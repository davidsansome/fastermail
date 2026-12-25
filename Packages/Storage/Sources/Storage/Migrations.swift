import Foundation
import GRDB

/// Central schema definition and GRDB `DatabaseMigrator` for Fastermail.
///
/// Every table is strictly scoped by `accountId`.
/// The `emails` table uses an explicit stable `rowid INTEGER PRIMARY KEY` paired with
/// `UNIQUE(accountId, id)` so `ON CONFLICT(accountId, id) DO UPDATE` preserves `rowid`
/// stability for the contentless FTS5 index (`emails_fts`).
public enum Migrations: Sendable {
    /// Current `PRAGMA user_version` expected by both the main app and the NSE.
    /// Increment this whenever a new migration is registered.
    public static let currentSchemaVersion: Int = 14

    public static var migrator: DatabaseMigrator {
        var migrator = DatabaseMigrator()

        migrator.registerMigration("v1_initial") { db in
            // 1. accounts
            try db.execute(sql: """
                CREATE TABLE accounts (
                    accountId TEXT PRIMARY KEY NOT NULL,
                    displayName TEXT NOT NULL DEFAULT '',
                    email TEXT NOT NULL DEFAULT '',
                    username TEXT NOT NULL DEFAULT '',
                    sessionUrl TEXT,
                    apiUrl TEXT,
                    downloadUrl TEXT,
                    uploadUrl TEXT,
                    eventSourceUrl TEXT,
                    capabilitiesJson TEXT NOT NULL DEFAULT '{}',
                    limitsJson TEXT NOT NULL DEFAULT '{}',
                    mailboxMode TEXT NOT NULL DEFAULT 'labels',
                    lastFullSyncAt REAL,
                    lastSuccessfulNSEWriteAt REAL,
                    createdAt REAL NOT NULL,
                    updatedAt REAL NOT NULL
                )
            """)

            // 2. sync_states
            try db.execute(sql: """
                CREATE TABLE sync_states (
                    accountId TEXT NOT NULL,
                    dataType TEXT NOT NULL,
                    stateToken TEXT,
                    oldestEagerSyncDate REAL,
                    updatedAt REAL NOT NULL,
                    PRIMARY KEY (accountId, dataType)
                )
            """)

            // 3. mailboxes
            try db.execute(sql: """
                CREATE TABLE mailboxes (
                    accountId TEXT NOT NULL,
                    id TEXT NOT NULL,
                    name TEXT NOT NULL,
                    parentId TEXT,
                    role TEXT,
                    sortOrder INTEGER NOT NULL DEFAULT 0,
                    totalEmails INTEGER NOT NULL DEFAULT 0,
                    unreadEmails INTEGER NOT NULL DEFAULT 0,
                    totalThreads INTEGER NOT NULL DEFAULT 0,
                    unreadThreads INTEGER NOT NULL DEFAULT 0,
                    localColor TEXT,
                    isSubscribed INTEGER NOT NULL DEFAULT 1,
                    PRIMARY KEY (accountId, id)
                )
            """)
            try db.execute(sql: """
                CREATE INDEX idx_mailboxes_account_role
                ON mailboxes (accountId, role)
            """)
            try db.execute(sql: """
                CREATE INDEX idx_mailboxes_account_parent_sort
                ON mailboxes (accountId, parentId, sortOrder)
            """)

            // 4. emails (stable rowid INTEGER PRIMARY KEY AUTOINCREMENT + UNIQUE(accountId, id))
            try db.execute(sql: """
                CREATE TABLE emails (
                    rowid INTEGER PRIMARY KEY AUTOINCREMENT,
                    accountId TEXT NOT NULL,
                    id TEXT NOT NULL,
                    threadId TEXT NOT NULL,
                    blobId TEXT,
                    messageIdHeader TEXT,
                    receivedAt REAL NOT NULL,
                    sentAt REAL,
                    subject TEXT NOT NULL DEFAULT '',
                    fromJson TEXT NOT NULL DEFAULT '[]',
                    toJson TEXT NOT NULL DEFAULT '[]',
                    ccJson TEXT NOT NULL DEFAULT '[]',
                    bccJson TEXT NOT NULL DEFAULT '[]',
                    replyToJson TEXT NOT NULL DEFAULT '[]',
                    preview TEXT NOT NULL DEFAULT '',
                    size INTEGER NOT NULL DEFAULT 0,
                    hasAttachment INTEGER NOT NULL DEFAULT 0,
                    keywordsJson TEXT NOT NULL DEFAULT '{}',
                    mailboxIdsJson TEXT NOT NULL DEFAULT '{}',
                    listUnsubscribeJson TEXT,
                    listUnsubscribePost TEXT,
                    dkimPass INTEGER,
                    bodyFetched INTEGER NOT NULL DEFAULT 0,
                    needsFtsIndex INTEGER NOT NULL DEFAULT 1,
                    ftsIndexedAt REAL,
                    plainTextExtracted TEXT,
                    textBody TEXT,
                    htmlBody TEXT,
                    attachmentsJson TEXT NOT NULL DEFAULT '[]',
                    inlinePartsJson TEXT NOT NULL DEFAULT '[]',
                    UNIQUE (accountId, id)
                )
            """)
            try db.execute(sql: """
                CREATE INDEX idx_emails_account_thread
                ON emails (accountId, threadId, receivedAt DESC)
            """)
            try db.execute(sql: """
                CREATE INDEX idx_emails_needs_fts
                ON emails (accountId, rowid)
                WHERE needsFtsIndex = 1
            """)
            try db.execute(sql: """
                CREATE INDEX idx_emails_message_id
                ON emails (accountId, messageIdHeader)
                WHERE messageIdHeader IS NOT NULL
            """)

            // 5. email_mailboxes
            try db.execute(sql: """
                CREATE TABLE email_mailboxes (
                    accountId TEXT NOT NULL,
                    emailId TEXT NOT NULL,
                    mailboxId TEXT NOT NULL,
                    receivedAt REAL NOT NULL,
                    PRIMARY KEY (accountId, emailId, mailboxId)
                )
            """)
            try db.execute(sql: """
                CREATE INDEX idx_email_mailboxes_mailbox_date
                ON email_mailboxes (accountId, mailboxId, receivedAt DESC)
            """)
            try db.execute(sql: """
                CREATE INDEX idx_email_mailboxes_email
                ON email_mailboxes (accountId, emailId)
            """)

            // 6. thread_mailbox_summaries
            try db.execute(sql: """
                CREATE TABLE thread_mailbox_summaries (
                    accountId TEXT NOT NULL,
                    mailboxId TEXT NOT NULL,
                    threadId TEXT NOT NULL,
                    latestReceivedAt REAL NOT NULL,
                    latestEmailId TEXT NOT NULL,
                    subject TEXT NOT NULL DEFAULT '',
                    preview TEXT NOT NULL DEFAULT '',
                    participantsJson TEXT NOT NULL DEFAULT '[]',
                    messageCount INTEGER NOT NULL DEFAULT 0,
                    unreadCount INTEGER NOT NULL DEFAULT 0,
                    isUnread INTEGER NOT NULL DEFAULT 0,
                    isPinned INTEGER NOT NULL DEFAULT 0,
                    hasAttachment INTEGER NOT NULL DEFAULT 0,
                    mailboxIdsJson TEXT NOT NULL DEFAULT '[]',
                    PRIMARY KEY (accountId, mailboxId, threadId)
                )
            """)
            try db.execute(sql: """
                CREATE INDEX idx_thread_mailbox_summaries_page
                ON thread_mailbox_summaries (
                    accountId,
                    mailboxId,
                    isPinned DESC,
                    latestReceivedAt DESC,
                    threadId DESC
                )
            """)

            // 7. emails_fts (Contentless FTS5 with contentless_delete=1, keyed by emails.rowid)
            try db.execute(sql: """
                CREATE VIRTUAL TABLE emails_fts USING fts5(
                    subject,
                    fromText,
                    toText,
                    ccText,
                    bodyText,
                    preview,
                    content='',
                    contentless_delete=1,
                    tokenize='unicode61 remove_diacritics 2'
                )
            """)
            // Automatically remove FTS5 rows whenever an email is deleted by any SQL path.
            try db.execute(sql: """
                CREATE TRIGGER emails_fts_ad AFTER DELETE ON emails BEGIN
                    DELETE FROM emails_fts WHERE rowid = old.rowid;
                END
            """)

            // 8. identities
            try db.execute(sql: """
                CREATE TABLE identities (
                    accountId TEXT NOT NULL,
                    id TEXT NOT NULL,
                    name TEXT NOT NULL DEFAULT '',
                    email TEXT NOT NULL,
                    replyToJson TEXT NOT NULL DEFAULT '[]',
                    bccJson TEXT NOT NULL DEFAULT '[]',
                    textSignature TEXT NOT NULL DEFAULT '',
                    htmlSignature TEXT NOT NULL DEFAULT '',
                    mayDelete INTEGER NOT NULL DEFAULT 0,
                    PRIMARY KEY (accountId, id)
                )
            """)

            // 9. contacts_cache
            try db.execute(sql: """
                CREATE TABLE contacts_cache (
                    accountId TEXT NOT NULL,
                    id TEXT NOT NULL,
                    displayName TEXT NOT NULL DEFAULT '',
                    email TEXT NOT NULL,
                    normalizedEmail TEXT NOT NULL,
                    avatarUrl TEXT,
                    frequency INTEGER NOT NULL DEFAULT 0,
                    lastUsedAt REAL,
                    updatedAt REAL NOT NULL,
                    PRIMARY KEY (accountId, id)
                )
            """)
            try db.execute(sql: """
                CREATE INDEX idx_contacts_cache_normalized_email
                ON contacts_cache (accountId, normalizedEmail)
            """)
            try db.execute(sql: """
                CREATE INDEX idx_contacts_cache_rank
                ON contacts_cache (accountId, frequency DESC, lastUsedAt DESC)
            """)

            // 10. email_submissions
            try db.execute(sql: """
                CREATE TABLE email_submissions (
                    accountId TEXT NOT NULL,
                    id TEXT NOT NULL,
                    identityId TEXT NOT NULL,
                    emailId TEXT NOT NULL,
                    threadId TEXT,
                    envelopeJson TEXT,
                    sendAt REAL,
                    undoStatus TEXT NOT NULL DEFAULT 'final',
                    deliveryStatusJson TEXT,
                    dsnBlobIdsJson TEXT NOT NULL DEFAULT '[]',
                    mdnBlobIdsJson TEXT NOT NULL DEFAULT '[]',
                    updatedAt REAL NOT NULL,
                    PRIMARY KEY (accountId, id)
                )
            """)
            try db.execute(sql: """
                CREATE INDEX idx_email_submissions_undo_send
                ON email_submissions (accountId, undoStatus, sendAt)
            """)

            // 11. local_drafts
            try db.execute(sql: """
                CREATE TABLE local_drafts (
                    accountId TEXT NOT NULL,
                    clientId TEXT NOT NULL,
                    serverEmailId TEXT,
                    threadId TEXT,
                    identityId TEXT,
                    inReplyToEmailId TEXT,
                    subject TEXT NOT NULL DEFAULT '',
                    toJson TEXT NOT NULL DEFAULT '[]',
                    ccJson TEXT NOT NULL DEFAULT '[]',
                    bccJson TEXT NOT NULL DEFAULT '[]',
                    bodyMarkdown TEXT NOT NULL DEFAULT '',
                    bodyHtml TEXT,
                    attachmentsJson TEXT NOT NULL DEFAULT '[]',
                    scheduledSendAt REAL,
                    updatedAt REAL NOT NULL,
                    PRIMARY KEY (accountId, clientId)
                )
            """)
            try db.execute(sql: """
                CREATE INDEX idx_local_drafts_updated
                ON local_drafts (accountId, updatedAt DESC)
            """)

            // 12. id_mappings
            try db.execute(sql: """
                CREATE TABLE id_mappings (
                    accountId TEXT NOT NULL,
                    entityType TEXT NOT NULL,
                    clientId TEXT NOT NULL,
                    serverId TEXT NOT NULL,
                    createdAt REAL NOT NULL,
                    PRIMARY KEY (accountId, entityType, clientId)
                )
            """)
            try db.execute(sql: """
                CREATE INDEX idx_id_mappings_server
                ON id_mappings (accountId, entityType, serverId)
            """)

            // 13. saved_searches
            try db.execute(sql: """
                CREATE TABLE saved_searches (
                    accountId TEXT NOT NULL,
                    id TEXT NOT NULL,
                    name TEXT NOT NULL,
                    query TEXT NOT NULL,
                    sortOrder INTEGER NOT NULL DEFAULT 0,
                    createdAt REAL NOT NULL,
                    updatedAt REAL NOT NULL,
                    PRIMARY KEY (accountId, id)
                )
            """)

            // 14. pending_mutations
            try db.execute(sql: """
                CREATE TABLE pending_mutations (
                    accountId TEXT NOT NULL,
                    id TEXT NOT NULL,
                    mutationType TEXT NOT NULL,
                    targetId TEXT,
                    payloadJson TEXT NOT NULL,
                    messageIdHeader TEXT,
                    preRequestState TEXT,
                    ackedNewState TEXT,
                    dependsOnClientId TEXT,
                    state TEXT NOT NULL DEFAULT 'queued'
                        CHECK (state IN ('queued', 'inFlight', 'needsReconcile', 'acked', 'failed')),
                    inFlightSince REAL,
                    attemptId TEXT,
                    retryCount INTEGER NOT NULL DEFAULT 0,
                    nextAttemptAt REAL,
                    lastError TEXT,
                    createdAt REAL NOT NULL,
                    updatedAt REAL NOT NULL,
                    PRIMARY KEY (accountId, id)
                )
            """)
            try db.execute(sql: """
                CREATE INDEX idx_pending_mutations_queue
                ON pending_mutations (accountId, state, nextAttemptAt, createdAt)
            """)
            try db.execute(sql: """
                CREATE INDEX idx_pending_mutations_depends
                ON pending_mutations (accountId, dependsOnClientId)
                WHERE dependsOnClientId IS NOT NULL
            """)

            // Record schema version for NSE PRAGMA user_version verification.
            try db.execute(sql: "PRAGMA user_version = 1")
        }

        migrator.registerMigration("v2_schema_updates") { db in
            try db.execute(sql: "ALTER TABLE saved_searches ADD COLUMN symbolName TEXT")
            try db.execute(sql: "ALTER TABLE local_drafts ADD COLUMN fromEmail TEXT")
            try db.execute(sql: "ALTER TABLE emails ADD COLUMN inReplyToJson TEXT")
            try db.execute(sql: "ALTER TABLE emails ADD COLUMN referencesJson TEXT")
            try db.execute(sql: "ALTER TABLE accounts ADD COLUMN lastNotifiedReceivedAt REAL")
            try db.execute(sql: "PRAGMA user_version = 2")
        }

        migrator.registerMigration("v3_mailbox_sidebar_visibility") { db in
            try db.execute(
                sql: "ALTER TABLE mailboxes ADD COLUMN sidebarVisibility TEXT NOT NULL DEFAULT 'alwaysShow'"
            )
            try db.execute(sql: "PRAGMA user_version = 3")
        }

        // Body caching bookkeeping (see `BodyCacheQueries`). Both columns are deliberately absent from
        // `EmailRecord`: they describe the local cache, not the email.
        migrator.registerMigration("v4_body_cache_bookkeeping") { db in
            try db.execute(sql: "ALTER TABLE emails ADD COLUMN bodyTruncatedAtBytes INTEGER")
            try db.execute(sql: "ALTER TABLE emails ADD COLUMN bodyFetchedAt REAL")
            try db.execute(
                sql: "UPDATE emails SET bodyFetchedAt = CAST(strftime('%s', 'now') AS REAL) WHERE bodyFetched = 1"
            )
            try db.execute(sql: """
                CREATE INDEX idx_emails_body_missing
                ON emails (accountId, receivedAt DESC)
                WHERE bodyFetched = 0
            """)
            try db.execute(sql: "PRAGMA user_version = 4")
        }

        // Forgetting the contacts' sync state makes the next sync download them again, with their photos.
        migrator.registerMigration("v5_contact_photos") { db in
            try db.execute(sql: "ALTER TABLE contacts_cache RENAME COLUMN avatarUrl TO photoBlobId")
            try db.execute(sql: "DELETE FROM sync_states WHERE dataType = 'ContactCard'")
            // A build from before this was merged may have run the later ones already.
            if try Int.fetchOne(db, sql: "PRAGMA user_version") ?? 0 < 5 {
                try db.execute(sql: "PRAGMA user_version = 5")
            }
        }

        // Which threads are known to have all their emails stored (`pending = 0`), and which are waiting
        // to be completed: 1 after a change on the server, 2 as part of a sweep of the stored mail.
        migrator.registerMigration("v5_thread_completeness") { db in
            try db.execute(sql: """
                CREATE TABLE thread_completeness (
                    accountId TEXT NOT NULL,
                    threadId TEXT NOT NULL,
                    pending INTEGER NOT NULL,
                    PRIMARY KEY (accountId, threadId)
                ) WITHOUT ROWID
            """)
            try db.execute(sql: """
                CREATE INDEX idx_thread_completeness_pending
                ON thread_completeness (accountId, pending)
                WHERE pending > 0
            """)
            try db.execute(sql: "PRAGMA user_version = 5")
        }

        // How far back each mailbox's mail has been fetched without gaps (see `MailboxHistory`).
        migrator.registerMigration("v6_mailbox_history") { db in
            try db.execute(sql: """
                CREATE TABLE mailbox_history (
                    accountId TEXT NOT NULL,
                    mailboxId TEXT NOT NULL,
                    fetchedBackTo REAL,
                    lastEmailId TEXT,
                    PRIMARY KEY (accountId, mailboxId)
                ) WITHOUT ROWID
            """)
            // The older-mail fetch runs once more, to record how far it reaches.
            try db.execute(sql: "DELETE FROM sync_states WHERE dataType = 'OlderEmail'")
            try db.execute(sql: "PRAGMA user_version = 6")
        }

        // Cached mail still to be checked against the server (see `StaleEmails`).
        migrator.registerMigration("v7_stale_emails") { db in
            try db.execute(sql: """
                CREATE TABLE stale_emails (
                    accountId TEXT NOT NULL,
                    priority INTEGER NOT NULL,
                    emailId TEXT NOT NULL,
                    PRIMARY KEY (accountId, priority, emailId)
                ) WITHOUT ROWID
            """)
            // An earlier resync may have left old mail wrong, so all of it is checked once, what is on show first.
            try db.execute(sql: """
                INSERT INTO stale_emails (accountId, priority, emailId)
                SELECT e.accountId,
                    CASE WHEN e.receivedAt >= s.oldestEagerSyncDate
                        OR json_extract(e.keywordsJson, '$."$flagged"')
                        OR json_extract(e.keywordsJson, '$."$pinned"')
                        OR EXISTS (
                            SELECT 1 FROM email_mailboxes AS em
                            JOIN mailboxes AS m ON m.accountId = em.accountId AND m.id = em.mailboxId
                            WHERE em.accountId = e.accountId AND em.emailId = e.id AND m.role = 'inbox'
                        )
                    THEN 0 ELSE 1 END,
                    e.id
                FROM emails AS e
                JOIN sync_states AS s ON s.accountId = e.accountId AND s.dataType = 'Email'
                WHERE e.id NOT GLOB 'c-*'
            """)
            try db.execute(sql: "PRAGMA user_version = 7")
        }

        // A pending `draftSync` row now means that a draft is owed an upload. Drafts saved before this may
        // have been left without one. The server has a draft unchanged if it has a copy that was not
        // uploaded before the last save.
        migrator.registerMigration("v8_owed_draft_uploads") { db in
            // Saved again since an upload that is still in doubt.
            try db.execute(sql: """
                UPDATE pending_mutations SET payloadJson = json_set(payloadJson, '$.revision', 1)
                WHERE mutationType = 'draftSync' AND state IN ('inFlight', 'needsReconcile')
                    AND json_valid(payloadJson)
                    AND EXISTS (
                        SELECT 1 FROM local_drafts AS d
                        WHERE d.accountId = pending_mutations.accountId AND d.clientId = pending_mutations.targetId
                            AND d.updatedAt > pending_mutations.createdAt
                    )
            """)
            try db.execute(sql: """
                INSERT INTO pending_mutations
                    (accountId, id, mutationType, targetId, payloadJson, state, retryCount, createdAt, updatedAt)
                SELECT d.accountId, lower(hex(randomblob(16))), 'draftSync', d.clientId,
                    json_object('localDraftId', d.clientId), 'queued', 0, d.updatedAt, d.updatedAt
                FROM local_drafts AS d
                WHERE (
                        IFNULL(d.serverEmailId, '') = ''
                        OR EXISTS (
                            SELECT 1 FROM id_mappings AS m
                            WHERE m.accountId = d.accountId AND m.entityType = 'Email'
                                AND m.serverId = d.serverEmailId AND m.createdAt < d.updatedAt
                        )
                    )
                    AND NOT EXISTS (
                        SELECT 1 FROM pending_mutations AS p
                        WHERE p.accountId = d.accountId AND p.targetId = d.clientId
                            AND p.mutationType IN ('draftSync', 'submitEmail')
                            AND (p.state IN ('queued', 'inFlight', 'needsReconcile')
                                -- Refused as it is.
                                OR (p.state = 'failed' AND p.updatedAt >= d.updatedAt))
                    )
            """)
            try db.execute(sql: "PRAGMA user_version = 8")
        }

        // Mail is indexed for search newest first, without sorting the whole backlog for every batch.
        migrator.registerMigration("v9_search_index_order") { db in
            try db.execute(sql: "DROP INDEX idx_emails_needs_fts")
            try db.execute(sql: """
                CREATE INDEX idx_emails_needs_fts
                ON emails (accountId, receivedAt DESC)
                WHERE needsFtsIndex = 1
            """)
            try db.execute(sql: "PRAGMA user_version = 9")
        }

        // A draft made elsewhere keeps its own Reply-To through edits and sending.
        migrator.registerMigration("v10_draft_reply_to") { db in
            try db.execute(sql: "ALTER TABLE local_drafts ADD COLUMN replyToJson TEXT")
            try db.execute(sql: "PRAGMA user_version = 10")
        }

        // Which mail notifications have told the user about. See `NotificationLedger`.
        migrator.registerMigration("v11_notification_ledger") { db in
            try db.execute(sql: """
                CREATE TABLE notification_ledger (
                    accountId TEXT NOT NULL,
                    emailId TEXT NOT NULL,
                    receivedAt REAL NOT NULL,
                    isAnnounced INTEGER NOT NULL,
                    claimedBy TEXT,
                    claimedAt REAL,
                    coversOlder INTEGER NOT NULL DEFAULT 0,
                    PRIMARY KEY (accountId, emailId)
                )
            """)
            // Recently announced already, and within reach of the late-arrival grace.
            try db.execute(sql: """
                INSERT INTO notification_ledger (accountId, emailId, receivedAt, isAnnounced)
                SELECT e.accountId, e.id, e.receivedAt, 1
                FROM emails e JOIN accounts a ON a.accountId = e.accountId
                WHERE e.receivedAt BETWEEN a.lastNotifiedReceivedAt - 600 AND a.lastNotifiedReceivedAt
            """)
            try db.execute(sql: "PRAGMA user_version = 11")
        }

        // Counts the changes to what is stored after the columns an open thread watches: the bodies and
        // everything behind them, which can't be compared without reading every page of them. Triggers,
        // so that no writer, in either process, can leave the count behind. A table of its own, as a
        // column on `emails` would follow the bodies too. With a rowid, as observations don't see writes
        // to a table without one.
        migrator.registerMigration("v12_body_versions") { db in
            try db.execute(sql: """
                CREATE TABLE email_body_versions (
                    accountId TEXT NOT NULL,
                    emailRowid INTEGER NOT NULL,
                    version INTEGER NOT NULL,
                    PRIMARY KEY (accountId, emailRowid)
                )
            """)
            // `UPDATE OF` also fires for a column set to what it was, and comparing bodies means reading them
            // both: so the headers, which every metadata upsert sets, have a trigger of their own.
            for (name, columns) in [
                ("body", ["plainTextExtracted", "textBody", "htmlBody", "attachmentsJson", "inlinePartsJson"]),
                ("headers", ["inReplyToJson", "referencesJson"]),
            ] {
                try db.execute(sql: """
                    CREATE TRIGGER emails_\(name)_version_au AFTER UPDATE OF \(columns.joined(separator: ", ")) ON emails
                    WHEN \(columns.map { "old.\($0) IS NOT new.\($0)" }.joined(separator: " OR "))
                    BEGIN
                        INSERT INTO email_body_versions (accountId, emailRowid, version)
                        VALUES (new.accountId, new.rowid, 1)
                        ON CONFLICT(accountId, emailRowid) DO UPDATE SET version = version + 1;
                    END
                """)
            }
            try db.execute(sql: """
                CREATE TRIGGER emails_version_ad AFTER DELETE ON emails BEGIN
                    DELETE FROM email_body_versions WHERE accountId = old.accountId AND emailRowid = old.rowid;
                END
            """)
            try db.execute(sql: "PRAGMA user_version = 12")
        }

        // Mail with pending changes, as the server has it, for the mailbox figures (`MailboxCounts`).
        migrator.registerMigration("v13_mutation_email_bases") { db in
            try db.execute(sql: """
                CREATE TABLE mutation_email_bases (
                    accountId TEXT NOT NULL,
                    mutationId TEXT NOT NULL,
                    emailId TEXT NOT NULL,
                    threadId TEXT NOT NULL,
                    keywordsJson TEXT NOT NULL,
                    mailboxIdsJson TEXT NOT NULL,
                    PRIMARY KEY (accountId, mutationId, emailId)
                )
                """)
            try db.execute(sql: "CREATE INDEX idx_mutation_email_bases_email ON mutation_email_bases (accountId, emailId)")
            try db.execute(sql: """
                CREATE TRIGGER mutation_email_bases_end AFTER DELETE ON pending_mutations BEGIN
                    DELETE FROM mutation_email_bases WHERE accountId = OLD.accountId AND mutationId = OLD.id;
                END
                """)
            // A refused change is kept to be reported, and is never sent again.
            try db.execute(sql: """
                CREATE TRIGGER mutation_email_bases_refused AFTER UPDATE OF state ON pending_mutations
                WHEN NEW.state = 'failed' BEGIN
                    DELETE FROM mutation_email_bases WHERE accountId = OLD.accountId AND mutationId = OLD.id;
                END
                """)
            // Older pinned mail is asked about once more, to record whether all of it could be fetched.
            try db.execute(sql: "DELETE FROM sync_states WHERE dataType = 'OlderEmail'")
            try db.execute(sql: "PRAGMA user_version = 13")
        }

        // Which acknowledged changes a server state has: see `MutationOutbox.pruneCaughtUpAckedMutations`.
        migrator.registerMigration("v14_mutation_order") { db in
            try db.execute(sql: "ALTER TABLE pending_mutations ADD COLUMN ackedOrder INTEGER")
            try db.execute(sql: "ALTER TABLE pending_mutations ADD COLUMN sentAfter INTEGER")
            try db.execute(sql: "PRAGMA user_version = 14")
        }

        return migrator
    }
}
