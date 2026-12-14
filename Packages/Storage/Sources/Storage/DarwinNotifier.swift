import CoreFoundation
import Foundation
import Synchronization

/// Token representing an active Darwin notification observation.
/// Cancels automatically on `deinit` or explicit `cancel()`.
public final class DarwinNotificationToken: Sendable {
    private let cancelBlock: @Sendable () -> Void
    private let isCancelled = Mutex(false)

    init(cancel: @escaping @Sendable () -> Void) {
        self.cancelBlock = cancel
    }

    public func cancel() {
        let shouldCancel = isCancelled.withLock { cancelled in
            if cancelled { return false }
            cancelled = true
            return true
        }
        if shouldCancel {
            cancelBlock()
        }
    }

    deinit {
        cancel()
    }
}

/// Process-lifetime registry backing `CFNotificationCenterGetDarwinNotifyCenter()`
/// so C callbacks never dereference a deallocated observer pointer.
private final class DarwinRegistry: Sendable {
    static let shared = DarwinRegistry()

    private struct State {
        var handlersByName: [String: [UUID: @Sendable () -> Void]] = [:]
        var registeredNames: Set<String> = []
    }

    private let state = Mutex(State())

    private init() {}

    func observe(name: String, handler: @escaping @Sendable () -> Void) -> DarwinNotificationToken {
        let tokenID = UUID()
        let observer = Unmanaged.passUnretained(self).toOpaque()

        state.withLock { state in
            var handlers = state.handlersByName[name] ?? [:]
            handlers[tokenID] = handler
            state.handlersByName[name] = handlers

            if !state.registeredNames.contains(name) {
                state.registeredNames.insert(name)
                let center = CFNotificationCenterGetDarwinNotifyCenter()
                CFNotificationCenterAddObserver(
                    center,
                    observer,
                    darwinNotificationCallback,
                    name as CFString,
                    nil,
                    .deliverImmediately
                )
            }
        }

        return DarwinNotificationToken { [weak self] in
            self?.removeObserver(name: name, tokenID: tokenID)
        }
    }

    private func removeObserver(name: String, tokenID: UUID) {
        let observer = Unmanaged.passUnretained(self).toOpaque()

        state.withLock { state in
            guard var handlers = state.handlersByName[name] else {
                return
            }
            handlers.removeValue(forKey: tokenID)
            if handlers.isEmpty {
                state.handlersByName.removeValue(forKey: name)
                if state.registeredNames.remove(name) != nil {
                    let center = CFNotificationCenterGetDarwinNotifyCenter()
                    let cfName = CFNotificationName(name as CFString)
                    CFNotificationCenterRemoveObserver(center, observer, cfName, nil)
                }
            } else {
                state.handlersByName[name] = handlers
            }
        }
    }

    fileprivate func dispatch(name: String) {
        let handlers: [@Sendable () -> Void] = state.withLock { state in
            guard let map = state.handlersByName[name] else { return [] }
            return Array(map.values)
        }
        for handler in handlers {
            handler()
        }
    }
}

private func darwinNotificationCallback(
    center: CFNotificationCenter?,
    observer: UnsafeMutableRawPointer?,
    name: CFNotificationName?,
    object: UnsafeRawPointer?,
    userInfo: CFDictionary?
) {
    guard let observer, let cfName = name?.rawValue as String? else {
        return
    }
    let registry = Unmanaged<DarwinRegistry>.fromOpaque(observer).takeUnretainedValue()
    registry.dispatch(name: cfName)
}

/// Cross-process notification bridge backed by `CFNotificationCenterGetDarwinNotifyCenter()`.
///
/// Used by the Notification Service Extension (NSE) to signal the main app whenever
/// it commits changes to the shared App Group SQLite database.
public final class DarwinNotifier: Sendable {
    public static let shared = DarwinNotifier()

    public init() {}

    /// Posts a Darwin notification for the given name.
    public func post(name: String = StorageConstants.dbDidChangeNotificationName) {
        let center = CFNotificationCenterGetDarwinNotifyCenter()
        let cfName = CFNotificationName(name as CFString)
        CFNotificationCenterPostNotification(center, cfName, nil, nil, true)
    }

    /// Convenience helper posting `com.davidsansome.fastermail.dbDidChange`.
    public func postDatabaseDidChange() {
        post(name: StorageConstants.dbDidChangeNotificationName)
    }

    /// Registers a callback invoked whenever the named Darwin notification fires.
    /// Keep the returned token alive for the duration of the observation.
    public func observe(
        name: String = StorageConstants.dbDidChangeNotificationName,
        handler: @escaping @Sendable () -> Void
    ) -> DarwinNotificationToken {
        DarwinRegistry.shared.observe(name: name, handler: handler)
    }

    /// Returns an `AsyncStream` that yields each time the named Darwin notification fires.
    public func notifications(
        name: String = StorageConstants.dbDidChangeNotificationName
    ) -> AsyncStream<Void> {
        AsyncStream { continuation in
            let token = self.observe(name: name) {
                continuation.yield(())
            }
            continuation.onTermination = { _ in
                token.cancel()
            }
        }
    }
}
