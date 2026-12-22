import Storage
import Testing
@testable import Fastermail

@Suite("Messages added to an open thread")
struct ThreadEarlierMessagesTests {
    private static func email(_ id: String, receivedAt: Double) -> EmailRecord {
        EmailRecord(accountId: "acc", id: id, threadId: "th", receivedAt: receivedAt)
    }

    @Test("Older messages that completing the thread added are told apart from new mail")
    func earlierButNotNewMail() {
        let emails = [Self.email("old", receivedAt: 1), Self.email("opened", receivedAt: 2), Self.email("new", receivedAt: 3)]

        let earlier = ThreadEarlierMessages.find(in: emails, seenIds: ["opened"], openedNewestReceivedAt: 2)

        #expect(earlier.map(\.id) == ["old"])
    }
}
