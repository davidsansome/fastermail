import Foundation
import GRDB

/// Queries deciding which email bodies are missing from (or stale in) the local cache.
///
/// Sizes are judged by the server's truncation of the body text itself (`bodyTruncatedAtBytes`),
/// never by `emails.size`, which includes attachments and so would exclude short emails with photos.
public enum BodyCacheQueries {
    /// Which emails background backfill may download.
    public struct BackfillScope: Sendable, Equatable {
        /// Oldest `receivedAt` (epoch seconds) to backfill.
        public var receivedAfter: Double
        /// `true` restricts backfill to the Inbox.
        public var inboxOnly: Bool
        /// Per-body-part cap; emails already found to exceed it are skipped.
        public var maxBodyBytes: Int

        public init(receivedAfter: Double, inboxOnly: Bool, maxBodyBytes: Int) {
            self.receivedAfter = receivedAfter
            self.inboxOnly = inboxOnly
            self.maxBodyBytes = maxBodyBytes
        }
    }

    /// The next emails to backfill: Inbox newest first, then everything else newest first.
    /// Emails in Trash or Spam are never returned.
    public static func nextBackfillBatch(
        accountId: String,
        scope: BackfillScope,
        excluding excludedIds: Set<String> = [],
        limit: Int,
        in db: Database
    ) throws -> [String] {
        let inInbox = """
            EXISTS (
                SELECT 1 FROM email_mailboxes em
                JOIN mailboxes m ON m.accountId = em.accountId AND m.id = em.mailboxId
                WHERE em.accountId = e.accountId AND em.emailId = e.id AND LOWER(m.role) = ?
            )
        """
        var sql = """
            SELECT e.id, \(inInbox) AS inInbox
            FROM emails e
            WHERE e.accountId = ?
              AND e.bodyFetched = 0
              AND e.receivedAt >= ?
              AND COALESCE(e.bodyTruncatedAtBytes, 0) < ?
              AND NOT EXISTS (
                SELECT 1 FROM email_mailboxes em
                JOIN mailboxes m ON m.accountId = em.accountId AND m.id = em.mailboxId
                WHERE em.accountId = e.accountId AND em.emailId = e.id AND LOWER(m.role) IN (?, ?)
              )
        """
        var arguments: StatementArguments = [
            StorageConstants.MailboxRole.inbox,
            accountId, scope.receivedAfter, scope.maxBodyBytes,
            StorageConstants.MailboxRole.trash, StorageConstants.MailboxRole.junk,
        ]
        if scope.inboxOnly {
            sql += " AND inInbox"
        }
        if !excludedIds.isEmpty {
            sql += " AND e.id NOT IN (SELECT value FROM json_each(?))"
            arguments += [try jsonArray(excludedIds)]
        }
        sql += " ORDER BY inInbox DESC, e.receivedAt DESC LIMIT ?"
        arguments += [limit]
        return try String.fetchAll(db, sql: sql, arguments: arguments)
    }

    /// Emails in `threadIds` whose bodies still need downloading, newest first.
    public static func missingBodies(
        accountId: String,
        threadIds: [String],
        maxBodyBytes: Int,
        in db: Database
    ) throws -> [String] {
        try String.fetchAll(
            db,
            sql: """
                SELECT id FROM emails
                WHERE accountId = ?
                  AND bodyFetched = 0
                  AND COALESCE(bodyTruncatedAtBytes, 0) < ?
                  AND threadId IN (SELECT value FROM json_each(?))
                ORDER BY receivedAt DESC
            """,
            arguments: [accountId, maxBodyBytes, try jsonArray(threadIds)]
        )
    }

    /// The subset of `ids` whose bodies are not cached.
    public static func uncachedIds(accountId: String, among ids: [String], in db: Database) throws -> Set<String> {
        try Set(String.fetchAll(
            db,
            sql: """
                SELECT id FROM emails
                WHERE accountId = ? AND bodyFetched = 0 AND id IN (SELECT value FROM json_each(?))
            """,
            arguments: [accountId, try jsonArray(ids)]
        ))
    }

    /// The subset of `threadIds` that have at least one email and no missing bodies.
    public static func fullyCachedThreads(
        accountId: String,
        among threadIds: [String],
        in db: Database
    ) throws -> Set<String> {
        try Set(String.fetchAll(
            db,
            sql: """
                SELECT threadId FROM emails
                WHERE accountId = ? AND threadId IN (SELECT value FROM json_each(?))
                GROUP BY threadId
                HAVING MIN(bodyFetched) = 1
            """,
            arguments: [accountId, try jsonArray(threadIds)]
        ))
    }

    /// Saves only the body fields of `record` onto its existing row. Metadata, mailbox membership and
    /// thread summaries are untouched, so caching a body never disturbs pending local changes or makes
    /// the thread list reload. Does nothing if the email has since been deleted.
    public static func storeBody(of record: EmailRecord, in db: Database) throws {
        try db.execute(
            sql: """
                UPDATE emails
                SET bodyFetched = 1,
                    bodyFetchedAt = CAST(strftime('%s', 'now') AS REAL),
                    needsFtsIndex = 1,
                    plainTextExtracted = ?, textBody = ?, htmlBody = ?,
                    attachmentsJson = ?, inlinePartsJson = ?
                WHERE accountId = ? AND id = ?
            """,
            arguments: [
                record.plainTextExtracted, record.textBody, record.htmlBody,
                record.attachmentsJson, record.inlinePartsJson,
                record.accountId, record.id,
            ]
        )
    }

    /// Records that `ids` exceed `maxBodyBytes`, so capped prefetches don't download them again.
    public static func markTruncated(
        accountId: String,
        ids: [String],
        maxBodyBytes: Int,
        in db: Database
    ) throws {
        guard !ids.isEmpty else { return }
        try db.execute(
            sql: """
                UPDATE emails
                SET bodyTruncatedAtBytes = MAX(COALESCE(bodyTruncatedAtBytes, 0), ?)
                WHERE accountId = ? AND id IN (SELECT value FROM json_each(?))
            """,
            arguments: [maxBodyBytes, accountId, try jsonArray(ids)]
        )
    }

    /// Drops cached bodies of emails received before `receivedBefore` that were downloaded before
    /// `fetchedBefore`. Pinned emails and drafts are kept. `plainTextExtracted` is kept so
    /// offline search still finds these emails; opening one downloads its body again. Emails not yet
    /// search-indexed are left for a later run.
    @discardableResult
    public static func evictBodies(
        accountId: String,
        receivedBefore: Double,
        fetchedBefore: Double,
        in db: Database
    ) throws -> Int {
        try db.execute(
            sql: """
                UPDATE emails
                SET bodyFetched = 0, textBody = NULL, htmlBody = NULL, bodyFetchedAt = NULL
                WHERE accountId = ?
                  AND bodyFetched = 1
                  AND needsFtsIndex = 0
                  AND receivedAt < ?
                  AND bodyFetchedAt < ?
                  AND COALESCE(json_extract(keywordsJson, '$."$flagged"'), 0) = 0
                  AND COALESCE(json_extract(keywordsJson, '$."$draft"'), 0) = 0
            """,
            arguments: [accountId, receivedBefore, fetchedBefore]
        )
        return db.changesCount
    }

    private static func jsonArray(_ values: some Collection<String>) throws -> String {
        String(decoding: try JSONEncoder().encode(Array(values)), as: UTF8.self)
    }
}
