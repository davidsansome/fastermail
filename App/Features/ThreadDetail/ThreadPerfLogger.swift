import Foundation
import OSLog
import os

/// Lightweight, thread-safe performance instrumentation for measuring every stage of opening
/// and rendering a thread. Emits structured `[ThreadPerf]` lines via `os.Logger` and `OSSignposter`
/// in `DEBUG` builds with millisecond offsets relative to the user's tap (`t0`), logging ONLY
/// opaque IDs, counts, byte sizes, and durations (never private email content, subjects, or addresses).
/// In Release builds, all logging & timing calls compile down to near-zero no-ops.
enum ThreadPerfLogger {
    static let logger = Logger(subsystem: "com.davidsansome.fastermail", category: "ThreadPerf")
    static let signposter = OSSignposter(logger: logger)

    #if DEBUG
    private struct TraceState: Sendable {
        var traceId: Int = 0
        var threadId: String?
        var tapTimeNs: UInt64 = 0
        var snapshotCount: Int = 0
        var fullRenderCount: Int = 0
        var webViewLoadCount: Int = 0
    }

    private static let state = OSAllocatedUnfairLock(initialState: TraceState())
    #endif

    /// Returns monotonic uptime in nanoseconds (`DispatchTime.now().uptimeNanoseconds`).
    @inline(__always)
    static func nowNs() -> UInt64 {
        #if DEBUG
        return DispatchTime.now().uptimeNanoseconds
        #else
        return 0
        #endif
    }

    /// Computes elapsed milliseconds between two `nowNs()` timestamps.
    @inline(__always)
    static func elapsedMs(since startNs: UInt64, to endNs: UInt64 = nowNs()) -> Double {
        #if DEBUG
        guard endNs >= startNs else { return 0 }
        return Double(endNs - startNs) / 1_000_000.0
        #else
        return 0
        #endif
    }

    /// Records `t0` when the user taps a thread row in `ThreadListView` (or opens a thread).
    @discardableResult
    static func markTap(threadId: String, source: String = "threadList") -> Int {
        #if DEBUG
        let now = nowNs()
        let traceId: Int = state.withLock { s in
            s.traceId += 1
            s.threadId = threadId
            s.tapTimeNs = now
            s.snapshotCount = 0
            s.fullRenderCount = 0
            s.webViewLoadCount = 0
            return s.traceId
        }
        signposter.emitEvent("ThreadOpenTap", "trace=\(traceId) thread=\(shortId(threadId)) source=\(source)")
        logger.notice("[ThreadPerf] trace=\(traceId, privacy: .public) t=+0.0ms stage=tap thread=\(shortId(threadId), privacy: .public) source=\(source, privacy: .public)")
        return traceId
        #else
        return 0
        #endif
    }

    /// Ensures a trace exists if a thread is opened programmatically without going through `ThreadListView` tap.
    static func ensureTrace(threadId: String, source: String) {
        #if DEBUG
        let now = nowNs()
        let created: Int? = state.withLock { s in
            if s.threadId == threadId && s.tapTimeNs > 0 {
                return nil
            }
            s.traceId += 1
            s.threadId = threadId
            s.tapTimeNs = now
            s.snapshotCount = 0
            s.fullRenderCount = 0
            s.webViewLoadCount = 0
            return s.traceId
        }
        if let traceId = created {
            logger.notice("[ThreadPerf] trace=\(traceId, privacy: .public) t=+0.0ms stage=open_implicit thread=\(shortId(threadId), privacy: .public) source=\(source, privacy: .public)")
        }
        #endif
    }

    static func nextSnapshotIndex(for threadId: String) -> Int {
        #if DEBUG
        return state.withLock { s in
            guard s.threadId == threadId else { return 0 }
            s.snapshotCount += 1
            return s.snapshotCount
        }
        #else
        return 0
        #endif
    }

    static func nextFullRenderIndex(for threadId: String) -> Int {
        #if DEBUG
        return state.withLock { s in
            guard s.threadId == threadId else { return 0 }
            s.fullRenderCount += 1
            return s.fullRenderCount
        }
        #else
        return 0
        #endif
    }

    static func nextWebViewLoadIndex(for threadId: String) -> Int {
        #if DEBUG
        return state.withLock { s in
            guard s.threadId == threadId else { return 0 }
            s.webViewLoadCount += 1
            return s.webViewLoadCount
        }
        #else
        return 0
        #endif
    }

    /// Logs a structured `[ThreadPerf]` event with `t=+XX.Xms` relative to the active tap for `threadId`.
    static func log(
        threadId: String?,
        stage: String,
        durationMs: Double? = nil,
        details: @autoclosure () -> String = ""
    ) {
        #if DEBUG
        let now = nowNs()
        let (traceId, offsetMs): (Int, Double) = state.withLock { s in
            guard let threadId, s.threadId == threadId, s.tapTimeNs > 0 else {
                return (s.traceId, 0)
            }
            return (s.traceId, elapsedMs(since: s.tapTimeNs, to: now))
        }
        let tStr = String(format: "%.1f", offsetMs)
        let durPart = durationMs.map { String(format: " dur=%.1fms", $0) } ?? ""
        let detailStr = details()
        let detailPart = detailStr.isEmpty ? "" : " \(detailStr)"
        let tid = threadId.map(shortId) ?? "nil"
        logger.notice("[ThreadPerf] trace=\(traceId, privacy: .public) t=+\(tStr, privacy: .public)ms stage=\(stage, privacy: .public)\(durPart, privacy: .public) thread=\(tid, privacy: .public)\(detailPart, privacy: .public)")
        #endif
    }

    /// Logs a structured `[ThreadPerf]` event inside code that doesn't hold `threadId` directly
    /// (e.g., `ThreadHTMLDocumentBuilder.render`), attaching it to whichever trace is currently active.
    static func logActive(
        stage: String,
        durationMs: Double? = nil,
        details: @autoclosure () -> String = ""
    ) {
        #if DEBUG
        let now = nowNs()
        let (traceId, tid, offsetMs): (Int, String, Double) = state.withLock { s in
            let offset = s.tapTimeNs > 0 ? elapsedMs(since: s.tapTimeNs, to: now) : 0
            return (s.traceId, s.threadId.map(shortId) ?? "none", offset)
        }
        let tStr = String(format: "%.1f", offsetMs)
        let durPart = durationMs.map { String(format: " dur=%.1fms", $0) } ?? ""
        let detailStr = details()
        let detailPart = detailStr.isEmpty ? "" : " \(detailStr)"
        logger.notice("[ThreadPerf] trace=\(traceId, privacy: .public) t=+\(tStr, privacy: .public)ms stage=\(stage, privacy: .public)\(durPart, privacy: .public) thread=\(tid, privacy: .public)\(detailPart, privacy: .public)")
        #endif
    }

    /// Returns a short, non-sensitive prefix of an opaque ID for readable logs.
    static func shortId(_ raw: String) -> String {
        if raw.count <= 16 { return raw }
        return String(raw.prefix(16)) + "…"
    }
}
