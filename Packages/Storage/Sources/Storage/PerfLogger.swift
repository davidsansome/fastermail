import Foundation
import os

/// Lightweight, zero-PII instrumentation logger for Storage and SyncEngine operations during thread loading.
/// Shares the `com.davidsansome.fastermail` / `ThreadPerf` category so unified `os_log` captures
/// correlate directly with UI timings.
///
/// Emits `.notice` logs in `DEBUG` builds for Simulator benchmarking and is a zero-overhead no-op
/// in Release builds.
public enum PerfLogger {
    #if DEBUG
    static let logger = Logger(subsystem: "com.davidsansome.fastermail", category: "ThreadPerf")
    #endif

    public static func now() -> ContinuousClock.Instant {
        ContinuousClock.now
    }

    public static func elapsedMs(since start: ContinuousClock.Instant) -> Double {
        let duration = ContinuousClock.now - start
        let components = duration.components
        return Double(components.seconds) * 1_000.0 + Double(components.attoseconds) / 1e15
    }

    public static func formatMs(_ ms: Double) -> String {
        String(format: "%.2f", ms)
    }

    public static func log(_ message: @autoclosure () -> String) {
        #if DEBUG
        let rendered = message()
        logger.notice("\(rendered, privacy: .public)")
        #endif
    }
}
