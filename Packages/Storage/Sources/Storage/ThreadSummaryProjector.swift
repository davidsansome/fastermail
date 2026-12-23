import Foundation
import GRDB

/// Keyset cursor for paginating `thread_mailbox_summaries` in
/// `(isPinned DESC, latestReceivedAt DESC, threadId DESC)` order.
public struct ThreadPageCursor: Hashable, Codable, Sendable {
    public let isPinned: Bool
    public let latestReceivedAt: Double
    public let threadId: String

    public init(isPinned: Bool, latestReceivedAt: Double, threadId: String) {
        self.isPinned = isPinned
        self.latestReceivedAt = latestReceivedAt
        self.threadId = threadId
    }
}

/// One keyset-paginated slice of `thread_mailbox_summaries`.
public struct ThreadPage: Equatable, Sendable {
    public let items: [ThreadMailboxSummaryRecord]
    public let nextCursor: ThreadPageCursor?
    public let hasMore: Bool

    public init(
        items: [ThreadMailboxSummaryRecord],
        nextCursor: ThreadPageCursor?,
        hasMore: Bool
    ) {
        self.items = items
        self.nextCursor = nextCursor
        self.hasMore = hasMore
    }
}

/// Incrementally maintains `thread_mailbox_summaries` (both real mailboxes/labels
/// and built-in Smart Views) inside GRDB write transactions, and provides covering-index
/// keyset pagination for the 120fps thread list.
///
/// Semantics:
/// - **Per-mailbox sort date, unread count, and pin state:** In each mailbox/label `M`,
///   `latestReceivedAt`, `latestEmailId`, `subject`, `preview`, `unreadCount`, `isUnread`,
///   `isPinned`, `hasAttachment`, and `messageCount` are derived strictly from the emails
///   in that thread belonging to `M`.
/// - **Trash & Junk exclusion:** Emails belonging to any mailbox with role `trash` or `junk`
///   are strictly excluded from all non-Trash/non-Junk mailboxes and from all Smart Views
///   (`smart:unread`, `smart:pinned`, `smart:attachments`). They appear only in Trash/Junk views.
/// - **Only differences are written:** rows that come out as they are stored are left alone, so a write that
///   changes no summary wakes no list. Whatever goes into a row must come out the same each time
///   (sorted, or in the order of the emails). A list that shows more than the summaries hold has to watch
///   `emails` too.
public struct ThreadSummaryProjector: Sendable {
    public init() {}

    /// Lightweight projection row avoiding decoding `htmlBody` / `textBody` / `plainTextExtracted`.
    private struct ProjectedEmailRow: FetchableRecord, Decodable {
        let rowid: Int64
        let id: String
        let receivedAt: Double
        let subject: String
        let preview: String
        let fromJson: String
        let keywordsJson: String
        let mailboxIdsJson: String
        let hasAttachment: Bool

        var parsedMailboxIds: Set<String> {
            StorageJSON.parseMailboxIDs(from: mailboxIdsJson)
        }

        var parsedFrom: [EmailAddressValue] {
            StorageJSON.parseAddresses(from: fromJson)
        }

        var isUnread: Bool {
            StorageJSON.parseKeywords(from: keywordsJson)["$seen"] != true
        }

        var isPinned: Bool {
            let keywords = StorageJSON.parseKeywords(from: keywordsJson)
            return keywords["$flagged"] == true || keywords["$pinned"] == true
        }
    }

    // MARK: - Incremental Projection

    /// Recomputes `thread_mailbox_summaries` for the specified `threadIds` inside an active
    /// GRDB write transaction.
    public func recompute(
        accountId: String,
        threadIds: some Sequence<String>,
        in db: Database
    ) throws {
        let uniqueThreadIds = Set(threadIds)
        guard !uniqueThreadIds.isEmpty else { return }

        #if DEBUG
        let t0 = StoragePerfLogger.now()
        #endif
        let trashOrJunkIds = try Self.trashAndJunkIds(accountId: accountId, in: db)

        let mailboxesJson = try StorageJSON.encode(fetchSummarizedMailboxIds(accountId: accountId, in: db))

        for threadId in uniqueThreadIds {
            var stored = try fetchSummaries(
                accountId: accountId, threadId: threadId, mailboxesJson: mailboxesJson, in: db
            )
            let summaries = try summarize(
                accountId: accountId, threadId: threadId, trashOrJunkIds: trashOrJunkIds, in: db
            )
            for summary in summaries {
                guard let old = stored.removeValue(forKey: summary.mailboxId) else {
                    try summary.insert(db)
                    continue
                }
                if summary != old {
                    try summary.updateChanges(db, from: old)
                }
            }
            for gone in stored.values {
                try gone.delete(db)
            }
        }
        #if DEBUG
        let elapsed = StoragePerfLogger.elapsedMs(since: t0)
        StoragePerfLogger.log(
            "[ThreadPerf] Storage.projector.recompute threads=\(uniqueThreadIds.count) ms=\(StoragePerfLogger.formatMs(elapsed))"
        )
        #endif
    }

    /// Recomputes `thread_mailbox_summaries` for every thread in the given account.
    public func recomputeAll(
        accountId: String,
        in db: Database
    ) throws {
        let emailThreads = try String.fetchAll(
            db,
            sql: "SELECT DISTINCT threadId FROM emails WHERE accountId = ?",
            arguments: [accountId]
        )
        let summaryThreads = try String.fetchAll(
            db,
            sql: "SELECT DISTINCT threadId FROM thread_mailbox_summaries WHERE accountId = ?",
            arguments: [accountId]
        )
        let allThreadIds = Set(emailThreads).union(summaryThreads)
        try recompute(accountId: accountId, threadIds: allThreadIds, in: db)
    }

    // MARK: - Keyset Pagination

    /// Fetches a keyset-paginated slice of `thread_mailbox_summaries` using the covering index
    /// `(accountId, mailboxId, isPinned DESC, latestReceivedAt DESC, threadId DESC)`.
    /// `notOlderThan` leaves out unpinned threads with nothing that new.
    public func fetchThreadPage(
        accountId: String,
        mailboxId: String,
        after cursor: ThreadPageCursor? = nil,
        notOlderThan floor: Double? = nil,
        limit: Int = 50,
        in db: Database
    ) throws -> ThreadPage {
        let clampedLimit = max(1, limit)
        let fetchLimit = clampedLimit + 1

        func fetch(_ extra: String, _ extraArguments: StatementArguments, limit: Int) throws -> [ThreadMailboxSummaryRecord] {
            try ThreadMailboxSummaryRecord.fetchAll(
                db,
                sql: """
                    SELECT *
                    FROM thread_mailbox_summaries
                    WHERE accountId = ? AND mailboxId = ?\(extra)
                    ORDER BY isPinned DESC, latestReceivedAt DESC, threadId DESC
                    LIMIT ?
                """,
                arguments: [accountId, mailboxId] + extraArguments + [limit]
            )
        }

        var rows: [ThreadMailboxSummaryRecord] = []
        if let floor {
            // Pinned and other threads separately, so that the index stops at the floor instead of
            // reading every older row to see whether it is pinned.
            if cursor?.isPinned ?? true {
                var extra = " AND isPinned = 1"
                var arguments = StatementArguments()
                if let cursor {
                    extra += " AND (latestReceivedAt, threadId) < (?, ?)"
                    arguments += [cursor.latestReceivedAt, cursor.threadId]
                }
                rows = try fetch(extra, arguments, limit: fetchLimit)
            }
            if rows.count < fetchLimit {
                var extra = " AND isPinned = 0 AND latestReceivedAt >= ?"
                var arguments: StatementArguments = [floor]
                if let cursor, !cursor.isPinned {
                    extra += " AND (latestReceivedAt, threadId) < (?, ?)"
                    arguments += [cursor.latestReceivedAt, cursor.threadId]
                }
                rows += try fetch(extra, arguments, limit: fetchLimit - rows.count)
            }
        } else if let cursor {
            rows = try fetch(
                " AND (isPinned, latestReceivedAt, threadId) < (?, ?, ?)",
                [cursor.isPinned, cursor.latestReceivedAt, cursor.threadId],
                limit: fetchLimit
            )
        } else {
            rows = try fetch("", StatementArguments(), limit: fetchLimit)
        }

        let hasMore = rows.count > clampedLimit
        let pageItems = hasMore ? Array(rows.prefix(clampedLimit)) : rows
        let nextCursor = hasMore ? pageItems.last?.cursor : nil

        return ThreadPage(
            items: pageItems,
            nextCursor: nextCursor,
            hasMore: hasMore
        )
    }

    /// Convenience overload reading from any `DatabaseReader`.
    public func fetchThreadPage(
        accountId: String,
        mailboxId: String,
        after cursor: ThreadPageCursor? = nil,
        limit: Int = 50,
        from reader: any DatabaseReader
    ) throws -> ThreadPage {
        try reader.read { db in
            try fetchThreadPage(
                accountId: accountId,
                mailboxId: mailboxId,
                after: cursor,
                limit: limit,
                in: db
            )
        }
    }

    // MARK: - Internal Projection Logic

    public static func trashAndJunkIds(
        accountId: String,
        in db: Database
    ) throws -> Set<String> {
        let ids = try String.fetchAll(
            db,
            sql: """
                SELECT id
                FROM mailboxes
                WHERE accountId = ?
                  AND LOWER(COALESCE(role, '')) IN (?, ?)
            """,
            arguments: [
                accountId,
                StorageConstants.MailboxRole.trash,
                StorageConstants.MailboxRole.junk,
            ]
        )
        return Set(ids)
    }

    /// The threads with mail in a mailbox that has become Trash or Spam, or stopped being it, since `before`:
    /// the role decides which lists their mail is in, so all their summaries are due.
    public static func threadIds(
        inBinsChangedSince before: Set<String>, accountId: String, in db: Database
    ) throws -> Set<String> {
        let changed = try trashAndJunkIds(accountId: accountId, in: db).symmetricDifference(before)
        guard !changed.isEmpty else { return [] }
        return try String.fetchSet(
            db,
            sql: """
                SELECT e.threadId FROM email_mailboxes AS em
                JOIN emails AS e ON e.accountId = em.accountId AND e.id = em.emailId
                WHERE em.accountId = ? AND em.mailboxId IN (SELECT value FROM json_each(?))
            """,
            arguments: [accountId, StorageJSON.encode(Array(changed))]
        )
    }

    /// Every mailbox and smart view with a stored row, found by stepping through the primary key from one to
    /// the next. No index leads to a thread's rows, but with these the key does: without, each thread would
    /// cost a walk through the whole account's.
    private func fetchSummarizedMailboxIds(accountId: String, in db: Database) throws -> [String] {
        try String.fetchAll(
            db,
            sql: """
                WITH RECURSIVE found(id) AS (
                    SELECT MIN(mailboxId) FROM thread_mailbox_summaries WHERE accountId = ?1
                    UNION ALL
                    SELECT (
                        SELECT MIN(mailboxId) FROM thread_mailbox_summaries WHERE accountId = ?1 AND mailboxId > found.id
                    ) FROM found WHERE found.id IS NOT NULL
                )
                SELECT id FROM found WHERE id IS NOT NULL
            """,
            arguments: [accountId]
        )
    }

    /// The stored rows of a thread, by mailbox.
    private func fetchSummaries(
        accountId: String,
        threadId: String,
        mailboxesJson: String,
        in db: Database
    ) throws -> [String: ThreadMailboxSummaryRecord] {
        let statement = try db.cachedStatement(sql: """
            SELECT * FROM thread_mailbox_summaries
            WHERE accountId = ? AND mailboxId IN (SELECT value FROM json_each(?)) AND threadId = ?
        """)
        let rows = try ThreadMailboxSummaryRecord.fetchAll(statement, arguments: [accountId, mailboxesJson, threadId])
        return Dictionary(uniqueKeysWithValues: rows.map { ($0.mailboxId, $0) })
    }

    /// The rows a thread should have, one for each mailbox and smart view it is in.
    private func summarize(
        accountId: String,
        threadId: String,
        trashOrJunkIds: Set<String>,
        in db: Database
    ) throws -> [ThreadMailboxSummaryRecord] {
        // Select only lightweight columns so cached HTML/text bodies are never decoded here.
        let statement = try db.cachedStatement(sql: """
            SELECT rowid, id, receivedAt, subject, preview,
                   fromJson, keywordsJson, mailboxIdsJson, hasAttachment
            FROM emails
            WHERE accountId = ? AND threadId = ?
            ORDER BY receivedAt ASC, rowid ASC
        """)
        let emails = try ProjectedEmailRow.fetchAll(statement, arguments: [accountId, threadId])
        guard !emails.isEmpty else { return [] }

        let emailMemberships: [(email: ProjectedEmailRow, mailboxIds: Set<String>, isTrashOrJunk: Bool)] = emails.map { email in
            let ids = email.parsedMailboxIds
            let inTrashOrJunk = !ids.isDisjoint(with: trashOrJunkIds)
            return (email, ids, inTrashOrJunk)
        }

        let activeEmails = emailMemberships.filter { !$0.isTrashOrJunk }.map(\.email)

        var activeLabelIds = Set<String>()
        var emailsByMailbox: [String: [ProjectedEmailRow]] = [:]

        for entry in emailMemberships {
            for mailboxId in entry.mailboxIds {
                let isTargetTrashOrJunk = trashOrJunkIds.contains(mailboxId)
                if isTargetTrashOrJunk {
                    emailsByMailbox[mailboxId, default: []].append(entry.email)
                } else if !entry.isTrashOrJunk {
                    emailsByMailbox[mailboxId, default: []].append(entry.email)
                    activeLabelIds.insert(mailboxId)
                }
            }
        }

        let sortedActiveLabels = activeLabelIds.sorted()
        var summaries: [ThreadMailboxSummaryRecord] = []

        for (mailboxId, subset) in emailsByMailbox {
            guard !subset.isEmpty else { continue }
            let labelsForRow = trashOrJunkIds.contains(mailboxId) ? [mailboxId] : sortedActiveLabels
            summaries.append(buildSummary(
                accountId: accountId,
                mailboxId: mailboxId,
                threadId: threadId,
                subset: subset,
                labelMailboxIds: labelsForRow
            ))
        }

        if !activeEmails.isEmpty {
            let activeHasUnread = activeEmails.contains(where: \.isUnread)
            let activeHasPinned = activeEmails.contains(where: \.isPinned)
            let activeHasAttachment = activeEmails.contains(where: \.hasAttachment)

            if activeHasUnread {
                summaries.append(buildSummary(
                    accountId: accountId,
                    mailboxId: StorageConstants.SmartView.unread,
                    threadId: threadId,
                    subset: activeEmails,
                    labelMailboxIds: sortedActiveLabels
                ))
            }

            if activeHasPinned {
                summaries.append(buildSummary(
                    accountId: accountId,
                    mailboxId: StorageConstants.SmartView.pinned,
                    threadId: threadId,
                    subset: activeEmails,
                    labelMailboxIds: sortedActiveLabels
                ))
            }

            if activeHasAttachment {
                summaries.append(buildSummary(
                    accountId: accountId,
                    mailboxId: StorageConstants.SmartView.attachments,
                    threadId: threadId,
                    subset: activeEmails,
                    labelMailboxIds: sortedActiveLabels
                ))
            }
        }
        return summaries
    }

    private func buildSummary(
        accountId: String,
        mailboxId: String,
        threadId: String,
        subset: [ProjectedEmailRow],
        labelMailboxIds: [String]
    ) -> ThreadMailboxSummaryRecord {
        let latest = subset[subset.count - 1]
        var unreadCount = 0
        var isPinned = false
        var hasAttachment = false
        var participants: [EmailAddressValue] = []
        var seenParticipantEmails = Set<String>()

        for email in subset {
            if email.isUnread {
                unreadCount += 1
            }
            if email.isPinned {
                isPinned = true
            }
            if email.hasAttachment {
                hasAttachment = true
            }
            for sender in email.parsedFrom {
                let key = sender.email.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                if seenParticipantEmails.insert(key).inserted {
                    participants.append(sender)
                }
            }
        }

        return ThreadMailboxSummaryRecord(
            accountId: accountId,
            mailboxId: mailboxId,
            threadId: threadId,
            latestReceivedAt: latest.receivedAt,
            latestEmailId: latest.id,
            subject: latest.subject,
            preview: latest.preview,
            participantsJson: StorageJSON.encode(participants),
            messageCount: subset.count,
            unreadCount: unreadCount,
            isUnread: unreadCount > 0,
            isPinned: isPinned,
            hasAttachment: hasAttachment,
            mailboxIdsJson: StorageJSON.encode(labelMailboxIds)
        )
    }
}
