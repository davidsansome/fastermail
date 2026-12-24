import Foundation
import HTMLRendering
import JMAPClient
import Storage

/// Which emails the phone stores without being asked for them: those in the rolling window, plus those in
/// places the user expects to be complete whatever their age (Inbox, Drafts, Scheduled and pinned),
/// or in the part of a mailbox's history that has been loaded.
struct EagerSyncPolicy: Sendable {
    let cutoff: Double
    let inboxIds: [String]
    let draftMailboxIds: [String]
    /// Pinned mail in Trash or Spam is in no list that should be complete.
    let trashAndJunkIds: [String]
    /// `MailboxHistory.recorded`.
    let histories: [String: MailboxHistory.Reach]

    init(accountId: String, cutoff: Double, in db: Database) throws {
        func ids(_ roles: [String]) throws -> [String] {
            try roles.compactMap { try MutationOutbox.mailboxId(accountId: accountId, role: $0, in: db) }
        }
        self.cutoff = cutoff
        inboxIds = try ids([StorageConstants.MailboxRole.inbox])
        draftMailboxIds = try ids([StorageConstants.MailboxRole.drafts, StorageConstants.MailboxRole.scheduled])
        trashAndJunkIds = try ids([StorageConstants.MailboxRole.trash, StorageConstants.MailboxRole.junk])
        histories = try MailboxHistory.recorded(accountId: accountId, in: db)
    }

    /// Needs only the email's `receivedAt`, `mailboxIds` and `keywords`.
    func includes(_ email: Email) -> Bool {
        includes(
            receivedAt: email.receivedAt?.timeIntervalSince1970 ?? 0,
            mailboxIds: Set((email.mailboxIds ?? [:]).filter(\.value).keys),
            isPinned: email.keywords?[EmailKeyword.flagged] == true || email.keywords?["$pinned"] == true
        )
    }

    func includes(_ record: EmailRecord) -> Bool {
        includes(receivedAt: record.receivedAt, mailboxIds: record.parsedMailboxIds, isPinned: record.isPinned)
    }

    func includes(receivedAt: Double, mailboxIds: Set<String>, isPinned: Bool) -> Bool {
        receivedAt >= cutoff
            || !mailboxIds.isDisjoint(with: inboxIds + draftMailboxIds)
            || (isPinned && mailboxIds.isDisjoint(with: trashAndJunkIds))
            || mailboxIds.contains { mailboxId in
                switch histories[mailboxId] {
                case .everything: true
                case .since(let date): receivedAt >= date
                case nil: false
                }
            }
    }
}

/// Coordinates initial 90-day rolling bootstrap, incremental JMAP `/changes` delta loops,
/// out-of-window policy enforcement, atomic optimistic mutation rebasing, `cannotCalculateChanges`
/// reconciliation, and scheduled submission finalization.
public actor DeltaSyncCoordinator {
    public let accountId: String
    public let client: JMAPClient
    public let database: AppGroupDatabase
    public let outbox: MutationOutbox
    public let configuration: SyncEngineConfiguration

    let projector = ThreadSummaryProjector()
    let dkimValidator = DKIMUnsubscribeValidator()

    /// Numbers the delta syncs, and the last of them to have finished.
    private(set) var syncsBegun = 0
    private(set) var lastSyncFinished = 0
    /// Submissions (server IDs) found to be gone when `syncsBegun` was this; see `removeLeftovers`.
    var goneSubmissions: (ids: Set<String>, syncsBegun: Int) = ([], 0)

    public init(
        accountId: String,
        client: JMAPClient,
        database: AppGroupDatabase,
        outbox: MutationOutbox,
        configuration: SyncEngineConfiguration = .default
    ) {
        self.accountId = accountId
        self.client = client
        self.database = database
        self.outbox = outbox
        self.configuration = configuration
    }

    // MARK: - Initial 90-Day Rolling Bootstrap

    /// Bootstraps local SQLite with mailboxes, identities and the emails in the rolling window, newest
    /// first, and alongside them pending submissions and optional contacts. `fetchOlderEmailsIfNeeded`
    /// brings the rest.
    public func performInitialSync(
        onProgress: (@Sendable (Int, Int) async -> Void)? = nil
    ) async throws -> SyncBootstrapResult {
        let now = configuration.now()
        let cutoffDate = now.addingTimeInterval(-configuration.rollingWindowSeconds)
        let session = try await client.discoverSession()

        // 1. Persist/update AccountRecord from session.
        let sessionURL = await client.configuration.sessionURL
        try await database.writer.write { db in
            let existing = try AccountRecord.fetchOne(
                db,
                sql: "SELECT * FROM accounts WHERE accountId = ?",
                arguments: [accountId]
            )
            let record = SyncRecordMapper.accountRecord(
                from: session,
                accountId: accountId,
                sessionUrl: sessionURL,
                existing: existing,
                now: now
            )
            try record.save(db)
        }

        // 2. One request for what the first screen needs: mailboxes, identities (compose needs them) and the
        //    newest mail. The Email & Thread state tokens are read BEFORE `Email/query`, in the same request
        //    (its calls run in order), so mail arriving or destroyed during a long bootstrap is NEVER missed
        //    by a later `/changes`.
        let chunkSize = max(1, min(session.maxObjectsInGet, 100))
        let windowFilter = EmailFilter.condition(EmailFilterCondition(after: cutoffDate))
        let newestFirst = [Comparator(property: "receivedAt", isAscending: false)]
        let account: [String: JSONValue] = ["accountId": .string(accountId)]
        let noIds = account.merging(["ids": .array([])]) { _, new in new }
        var builder = JMAPRequestBuilder()
        let mailboxesCall = builder.addRaw(method: "Mailbox/get", arguments: account)
        let identitiesCall = builder.addRaw(method: "Identity/get", arguments: account)
        let emailStateCall = builder.addRaw(
            method: "Email/get",
            arguments: noIds.merging(["properties": .array([.string(EmailProperty.id)])]) { _, new in new }
        )
        let threadStateCall = builder.addRaw(method: "Thread/get", arguments: noIds)
        // A call that refers to another has to travel with it.
        var newestCalls: (query: String, get: String)?
        if session.maxCallsInRequest >= 2 {
            let query = try builder.add(
                method: "Email/query",
                arguments: EmailQueryRequest(
                    accountId: accountId, filter: windowFilter, sort: newestFirst,
                    position: 0, limit: chunkSize, calculateTotal: true
                )
            )
            let get = builder.addRaw(
                method: "Email/get",
                arguments: account.merging(["properties": .array(SyncEmailProperties.metadata.map { .string($0) })]) { _, new in new },
                references: ["ids": ResultReference(resultOf: query, name: "Email/query", path: "/ids")]
            )
            newestCalls = (query, get)
        }
        let first = try await client.execute(builder.build())

        let mailboxes = try first.decodeResponse(GetResponse<Mailbox>.self, forCallId: mailboxesCall)
        try await storeAllMailboxes(mailboxes, syncStartedAt: now.timeIntervalSince1970)
        let identities = try first.decodeResponse(GetResponse<Identity>.self, forCallId: identitiesCall)
        try await saveAllIdentities(identities.list, state: identities.state)
        let preQueryEmailState = try first.decodeResponse(GetResponse<Email>.self, forCallId: emailStateCall).state
        let preQueryThreadState = try first.decodeResponse(GetResponse<JMAPThread>.self, forCallId: threadStateCall).state

        var earliestEmailState: String? = preQueryEmailState.isEmpty ? nil : preQueryEmailState
        var fetchedIds: [String] = []
        var totalEmails = 0

        // 3. Show the newest mail before asking for anything else.
        var newestPage: QueryResponse?
        if let newestCalls {
            let query = try first.decodeResponse(QueryResponse.self, forCallId: newestCalls.query)
            let newest = try first.decodeResponse(GetResponse<Email>.self, forCallId: newestCalls.get)
            if earliestEmailState == nil, !newest.state.isEmpty {
                earliestEmailState = newest.state
            }
            newestPage = query
            totalEmails = query.total ?? query.ids.count
            await onProgress?(0, totalEmails)
            if !newest.list.isEmpty {
                fetchedIds = try await storeWindowEmails(newest.list)
                await onProgress?(fetchedIds.count, totalEmails)
            }
        }

        // 4. Submissions and contacts come alongside the rest of the mail, so that they never delay it.
        //    A bootstrap cut off before they are stored leaves them without a state token, so the next
        //    delta sync fetches them.
        async let others = storeSubmissionsAndContacts(now: now)

        // 5. The rest of the window. Older mail waits until this is on screen.
        var remaining: [String] = []
        if newestPage?.reachesEnd != true {
            let newestIds = Set(newestPage?.ids ?? [])
            remaining = try await queryEmailIds(filter: windowFilter, startingWith: newestPage)
                .filter { !newestIds.contains($0) }
            totalEmails = newestIds.count + remaining.count
            if newestCalls == nil {
                await onProgress?(0, totalEmails)
            }
        }
        let idChunks = remaining.isEmpty ? [] : JMAPRequestChunker.chunkIDs(remaining, maxObjectsInGet: chunkSize)

        for chunk in idChunks {
            try Task.checkCancellation()
            let response = try await client.getEmails(
                accountId: accountId,
                ids: chunk,
                properties: SyncEmailProperties.metadata
            )
            if earliestEmailState == nil, !response.state.isEmpty {
                earliestEmailState = response.state
            }
            fetchedIds += try await storeWindowEmails(response.list)
            await onProgress?(fetchedIds.count, totalEmails)
        }

        // 8. Save pre-query Email & Thread sync states, mark lastFullSyncAt, and initialize
        //    `lastNotifiedReceivedAt` baseline from Inbox so NSE reliably detects post-bootstrap mail.
        let finalEmailState = earliestEmailState
        let windowIds = fetchedIds
        try await database.writer.write { db in
            // Nothing on a new install. An interrupted bootstrap leaves mail that may have changed since.
            try StaleEmails.queueAll(
                accountId: accountId, except: windowIds, recentSince: cutoffDate.timeIntervalSince1970, in: db
            )
            if let finalEmailState, !finalEmailState.isEmpty {
                try Self.saveSyncState(
                    accountId: accountId,
                    dataType: .email,
                    stateToken: finalEmailState,
                    oldestEagerSyncDate: cutoffDate.timeIntervalSince1970,
                    now: now,
                    in: db
                )
            }
            try Self.forgetCompleteThreads(accountId: accountId, in: db)
            // The window starts afresh, and so does what reaches back from it.
            try MailboxHistory.forgetAll(accountId: accountId, in: db)
            try db.execute(
                sql: "DELETE FROM sync_states WHERE accountId = ? AND dataType = ?",
                arguments: [accountId, SyncDataType.olderEmail.rawValue]
            )
            if !preQueryThreadState.isEmpty {
                try Self.saveSyncState(
                    accountId: accountId,
                    dataType: .thread,
                    stateToken: preQueryThreadState,
                    oldestEagerSyncDate: nil,
                    now: now,
                    in: db
                )
            }
            let inboxId = try MutationOutbox.mailboxId(
                accountId: accountId,
                role: StorageConstants.MailboxRole.inbox,
                in: db
            )
            let maxInboxReceivedAt: Double?
            if let inboxId {
                maxInboxReceivedAt = try Double.fetchOne(
                    db,
                    sql: "SELECT MAX(receivedAt) FROM email_mailboxes WHERE accountId = ? AND mailboxId = ?",
                    arguments: [accountId, inboxId]
                )
            } else {
                maxInboxReceivedAt = nil
            }
            let initialNotifiedAt = maxInboxReceivedAt ?? now.timeIntervalSince1970
            let hasWatermark = try Double.fetchOne(
                db,
                sql: "SELECT lastNotifiedReceivedAt FROM accounts WHERE accountId = ?",
                arguments: [accountId]
            ) != nil
            if !hasWatermark {
                try NotificationLedger.recordExisting(accountId: accountId, upTo: initialNotifiedAt, in: db)
            }
            try db.execute(
                sql: """
                    UPDATE accounts
                    SET lastFullSyncAt = ?,
                        lastNotifiedReceivedAt = COALESCE(lastNotifiedReceivedAt, ?),
                        updatedAt = ?
                    WHERE accountId = ?
                """,
                arguments: [now.timeIntervalSince1970, initialNotifiedAt, now.timeIntervalSince1970, accountId]
            )
        }

        let (submissionCount, contactCount) = try await others
        return SyncBootstrapResult(
            mailboxCount: mailboxes.list.count,
            emailCount: fetchedIds.count,
            identityCount: identities.list.count,
            contactCount: contactCount,
            submissionCount: submissionCount,
            oldestEagerSyncDate: cutoffDate
        )
    }

    private func storeWindowEmails(_ emails: [Email]) async throws -> [String] {
        let records = emails.map {
            SyncRecordMapper.emailRecord(from: $0, accountId: accountId, bodyFetched: false, validator: dkimValidator)
        }
        try await database.writer.write { [accountId, projector] db in
            var affectedThreads = Set<String>()
            for record in records {
                try record.upsert(in: db, preserveFetchedBody: true, syncMailboxIndex: true)
                affectedThreads.insert(record.threadId)
            }
            try MailboxCounts.serverHas(records, in: db)
            let rebasedThreads = try MutationOutbox.rebasePendingMutations(
                onto: .emails(records.map(\.id)), accountId: accountId, in: db
            )
            affectedThreads.formUnion(rebasedThreads)
            if !affectedThreads.isEmpty {
                try projector.recompute(accountId: accountId, threadIds: affectedThreads, in: db)
            }
        }
        return records.map(\.id)
    }

    /// Stores what a bootstrap needs besides mail: pending submissions, and contacts if supported.
    private func storeSubmissionsAndContacts(now: Date) async throws -> (submissions: Int, contacts: Int) {
        // An earlier, interrupted bootstrap may have stored some that are gone since. No `/changes` after
        // the state saved here would say so, so each one not listed is asked about.
        let stored = try await database.reader.read { [accountId] db in
            try String.fetchAll(db, sql: "SELECT id FROM email_submissions WHERE accountId = ?", arguments: [accountId])
        }
        let response = try await fetchAllSubmissions()
        var submissions = response.list
        var goneIds: [String] = []
        let unlisted = Array(Set(stored).subtracting(submissions.map(\.id)))
        if !unlisted.isEmpty {
            let maxObjectsInGet = try await client.discoverSession().maxObjectsInGet
            for chunk in JMAPRequestChunker.chunkIDs(unlisted, maxObjectsInGet: maxObjectsInGet) {
                let found = try await client.getEmailSubmissions(accountId: accountId, ids: chunk)
                submissions += found.list
                goneIds += found.notFound
            }
        }
        _ = try await applySubmissions(
            submissions,
            destroyedIds: goneIds,
            previousState: nil,
            newState: response.state,
            syncStartedAt: now.timeIntervalSince1970,
            isFullReconcile: false,
            isFinalPage: false
        )

        guard case .available(let contacts) = try await client.getContactCards(accountId: accountId) else {
            return (submissions.count, 0)
        }
        return (submissions.count, try await saveAllContacts(contacts.list, state: contacts.state))
    }

    // MARK: - Incremental Delta Sync

    /// Runs incremental `/changes` loops for Mailbox, Thread, Email, EmailSubmission, Identity,
    /// and ContactCard (if supported), respecting `hasMoreChanges`, out-of-window policy,
    /// atomic mutation rebasing, `cannotCalculateChanges` recovery, and scheduled submission finalization.
    /// Every type's first page arrives in one request (`fetchFirstPages`), and is applied mail first.
    public func performDeltaSync(
        onProgress: (@Sendable (SyncProgress?) async -> Void)? = nil
    ) async throws -> DeltaSyncResult {
        let syncStartedAt = configuration.now().timeIntervalSince1970
        syncsBegun += 1
        let syncNumber = syncsBegun
        let session = try await client.discoverSession()

        var mailboxesUpdated = 0
        var mailboxesDestroyed = 0
        var emailsCreatedOrUpdated = 0
        var emailsDestroyed = 0
        var outOfWindowUpdatesIgnored = 0
        var submissionsUpdated = 0
        var scheduledSubmissionsFinalized = 0
        var identitiesUpdated = 0
        var contactsUpdated = 0
        var contactsSupported = session.supportsContacts(accountId: accountId)
        var recalculatedTypes = Set<SyncDataType>()

        let maxObjectsInGet = max(1, session.maxObjectsInGet)
        let maxChangesPerPage = max(50, min(maxObjectsInGet, 500))

        // Usually the whole sync: what follows applies it, mail first, and asks only for what is left.
        // The page is small, as every type's objects are in memory at once, and no more than one
        // referring `/get` can return.
        var ahead = try await fetchFirstPages(session: session, maxChanges: min(maxObjectsInGet, 100))

        // 1. Mailbox/changes
        do {
            let mbRes = try await syncMailboxChanges(
                syncStartedAt: syncStartedAt,
                maxObjectsInGet: maxObjectsInGet,
                maxChanges: maxChangesPerPage,
                ahead: ahead.mailbox.take()
            )
            mailboxesUpdated = mbRes.updated
            mailboxesDestroyed = mbRes.destroyed
            if mbRes.recalculated { recalculatedTypes.insert(.mailbox) }
        }

        // 2. Thread/changes
        let threadRes = try await syncThreadChanges(maxChanges: maxChangesPerPage, ahead: ahead.thread.take())
        if threadRes.recalculated { recalculatedTypes.insert(.thread) }

        // 3. Email/changes (includes Thread/changes affected threads + rebase + ThreadSummaryProjector)
        let emailRes = try await syncEmailChanges(
            syncStartedAt: syncStartedAt,
            extraAffectedThreads: threadRes.affectedThreads,
            maxObjectsInGet: maxObjectsInGet,
            maxChanges: maxChangesPerPage,
            ahead: ahead.email.take(),
            onProgress: onProgress
        )
        emailsCreatedOrUpdated = emailRes.createdOrUpdated
        emailsDestroyed = emailRes.destroyed
        outOfWindowUpdatesIgnored = emailRes.outOfWindowIgnored
        if emailRes.recalculated { recalculatedTypes.insert(.email) }
        // Only now are the emails of new threads stored.
        try await pruneThreadQueue()

        // 4. EmailSubmission/changes (detects scheduled submissions transitioning to `final`)
        let subRes = try await syncSubmissionChanges(
            syncStartedAt: syncStartedAt,
            maxObjectsInGet: maxObjectsInGet,
            maxChanges: maxChangesPerPage,
            ahead: ahead.submission.take()
        )
        submissionsUpdated = subRes.updated
        scheduledSubmissionsFinalized = subRes.scheduledFinalized
        if subRes.recalculated { recalculatedTypes.insert(.emailSubmission) }

        // 5. Identity/changes
        let idRes = try await syncIdentityChanges(
            maxObjectsInGet: maxObjectsInGet,
            maxChanges: maxChangesPerPage,
            ahead: ahead.identity.take()
        )
        identitiesUpdated = idRes.updated
        if idRes.recalculated { recalculatedTypes.insert(.identity) }

        // 6. ContactCard/changes (gracefully skipped when unsupported)
        let contactRes = try await syncContactCardChanges(
            maxObjectsInGet: maxObjectsInGet,
            maxChanges: maxChangesPerPage,
            ahead: ahead.contact.take()
        )
        contactsUpdated = contactRes.updated
        contactsSupported = contactRes.supported
        if contactRes.recalculated { recalculatedTypes.insert(.contactCard) }
        lastSyncFinished = max(lastSyncFinished, syncNumber)

        return DeltaSyncResult(
            mailboxesUpdated: mailboxesUpdated,
            mailboxesDestroyed: mailboxesDestroyed,
            emailsCreatedOrUpdated: emailsCreatedOrUpdated,
            emailsDestroyed: emailsDestroyed,
            outOfWindowUpdatesIgnored: outOfWindowUpdatesIgnored,
            submissionsUpdated: submissionsUpdated,
            scheduledSubmissionsFinalized: scheduledSubmissionsFinalized,
            identitiesUpdated: identitiesUpdated,
            contactsUpdated: contactsUpdated,
            contactsSupported: contactsSupported,
            recalculatedTypes: recalculatedTypes
        )
    }

    // MARK: - Fetching Ahead

    /// A type's first page of `/changes`, with the objects it names, fetched along with the other types'.
    struct FirstPage<Item: Sendable>: Sendable {
        let sinceState: String
        let changes: ChangesResponse
        /// `nil` if they weren't asked for, or not all returned: then they are fetched as for any page.
        var fetched: (list: [Item], notFound: [String])?
    }

    private struct FirstPages: Sendable {
        var mailbox: FirstPage<Mailbox>?
        var thread: FirstPage<JMAPThread>?
        var email: FirstPage<Email>?
        var submission: FirstPage<EmailSubmission>?
        var identity: FirstPage<Identity>?
        var contact: FirstPage<ContactCard>?
    }

    private struct PageCalls {
        let sinceState: String
        let changes: String
        var gets: [String] = []
    }

    /// Asks for every type's changes, and the objects they say were created or updated, in one request.
    /// Only what succeeded is returned: each type's own loop asks for the rest, and deals with its errors.
    private func fetchFirstPages(session: JMAPSession, maxChanges: Int) async throws -> FirstPages {
        let tokens = try await database.reader.read { [accountId] db in
            try Row.fetchAll(db, sql: "SELECT dataType, stateToken FROM sync_states WHERE accountId = ?", arguments: [accountId])
                .reduce(into: [String: String]()) { $0[$1["dataType"]] = $1["stateToken"] }
        }
        var builder = JMAPRequestBuilder()

        func add(_ type: SyncDataType, getting: Bool = true, properties: [String]? = nil) throws -> PageCalls? {
            guard let sinceState = tokens[type.rawValue], !sinceState.isEmpty else { return nil }
            let method = "\(type.rawValue)/changes"
            var calls = PageCalls(sinceState: sinceState, changes: try builder.add(
                method: method,
                arguments: ChangesRequest(accountId: accountId, sinceState: sinceState, maxChanges: maxChanges)
            ))
            // The calls that refer to it have to travel with it.
            guard getting, session.maxCallsInRequest >= 3 else { return calls }
            var arguments: [String: JSONValue] = ["accountId": .string(accountId)]
            if let properties {
                arguments["properties"] = .array(properties.map { .string($0) })
            }
            calls.gets = ["/created", "/updated"].map { path in
                builder.addRaw(
                    method: "\(type.rawValue)/get",
                    arguments: arguments,
                    references: ["ids": ResultReference(resultOf: calls.changes, name: method, path: path)]
                )
            }
            return calls
        }

        let mailbox = try add(.mailbox)
        let thread = try add(.thread, getting: false)
        let email = try add(.email, properties: SyncEmailProperties.metadata)
        let submission = try add(.emailSubmission)
        let identity = try add(.identity)
        let contact = session.supportsContacts(accountId: accountId) ? try add(.contactCard) : nil
        guard !builder.isEmpty else { return FirstPages() }

        let response: JMAPResponse
        do {
            response = try await client.execute(builder.build())
        } catch JMAPError.requestProblem, JMAPError.methodError {
            // The server won't take the request as a whole (a limit, or a capability it rejects).
            return FirstPages()
        }

        func page<Item: Decodable & Sendable & Identifiable>(_ calls: PageCalls?) -> FirstPage<Item>? where Item.ID == String {
            guard let calls,
                  let changes = try? response.decodeResponse(ChangesResponse.self, forCallId: calls.changes)
            else { return nil }
            var page = FirstPage<Item>(sinceState: calls.sinceState, changes: changes)
            let parts = calls.gets.compactMap {
                try? response.decodeResponse(GetResponse<Item>.self, forCallId: $0)
            }
            if !calls.gets.isEmpty, parts.count == calls.gets.count {
                let list = parts.flatMap(\.list)
                let notFound = parts.flatMap(\.notFound)
                // An answer cut short would lose those changes for good once the state is saved.
                if Set(list.map(\.id)).union(notFound).isSuperset(of: changes.created + changes.updated) {
                    page.fetched = (list, notFound)
                }
            }
            return page
        }

        return FirstPages(
            mailbox: page(mailbox),
            thread: page(thread),
            email: page(email),
            submission: page(submission),
            identity: page(identity),
            contact: page(contact)
        )
    }

    func readSyncStateRecord(for dataType: SyncDataType) async throws -> SyncStateRecord? {
        try await database.reader.read { db in
            try SyncStateRecord.fetchOne(
                db,
                sql: "SELECT * FROM sync_states WHERE accountId = ? AND dataType = ?",
                arguments: [accountId, dataType.rawValue]
            )
        }
    }

    func readStateToken(for dataType: SyncDataType) async throws -> String? {
        try await readSyncStateRecord(for: dataType)?.stateToken
    }

    static func saveSyncState(
        accountId: String,
        dataType: SyncDataType,
        stateToken: String,
        oldestEagerSyncDate: Double?,
        now: Date,
        in db: Database
    ) throws {
        let existingOldest: Double?
        if oldestEagerSyncDate == nil {
            existingOldest = try Double.fetchOne(
                db,
                sql: "SELECT oldestEagerSyncDate FROM sync_states WHERE accountId = ? AND dataType = ?",
                arguments: [accountId, dataType.rawValue]
            )
        } else {
            existingOldest = oldestEagerSyncDate
        }

        let record = SyncStateRecord(
            accountId: accountId,
            dataType: dataType.rawValue,
            stateToken: stateToken,
            oldestEagerSyncDate: existingOldest,
            updatedAt: now.timeIntervalSince1970
        )
        try record.save(db)
    }

    func isCannotCalculateChanges(_ error: JMAPError) -> Bool {
        if case .methodError(let methodError) = error {
            return methodError.type == .cannotCalculateChanges
        }
        return false
    }
}
