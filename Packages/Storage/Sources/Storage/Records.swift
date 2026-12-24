import Foundation
import GRDB
import Synchronization

// MARK: - Supporting Value Types

/// Mailbox organization mode configured for an account.
public enum MailboxMode: String, Codable, Hashable, Sendable {
    case labels
    case folders
}

/// Lifecycle state of an outbox mutation in `pending_mutations`.
public enum PendingMutationState: String, Codable, Hashable, Sendable {
    case queued
    case inFlight
    case needsReconcile
    case acked
    case failed
}

/// JMAP EmailSubmission undo status (RFC 8621).
public enum SubmissionUndoStatus: String, Codable, Hashable, Sendable {
    case pending
    case final
    case canceled
}

/// Lightweight JSON-serializable email address matching RFC 8621 `EmailAddress`.
public struct EmailAddressValue: Codable, Hashable, Sendable {
    public var name: String?
    public var email: String

    public init(name: String? = nil, email: String) {
        self.name = name
        self.email = email
    }

    /// Preferred display string (name if non-empty, otherwise email).
    public var displayName: String {
        if let name, !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return name
        }
        return email
    }
}

/// Lightweight JSON-serializable attachment metadata stored in `emails.attachmentsJson` / `inlinePartsJson`.
public struct EmailAttachmentValue: Codable, Hashable, Sendable {
    public var partId: String?
    /// Empty if the server doesn't have it yet, which only a draft's attachments can be.
    public var blobId: String
    public var name: String?
    public var type: String
    public var size: Int64
    public var cid: String?
    public var disposition: String?
    /// The file in `DraftAttachmentStore` that a draft's attachment was uploaded from, or is still to be.
    /// Forgotten once the server has a draft or message with it.
    public var localFile: String?
    /// How often the server has dropped the blob of `localFile` before any email had it.
    public var lostBlobs: Int?

    public init(
        partId: String? = nil,
        blobId: String,
        name: String? = nil,
        type: String,
        size: Int64,
        cid: String? = nil,
        disposition: String? = nil,
        localFile: String? = nil,
        lostBlobs: Int? = nil
    ) {
        self.partId = partId
        self.blobId = blobId
        self.name = name
        self.type = type
        self.size = size
        self.cid = cid
        self.disposition = disposition
        self.localFile = localFile
        self.lostBlobs = lostBlobs
    }

    public var isUploaded: Bool { !blobId.isEmpty }
    /// Not uploaded again by itself: once has been tried, and the server dropped that too.
    public var awaitsRetry: Bool { !isUploaded && (lostBlobs ?? 0) > 1 }
}

// MARK: - JSON Encoding Helpers

public enum StorageJSON: Sendable {
    public static func encode<T: Encodable>(_ value: T) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(value),
              let string = String(data: data, encoding: .utf8)
        else {
            return "{}"
        }
        return string
    }

    public static func decode<T: Decodable>(_ type: T.Type, from json: String?) -> T? {
        guard let json, let data = json.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(type, from: data)
    }

    /// Parses JMAP `mailboxIdsJson` (`{"mb1": true}`) or a JSON string array (`["mb1"]`).
    public static func parseMailboxIDs(from json: String) -> Set<String> {
        guard let data = json.data(using: .utf8) else { return [] }
        if let dict = try? JSONDecoder().decode([String: Bool].self, from: data) {
            return Set(dict.compactMap { $0.value ? $0.key : nil })
        }
        if let array = try? JSONDecoder().decode([String].self, from: data) {
            return Set(array)
        }
        return []
    }

    /// Parses JMAP `keywordsJson` (`{"$seen": true, "$flagged": true}`).
    public static func parseKeywords(from json: String) -> [String: Bool] {
        guard let data = json.data(using: .utf8),
              let dict = try? JSONDecoder().decode([String: Bool].self, from: data)
        else {
            return [:]
        }
        return dict
    }

    /// Parses JSON array of `EmailAddressValue`.
    public static func parseAddresses(from json: String) -> [EmailAddressValue] {
        decode([EmailAddressValue].self, from: json) ?? []
    }
}

// MARK: - 1. AccountRecord

public struct AccountRecord: Codable, Equatable, Sendable, FetchableRecord, PersistableRecord {
    public static let databaseTableName = "accounts"

    public var accountId: String
    public var displayName: String
    public var email: String
    public var username: String
    public var sessionUrl: String?
    public var apiUrl: String?
    public var downloadUrl: String?
    public var uploadUrl: String?
    public var eventSourceUrl: String?
    public var capabilitiesJson: String
    public var limitsJson: String
    public var mailboxMode: String
    public var lastFullSyncAt: Double?
    public var lastSuccessfulNSEWriteAt: Double?
    public var lastNotifiedReceivedAt: Double?
    public var createdAt: Double
    public var updatedAt: Double

    public init(
        accountId: String,
        displayName: String = "",
        email: String = "",
        username: String = "",
        sessionUrl: String? = nil,
        apiUrl: String? = nil,
        downloadUrl: String? = nil,
        uploadUrl: String? = nil,
        eventSourceUrl: String? = nil,
        capabilitiesJson: String = "{}",
        limitsJson: String = "{}",
        mailboxMode: String = MailboxMode.labels.rawValue,
        lastFullSyncAt: Double? = nil,
        lastSuccessfulNSEWriteAt: Double? = nil,
        createdAt: Double = Date().timeIntervalSince1970,
        updatedAt: Double = Date().timeIntervalSince1970,
        lastNotifiedReceivedAt: Double? = nil
    ) {
        self.accountId = accountId
        self.displayName = displayName
        self.email = email
        self.username = username
        self.sessionUrl = sessionUrl
        self.apiUrl = apiUrl
        self.downloadUrl = downloadUrl
        self.uploadUrl = uploadUrl
        self.eventSourceUrl = eventSourceUrl
        self.capabilitiesJson = capabilitiesJson
        self.limitsJson = limitsJson
        self.mailboxMode = mailboxMode
        self.lastFullSyncAt = lastFullSyncAt
        self.lastSuccessfulNSEWriteAt = lastSuccessfulNSEWriteAt
        self.lastNotifiedReceivedAt = lastNotifiedReceivedAt
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }

    public var parsedMailboxMode: MailboxMode {
        MailboxMode(rawValue: mailboxMode) ?? .labels
    }
}

// MARK: - 2. SyncStateRecord

public struct SyncStateRecord: Codable, Equatable, Sendable, FetchableRecord, PersistableRecord {
    public static let databaseTableName = "sync_states"

    public var accountId: String
    public var dataType: String
    public var stateToken: String?
    public var oldestEagerSyncDate: Double?
    public var updatedAt: Double

    public init(
        accountId: String,
        dataType: String,
        stateToken: String? = nil,
        oldestEagerSyncDate: Double? = nil,
        updatedAt: Double = Date().timeIntervalSince1970
    ) {
        self.accountId = accountId
        self.dataType = dataType
        self.stateToken = stateToken
        self.oldestEagerSyncDate = oldestEagerSyncDate
        self.updatedAt = updatedAt
    }
}

// MARK: - 3. MailboxRecord

/// Local per-label sidebar visibility preference matching Fastmail's 4-state sidebar options.
public enum SidebarVisibility: String, Codable, CaseIterable, Sendable, Hashable, Identifiable, DatabaseValueConvertible {
    case alwaysShow
    case hideIfNoUnread
    case hideIfEmpty
    case alwaysHide

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .alwaysShow: "Always show"
        case .hideIfNoUnread: "Hide if no unread"
        case .hideIfEmpty: "Hide if empty"
        case .alwaysHide: "Always hide"
        }
    }
}

public struct MailboxRecord: Codable, Equatable, Sendable, FetchableRecord, PersistableRecord {
    public static let databaseTableName = "mailboxes"

    public var accountId: String
    public var id: String
    public var name: String
    public var parentId: String?
    public var role: String?
    public var sortOrder: Int
    public var totalEmails: Int
    public var unreadEmails: Int
    public var totalThreads: Int
    public var unreadThreads: Int
    public var localColor: String?
    public var isSubscribed: Bool
    public var sidebarVisibility: SidebarVisibility

    public init(
        accountId: String,
        id: String,
        name: String,
        parentId: String? = nil,
        role: String? = nil,
        sortOrder: Int = 0,
        totalEmails: Int = 0,
        unreadEmails: Int = 0,
        totalThreads: Int = 0,
        unreadThreads: Int = 0,
        localColor: String? = nil,
        isSubscribed: Bool = true,
        sidebarVisibility: SidebarVisibility = .alwaysShow
    ) {
        self.accountId = accountId
        self.id = id
        self.name = name
        self.parentId = parentId
        self.role = role
        self.sortOrder = sortOrder
        self.totalEmails = totalEmails
        self.unreadEmails = unreadEmails
        self.totalThreads = totalThreads
        self.unreadThreads = unreadThreads
        self.localColor = localColor
        self.isSubscribed = isSubscribed
        self.sidebarVisibility = sidebarVisibility
    }

    /// Persists a local `SidebarVisibility` preference for a single mailbox.
    public static func updateSidebarVisibility(
        _ visibility: SidebarVisibility,
        accountId: String,
        mailboxId: String,
        in db: Database
    ) throws {
        try db.execute(
            sql: "UPDATE mailboxes SET sidebarVisibility = ? WHERE accountId = ? AND id = ?",
            arguments: [visibility.rawValue, accountId, mailboxId]
        )
    }

    public var isTrash: Bool {
        role?.lowercased() == StorageConstants.MailboxRole.trash
    }

    public var isJunk: Bool {
        role?.lowercased() == StorageConstants.MailboxRole.junk
    }

    public var isTrashOrJunk: Bool {
        isTrash || isJunk
    }
}

// MARK: - 4. EmailRecord

/// Represents a row in the `emails` table.
///
/// **CRITICAL:** Always persist emails using ``upsert(in:preserveFetchedBody:syncMailboxIndex:)``,
/// which uses `INSERT ... ON CONFLICT(accountId, id) DO UPDATE`. NEVER use `INSERT OR REPLACE`,
/// as that destroys the stable `rowid` used by `emails_fts`.
public struct EmailRecord: Codable, Equatable, Sendable, FetchableRecord, PersistableRecord {
    public static let databaseTableName = "emails"

    /// Prevent accidental `INSERT OR REPLACE` via GRDB persistence APIs.
    public static let persistenceConflictPolicy = PersistenceConflictPolicy(
        insert: .abort,
        update: .abort
    )

    public var rowid: Int64?
    public var accountId: String
    public var id: String
    public var threadId: String
    public var blobId: String?
    public var messageIdHeader: String?
    public var receivedAt: Double
    public var sentAt: Double?
    public var subject: String
    public var fromJson: String
    public var toJson: String
    public var ccJson: String
    public var bccJson: String
    public var replyToJson: String
    public var preview: String
    public var size: Int64
    public var hasAttachment: Bool
    public var keywordsJson: String
    public var mailboxIdsJson: String
    public var listUnsubscribeJson: String?
    public var listUnsubscribePost: String?
    public var dkimPass: Bool?
    public var bodyFetched: Bool
    public var needsFtsIndex: Bool
    public var ftsIndexedAt: Double?
    public var plainTextExtracted: String?
    public var textBody: String?
    public var htmlBody: String?
    public var attachmentsJson: String
    public var inlinePartsJson: String
    public var inReplyToJson: String?
    public var referencesJson: String?

    public init(
        rowid: Int64? = nil,
        accountId: String,
        id: String,
        threadId: String,
        blobId: String? = nil,
        messageIdHeader: String? = nil,
        receivedAt: Double,
        sentAt: Double? = nil,
        subject: String = "",
        fromJson: String = "[]",
        toJson: String = "[]",
        ccJson: String = "[]",
        bccJson: String = "[]",
        replyToJson: String = "[]",
        preview: String = "",
        size: Int64 = 0,
        hasAttachment: Bool = false,
        keywordsJson: String = "{}",
        mailboxIdsJson: String = "{}",
        listUnsubscribeJson: String? = nil,
        listUnsubscribePost: String? = nil,
        dkimPass: Bool? = nil,
        bodyFetched: Bool = false,
        needsFtsIndex: Bool = true,
        ftsIndexedAt: Double? = nil,
        plainTextExtracted: String? = nil,
        textBody: String? = nil,
        htmlBody: String? = nil,
        attachmentsJson: String = "[]",
        inlinePartsJson: String = "[]",
        inReplyToJson: String? = nil,
        referencesJson: String? = nil
    ) {
        self.rowid = rowid
        self.accountId = accountId
        self.id = id
        self.threadId = threadId
        self.blobId = blobId
        self.messageIdHeader = messageIdHeader
        self.receivedAt = receivedAt
        self.sentAt = sentAt
        self.subject = subject
        self.fromJson = fromJson
        self.toJson = toJson
        self.ccJson = ccJson
        self.bccJson = bccJson
        self.replyToJson = replyToJson
        self.preview = preview
        self.size = size
        self.hasAttachment = hasAttachment
        self.keywordsJson = keywordsJson
        self.mailboxIdsJson = mailboxIdsJson
        self.listUnsubscribeJson = listUnsubscribeJson
        self.listUnsubscribePost = listUnsubscribePost
        self.dkimPass = dkimPass
        self.bodyFetched = bodyFetched
        self.needsFtsIndex = needsFtsIndex
        self.ftsIndexedAt = ftsIndexedAt
        self.plainTextExtracted = plainTextExtracted
        self.textBody = textBody
        self.htmlBody = htmlBody
        self.attachmentsJson = attachmentsJson
        self.inlinePartsJson = inlinePartsJson
        self.inReplyToJson = inReplyToJson
        self.referencesJson = referencesJson
    }

    // MARK: - Computed Helpers

    public var parsedKeywords: [String: Bool] {
        StorageJSON.parseKeywords(from: keywordsJson)
    }

    public var parsedMailboxIds: Set<String> {
        StorageJSON.parseMailboxIDs(from: mailboxIdsJson)
    }

    public var parsedFrom: [EmailAddressValue] {
        StorageJSON.parseAddresses(from: fromJson)
    }

    public var parsedTo: [EmailAddressValue] {
        StorageJSON.parseAddresses(from: toJson)
    }

    public var parsedCc: [EmailAddressValue] {
        StorageJSON.parseAddresses(from: ccJson)
    }

    public var parsedInReplyTo: [String] {
        StorageJSON.decode([String].self, from: inReplyToJson) ?? []
    }

    public var parsedReferences: [String] {
        StorageJSON.decode([String].self, from: referencesJson) ?? []
    }

    /// True when `$seen` is not set to `true` in `keywordsJson`.
    public var isUnread: Bool {
        parsedKeywords["$seen"] != true
    }

    /// True when `$flagged` (or `$pinned`) is set to `true` in `keywordsJson`.
    public var isPinned: Bool {
        let keywords = parsedKeywords
        return keywords["$flagged"] == true || keywords["$pinned"] == true
    }

    /// True when `$draft` is set to `true` in `keywordsJson`.
    public var isDraft: Bool {
        parsedKeywords["$draft"] == true
    }

    // MARK: - Safe Upsert (Preserves Stable rowid)

    /// Inserts or updates this email using `ON CONFLICT(accountId, id) DO UPDATE`,
    /// guaranteeing that `emails.rowid` never changes on update.
    ///
    /// - New rows always start with `needsFtsIndex = 1` and `ftsIndexedAt = NULL`.
    /// - Conflicting updates only set `needsFtsIndex = 1` when searchable text actually changed
    ///   (or when `forceReindex == true`), avoiding redundant FTS re-indexing on keyword/mailbox
    ///   changes such as mark-read, flag, or move.
    /// - `ftsIndexedAt` is owned exclusively by `FTS5Indexer` and is never overwritten on upsert.
    ///
    /// - Parameters:
    ///   - db: Active GRDB write connection.
    ///   - preserveFetchedBody: When `true` (default), a metadata-only update (`bodyFetched == false`)
    ///     will not overwrite an already-cached body (`textBody`, `htmlBody`, `plainTextExtracted`,
    ///     `attachmentsJson`, `inlinePartsJson`).
    ///   - syncMailboxIndex: When `true` (default), keeps `email_mailboxes` synchronized with `mailboxIdsJson`.
    ///   - forceReindex: When `true`, forces `needsFtsIndex = 1` even if searchable fields are unchanged.
    /// - Returns: The stable `rowid` of the inserted or updated email row.
    @discardableResult
    public func upsert(
        in db: Database,
        preserveFetchedBody: Bool = true,
        syncMailboxIndex: Bool = true,
        forceReindex: Bool = false
    ) throws -> Int64 {
        // Keeping a cached body means not naming its columns: named, they are compared by the body version's
        // trigger even when set to what they were.
        let keepsBody = preserveFetchedBody && !bodyFetched
        let bodyUpdateClause: String
        if keepsBody {
            bodyUpdateClause = ""
        } else if preserveFetchedBody {
            bodyUpdateClause = """
                bodyFetched = MAX(emails.bodyFetched, excluded.bodyFetched),
                plainTextExtracted = CASE WHEN excluded.bodyFetched = 1 THEN excluded.plainTextExtracted ELSE emails.plainTextExtracted END,
                textBody = CASE WHEN excluded.bodyFetched = 1 THEN excluded.textBody ELSE emails.textBody END,
                htmlBody = CASE WHEN excluded.bodyFetched = 1 THEN excluded.htmlBody ELSE emails.htmlBody END,
                attachmentsJson = CASE WHEN excluded.bodyFetched = 1 THEN excluded.attachmentsJson ELSE emails.attachmentsJson END,
                inlinePartsJson = CASE WHEN excluded.bodyFetched = 1 THEN excluded.inlinePartsJson ELSE emails.inlinePartsJson END,
            """
        } else {
            bodyUpdateClause = """
                bodyFetched = excluded.bodyFetched,
                plainTextExtracted = excluded.plainTextExtracted,
                textBody = excluded.textBody,
                htmlBody = excluded.htmlBody,
                attachmentsJson = excluded.attachmentsJson,
                inlinePartsJson = excluded.inlinePartsJson,
            """
        }

        let bodyDiffCondition: String
        if keepsBody {
            bodyDiffCondition = "0"
        } else if preserveFetchedBody {
            bodyDiffCondition = """
                (excluded.bodyFetched = 1 AND (
                    COALESCE(excluded.plainTextExtracted, '') != COALESCE(emails.plainTextExtracted, '')
                    OR COALESCE(excluded.textBody, '') != COALESCE(emails.textBody, '')
                    OR COALESCE(excluded.htmlBody, '') != COALESCE(emails.htmlBody, '')
                ))
            """
        } else {
            bodyDiffCondition = """
                (COALESCE(excluded.plainTextExtracted, '') != COALESCE(emails.plainTextExtracted, '')
                    OR COALESCE(excluded.textBody, '') != COALESCE(emails.textBody, '')
                    OR COALESCE(excluded.htmlBody, '') != COALESCE(emails.htmlBody, ''))
            """
        }

        let forceFlag = forceReindex ? 1 : 0

        let sql = """
            INSERT INTO emails (
                accountId, id, threadId, blobId, messageIdHeader,
                receivedAt, sentAt, subject,
                fromJson, toJson, ccJson, bccJson, replyToJson,
                preview, size, hasAttachment,
                keywordsJson, mailboxIdsJson,
                listUnsubscribeJson, listUnsubscribePost, dkimPass,
                bodyFetched, needsFtsIndex, ftsIndexedAt,
                plainTextExtracted, textBody, htmlBody,
                attachmentsJson, inlinePartsJson,
                inReplyToJson, referencesJson,
                bodyFetchedAt
            ) VALUES (
                ?, ?, ?, ?, ?,
                ?, ?, ?,
                ?, ?, ?, ?, ?,
                ?, ?, ?,
                ?, ?,
                ?, ?, ?,
                ?, 1, NULL,
                ?, ?, ?,
                ?, ?,
                ?, ?,
                CASE WHEN ? THEN CAST(strftime('%s', 'now') AS REAL) END
            )
            ON CONFLICT(accountId, id) DO UPDATE SET
                threadId = excluded.threadId,
                bodyFetchedAt = COALESCE(excluded.bodyFetchedAt, emails.bodyFetchedAt),
                blobId = COALESCE(excluded.blobId, emails.blobId),
                messageIdHeader = COALESCE(excluded.messageIdHeader, emails.messageIdHeader),
                receivedAt = excluded.receivedAt,
                sentAt = COALESCE(excluded.sentAt, emails.sentAt),
                subject = excluded.subject,
                fromJson = excluded.fromJson,
                toJson = excluded.toJson,
                ccJson = excluded.ccJson,
                bccJson = excluded.bccJson,
                replyToJson = excluded.replyToJson,
                preview = excluded.preview,
                size = excluded.size,
                hasAttachment = excluded.hasAttachment,
                keywordsJson = excluded.keywordsJson,
                mailboxIdsJson = excluded.mailboxIdsJson,
                listUnsubscribeJson = COALESCE(excluded.listUnsubscribeJson, emails.listUnsubscribeJson),
                listUnsubscribePost = COALESCE(excluded.listUnsubscribePost, emails.listUnsubscribePost),
                dkimPass = COALESCE(excluded.dkimPass, emails.dkimPass),
                inReplyToJson = COALESCE(excluded.inReplyToJson, emails.inReplyToJson),
                referencesJson = COALESCE(excluded.referencesJson, emails.referencesJson),
                \(bodyUpdateClause)
                needsFtsIndex = CASE
                    WHEN \(forceFlag) = 1
                      OR excluded.subject != emails.subject
                      OR excluded.fromJson != emails.fromJson
                      OR excluded.toJson != emails.toJson
                      OR excluded.ccJson != emails.ccJson
                      OR excluded.preview != emails.preview
                      OR \(bodyDiffCondition)
                    THEN 1
                    ELSE emails.needsFtsIndex
                END,
                ftsIndexedAt = emails.ftsIndexedAt
            RETURNING rowid
        """

        let arguments: StatementArguments = [
            accountId, id, threadId, blobId, messageIdHeader,
            receivedAt, sentAt, subject,
            fromJson, toJson, ccJson, bccJson, replyToJson,
            preview, size, hasAttachment,
            keywordsJson, mailboxIdsJson,
            listUnsubscribeJson, listUnsubscribePost, dkimPass,
            bodyFetched,
            plainTextExtracted, textBody, htmlBody,
            attachmentsJson, inlinePartsJson,
            inReplyToJson, referencesJson,
            bodyFetched,
        ]

        guard let returnedRowID = try Int64.fetchOne(db, sql: sql, arguments: arguments) else {
            throw StorageError.invalidRecord("Failed to obtain rowid after upserting email '\(id)'.")
        }

        if syncMailboxIndex {
            try syncEmailMailboxes(in: db)
        }

        return returnedRowID
    }

    /// Synchronizes `email_mailboxes` rows for this email with `mailboxIdsJson`.
    public func syncEmailMailboxes(in db: Database) throws {
        try Self.syncEmailMailboxes(
            accountId: accountId, emailId: id, mailboxIds: parsedMailboxIds, receivedAt: receivedAt, in: db
        )
    }

    static func syncEmailMailboxes(
        accountId: String,
        emailId: String,
        mailboxIds: Set<String>,
        receivedAt: Double,
        in db: Database
    ) throws {
        try db.execute(
            sql: "DELETE FROM email_mailboxes WHERE accountId = ? AND emailId = ?",
            arguments: [accountId, emailId]
        )
        for mailboxID in mailboxIds {
            try db.execute(
                sql: """
                    INSERT INTO email_mailboxes (accountId, emailId, mailboxId, receivedAt)
                    VALUES (?, ?, ?, ?)
                    ON CONFLICT(accountId, emailId, mailboxId) DO UPDATE SET
                        receivedAt = excluded.receivedAt
                """,
                arguments: [accountId, emailId, mailboxID, receivedAt]
            )
        }
    }

    /// Fetches a single email by `(accountId, id)`.
    public static func fetchOne(
        accountId: String,
        id: String,
        in db: Database
    ) throws -> EmailRecord? {
        try EmailRecord.fetchOne(
            db,
            sql: "SELECT * FROM emails WHERE accountId = ? AND id = ?",
            arguments: [accountId, id]
        )
    }

    /// Permanently deletes emails by `(accountId, ids)`, removing their
    /// `email_mailboxes` memberships cleanly inside the caller's write transaction.
    /// The `emails_fts_ad` AFTER DELETE trigger automatically removes corresponding
    /// `emails_fts` rows.
    /// Returns the affected `threadId`s so the caller can recompute thread summaries.
    @discardableResult
    public static func deleteEmails(
        accountId: String,
        ids: [String],
        in db: Database
    ) throws -> Set<String> {
        guard !ids.isEmpty else { return [] }
        var affectedThreads = Set<String>()

        for emailID in ids {
            guard let row = try Row.fetchOne(
                db,
                sql: """
                    SELECT rowid, threadId
                    FROM emails
                    WHERE accountId = ? AND id = ?
                """,
                arguments: [accountId, emailID]
            ) else {
                continue
            }

            let rowid: Int64 = row["rowid"]
            let threadId: String = row["threadId"]
            affectedThreads.insert(threadId)

            try db.execute(
                sql: "DELETE FROM email_mailboxes WHERE accountId = ? AND emailId = ?",
                arguments: [accountId, emailID]
            )
            // Triggers `emails_fts_ad` to remove any indexed FTS5 row automatically.
            try db.execute(
                sql: "DELETE FROM emails WHERE rowid = ?",
                arguments: [rowid]
            )
        }

        return affectedThreads
    }
}

// MARK: - 5. EmailMailboxRecord

public struct EmailMailboxRecord: Codable, Equatable, Sendable, FetchableRecord, PersistableRecord {
    public static let databaseTableName = "email_mailboxes"

    public var accountId: String
    public var emailId: String
    public var mailboxId: String
    public var receivedAt: Double

    public init(accountId: String, emailId: String, mailboxId: String, receivedAt: Double) {
        self.accountId = accountId
        self.emailId = emailId
        self.mailboxId = mailboxId
        self.receivedAt = receivedAt
    }
}

// MARK: - 6. ThreadMailboxSummaryRecord

public struct ThreadMailboxSummaryRecord: Codable, Equatable, Sendable, FetchableRecord, PersistableRecord {
    public static let databaseTableName = "thread_mailbox_summaries"

    public var accountId: String
    public var mailboxId: String
    public var threadId: String
    public var latestReceivedAt: Double
    public var latestEmailId: String
    public var subject: String
    public var preview: String
    public var participantsJson: String
    public var messageCount: Int
    public var unreadCount: Int
    public var isUnread: Bool
    public var isPinned: Bool
    public var hasAttachment: Bool
    public var mailboxIdsJson: String

    public init(
        accountId: String,
        mailboxId: String,
        threadId: String,
        latestReceivedAt: Double,
        latestEmailId: String,
        subject: String,
        preview: String,
        participantsJson: String = "[]",
        messageCount: Int,
        unreadCount: Int,
        isUnread: Bool,
        isPinned: Bool,
        hasAttachment: Bool,
        mailboxIdsJson: String = "[]"
    ) {
        self.accountId = accountId
        self.mailboxId = mailboxId
        self.threadId = threadId
        self.latestReceivedAt = latestReceivedAt
        self.latestEmailId = latestEmailId
        self.subject = subject
        self.preview = preview
        self.participantsJson = participantsJson
        self.messageCount = messageCount
        self.unreadCount = unreadCount
        self.isUnread = isUnread
        self.isPinned = isPinned
        self.hasAttachment = hasAttachment
        self.mailboxIdsJson = mailboxIdsJson
    }

    public var cursor: ThreadPageCursor {
        ThreadPageCursor(
            isPinned: isPinned,
            latestReceivedAt: latestReceivedAt,
            threadId: threadId
        )
    }

    public var parsedParticipants: [EmailAddressValue] {
        StorageJSON.parseAddresses(from: participantsJson)
    }

    public var parsedMailboxIds: [String] {
        StorageJSON.decode([String].self, from: mailboxIdsJson) ?? []
    }
}

// MARK: - 7. IdentityRecord

public struct IdentityRecord: Codable, Equatable, Sendable, FetchableRecord, PersistableRecord {
    public static let databaseTableName = "identities"

    public var accountId: String
    public var id: String
    public var name: String
    public var email: String
    public var replyToJson: String
    public var bccJson: String
    public var textSignature: String
    public var htmlSignature: String
    public var mayDelete: Bool

    public init(
        accountId: String,
        id: String,
        name: String = "",
        email: String,
        replyToJson: String = "[]",
        bccJson: String = "[]",
        textSignature: String = "",
        htmlSignature: String = "",
        mayDelete: Bool = false
    ) {
        self.accountId = accountId
        self.id = id
        self.name = name
        self.email = email
        self.replyToJson = replyToJson
        self.bccJson = bccJson
        self.textSignature = textSignature
        self.htmlSignature = htmlSignature
        self.mayDelete = mayDelete
    }
}

// MARK: - 8. ContactCacheRecord

public struct ContactCacheRecord: Codable, Equatable, Sendable, FetchableRecord, PersistableRecord {
    public static let databaseTableName = "contacts_cache"

    public var accountId: String
    public var id: String
    public var displayName: String
    public var email: String
    public var normalizedEmail: String
    public var avatarUrl: String?
    public var frequency: Int
    public var lastUsedAt: Double?
    public var updatedAt: Double

    public init(
        accountId: String,
        id: String,
        displayName: String = "",
        email: String,
        normalizedEmail: String? = nil,
        avatarUrl: String? = nil,
        frequency: Int = 0,
        lastUsedAt: Double? = nil,
        updatedAt: Double = Date().timeIntervalSince1970
    ) {
        self.accountId = accountId
        self.id = id
        self.displayName = displayName
        self.email = email
        self.normalizedEmail = normalizedEmail ?? email.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        self.avatarUrl = avatarUrl
        self.frequency = frequency
        self.lastUsedAt = lastUsedAt
        self.updatedAt = updatedAt
    }
}

// MARK: - 9. EmailSubmissionRecord

public struct EmailSubmissionRecord: Codable, Equatable, Sendable, FetchableRecord, PersistableRecord {
    public static let databaseTableName = "email_submissions"

    public var accountId: String
    public var id: String
    public var identityId: String
    public var emailId: String
    public var threadId: String?
    public var envelopeJson: String?
    public var sendAt: Double?
    public var undoStatus: String
    public var deliveryStatusJson: String?
    public var dsnBlobIdsJson: String
    public var mdnBlobIdsJson: String
    public var updatedAt: Double

    public init(
        accountId: String,
        id: String,
        identityId: String,
        emailId: String,
        threadId: String? = nil,
        envelopeJson: String? = nil,
        sendAt: Double? = nil,
        undoStatus: String = SubmissionUndoStatus.final.rawValue,
        deliveryStatusJson: String? = nil,
        dsnBlobIdsJson: String = "[]",
        mdnBlobIdsJson: String = "[]",
        updatedAt: Double = Date().timeIntervalSince1970
    ) {
        self.accountId = accountId
        self.id = id
        self.identityId = identityId
        self.emailId = emailId
        self.threadId = threadId
        self.envelopeJson = envelopeJson
        self.sendAt = sendAt
        self.undoStatus = undoStatus
        self.deliveryStatusJson = deliveryStatusJson
        self.dsnBlobIdsJson = dsnBlobIdsJson
        self.mdnBlobIdsJson = mdnBlobIdsJson
        self.updatedAt = updatedAt
    }

    public var parsedUndoStatus: SubmissionUndoStatus {
        SubmissionUndoStatus(rawValue: undoStatus) ?? .final
    }

    /// Longest `HOLDFOR` treated as an Undo Send hold rather than a scheduled send.
    static let maxUndoSendHoldSeconds = 60

    /// True for an ordinary send held briefly so it can be undone, as opposed to one the user scheduled.
    public var isUndoSendHold: Bool {
        struct HoldEnvelope: Decodable {
            struct Sender: Decodable { var parameters: [String: String?]? }
            var mailFrom: Sender
        }
        guard let data = envelopeJson?.data(using: .utf8),
              let envelope = try? JSONDecoder().decode(HoldEnvelope.self, from: data),
              let hold = envelope.mailFrom.parameters?.first(where: { $0.key.uppercased() == "HOLDFOR" })?.value,
              let seconds = Int(hold)
        else { return false }
        return seconds <= Self.maxUndoSendHoldSeconds
    }

    /// Pending submissions the user scheduled, soonest first. Excludes sends in their Undo Send window.
    public static func fetchScheduled(accountId: String, in db: Database) throws -> [EmailSubmissionRecord] {
        try fetchAll(
            db,
            sql: """
                SELECT * FROM email_submissions
                WHERE accountId = ? AND undoStatus = ?
                ORDER BY COALESCE(sendAt, updatedAt) ASC
            """,
            arguments: [accountId, SubmissionUndoStatus.pending.rawValue]
        ).filter { !$0.isUndoSendHold }
    }
}

// MARK: - 10. LocalDraftRecord

public struct LocalDraftRecord: Codable, Equatable, Sendable, FetchableRecord, PersistableRecord {
    public static let databaseTableName = "local_drafts"

    public var accountId: String
    public var clientId: String
    public var serverEmailId: String?
    public var threadId: String?
    public var identityId: String?
    public var inReplyToEmailId: String?
    public var subject: String
    public var toJson: String
    public var ccJson: String
    public var bccJson: String
    public var bodyMarkdown: String
    public var bodyHtml: String?
    public var attachmentsJson: String
    public var scheduledSendAt: Double?
    public var updatedAt: Double
    public var fromEmail: String?
    /// The draft's own Reply-To; `nil` uses the sending identity's.
    public var replyToJson: String?
    /// For a snapshot of an open message, when it was made relative to others, so that one that arrives
    /// late can be told. Not stored, and only good while the app runs.
    public var revision: UInt64?

    private static let lastRevision = Mutex<UInt64>(0)

    /// Higher than any before.
    public static func nextRevision() -> UInt64 {
        lastRevision.withLock {
            $0 += 1
            return $0
        }
    }

    private enum CodingKeys: String, CodingKey {
        case accountId, clientId, serverEmailId, threadId, identityId, inReplyToEmailId, subject
        case toJson, ccJson, bccJson, bodyMarkdown, bodyHtml, attachmentsJson
        case scheduledSendAt, updatedAt, fromEmail, replyToJson
    }

    public init(
        accountId: String,
        clientId: String = UUID().uuidString,
        serverEmailId: String? = nil,
        threadId: String? = nil,
        identityId: String? = nil,
        inReplyToEmailId: String? = nil,
        subject: String = "",
        toJson: String = "[]",
        ccJson: String = "[]",
        bccJson: String = "[]",
        bodyMarkdown: String = "",
        bodyHtml: String? = nil,
        attachmentsJson: String = "[]",
        scheduledSendAt: Double? = nil,
        updatedAt: Double = Date().timeIntervalSince1970,
        fromEmail: String? = nil,
        replyToJson: String? = nil
    ) {
        self.accountId = accountId
        self.clientId = clientId
        self.serverEmailId = serverEmailId
        self.threadId = threadId
        self.identityId = identityId
        self.inReplyToEmailId = inReplyToEmailId
        self.subject = subject
        self.toJson = toJson
        self.ccJson = ccJson
        self.bccJson = bccJson
        self.bodyMarkdown = bodyMarkdown
        self.bodyHtml = bodyHtml
        self.attachmentsJson = attachmentsJson
        self.scheduledSendAt = scheduledSendAt
        self.updatedAt = updatedAt
        self.fromEmail = fromEmail
        self.replyToJson = replyToJson
    }
}

// MARK: - 11. IDMappingRecord

public struct IDMappingRecord: Codable, Equatable, Sendable, FetchableRecord, PersistableRecord {
    public static let databaseTableName = "id_mappings"

    public var accountId: String
    public var entityType: String
    public var clientId: String
    public var serverId: String
    public var createdAt: Double

    public init(
        accountId: String,
        entityType: String,
        clientId: String,
        serverId: String,
        createdAt: Double = Date().timeIntervalSince1970
    ) {
        self.accountId = accountId
        self.entityType = entityType
        self.clientId = clientId
        self.serverId = serverId
        self.createdAt = createdAt
    }
}

// MARK: - 12. SavedSearchRecord

public struct SavedSearchRecord: Codable, Equatable, Sendable, FetchableRecord, PersistableRecord {
    public static let databaseTableName = "saved_searches"

    public var accountId: String
    public var id: String
    public var name: String
    public var query: String
    public var sortOrder: Int
    public var createdAt: Double
    public var updatedAt: Double
    public var symbolName: String?

    public init(
        accountId: String,
        id: String = UUID().uuidString,
        name: String,
        query: String,
        sortOrder: Int = 0,
        createdAt: Double = Date().timeIntervalSince1970,
        updatedAt: Double = Date().timeIntervalSince1970,
        symbolName: String? = nil
    ) {
        self.accountId = accountId
        self.id = id
        self.name = name
        self.query = query
        self.sortOrder = sortOrder
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.symbolName = symbolName
    }
}

// MARK: - 13. PendingMutationRecord

public struct PendingMutationRecord: Codable, Equatable, Sendable, FetchableRecord, PersistableRecord {
    public static let databaseTableName = "pending_mutations"

    public var accountId: String
    public var id: String
    public var mutationType: String
    public var targetId: String?
    public var payloadJson: String
    public var messageIdHeader: String?
    public var preRequestState: String?
    public var ackedNewState: String?
    public var dependsOnClientId: String?
    public var state: String
    public var inFlightSince: Double?
    public var attemptId: String?
    public var retryCount: Int
    public var nextAttemptAt: Double?
    public var lastError: String?
    public var createdAt: Double
    public var updatedAt: Double
    /// Numbers the acknowledgements in the order they were heard.
    public var ackedOrder: Int64?
    /// The last of them when this was sent.
    public var sentAfter: Int64?

    public init(
        accountId: String,
        id: String = UUID().uuidString,
        mutationType: String,
        targetId: String? = nil,
        payloadJson: String,
        messageIdHeader: String? = nil,
        preRequestState: String? = nil,
        ackedNewState: String? = nil,
        dependsOnClientId: String? = nil,
        state: PendingMutationState = .queued,
        inFlightSince: Double? = nil,
        attemptId: String? = nil,
        retryCount: Int = 0,
        nextAttemptAt: Double? = nil,
        lastError: String? = nil,
        createdAt: Double = Date().timeIntervalSince1970,
        updatedAt: Double = Date().timeIntervalSince1970
    ) {
        self.accountId = accountId
        self.id = id
        self.mutationType = mutationType
        self.targetId = targetId
        self.payloadJson = payloadJson
        self.messageIdHeader = messageIdHeader
        self.preRequestState = preRequestState
        self.ackedNewState = ackedNewState
        self.dependsOnClientId = dependsOnClientId
        self.state = state.rawValue
        self.inFlightSince = inFlightSince
        self.attemptId = attemptId
        self.retryCount = retryCount
        self.nextAttemptAt = nextAttemptAt
        self.lastError = lastError
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }

    public var parsedState: PendingMutationState {
        PendingMutationState(rawValue: state) ?? .queued
    }
}
