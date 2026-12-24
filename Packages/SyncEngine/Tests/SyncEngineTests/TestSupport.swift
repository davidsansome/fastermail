import Foundation
import Synchronization

/// Whether `condition` comes true in good time.
func waitUntil(_ condition: () async throws -> Bool) async throws -> Bool {
    for _ in 0..<2000 {
        if try await condition() { return true }
        try await Task.sleep(for: .milliseconds(10))
    }
    return false
}

final class TestClock: Sendable {
    private let time: Mutex<Date>
    init(_ start: Date = Date(timeIntervalSince1970: 1_750_000_000)) { time = Mutex(start) }
    func now() -> Date { time.withLock { $0 } }
    func advance(_ seconds: TimeInterval = 600) { time.withLock { $0 += seconds } }
}

final class Flag: Sendable {
    private let value = Mutex(false)
    var isSet: Bool { value.withLock { $0 } }
    func set() { value.withLock { $0 = true } }
    func wait() async throws {
        while !isSet { try await Task.sleep(for: .milliseconds(10)) }
    }
}

final class Gate: Sendable {
    private let opened = Flag()
    let arrivals = Mutex(0)
    var isOpen: Bool { opened.isSet }
    func open() { opened.set() }
    func wait() async throws { try await opened.wait() }
}

/// Holds back requests calling `method` until the gate opens.
func hold(_ method: String, on backend: MockJMAPBackend) async -> Gate {
    let gate = Gate()
    await backend.setCustomMethodHandler { call, _ in
        if call.name == method, !gate.isOpen {
            gate.arrivals.withLock { $0 += 1 }
            try await gate.wait()
        }
        return nil
    }
    return gate
}
