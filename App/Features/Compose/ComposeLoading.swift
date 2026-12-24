import Foundation
import GRDB
import JMAPClient
import Storage
import SyncEngine

extension ComposeViewModel {
    // MARK: - Initial Load

    /// What the sender row and limits come from.
    private struct Account: Sendable {
        var identities: [IdentityRecord] = []
        var maxDelayedSend: Int?
        var maxSizeUpload: Int64?
        var maxSizeAttachments: Int64?
    }

    /// Everything that fills in the message, so that it can be filled in without waiting for anything.
    private enum Content {
        /// What `context` says, or an empty draft.
        case context
        case answer(EmailRecord, QuoteHydrationMode, quoting: Bool, sentMailboxId: String?, ComposeThreadingContext)
        case localDraft(LocalDraftRecord, serverCopy: EmailRecord?, RestoredThreading)
        case serverDraft(EmailRecord, RestoredThreading)
    }

    struct RestoredThreading {
        /// `nil` if the draft has none.
        var context: ComposeThreadingContext?
        var parentId: String?
    }

    func loadInitialData(environment: AppEnvironment) async {
        await load(environment: environment)
        await loadContacts(environment: environment)
    }

    /// Asks again for what couldn't be loaded.
    func retry(environment: AppEnvironment) async {
        guard case .missing = phase else { return }
        await load(environment: environment)
    }

    /// Loads and uploads what is missing once back online, and says so once offline.
    func connectionChanged(environment: AppEnvironment) async {
        switch phase {
        case .ready:
            if !environment.isOffline {
                Task { await checkSender(environment: environment) }
                for item in attachments where item.state.isFailed && item.asEmailAttachmentValue?.awaitsRetry == false {
                    startUpload(itemId: item.id, environment: environment)
                }
            }
        case .missing(.notFound):
            break
        case .loading:
            reconnectedWhileLoading = !environment.isOffline
        case .missing(.failed), .missing(.offline):
            await load(environment: environment)
        }
    }

    var canReplyWithoutQuoting: Bool {
        switch context.mode {
        case .reply, .replyAll: !isReady && isOriginalKnown
        default: false
        }
    }

    /// Answers a message whose body isn't here. Doesn't wait for a download under way.
    func replyWithoutQuoting(environment: AppEnvironment) async {
        guard canReplyWithoutQuoting else { return }
        await load(quoting: false, environment: environment)
    }

    /// Gathers what the mode calls for, and then fills in the message and makes it `ready` in one step.
    private func load(quoting: Bool = true, environment: AppEnvironment) async {
        guard !isReady, !isClosed else { return }
        loadAttempt += 1
        let attempt = loadAttempt
        phase = .loading
        reconnectedWhileLoading = false

        // From before the draft is read until its files are held below: they may be on their way out, once
        // an upload under way ends.
        var reading: DraftAttachmentStore.Hold?
        if case .editDraft = context.mode {
            reading = environment.database.draftAttachments.makeHold(keepingEverything: true)
        }
        defer { reading?.releaseAll() }

        guard let accountId = environment.accountId else {
            if context.mode.needsStoredMessage {
                phase = .missing(.failed)
            } else {
                applyPrepopulatedContextFields()
                phase = .ready
            }
            return
        }

        let account = await readAccount(accountId, environment: environment)
        guard attempt == loadAttempt else { return }
        var result: Result<Content, MissingOriginal>
        repeat {
            reconnectedWhileLoading = false
            result = await gatherContent(
                quoting: quoting, attempt: attempt, accountId: accountId, environment: environment
            )
            guard attempt == loadAttempt else { return }
        } while reconnectedWhileLoading && result.isWorthAnotherRequest

        switch result {
        case .failure(let reason):
            phase = .missing(reason)
        case .success(let content):
            apply(account, environment: environment)
            apply(content, environment: environment)
            phase = .ready
            resumeUploads(environment: environment)
        }
    }

    private func readAccount(_ accountId: String, environment: AppEnvironment) async -> Account {
        var account = (try? await environment.database.reader.read { db in
            var account = Account()
            account.identities = try Self.readIdentities(accountId: accountId, in: db)
            if let limitsJson = try String.fetchOne(
                db,
                sql: "SELECT limitsJson FROM accounts WHERE accountId = ?",
                arguments: [accountId]
            ),
               let limits = StorageJSON.decode([String: Int64].self, from: limitsJson) {
                account.maxDelayedSend = limits["maxDelayedSend"].map { Int($0) }
                account.maxSizeUpload = limits["maxSizeUpload"].flatMap { $0 > 0 ? $0 : nil }
                account.maxSizeAttachments = limits["maxSizeAttachmentsPerEmail"].flatMap { $0 > 0 ? $0 : nil }
            }
            return account
        }) ?? Account()

        // Prefer live cached JMAPSession limits if available
        if let session = await environment.jmapClient?.currentSession() {
            account.maxDelayedSend = session.maxDelayedSend(for: accountId)
            if session.maxSizeUpload > 0 {
                account.maxSizeUpload = session.maxSizeUpload
            }
            if let mailCap = session.mailCapability(for: accountId), mailCap.maxSizeAttachmentsPerEmail > 0 {
                account.maxSizeAttachments = mailCap.maxSizeAttachmentsPerEmail
            }
        }
        return account
    }

    nonisolated static func readIdentities(accountId: String, in db: Database) throws -> [IdentityRecord] {
        try IdentityRecord.fetchAll(
            db,
            sql: "SELECT * FROM identities WHERE accountId = ? ORDER BY mayDelete ASC, id ASC",
            arguments: [accountId]
        )
    }

    private func apply(_ account: Account, environment: AppEnvironment) {
        identities = account.identities
        if let maxDelayedSend = account.maxDelayedSend {
            maxDelayedSendSeconds = maxDelayedSend
            supportsDelayedSend = maxDelayedSend > 0
        }
        if let maxSizeUpload = account.maxSizeUpload {
            maxSizeUploadBytes = maxSizeUpload
        }
        if let maxSizeAttachments = account.maxSizeAttachments {
            maxSizeAttachmentsPerEmailBytes = maxSizeAttachments
        }

        // Ensure sensible default identity
        let defaultIdentity = resolveDefaultIdentity(accountEmail: environment.accountEmail)
        selectedIdentityId = defaultIdentity?.id
        if let defaultIdentity, ComposeHelpers.isWildcard(defaultIdentity) {
            wildcardLocalPart = defaultWildcardLocalPart(accountEmail: environment.accountEmail)
        }
    }

    /// Reads, and downloads if need be, what the message is filled in from. Changes none of its fields.
    private func gatherContent(
        quoting: Bool,
        attempt: Int,
        accountId: String,
        environment: AppEnvironment
    ) async -> Result<Content, MissingOriginal> {
        do {
            switch context.mode {
            case .new, .mailto:
                return .success(.context)
            case .reply(let emailId):
                return try await gatherAnswer(
                    to: emailId, mode: .reply, quoting: quoting, attempt: attempt,
                    accountId: accountId, environment: environment
                )
            case .replyAll(let emailId):
                return try await gatherAnswer(
                    to: emailId, mode: .replyAll, quoting: quoting, attempt: attempt,
                    accountId: accountId, environment: environment
                )
            case .forward(let emailId):
                return try await gatherAnswer(
                    to: emailId, mode: .forward, quoting: quoting, attempt: attempt,
                    accountId: accountId, environment: environment
                )
            case .editDraft(let localDraftId, let serverEmailId):
                return try await gatherDraft(
                    localDraftId: localDraftId, serverEmailId: serverEmailId,
                    accountId: accountId, environment: environment
                )
            }
        } catch {
            return .failure(.failed)
        }
    }

    private func gatherAnswer(
        to emailId: String,
        mode: QuoteHydrationMode,
        quoting: Bool,
        attempt: Int,
        accountId: String,
        environment: AppEnvironment
    ) async throws -> Result<Content, MissingOriginal> {
        let stored = try await readEmail(emailId, accountId: accountId, environment: environment)
        if attempt == loadAttempt {
            isOriginalKnown = stored != nil
        }
        let source: EmailRecord
        if let stored, stored.bodyFetched || !quoting {
            source = stored
        } else {
            switch await downloadEmail(emailId, environment: environment) {
            case .success(let email): source = email
            case .failure(let reason): return .failure(reason)
            }
        }

        let sentMailboxId = try? await environment.database.reader.read { db in
            try String.fetchOne(
                db,
                sql: "SELECT id FROM mailboxes WHERE accountId = ? AND LOWER(role) = ? LIMIT 1",
                arguments: [accountId, StorageConstants.MailboxRole.sent]
            )
        }
        let threading = mode == .forward
            ? ComposeThreadingContext()
            : await loadThreadingContext(for: source, accountId: accountId, environment: environment)
        return .success(.answer(source, mode, quoting: quoting, sentMailboxId: sentMailboxId, threading))
    }

    private func gatherDraft(
        localDraftId requestedLocalId: String?,
        serverEmailId requestedServerId: String?,
        accountId: String,
        environment: AppEnvironment
    ) async throws -> Result<Content, MissingOriginal> {
        // 1. Try loading from `local_drafts` first (by localDraftId, or by serverEmailId)
        let localDraft: LocalDraftRecord? = try await environment.database.reader.read { db in
            if let requestedLocalId,
               let found = try LocalDraftRecord.fetchOne(accountId: accountId, clientId: requestedLocalId, in: db) {
                return found
            }
            if let requestedServerId,
               let found = try LocalDraftRecord.fetchOne(
                   db,
                   sql: "SELECT * FROM local_drafts WHERE accountId = ? AND serverEmailId = ? ORDER BY updatedAt DESC LIMIT 1",
                   arguments: [accountId, requestedServerId]
               ) {
                return found
            }
            return nil
        }
        if let localDraft {
            var serverCopy: EmailRecord?
            if let serverId = localDraft.serverEmailId ?? requestedServerId {
                serverCopy = try? await readEmail(serverId, accountId: accountId, environment: environment)
            }
            var threading = RestoredThreading()
            if let parentId = localDraft.inReplyToEmailId {
                if let parent = try? await readEmail(parentId, accountId: accountId, environment: environment) {
                    threading.context = await loadThreadingContext(
                        for: parent, accountId: accountId, environment: environment
                    )
                }
            } else if let serverCopy {
                threading = await restoredThreading(of: serverCopy, accountId: accountId, environment: environment)
            }
            return .success(.localDraft(localDraft, serverCopy: serverCopy, threading))
        }

        // 2. Fall back to loading server draft `EmailRecord` (e.g., opened from Drafts mailbox or Undo Send restore)
        guard let requestedServerId else { return .success(.context) }
        let draft: EmailRecord
        if let stored = try await readEmail(requestedServerId, accountId: accountId, environment: environment),
           stored.bodyFetched {
            draft = stored
        } else {
            switch await downloadEmail(requestedServerId, environment: environment) {
            case .success(let email): draft = email
            case .failure(let reason): return .failure(reason)
            }
        }
        // Restore RFC 5322 In-Reply-To & References from the server draft so reply drafts
        // started on another client preserve conversation threading when synced/sent.
        return .success(.serverDraft(
            draft, await restoredThreading(of: draft, accountId: accountId, environment: environment)
        ))
    }

    private func readEmail(
        _ emailId: String, accountId: String, environment: AppEnvironment
    ) async throws -> EmailRecord? {
        try await environment.database.reader.read { db in
            try EmailRecord.fetchOne(accountId: accountId, id: emailId, in: db)
        }
    }

    /// The email with its whole body: a part of it must not be quoted as the whole, or saved over the whole.
    private func downloadEmail(
        _ emailId: String, environment: AppEnvironment
    ) async -> Result<EmailRecord, MissingOriginal> {
        guard !environment.isOffline else { return .failure(.offline) }
        guard let engine = environment.syncEngine else { return .failure(.failed) }
        do {
            let email = try await engine.fetchEmailBody(emailId: emailId)
            // A body that the server cut off isn't stored.
            return email.bodyFetched ? .success(email) : .failure(.failed)
        } catch SyncEngineError.emailNotFound {
            return .failure(.notFound)
        } catch {
            return .failure(environment.isOffline ? .offline : .failed)
        }
    }

    private func apply(_ content: Content, environment: AppEnvironment) {
        switch content {
        case .context:
            if case .editDraft = context.mode {
                insertInitialSignatureIfPresent()
            } else {
                applyPrepopulatedContextFields()
                insertInitialSignatureIfPresent()
            }
        case .answer(let source, let mode, let quoting, let sentMailboxId, let threading):
            applyAnswer(
                to: source, mode: mode, quoting: quoting, sentMailboxId: sentMailboxId,
                threading: threading, environment: environment
            )
        case .localDraft(let draft, let serverCopy, let threading):
            applyLocalDraft(draft, serverCopy: serverCopy, threading: threading, environment: environment)
        case .serverDraft(let draft, let threading):
            applyServerDraft(draft, threading: threading)
        }

        if case .editDraft = context.mode {
            // Recognised so that switching From swaps them; nothing is added to a draft on opening.
            identityBccKeys = Set(bccRecipients.map { MailAddress.key($0.email) })
                .intersection(identityBcc.map { MailAddress.key($0.email) })
        } else {
            followsIdentityBcc = true
            applyIdentityBcc()
            if case .mailto = context.mode {
                isDirty = hasAnyContent
            }
        }
    }

    private func applyPrepopulatedContextFields() {
        toRecipients = context.to.compactMap(ComposeHelpers.parseAddressInput).withoutDuplicates()
        ccRecipients = context.cc.compactMap(ComposeHelpers.parseAddressInput).withoutDuplicates()
        bccRecipients = context.bcc.compactMap(ComposeHelpers.parseAddressInput).withoutDuplicates()
        if !ccRecipients.isEmpty || !bccRecipients.isEmpty {
            showCcBcc = true
        }
        subject = context.subject
        bodyMarkdown = context.body
        if !context.body.isEmpty {
            bodyHTMLInner = Self.escapePlainTextToHTML(context.body)
            isBodyEmpty = false
        }
        editorController.setHTML(bodyHTMLInner, moveCursorToStart: false)
    }
}
