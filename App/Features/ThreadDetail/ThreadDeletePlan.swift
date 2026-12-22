import Storage

/// What "Delete" does to an open conversation. Permanent deletion only ever destroys emails that are
/// themselves in Trash or Spam, matching the list's per-mailbox scope.
enum ThreadDeletePlan: Equatable {
    case moveToTrash(emailIds: [String])
    /// `total` is the size of the conversation, so the UI can say when only part of it goes.
    /// `scope` is set when the deletion is limited to the Trash or Spam mailbox being viewed.
    case deleteForever(emailIds: [String], total: Int, scope: Scope?)

    struct Scope: Equatable {
        let mailboxId: String
        /// "Trash" or "Spam".
        let name: String
    }

    static func resolve(
        destination: SidebarDestination?,
        emails: [EmailRecord],
        mailboxes: [MailboxRecord]
    ) -> ThreadDeletePlan {
        let trashOrJunkIds = Set(mailboxes.filter(\.isTrashOrJunk).map(\.id))

        // Opened from the Trash or Spam list: destroy only what is in that mailbox.
        if case .mailbox(let viewedId) = destination,
           let viewed = mailboxes.first(where: { $0.id == viewedId && $0.isTrashOrJunk }) {
            let scope = Scope(mailboxId: viewedId, name: viewed.isTrash ? "Trash" : "Spam")
            let ids = emails.filter { isDestroyable($0, scope: scope, trashOrJunkIds: trashOrJunkIds) }.map(\.id)
            if !ids.isEmpty {
                return .deleteForever(emailIds: ids, total: emails.count, scope: scope)
            }
        }

        // Elsewhere (Inbox, search, ...): only when no message has a copy anywhere else.
        let isWhollyDiscarded = !emails.isEmpty && emails.allSatisfy {
            isDestroyable($0, scope: nil, trashOrJunkIds: trashOrJunkIds)
        }
        return isWhollyDiscarded
            ? .deleteForever(emailIds: emails.map(\.id), total: emails.count, scope: nil)
            : .moveToTrash(emailIds: emails.map(\.id))
    }

    /// The one rule for what may be destroyed, both when offering and when carrying out.
    private static func isDestroyable(_ email: EmailRecord, scope: Scope?, trashOrJunkIds: Set<String>) -> Bool {
        let ids = email.parsedMailboxIds
        if let scope {
            return ids.contains(scope.mailboxId)
        }
        return !ids.isEmpty && ids.isSubset(of: trashOrJunkIds)
    }

    /// The plan the user confirmed, minus anything that no longer qualifies since it was shown.
    /// It never gains emails. `nil` if nothing is left to destroy.
    func revalidated(emails: [EmailRecord], mailboxes: [MailboxRecord]) -> ThreadDeletePlan? {
        guard case .deleteForever(let ids, let total, let scope) = self else { return self }
        let trashOrJunkIds = Set(mailboxes.filter(\.isTrashOrJunk).map(\.id))
        let destroyable = emails.filter { Self.isDestroyable($0, scope: scope, trashOrJunkIds: trashOrJunkIds) }
        let remaining = ids.filter(Set(destroyable.map(\.id)).contains)
        return remaining.isEmpty ? nil : .deleteForever(emailIds: remaining, total: total, scope: scope)
    }

    var isPermanent: Bool {
        if case .deleteForever = self { true } else { false }
    }

    /// Number of messages destroyed when that is only part of the conversation, otherwise `nil`.
    private var partialCount: Int? {
        guard case .deleteForever(let ids, let total, _) = self, ids.count < total else { return nil }
        return ids.count
    }

    private var inMailbox: String {
        guard case .deleteForever(_, _, let scope?) = self else { return "" }
        return " in \(scope.name)"
    }

    private static func messages(_ count: Int) -> String {
        count == 1 ? "1 Message" : "\(count) Messages"
    }

    var menuTitle: String {
        guard isPermanent else { return "Delete" }
        return partialCount.map { "Delete \(Self.messages($0))\(inMailbox) Forever" } ?? "Delete Forever"
    }

    /// Shorter than `menuTitle` to fit the bottom toolbar.
    var toolbarTitle: String {
        guard isPermanent else { return "Delete" }
        return partialCount.map { "Delete \($0) Forever" } ?? "Delete Forever"
    }

    var confirmationTitle: String {
        guard isPermanent else { return "Move Conversation to Trash?" }
        return partialCount.map { "Delete \(Self.messages($0))\(inMailbox) Forever?" } ?? "Delete Conversation Forever?"
    }

    var confirmationButtonTitle: String {
        isPermanent ? menuTitle : "Move to Trash"
    }

    var confirmationMessage: String {
        guard case .deleteForever(let ids, let total, _) = self else {
            return "All messages in this conversation will be moved to Trash."
        }
        guard ids.count < total else {
            return "This conversation will be permanently removed from your account."
        }
        return "\(ids.count) of the \(total) messages in this conversation\(inMailbox.isEmpty ? "" : ", the \(ids.count == 1 ? "one" : "ones")\(inMailbox),") will be permanently deleted. The rest will not be affected."
    }

    var bannerMessage: String {
        guard isPermanent else { return "Moved to Trash" }
        return partialCount.map { "Deleted \(Self.messages($0).lowercased()) permanently" } ?? "Deleted permanently"
    }
}

/// Which emails of a conversation the spam actions may touch.
enum SpamActionScope {
    /// The user's own mail (Sent, drafts, scheduled) is never reported; mail in Trash only when
    /// the user is acting from the Trash list itself.
    static func canReport(
        mailboxIds: Set<String>,
        isDraft: Bool,
        mailboxes: [MailboxRecord],
        viewedMailboxId: String? = nil
    ) -> Bool {
        !isDraft && !mailboxes.contains { mailbox in
            guard mailboxIds.contains(mailbox.id) else { return false }
            switch mailbox.role?.lowercased() {
            case StorageConstants.MailboxRole.sent,
                 StorageConstants.MailboxRole.drafts,
                 StorageConstants.MailboxRole.scheduled:
                return true
            case StorageConstants.MailboxRole.trash:
                return mailbox.id != viewedMailboxId
            default:
                return false
            }
        }
    }

    static func reportable(_ emails: [EmailRecord], mailboxes: [MailboxRecord]) -> [EmailRecord] {
        emails.filter { canReport(mailboxIds: $0.parsedMailboxIds, isDraft: $0.isDraft, mailboxes: mailboxes) }
    }

    /// `move` is what is in the Spam mailbox and goes back to Inbox. `unmark` only carries the
    /// `$junk` keyword elsewhere, so it must stay where it is.
    static func notSpam(
        _ emails: [EmailRecord],
        mailboxes: [MailboxRecord]
    ) -> (move: [EmailRecord], unmark: [EmailRecord]) {
        let junkIds = Set(mailboxes.filter(\.isJunk).map(\.id))
        let move = emails.filter { !$0.parsedMailboxIds.isDisjoint(with: junkIds) }
        let unmark = emails.filter {
            $0.parsedMailboxIds.isDisjoint(with: junkIds) && $0.parsedKeywords["$junk"] == true
        }
        return (move, unmark)
    }
}
