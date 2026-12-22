import Storage
import Testing
@testable import Fastermail

@Suite("Thread Delete Plan")
struct ThreadDeletePlanTests {
    private let mailboxes = ["inbox", "junk", "trash", "sent", "drafts"].map {
        MailboxRecord(accountId: "a", id: $0, name: $0, role: $0)
    } + [MailboxRecord(accountId: "a", id: "label", name: "Label")]

    private func email(_ id: String, in mailboxIds: String..., keywords: [String] = []) -> EmailRecord {
        func json(_ keys: [String]) -> String {
            "{" + keys.map { "\"\($0)\":true" }.joined(separator: ",") + "}"
        }
        return EmailRecord(
            accountId: "a", id: id, threadId: "t", receivedAt: 0,
            keywordsJson: json(keywords), mailboxIdsJson: json(mailboxIds)
        )
    }

    private func plan(_ destination: SidebarDestination?, _ emails: [EmailRecord]) -> ThreadDeletePlan {
        ThreadDeletePlan.resolve(destination: destination, emails: emails, mailboxes: mailboxes)
    }

    @Test("A partly spam conversation is only moved to Trash outside the Spam mailbox")
    func mixedOutsideSpam() {
        let emails = [email("1", in: "inbox"), email("2", in: "junk")]
        // Inbox, search opened over the Inbox (destination is nil or a smart view), saved search.
        for destination in [SidebarDestination.mailbox(id: "inbox"), nil, .smartView(.unread), .savedSearch(id: "s")] {
            #expect(plan(destination, emails) == .moveToTrash(emailIds: ["1", "2"]))
        }
    }

    @Test("Viewing Spam or Trash destroys only the emails in that mailbox")
    func scopedToViewedMailbox() {
        let emails = [email("1", in: "inbox"), email("2", in: "junk"), email("3", in: "trash", "label")]
        #expect(plan(.mailbox(id: "junk"), emails) == .deleteForever(emailIds: ["2"], total: 3, scope: .init(mailboxId: "junk", name: "Spam")))
        // An email in Trash and a label goes, as it does from the list.
        #expect(plan(.mailbox(id: "trash"), emails) == .deleteForever(emailIds: ["3"], total: 3, scope: .init(mailboxId: "trash", name: "Trash")))
        #expect(plan(.mailbox(id: "junk"), emails).confirmationTitle == "Delete 1 Message in Spam Forever?")
        #expect(plan(.mailbox(id: "junk"), emails).confirmationMessage.contains("the one in Spam,"))
        #expect(plan(.mailbox(id: "junk"), emails).bannerMessage == "Deleted 1 message permanently")
    }

    @Test("A conversation wholly in Trash or Spam is deleted forever from anywhere")
    func whollyDiscarded() {
        for mailbox in ["trash", "junk"] {
            let emails = [email("1", in: mailbox), email("2", in: mailbox)]
            for destination in [SidebarDestination.mailbox(id: mailbox), .mailbox(id: "inbox"), nil] {
                let result = plan(destination, emails)
                #expect(result.isPermanent)
                #expect(result.confirmationButtonTitle == "Delete Forever")
            }
            #expect(plan(nil, emails).confirmationTitle == "Delete Conversation Forever?")
        }
    }

    @Test("Outside Trash and Spam, a copy elsewhere or an unknown mailbox blocks permanent deletion")
    func neverDestroysOtherCopies() {
        #expect(plan(.mailbox(id: "label"), [email("1", in: "trash", "label")]) == .moveToTrash(emailIds: ["1"]))
        #expect(plan(nil, [email("1", in: "trash"), email("2")]) == .moveToTrash(emailIds: ["1", "2"]))
        #expect(plan(.mailbox(id: "trash"), []) == .moveToTrash(emailIds: []))
    }

    @Test("A confirmed deletion never gains emails and drops ones rescued since")
    func revalidation() {
        let shown = plan(.mailbox(id: "trash"), [email("1", in: "trash"), email("2", in: "trash")])
        let later = [email("1", in: "trash"), email("2", in: "inbox"), email("3", in: "trash")]
        #expect(
            shown.revalidated(emails: later, mailboxes: mailboxes)
                == .deleteForever(emailIds: ["1"], total: 2, scope: .init(mailboxId: "trash", name: "Trash"))
        )
        #expect(shown.revalidated(emails: [email("1", in: "inbox")], mailboxes: mailboxes) == nil)
        // Scoped to Trash: moving on to Spam takes it out of what was confirmed.
        #expect(shown.revalidated(emails: [email("1", in: "junk")], mailboxes: mailboxes) == nil)

        // Unscoped: a new copy anywhere else, even while still in Trash, takes it out too.
        let whole = plan(nil, [email("1", in: "trash"), email("2", in: "junk")])
        let copied = [email("1", in: "trash", "label"), email("2", in: "trash")]
        #expect(
            whole.revalidated(emails: copied, mailboxes: mailboxes)
                == .deleteForever(emailIds: ["2"], total: 2, scope: nil)
        )

        let move = ThreadDeletePlan.moveToTrash(emailIds: ["1"])
        #expect(move.revalidated(emails: later, mailboxes: mailboxes) == move)
    }

    @Test("Only a thread picked from a list carries that list's scope")
    @MainActor
    func openedThreadSource() {
        let router = AppRouter(selectedDestination: .mailbox(id: "trash"))
        router.openThreadFromList("t")
        #expect(router.threadSourceDestination == .mailbox(id: "trash"))
        // Search and notifications assign the id directly, even for the thread already open.
        router.selectedThreadID = "t"
        #expect(router.threadSourceDestination == nil)
    }

    @Test("Report Spam leaves the user's own mail and Trash alone")
    func reportable() {
        let emails = [
            email("1", in: "inbox"), email("2", in: "sent"), email("3", in: "drafts"),
            email("4", in: "trash"), email("5", in: "label", keywords: ["$draft"]), email("6", in: "inbox", "sent"),
        ]
        #expect(SpamActionScope.reportable(emails, mailboxes: mailboxes).map(\.id) == ["1"])
        // Moving from the Trash list to Spam is explicit.
        func canReportFromTrash(isDraft: Bool) -> Bool {
            SpamActionScope.canReport(
                mailboxIds: ["trash"], isDraft: isDraft, mailboxes: mailboxes, viewedMailboxId: "trash"
            )
        }
        #expect(canReportFromTrash(isDraft: false))
        #expect(!canReportFromTrash(isDraft: true))
    }

    @Test("Not Spam moves only what is in the Spam mailbox")
    func notSpam() {
        let scope = SpamActionScope.notSpam(
            [
                email("1", in: "junk"),
                email("2", in: "trash", keywords: ["$junk"]),
                email("3", in: "inbox"),
            ],
            mailboxes: mailboxes
        )
        #expect(scope.move.map(\.id) == ["1"])
        #expect(scope.unmark.map(\.id) == ["2"])
    }
}
