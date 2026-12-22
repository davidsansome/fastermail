import Storage
import Testing
@testable import Fastermail

@Suite("Automatic mark-read")
@MainActor
struct AutoReadStateTests {
    private struct Busy: Error {}

    private let autoRead = AutoReadState()
    private let record = PendingMutationRecord(
        accountId: "acc", mutationType: "emailPatch", payloadJson: "{}",
        state: .queued, createdAt: 0, updatedAt: 0
    )

    @Test("A thread is claimed once, and again only after a failed write")
    func claim() {
        #expect(autoRead.claim(threadId: "a"))
        #expect(!autoRead.claim(threadId: "a"))
        autoRead.release(threadId: "b")
        #expect(!autoRead.claim(threadId: "a"))
        autoRead.release(threadId: "a")
        #expect(autoRead.claim(threadId: "a"))
    }

    @Test("Marking unread holds off automatic reading, from before the write")
    func suppressed() async throws {
        _ = try await autoRead.suppressing(threadId: "a", showing: "a") {
            #expect(!autoRead.claim(threadId: "a"))
            return record
        }
        #expect(autoRead.state == .suppressed(threadId: "a"))
        autoRead.release(threadId: "a")
        #expect(!autoRead.claim(threadId: "a"))
    }

    @Test("A write that fails or records nothing is rolled back")
    func rolledBack() async throws {
        _ = autoRead.claim(threadId: "a")
        _ = try await autoRead.suppressing(threadId: "a", showing: "a") { nil }
        #expect(autoRead.state == .marked(threadId: "a"))
        await #expect(throws: Busy.self) {
            _ = try await autoRead.suppressing(threadId: "a", showing: "a") { throw Busy() }
        }
        #expect(autoRead.state == .marked(threadId: "a"))
    }

    @Test("Another thread on show keeps its state")
    func anotherThread() async throws {
        _ = autoRead.claim(threadId: "b")
        // An Undo for a thread left earlier.
        _ = try await autoRead.suppressing(threadId: "a", showing: "b") { record }
        #expect(autoRead.state == .marked(threadId: "b"))

        // The view moves on while a failing write is under way.
        _ = try await autoRead.suppressing(threadId: "b", showing: "b") {
            autoRead.reset()
            _ = autoRead.claim(threadId: "c")
            return nil
        }
        #expect(autoRead.state == .marked(threadId: "c"))
    }
}
