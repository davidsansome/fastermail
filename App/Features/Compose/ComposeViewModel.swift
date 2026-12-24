import Foundation
import GRDB
import HTMLRendering
import JMAPClient
import Observation
import PhotosUI
import Storage
import SwiftUI
import SyncEngine
import UniformTypeIdentifiers

@Observable
@MainActor
final class ComposeViewModel {
    // MARK: - Core Context & Draft Identity

    let context: ComposeContext
    private(set) var localDraftId: String
    private(set) var serverEmailId: String?
    private(set) var threadId: String?
    private(set) var inReplyToEmailId: String?
    private(set) var threadingContext = ComposeThreadingContext()

    // MARK: - Identities & From State

    private(set) var identities: [IdentityRecord] = []
    var selectedIdentityId: String? {
        didSet { noteChange(selectedIdentityId != oldValue) }
    }
    var wildcardLocalPart: String = "" {
        didSet { noteChange(wildcardLocalPart != oldValue) }
    }
    /// The address the message is from, if none of the identities can send as it. Another has to be chosen.
    private(set) var unavailableSender: String?
    /// The server has said so: until then the stored identities may be behind.
    private(set) var isSenderGone = false
    /// The identity as the user saw it before it went away. If another that sends as the same address took
    /// its place, it is that one under this name and with this Reply-To.
    private var keptIdentity: IdentityRecord?
    private(set) var appliedSignature: String?
    private(set) var appliedSignatureRange: NSRange?

    // MARK: - Recipients & Autocomplete

    var toRecipients: [EmailAddressValue] = [] {
        didSet { noteChange(toRecipients != oldValue) }
    }
    var ccRecipients: [EmailAddressValue] = [] {
        didSet { noteChange(ccRecipients != oldValue) }
    }
    var bccRecipients: [EmailAddressValue] = [] {
        didSet { noteChange(bccRecipients != oldValue) }
    }

    var toInputText: String = "" {
        didSet { noteChange(toInputText != oldValue) }
    }
    var ccInputText: String = "" {
        didSet { noteChange(ccInputText != oldValue) }
    }
    var bccInputText: String = "" {
        didSet { noteChange(bccInputText != oldValue) }
    }

    var activeRecipientField: ComposeRecipientFieldKind?
    var showCcBcc: Bool = false

    /// Bcc recipients that are there only because the identity adds them (lowercased).
    private var identityBccKeys: Set<String> = []
    /// Bcc recipients the user removed, which are not added again.
    private var removedBccKeys: Set<String> = []
    /// Off for a reopened draft, which keeps its recipients until the From identity changes.
    private var followsIdentityBcc = false
    /// The Reply-To of a draft made elsewhere; `nil` uses the identity's.
    private var draftReplyToJson: String?

    private(set) var contactIndex: [ComposeContactSuggestion] = []

    // MARK: - Subject & Rich Text Body (Squire)

    let editorController = SquireEditorController()
    var subject: String = "" {
        didSet { noteChange(subject != oldValue) }
    }
    var bodyMarkdown: String = "" {
        didSet { noteChange(bodyMarkdown != oldValue) }
    }
    var bodyHTMLInner: String = "" {
        didSet { noteChange(bodyHTMLInner != oldValue) }
    }
    var isBodyEmpty: Bool = true

    // MARK: - Attachments

    var attachments: [ComposeAttachmentItem] = [] {
        // How far their uploads are is no change of the message.
        didSet { noteChange(attachments.map(\.id) != oldValue.map(\.id)) }
    }
    /// Keeps their files while this is open, saved or not.
    @ObservationIgnored private var attachmentHold: DraftAttachmentStore.Hold?
    /// Attached files still being copied, by item.
    @ObservationIgnored private var copiesUnderWay: Set<UUID> = []
    /// Of `waitForCopies`.
    @ObservationIgnored private var copyWaiters: [CheckedContinuation<Void, Never>] = []

    // MARK: - Scheduling & Capabilities

    private(set) var maxDelayedSendSeconds: Int = 2_592_000 // Default 30 days until session checked
    private(set) var supportsDelayedSend: Bool = true
    private(set) var maxSizeUploadBytes: Int64 = 50_000_000
    private(set) var maxSizeAttachmentsPerEmailBytes: Int64 = 50_000_000

    // MARK: - Status & Lifecycle

    /// Only a `ready` message can be typed in, sent, scheduled or saved.
    private(set) var phase: ComposePhase = .loading
    var isReady: Bool { phase == .ready }
    /// The message has changed since it was opened. Set by `noteChange`, whatever made the change.
    private(set) var isDirty: Bool = false
    private(set) var isSending: Bool = false
    private(set) var isPreparingSend: Bool = false
    private(set) var draftSaveStatus: DraftSaveStatus = .idle
    var validationError: String?
    /// Counts the attempts to fill in the message. An overtaken one changes nothing.
    private var loadAttempt = 0
    /// The connection came back while loading, so if that fails it is worth another request.
    private var reconnectedWhileLoading = false
    /// The headers of the message to answer are stored, so it can be answered without its body.
    private var isOriginalKnown = false

    private var hasSavedDraftLocally: Bool = false
    /// Nothing is changed or saved any more.
    private(set) var isClosed: Bool = false
    private var autoSaveDebounceTask: Task<Void, Never>?
    private var autoSaveGeneration: UInt64 = 0
    private var statusBadgeResetTask: Task<Void, Never>?

    private func noteChange(_ isChange: Bool) {
        // Until it is ready it is being filled in.
        guard isChange, !isDirty, isReady, !isClosed else { return }
        isDirty = true
    }

    init(context: ComposeContext) {
        self.context = context
        if case .editDraft(let draftId, let emailId) = context.mode {
            self.localDraftId = draftId ?? UUID().uuidString
            self.serverEmailId = emailId
        } else {
            self.localDraftId = UUID().uuidString
            self.serverEmailId = nil
        }
        self.threadId = context.threadId
        self.inReplyToEmailId = context.inReplyToEmailId
    }

    // MARK: - Computed Properties

    var navigationTitle: String {
        switch context.mode {
        case .new, .mailto:
            return "New Message"
        case .reply:
            return "Reply"
        case .replyAll:
            return "Reply All"
        case .forward:
            return "Forward"
        case .editDraft:
            return "Draft"
        }
    }

    var selectedIdentity: IdentityRecord? {
        guard unavailableSender == nil else { return nil }
        if let keptIdentity { return keptIdentity }
        return identities.first { $0.id == selectedIdentityId }
    }

    var isSelectedIdentityWildcard: Bool {
        selectedIdentity.map(ComposeHelpers.isWildcard) ?? false
    }

    var selectedWildcardDomain: String? {
        selectedIdentity.flatMap(ComposeHelpers.wildcardDomain)
    }

    var effectiveFromEmail: String {
        guard let identity = selectedIdentity else {
            return unavailableSender ?? ""
        }
        return ComposeHelpers.effectiveFromEmail(for: identity, wildcardLocalPart: wildcardLocalPart)
    }

    var effectiveFromDisplayName: String {
        guard let identity = selectedIdentity else { return "" }
        let trimmed = identity.name.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? effectiveFromEmail : trimmed
    }

    var hasUploadingAttachments: Bool {
        attachments.contains { $0.state.isUploading }
    }

    var hasFailedAttachments: Bool {
        attachments.contains { $0.state.isFailed }
    }

    var hasAnyContent: Bool {
        !toRecipients.isEmpty
            || !ccRecipients.isEmpty
            || !typedBccRecipients.isEmpty
            || !toInputText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || !ccInputText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || !bccInputText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || !subject.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || !bodyWithoutSignatureIsEmpty
            || !attachments.isEmpty
    }

    private var typedBccRecipients: [EmailAddressValue] {
        bccRecipients.filter { !identityBccKeys.contains($0.email.lowercased()) }
    }

    private var bodyWithoutSignatureIsEmpty: Bool {
        if isBodyEmpty && bodyMarkdown.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return true
        }
        var stripped = bodyMarkdown
        if let sig = appliedSignature,
           !sig.isEmpty,
           let sigRange = appliedSignatureRange,
           let swiftRange = ComposeHelpers.verifiedSignatureRange(sigRange, matching: sig, in: stripped)
        {
            stripped.removeSubrange(swiftRange)
        }
        return stripped.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    func handleEditorContentChange(_ snapshot: SquireSnapshot, environment: AppEnvironment) {
        guard isReady else { return }
        bodyHTMLInner = snapshot.html
        isBodyEmpty = snapshot.isEmpty
        updateBodyMarkdown(snapshot.plainText, environment: environment)
    }

    func refreshFromEditorSnapshot() async {
        guard isReady else { return }
        if let snapshot = await editorController.captureSnapshot() {
            bodyHTMLInner = snapshot.html
            isBodyEmpty = snapshot.isEmpty
            bodyMarkdown = snapshot.plainText
            editorController.recordKnownHTML(snapshot.html)
        }
    }

    func updateBodyMarkdown(_ newValue: String, environment: AppEnvironment) {
        let oldLength = (bodyMarkdown as NSString).length
        let newLength = (newValue as NSString).length
        let delta = newLength - oldLength
        bodyMarkdown = newValue

        if let sig = appliedSignature, let currentRange = appliedSignatureRange {
            if ComposeHelpers.verifiedSignatureRange(currentRange, matching: sig, in: newValue) != nil {
                // Edit happened after the signature; tracked range still matches verbatim.
            } else {
                let shifted = NSRange(location: currentRange.location + delta, length: currentRange.length)
                if ComposeHelpers.verifiedSignatureRange(shifted, matching: sig, in: newValue) != nil {
                    appliedSignatureRange = shifted
                } else {
                    // User modified or deleted the signature itself; stop tracking it.
                    appliedSignature = nil
                    appliedSignatureRange = nil
                }
            }
        }

        scheduleAutoSave(environment: environment)
    }

    var canSend: Bool {
        isReady && !isSending && !isPreparingSend && !isClosed && !hasUploadingAttachments
    }

    /// Synchronously claims the send/schedule critical section BEFORE awaiting `refreshFromEditorSnapshot()`
    /// so rapid double-taps cannot spawn concurrent sends.
    func beginSendPreparation() -> Bool {
        guard isReady, !isSending, !isPreparingSend, !isClosed else { return false }
        isPreparingSend = true
        return true
    }

    func endSendPreparation() {
        isPreparingSend = false
    }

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

    private struct RestoredThreading {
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

    private nonisolated static func readIdentities(accountId: String, in db: Database) throws -> [IdentityRecord] {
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

    /// The offline autocomplete index. Large, so the message doesn't wait for it.
    private func loadContacts(environment: AppEnvironment) async {
        guard let accountId = environment.accountId else { return }
        if let contacts = try? await environment.database.reader.read({ db in
            try Self.buildMergedContacts(accountId: accountId, in: db)
        }) {
            contactIndex = contacts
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
               let found = try LocalDraftRecord.fetchOne(
                   db,
                   sql: "SELECT * FROM local_drafts WHERE accountId = ? AND clientId = ?",
                   arguments: [accountId, requestedLocalId]
               ) {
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
            applyServerDraft(draft, threading: threading, environment: environment)
        }

        if case .editDraft = context.mode {
            // Recognised so that switching From swaps them; nothing is added to a draft on opening.
            identityBccKeys = Set(bccRecipients.map { $0.email.lowercased() })
                .intersection(identityBcc.map { $0.email.lowercased() })
        } else {
            followsIdentityBcc = true
            applyIdentityBcc()
            if case .mailto = context.mode {
                isDirty = hasAnyContent
            }
        }
    }

    private var identityBcc: [EmailAddressValue] {
        deduplicateAddresses(StorageJSON.parseAddresses(from: selectedIdentity?.bccJson ?? "[]"))
    }

    /// Replaces the previous identity's automatic Bcc with the selected one's, leaving what the user typed.
    private func applyIdentityBcc() {
        bccRecipients.removeAll { identityBccKeys.contains($0.email.lowercased()) }
        let taken = Set((toRecipients + ccRecipients + bccRecipients).map { $0.email.lowercased() })
        let added = identityBcc.filter {
            !taken.contains($0.email.lowercased()) && !removedBccKeys.contains($0.email.lowercased())
        }
        identityBccKeys = Set(added.map { $0.email.lowercased() })
        bccRecipients += added
        if !added.isEmpty {
            showCcBcc = true
        }
    }

    private func applyPrepopulatedContextFields() {
        toRecipients = deduplicateAddresses(context.to.compactMap(ComposeHelpers.parseAddressInput))
        ccRecipients = deduplicateAddresses(context.cc.compactMap(ComposeHelpers.parseAddressInput))
        bccRecipients = deduplicateAddresses(context.bcc.compactMap(ComposeHelpers.parseAddressInput))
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

    private func resolveDefaultIdentity(accountEmail: String?) -> IdentityRecord? {
        if let accountEmail, !accountEmail.isEmpty,
           let exact = identities.first(where: { !ComposeHelpers.isWildcard($0) && ComposeHelpers.matches($0, emailAddress: accountEmail) }) {
            return exact
        }
        return identities.first(where: { !ComposeHelpers.isWildcard($0) }) ?? identities.first
    }

    private func defaultWildcardLocalPart(accountEmail: String?) -> String {
        if let accountEmail, !accountEmail.isEmpty {
            let local = ComposeHelpers.localPart(of: accountEmail)
            if ComposeHelpers.isValidWildcardLocalPart(local) {
                return local
            }
        }
        return "mail"
    }

    private func insertInitialSignatureIfPresent() {
        let sigHTML = Self.signatureHTML(for: selectedIdentity)
        guard let sig = selectedIdentity?.textSignature.trimmingCharacters(in: .whitespacesAndNewlines),
              !sig.isEmpty || !sigHTML.isEmpty
        else {
            appliedSignature = nil
            appliedSignatureRange = nil
            if bodyHTMLInner.isEmpty {
                editorController.setHTML("", moveCursorToStart: true)
            }
            return
        }
        let swapped = ComposeHelpers.swapSignature(
            in: bodyMarkdown,
            previousSignature: nil,
            previousRange: nil,
            newSignature: sig.isEmpty ? nil : sig
        )
        bodyMarkdown = swapped.text
        appliedSignature = sig.isEmpty ? nil : sig
        appliedSignatureRange = swapped.signatureRange

        let prefixHTML = bodyHTMLInner.isEmpty ? "<div><br></div><div><br></div>" : "\(bodyHTMLInner)<div><br></div>"
        bodyHTMLInner = "\(prefixHTML)\(sigHTML)"
        isBodyEmpty = false
        editorController.setHTML(bodyHTMLInner, moveCursorToStart: true)
    }

    // MARK: - Reply / Reply All / Forward Hydration

    private enum QuoteHydrationMode {
        case reply
        case replyAll
        case forward
    }

    private func applyAnswer(
        to source: EmailRecord,
        mode: QuoteHydrationMode,
        quoting: Bool,
        sentMailboxId: String?,
        threading: ComposeThreadingContext,
        environment: AppEnvironment
    ) {
        threadId = source.threadId
        threadingContext = threading

        // Determine if this message is the user's own sent mail (belongs to Sent mailbox OR sent from an exact identity).
        let exactOwnEmails = Set(
            ([environment.accountEmail].compactMap { $0 } + identities.filter { !ComposeHelpers.isWildcard($0) }.map(\.email))
                .map(MailAddress.key)
        )
        let isInSentMailbox = sentMailboxId.map { source.parsedMailboxIds.contains($0) } ?? false
        let fromMatchesExactOwn = !source.parsedFrom.isEmpty && source.parsedFrom.allSatisfy {
            exactOwnEmails.contains(MailAddress.key($0.email))
        }
        let isOwnSentMail = isInSentMailbox || fromMatchesExactOwn

        // 1. Auto-match receiving Identity: ONLY match against To/Cc (never From unless replying to our own sent mail),
        //    so replying to a colleague at our wildcard domain never spoofs their From address.
        if let match = ComposeHelpers.bestMatchingReplyIdentity(
            in: identities,
            toAndCc: source.parsedTo + source.parsedCc,
            from: source.parsedFrom,
            isOwnSentMail: isOwnSentMail
        ) {
            selectedIdentityId = match.identity.id
            if ComposeHelpers.isWildcard(match.identity) {
                if let matchedEmail = match.matchedEmail {
                    let local = ComposeHelpers.localPart(of: matchedEmail)
                    wildcardLocalPart = ComposeHelpers.isValidWildcardLocalPart(local)
                        ? local
                        : defaultWildcardLocalPart(accountEmail: environment.accountEmail)
                } else {
                    wildcardLocalPart = defaultWildcardLocalPart(accountEmail: environment.accountEmail)
                }
            } else {
                wildcardLocalPart = ""
            }
        }

        // Build self-address checker so Reply All excludes our own address(es)
        let ownEmails = Set(
            ([environment.accountEmail].compactMap { $0 } + identities.filter { !ComposeHelpers.isWildcard($0) }.map(\.email) + [effectiveFromEmail])
                .map(MailAddress.key)
                .filter { !$0.isEmpty && !$0.hasPrefix("*@") }
        )
        func isSelfAddress(_ addr: EmailAddressValue) -> Bool {
            ownEmails.contains(MailAddress.key(addr.email))
        }

        let replyToAddrs = StorageJSON.parseAddresses(from: source.replyToJson)
        let fromAddrs = source.parsedFrom
        let toAddrs = source.parsedTo
        let ccAddrs = source.parsedCc

        switch mode {
        case .reply:
            inReplyToEmailId = source.id

            let primaryTargets: [EmailAddressValue]
            if !replyToAddrs.isEmpty {
                primaryTargets = replyToAddrs
            } else if !fromAddrs.isEmpty, (fromAddrs.allSatisfy(isSelfAddress) || isInSentMailbox), !toAddrs.isEmpty {
                // Replying to our own sent message -> reply to its recipients
                primaryTargets = toAddrs
            } else {
                primaryTargets = fromAddrs
            }
            toRecipients = deduplicateAddresses(primaryTargets)
            subject = prefixSubject(source.subject, with: "Re:")

            setReplyBody(to: source, quoting: quoting)

        case .replyAll:
            inReplyToEmailId = source.id

            let primaryTargets: [EmailAddressValue]
            if !replyToAddrs.isEmpty {
                primaryTargets = replyToAddrs
            } else if !fromAddrs.isEmpty, (fromAddrs.allSatisfy(isSelfAddress) || isInSentMailbox), !toAddrs.isEmpty {
                primaryTargets = toAddrs
            } else {
                primaryTargets = fromAddrs
            }
            toRecipients = deduplicateAddresses(primaryTargets)
            let toKeys = Set(toRecipients.map { $0.email.lowercased() })

            // Combine To + Cc (+ From if Reply-To differed), deduplicated excluding To and excluding self
            var ccPool: [EmailAddressValue] = []
            if !replyToAddrs.isEmpty {
                ccPool.append(contentsOf: fromAddrs)
            }
            ccPool.append(contentsOf: toAddrs)
            ccPool.append(contentsOf: ccAddrs)

            ccRecipients = deduplicateAddresses(ccPool).filter { addr in
                let key = addr.email.lowercased()
                return !toKeys.contains(key) && !isSelfAddress(addr)
            }
            if !ccRecipients.isEmpty {
                showCcBcc = true
            }

            subject = prefixSubject(source.subject, with: "Re:")

            setReplyBody(to: source, quoting: quoting)

        case .forward:
            inReplyToEmailId = nil
            subject = prefixSubject(source.subject, with: "Fwd:")

            let bodyText = extractReadableBody(from: source)
            let forwardedBlock = formatForwardedBlock(source: source, bodyText: bodyText)
            let forwardedHTML = Self.formatForwardedHTML(source: source, plainBodyText: bodyText)
            setInitialBodyWithSignature(trailingBlock: forwardedBlock, trailingHTML: forwardedHTML)

            // Carry forward existing attachments by reusing their `blobId`s directly (zero re-upload!),
            // preserving disposition/cid and sanitizing filenames.
            let existingAttachments = StorageJSON.decode([EmailAttachmentValue].self, from: source.attachmentsJson) ?? []
            attachments = existingAttachments
                .filter { att in
                    let disp = att.disposition?.lowercased()
                    return !(disp == "inline" && att.cid != nil)
                }
                .map { att in
                    ComposeAttachmentItem(
                        filename: ComposeHelpers.sanitizeAttachmentFilename(att.name ?? "attachment"),
                        mimeType: att.type,
                        byteCount: att.size,
                        state: .reused(blobId: att.blobId),
                        cid: att.cid,
                        disposition: att.disposition ?? "attachment"
                    )
                }
        }
    }

    /// Without a quote if the original's body isn't here.
    private func setReplyBody(to source: EmailRecord, quoting: Bool) {
        guard quoting else {
            insertInitialSignatureIfPresent()
            return
        }
        let bodyText = extractReadableBody(from: source)
        setInitialBodyWithSignature(
            trailingBlock: formatQuotedReply(source: source, bodyText: bodyText),
            trailingHTML: Self.formatQuotedReplyHTML(source: source, plainBodyText: bodyText)
        )
    }

    private func setInitialBodyWithSignature(trailingBlock: String, trailingHTML: String) {
        let sig = selectedIdentity?.textSignature.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let sigHTML = Self.signatureHTML(for: selectedIdentity)
        if sig.isEmpty && sigHTML.isEmpty {
            bodyMarkdown = "\n\n\(trailingBlock)"
            bodyHTMLInner = "<div><br></div><div><br></div>\(trailingHTML)"
            appliedSignature = nil
            appliedSignatureRange = nil
        } else {
            let prefix = "\n\n"
            bodyMarkdown = "\(prefix)\(sig)\n\n\(trailingBlock)"
            bodyHTMLInner = "<div><br></div><div><br></div>\(sigHTML)<div><br></div>\(trailingHTML)"
            appliedSignature = sig.isEmpty ? nil : sig
            appliedSignatureRange = sig.isEmpty ? nil : NSRange(location: (prefix as NSString).length, length: (sig as NSString).length)
        }
        isBodyEmpty = false
        editorController.setHTML(bodyHTMLInner, moveCursorToStart: true)
    }

    // MARK: - Edit Draft Hydration

    private func applyLocalDraft(
        _ draft: LocalDraftRecord,
        serverCopy: EmailRecord?,
        threading: RestoredThreading,
        environment: AppEnvironment
    ) {
        localDraftId = draft.clientId
        serverEmailId = draft.serverEmailId ?? serverEmailId
        threadId = draft.threadId
        inReplyToEmailId = draft.inReplyToEmailId
        let from = draft.fromEmail.flatMap { $0.isEmpty ? nil : $0 }
        let chosen = identities.first { $0.id == draft.identityId }
        if let chosen, from.map({ ComposeHelpers.matches(chosen, emailAddress: $0) }) ?? true {
            selectedIdentityId = chosen.id
        } else if let address = from ?? serverCopy?.parsedFrom.first?.email, !address.isEmpty {
            setSender(address, chosenId: draft.identityId)
        }
        toRecipients = deduplicateAddresses(StorageJSON.parseAddresses(from: draft.toJson))
        ccRecipients = deduplicateAddresses(StorageJSON.parseAddresses(from: draft.ccJson))
        bccRecipients = deduplicateAddresses(StorageJSON.parseAddresses(from: draft.bccJson))
        draftReplyToJson = draft.replyToJson
        if !ccRecipients.isEmpty || !bccRecipients.isEmpty {
            showCcBcc = true
        }
        subject = draft.subject
        bodyMarkdown = draft.bodyMarkdown
        if let existingHTML = draft.bodyHtml, !existingHTML.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            bodyHTMLInner = Self.sanitizeAndExtractBodyHTML(existingHTML)
            isBodyEmpty = false
        } else if !draft.bodyMarkdown.isEmpty {
            bodyHTMLInner = Self.escapePlainTextToHTML(draft.bodyMarkdown)
            isBodyEmpty = false
        } else {
            bodyHTMLInner = ""
            isBodyEmpty = true
        }
        editorController.setHTML(bodyHTMLInner, moveCursorToStart: true)
        attachments = draft.parsedAttachments.map { att in
            // `resumeUploads` sees to those without a blob.
            ComposeAttachmentItem(att, state: att.isUploaded ? .uploaded(blobId: att.blobId) : .uploading(progress: 0.1))
        }
        detectExistingSignature()
        hasSavedDraftLocally = true
        draftSaveStatus = draft.serverEmailId != nil ? .syncedRemote : .savedLocal

        // Restore wildcard local part from persisted `local_drafts.fromEmail` first,
        // falling back to server email (strictly rejecting `*` or invalid local parts).
        if let identity = selectedIdentity, ComposeHelpers.isWildcard(identity) {
            if let persistedFrom = draft.fromEmail,
               ComposeHelpers.matches(identity, emailAddress: persistedFrom) {
                let local = ComposeHelpers.localPart(of: persistedFrom)
                if ComposeHelpers.isValidWildcardLocalPart(local) {
                    wildcardLocalPart = local
                }
            }
            if wildcardLocalPart.isEmpty,
               let from = serverCopy?.parsedFrom.first,
               ComposeHelpers.matches(identity, emailAddress: from.email) {
                let local = ComposeHelpers.localPart(of: from.email)
                if ComposeHelpers.isValidWildcardLocalPart(local) {
                    wildcardLocalPart = local
                }
            }
            if !ComposeHelpers.isValidWildcardLocalPart(wildcardLocalPart) {
                wildcardLocalPart = defaultWildcardLocalPart(accountEmail: environment.accountEmail)
            }
        }

        apply(threading)
    }

    private func applyServerDraft(
        _ draftEmail: EmailRecord,
        threading: RestoredThreading,
        environment: AppEnvironment
    ) {
        serverEmailId = draftEmail.id
        threadId = draftEmail.threadId
        toRecipients = deduplicateAddresses(draftEmail.parsedTo)
        ccRecipients = deduplicateAddresses(draftEmail.parsedCc)
        bccRecipients = deduplicateAddresses(StorageJSON.parseAddresses(from: draftEmail.bccJson))
        if !ccRecipients.isEmpty || !bccRecipients.isEmpty {
            showCcBcc = true
        }
        subject = draftEmail.subject
        bodyMarkdown = extractReadableBody(from: draftEmail)
        if let existingHTML = draftEmail.htmlBody, !existingHTML.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            bodyHTMLInner = Self.sanitizeAndExtractBodyHTML(existingHTML)
            isBodyEmpty = false
        } else if !bodyMarkdown.isEmpty {
            bodyHTMLInner = Self.escapePlainTextToHTML(bodyMarkdown)
            isBodyEmpty = false
        } else {
            bodyHTMLInner = ""
            isBodyEmpty = true
        }
        editorController.setHTML(bodyHTMLInner, moveCursorToStart: true)

        let match = ComposeHelpers.bestMatchingIdentity(in: identities, for: draftEmail.parsedFrom)
        if let address = match?.matchedEmail ?? draftEmail.parsedFrom.first?.email, !address.isEmpty {
            setSender(address, chosenId: nil)
        }

        draftReplyToJson = ComposeHelpers.chosenReplyTo(draftEmail.replyToJson, identity: selectedIdentity)

        apply(threading)

        let storedAtts = StorageJSON.decode([EmailAttachmentValue].self, from: draftEmail.attachmentsJson) ?? []
        attachments = storedAtts
            .filter { !($0.disposition?.lowercased() == "inline" && $0.cid != nil) }
            .map { att in
                ComposeAttachmentItem(
                    filename: ComposeHelpers.sanitizeAttachmentFilename(att.name ?? "attachment"),
                    mimeType: att.type,
                    byteCount: att.size,
                    state: .uploaded(blobId: att.blobId),
                    cid: att.cid,
                    disposition: att.disposition ?? "attachment"
                )
            }
        detectExistingSignature()
        draftSaveStatus = .syncedRemote
    }

    private func apply(_ threading: RestoredThreading) {
        if let context = threading.context {
            threadingContext = context
        }
        if let parentId = threading.parentId {
            inReplyToEmailId = parentId
        }
    }

    private func restoredThreading(
        of draftEmail: EmailRecord,
        accountId: String,
        environment: AppEnvironment
    ) async -> RestoredThreading {
        let restoredInReplyTo = draftEmail.parsedInReplyTo
            .map { SyncRecordMapper.normalizeMessageID($0) }
            .filter { !$0.isEmpty }
        let restoredRefs = draftEmail.parsedReferences
            .map { SyncRecordMapper.normalizeMessageID($0) }
            .filter { !$0.isEmpty }

        guard !restoredInReplyTo.isEmpty || !restoredRefs.isEmpty else { return RestoredThreading() }

        var threading = RestoredThreading()
        threading.context = ComposeThreadingContext(
            inReplyTo: restoredInReplyTo,
            references: restoredRefs
        )

        // Best-effort locate the parent email row locally so `inReplyToEmailId` is populated too.
        if let parentMsgId = restoredInReplyTo.first {
            threading.parentId = try? await environment.database.reader.read { db in
                try String.fetchOne(
                    db,
                    sql: """
                        SELECT id FROM emails
                        WHERE accountId = ?
                          AND (messageIdHeader = ? OR messageIdHeader = ?)
                        LIMIT 1
                    """,
                    arguments: [accountId, parentMsgId, "<\(parentMsgId)>"]
                )
            }
        }
        return threading
    }

    private func detectExistingSignature() {
        guard let sig = selectedIdentity?.textSignature.trimmingCharacters(in: .whitespacesAndNewlines),
              !sig.isEmpty,
              let range = ComposeHelpers.findExistingSignatureRange(of: sig, in: bodyMarkdown)
        else {
            appliedSignature = nil
            appliedSignatureRange = nil
            return
        }
        appliedSignature = sig
        appliedSignatureRange = range
    }

    private func loadThreadingContext(
        for parent: EmailRecord,
        accountId: String,
        environment: AppEnvironment
    ) async -> ComposeThreadingContext {
        guard let parentMsgId = parent.messageIdHeader, !parentMsgId.isEmpty else {
            return ComposeThreadingContext()
        }
        let normalizedParent = SyncRecordMapper.normalizeMessageID(parentMsgId)
        guard !normalizedParent.isEmpty else {
            return ComposeThreadingContext()
        }

        // RFC 5322 §3.6.4: `References` = parent's `References` followed by parent's `Message-ID` last.
        var refs: [String] = []
        var seen = Set<String>()

        let storedParentRefs = parent.parsedReferences
            .map { SyncRecordMapper.normalizeMessageID($0) }
            .filter { !$0.isEmpty }

        if !storedParentRefs.isEmpty {
            for ref in storedParentRefs where ref != normalizedParent {
                if seen.insert(ref).inserted {
                    refs.append(ref)
                }
            }
        } else {
            // Fallback when parent's `References` header wasn't stored: gather only non-draft,
            // non-scheduled ancestor messages in the thread received at or before the parent.
            let ancestorMsgIds: [String] = (try? await environment.database.reader.read { db in
                let excludedMailboxIds = try String.fetchAll(
                    db,
                    sql: "SELECT id FROM mailboxes WHERE accountId = ? AND LOWER(role) IN (?, ?)",
                    arguments: [
                        accountId,
                        StorageConstants.MailboxRole.drafts,
                        StorageConstants.MailboxRole.scheduled,
                    ]
                )
                let excludedSet = Set(excludedMailboxIds)

                let rows = try Row.fetchAll(
                    db,
                    sql: """
                        SELECT id, messageIdHeader, keywordsJson, mailboxIdsJson
                        FROM emails
                        WHERE accountId = ?
                          AND threadId = ?
                          AND messageIdHeader IS NOT NULL
                          AND receivedAt <= ?
                          AND id != ?
                        ORDER BY receivedAt ASC, rowid ASC
                    """,
                    arguments: [accountId, parent.threadId, parent.receivedAt, parent.id]
                )

                var eligible: [String] = []
                for row in rows {
                    let keywordsJson: String = row["keywordsJson"]
                    let keywords = StorageJSON.parseKeywords(from: keywordsJson)
                    if keywords[EmailKeyword.draft] == true {
                        continue
                    }
                    let mbJson: String = row["mailboxIdsJson"]
                    let mbIds = StorageJSON.parseMailboxIDs(from: mbJson)
                    if !excludedSet.isEmpty && !mbIds.isDisjoint(with: excludedSet) {
                        continue
                    }
                    if let msgId: String = row["messageIdHeader"], !msgId.isEmpty {
                        eligible.append(msgId)
                    }
                }
                return eligible
            }) ?? []

            for raw in ancestorMsgIds {
                let norm = SyncRecordMapper.normalizeMessageID(raw)
                if !norm.isEmpty && norm != normalizedParent && seen.insert(norm).inserted {
                    refs.append(norm)
                }
            }
        }

        // Always append parent's Message-ID strictly LAST per RFC 5322.
        refs.append(normalizedParent)

        // Bound `References` length (keep root + last 19 entries including parent) so long threads stay RFC-friendly.
        let maxReferences = 20
        if refs.count > maxReferences {
            let root = refs[0]
            let tail = Array(refs.suffix(maxReferences - 1))
            refs = [root] + tail
        }

        return ComposeThreadingContext(inReplyTo: [normalizedParent], references: refs)
    }

    // MARK: - Identity Switching & Signature Swapping

    func selectIdentity(_ identity: IdentityRecord, environment: AppEnvironment) {
        // Tapping the current identity changes nothing, and must not bring back a removed Bcc.
        guard identity.id != selectedIdentity?.id || keptIdentity != nil else { return }
        if unavailableSender != nil {
            // It may be the lost identity's, not one chosen for this message, and isn't shown.
            draftReplyToJson = nil
        }
        use(identity, environment: environment)
        validationError = nil
        scheduleAutoSave(environment: environment)
    }

    private func use(_ identity: IdentityRecord, environment: AppEnvironment) {
        unavailableSender = nil
        isSenderGone = false
        keptIdentity = nil
        let previousSig = appliedSignature
        let previousRange = appliedSignatureRange
        selectedIdentityId = identity.id

        if ComposeHelpers.isWildcard(identity) {
            if !ComposeHelpers.isValidWildcardLocalPart(wildcardLocalPart) {
                wildcardLocalPart = defaultWildcardLocalPart(accountEmail: environment.accountEmail)
            }
        } else {
            wildcardLocalPart = ""
        }

        let newSig = identity.textSignature.trimmingCharacters(in: .whitespacesAndNewlines)
        let swapped = ComposeHelpers.swapSignature(
            in: bodyMarkdown,
            previousSignature: previousSig,
            previousRange: previousRange,
            newSignature: newSig.isEmpty ? nil : newSig
        )
        bodyMarkdown = swapped.text
        appliedSignature = newSig.isEmpty ? nil : newSig
        appliedSignatureRange = swapped.signatureRange
        let newSigHTML = Self.signatureHTML(for: identity)
        editorController.replaceSignature(newSigHTML)
        followsIdentityBcc = true
        applyIdentityBcc()
    }

    // MARK: - Identities That Come and Go

    /// Has the message sent from `address`: with the chosen identity, or if that is gone with another that
    /// sends as exactly that address. If there is none, the user has to choose. The text and recipients stay.
    /// - Parameter seen: The identity as it was shown, if it was.
    private func setSender(_ address: String, chosenId: String?, seen: IdentityRecord? = nil) {
        let chosen = identities.first { $0.id == chosenId && ComposeHelpers.matches($0, emailAddress: address) }
        guard let identity = chosen ?? ComposeHelpers.bestMatchingIdentity(
            in: identities, for: [EmailAddressValue(email: address)]
        )?.identity else {
            unavailableSender = address
            selectedIdentityId = chosenId
            keptIdentity = seen
            return
        }
        unavailableSender = nil
        isSenderGone = false
        selectedIdentityId = identity.id
        wildcardLocalPart = ComposeHelpers.isWildcard(identity) ? ComposeHelpers.localPart(of: address) : ""
        keptIdentity = nil
        if let seen, seen.id != identity.id {
            var kept = identity
            kept.name = seen.name
            kept.replyToJson = seen.replyToJson
            keptIdentity = kept
            // The Bcc stays as it is shown, too.
            followsIdentityBcc = false
        }
    }

    /// What the From row says, for the message to go out with just that.
    private func shownSender(accountId: String) -> IdentityRecord? {
        selectedIdentity ?? keptIdentity
            ?? unavailableSender.map { IdentityRecord(accountId: accountId, id: "", email: $0) }
    }

    /// Follows the stored identities while the message is open.
    func followIdentities(environment: AppEnvironment) async {
        guard isReady, let accountId = environment.accountId else { return }
        await follow(
            environment.database.reader, fetch: { try Self.readIdentities(accountId: accountId, in: $0) }
        ) { identities in
            identitiesChanged(to: identities, environment: environment)
        }
    }

    func identitiesChanged(to newIdentities: [IdentityRecord], environment: AppEnvironment) {
        guard isReady, !isClosed, newIdentities != identities else { return }
        // Nothing the user did.
        let wasDirty = isDirty
        defer { isDirty = wasDirty }

        let shown = selectedIdentity
        let address = effectiveFromEmail
        identities = newIdentities
        if let shown {
            // Still there, perhaps under a new name, which is then shown.
            if identities.contains(where: { $0.id == shown.id && $0.email == shown.email }) { return }
            setSender(address, chosenId: shown.id, seen: shown)
            isSenderGone = unavailableSender != nil
        } else if unavailableSender != nil {
            setSender(address, chosenId: selectedIdentityId, seen: keptIdentity)
        } else if let identity = resolveDefaultIdentity(accountEmail: environment.accountEmail) {
            // Opened before there were any.
            if case .editDraft = context.mode {
                selectedIdentityId = identity.id
                if ComposeHelpers.isWildcard(identity) {
                    wildcardLocalPart = defaultWildcardLocalPart(accountEmail: environment.accountEmail)
                }
            } else {
                use(identity, environment: environment)
            }
        }
    }

    /// Asks the server for the identities if the message has none to go out with: the sync may be behind.
    func checkSender(environment: AppEnvironment) async {
        guard isReady, !isClosed, selectedIdentity == nil, !environment.isOffline,
              let accountId = environment.accountId, let engine = environment.syncEngine,
              (try? await engine.refreshIdentities()) != nil,
              let current = try? await environment.database.reader.read({
                  try Self.readIdentities(accountId: accountId, in: $0)
              })
        else { return }
        identitiesChanged(to: current, environment: environment)
        isSenderGone = unavailableSender != nil
    }

    // MARK: - Recipient Token Operations & Autocomplete

    func recipients(for field: ComposeRecipientFieldKind) -> [EmailAddressValue] {
        switch field {
        case .to: toRecipients
        case .cc: ccRecipients
        case .bcc: bccRecipients
        }
    }

    func inputText(for field: ComposeRecipientFieldKind) -> String {
        switch field {
        case .to: toInputText
        case .cc: ccInputText
        case .bcc: bccInputText
        }
    }

    func setInputText(_ value: String, for field: ComposeRecipientFieldKind, environment: AppEnvironment) {
        // Quote-aware delimiter check: do not split `"Doe, John" <j@x.com>` on commas inside quotes/angles.
        if ComposeHelpers.hasUnquotedTrailingDelimiter(value) {
            let candidate = String(value.dropLast())
            setRawInputText("", for: field)
            for part in ComposeHelpers.splitAddressList(candidate) {
                if let parsed = ComposeHelpers.parseAddressInput(part) {
                    addRecipient(parsed, to: field, environment: environment)
                }
            }
            return
        }

        // If user typed space after a complete valid email address, commit as chip
        if value.hasSuffix(" ") {
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            if ComposeHelpers.isValidEmail(trimmed),
               let parsed = ComposeHelpers.parseAddressInput(trimmed) {
                setRawInputText("", for: field)
                addRecipient(parsed, to: field, environment: environment)
                return
            }
        }

        setRawInputText(value, for: field)
        validationError = nil
    }

    private func setRawInputText(_ value: String, for field: ComposeRecipientFieldKind) {
        switch field {
        case .to: toInputText = value
        case .cc: ccInputText = value
        case .bcc: bccInputText = value
        }
    }

    func commitInput(
        for field: ComposeRecipientFieldKind,
        environment: AppEnvironment,
        triggerAutoSave: Bool = true
    ) {
        let raw = inputText(for: field).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { return }

        // Quote-aware split so `"Doe, John" <j@x.com>, alice@example.com` parses cleanly.
        let parts = ComposeHelpers.splitAddressList(raw)

        setRawInputText("", for: field)
        for part in parts {
            if let parsed = ComposeHelpers.parseAddressInput(part) {
                addRecipient(parsed, to: field, environment: environment, triggerAutoSave: triggerAutoSave)
            }
        }
    }

    func commitAllPendingRecipientInputs(
        environment: AppEnvironment,
        triggerAutoSave: Bool = true
    ) {
        guard isReady else { return }
        for field in ComposeRecipientFieldKind.allCases {
            commitInput(for: field, environment: environment, triggerAutoSave: triggerAutoSave)
        }
    }

    func addRecipient(
        _ address: EmailAddressValue,
        to field: ComposeRecipientFieldKind,
        environment: AppEnvironment,
        triggerAutoSave: Bool = true
    ) {
        let trimmedEmail = address.email.trimmingCharacters(in: .whitespacesAndNewlines)
        let key = trimmedEmail.lowercased()
        guard !key.isEmpty else { return }
        let normalized = EmailAddressValue(name: address.name, email: trimmedEmail)

        switch field {
        case .to:
            if !toRecipients.contains(where: { $0.email.lowercased() == key }) {
                toRecipients.append(normalized)
            }
        case .cc:
            showCcBcc = true
            if !ccRecipients.contains(where: { $0.email.lowercased() == key }) {
                ccRecipients.append(normalized)
            }
        case .bcc:
            showCcBcc = true
            if !bccRecipients.contains(where: { $0.email.lowercased() == key }) {
                bccRecipients.append(normalized)
            }
            // Typed, so it stays whatever the identity.
            identityBccKeys.remove(key)
            removedBccKeys.remove(key)
        }
        if field != .bcc, followsIdentityBcc {
            applyIdentityBcc()
        }
        validationError = nil
        if triggerAutoSave {
            scheduleAutoSave(environment: environment)
        }
    }

    func removeRecipient(_ address: EmailAddressValue, from field: ComposeRecipientFieldKind, environment: AppEnvironment) {
        let key = address.email.lowercased()
        switch field {
        case .to:
            toRecipients.removeAll { $0.email.lowercased() == key }
        case .cc:
            ccRecipients.removeAll { $0.email.lowercased() == key }
        case .bcc:
            bccRecipients.removeAll { $0.email.lowercased() == key }
            identityBccKeys.remove(key)
            removedBccKeys.insert(key)
        }
        if field != .bcc, followsIdentityBcc {
            applyIdentityBcc()
        }
        validationError = nil
        scheduleAutoSave(environment: environment)
    }

    func selectSuggestion(
        _ suggestion: ComposeContactSuggestion,
        for field: ComposeRecipientFieldKind,
        environment: AppEnvironment
    ) {
        setRawInputText("", for: field)
        addRecipient(suggestion.asEmailAddressValue, to: field, environment: environment)
    }

    /// Instant offline prefix/substring autocomplete ranked by prefix match, interaction count, and recency.
    func autocompleteSuggestions(for field: ComposeRecipientFieldKind) -> [ComposeContactSuggestion] {
        let rawQuery = inputText(for: field).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !rawQuery.isEmpty else { return [] }

        let alreadyAdded = Set(recipients(for: field).map { $0.email.lowercased() })

        var scored: [(suggestion: ComposeContactSuggestion, isPrefix: Bool)] = []
        for candidate in contactIndex {
            guard !alreadyAdded.contains(candidate.normalizedEmail) else { continue }
            let lowerName = candidate.displayName.lowercased()
            let lowerEmail = candidate.normalizedEmail

            let nameWords = lowerName.split(whereSeparator: { $0.isWhitespace })
            let isPrefix = lowerEmail.hasPrefix(rawQuery)
                || lowerName.hasPrefix(rawQuery)
                || nameWords.contains(where: { $0.hasPrefix(rawQuery) })
            let isSubstring = isPrefix
                || lowerEmail.contains(rawQuery)
                || lowerName.contains(rawQuery)

            if isSubstring {
                scored.append((candidate, isPrefix))
            }
        }

        scored.sort { lhs, rhs in
            if lhs.isPrefix != rhs.isPrefix {
                return lhs.isPrefix
            }
            if lhs.suggestion.interactionCount != rhs.suggestion.interactionCount {
                return lhs.suggestion.interactionCount > rhs.suggestion.interactionCount
            }
            if lhs.suggestion.lastUsedAt != rhs.suggestion.lastUsedAt {
                return lhs.suggestion.lastUsedAt > rhs.suggestion.lastUsedAt
            }
            if lhs.suggestion.source != rhs.suggestion.source {
                return lhs.suggestion.source == .contactCard
            }
            return lhs.suggestion.primaryTitle.localizedCaseInsensitiveCompare(rhs.suggestion.primaryTitle) == .orderedAscending
        }

        return Array(scored.prefix(6).map(\.suggestion))
    }

    // MARK: - Attachments (Files & Photos)

    private var currentTotalAttachmentBytes: Int64 {
        attachments.reduce(into: Int64(0)) { total, item in
            total += item.byteCount
        }
    }

    func attachFiles(urls: [URL], environment: AppEnvironment) {
        guard isReady else { return }
        for url in urls {
            attach(
                filename: ComposeHelpers.sanitizeAttachmentFilename(
                    url.lastPathComponent.isEmpty ? "attachment" : url.lastPathComponent
                ),
                mimeType: UTType(filenameExtension: url.pathExtension)?.preferredMIMEType ?? "application/octet-stream",
                environment: environment
            ) { try $0(url, false) }
        }
    }

    func attachPhotoItems(_ items: [PhotosPickerItem], environment: AppEnvironment) {
        guard isReady else { return }
        for (index, pickerItem) in items.enumerated() {
            let contentType = pickerItem.supportedContentTypes.first ?? .jpeg
            let ext = contentType.preferredFilenameExtension ?? "jpg"
            attach(
                filename: "Photo-\(Int(Date().timeIntervalSince1970))-\(index + 1).\(ext)",
                mimeType: contentType.preferredMIMEType ?? "image/jpeg",
                environment: environment
            ) { importFile in
                guard let photo = try await pickerItem.loadTransferable(type: PickedPhoto.self) else {
                    throw ComposeAttachmentError.unreadablePhoto
                }
                defer { try? FileManager.default.removeItem(at: photo.url) }
                return try importFile(photo.url, true)
            }
        }
    }

    /// Copies a file into the draft's own storage, off the main actor, and uploads it from there. The
    /// draft names it once the copy is there; closing waits for that.
    /// - Parameter load: Finds the file and passes it on, saying whether it may be moved.
    private func attach(
        filename: String,
        mimeType: String,
        environment: AppEnvironment,
        load: @escaping @Sendable (_ importFile: @Sendable (URL, Bool) throws -> Int64) async throws -> Int64
    ) {
        let id = UUID()
        let file = id.uuidString
        attachments.append(ComposeAttachmentItem(
            id: id, filename: filename, mimeType: mimeType, byteCount: 0, state: .uploading(progress: 0.1)
        ))
        let store = environment.database.draftAttachments
        hold(file, in: store)

        // Before copying it in vain. What counts is checked below, when its size is certain.
        let checkSize = sizeCheck()
        copiesUnderWay.insert(id)
        Task { @MainActor in
            let result: Result<Int64, any Error> = await Task.detached(priority: .userInitiated) {
                do {
                    return .success(try await load { url, isTemporary in
                        let isAccessed = url.startAccessingSecurityScopedResource()
                        defer {
                            if isAccessed { url.stopAccessingSecurityScopedResource() }
                        }
                        try checkSize(Int64(try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0))
                        return try store.add(url, as: file, moving: isTemporary)
                    })
                } catch {
                    return .failure(error)
                }
            }.value
            copiesUnderWay.remove(id)
            defer { copiesChanged() }

            // Unless it was removed meanwhile, or the message closed without it.
            guard !isClosed, attachments.contains(where: { $0.id == id }) else {
                attachmentHold?.release(file)
                return
            }
            do {
                let size = try result.get()
                try sizeCheck()(size)
                updateAttachment(id: id) {
                    $0.byteCount = size
                    $0.localFile = file
                }
                scheduleAutoSave(environment: environment)
                startUpload(itemId: id, environment: environment)
            } catch {
                attachmentHold?.release(file)
                let message = ComposeAttachmentError.message(for: error)
                updateAttachment(id: id) { $0.state = .failed(message: message) }
                validationError = message
            }
        }
    }

    /// Whether a file of a size may be added to what is attached now.
    private func sizeCheck() -> @Sendable (Int64) throws -> Void {
        let (maxSingle, maxTotal) = (maxSizeUploadBytes, maxSizeAttachmentsPerEmailBytes)
        let existing = currentTotalAttachmentBytes
        return { size in
            if maxSingle > 0 && size > maxSingle {
                throw ComposeAttachmentError.fileTooLarge(limit: maxSingle)
            }
            if maxTotal > 0 && existing + size > maxTotal {
                throw ComposeAttachmentError.totalTooLarge(limit: maxTotal)
            }
        }
    }

    private func hold(_ file: String, in store: DraftAttachmentStore) {
        let hold = attachmentHold ?? store.makeHold()
        attachmentHold = hold
        hold.add(file)
    }

    func retryAttachment(_ item: ComposeAttachmentItem, environment: AppEnvironment) {
        if item.localFile != nil {
            startUpload(itemId: item.id, environment: environment)
        } else if case .failed(let message) = item.state {
            // Nothing to retry with: say why again.
            validationError = message
        }
    }

    func removeAttachment(_ item: ComposeAttachmentItem, environment: AppEnvironment) {
        guard !isClosed else { return }
        attachments.removeAll { $0.id == item.id }
        copiesChanged()
        // The file is kept until this closes, as a snapshot on its way may still name it.
        if let file = item.localFile, let engine = environment.syncEngine {
            Task { await engine.draftSync.cancelUpload(of: file) }
        }
        scheduleAutoSave(environment: environment)
    }

    /// Carries on with what a reopened draft had not finished uploading.
    private func resumeUploads(environment: AppEnvironment) {
        for item in attachments {
            guard let file = item.localFile, let value = item.asEmailAttachmentValue else { continue }
            hold(file, in: environment.database.draftAttachments)
            if value.awaitsRetry {
                updateAttachment(id: item.id) {
                    $0.state = .failed(message: ComposeAttachmentError.droppedByServer.message)
                }
            } else if !value.isUploaded {
                startUpload(itemId: item.id, environment: environment)
            }
        }
    }

    private func startUpload(itemId: UUID, environment: AppEnvironment) {
        guard !isClosed, let item = attachments.first(where: { $0.id == itemId }), let value = item.asEmailAttachmentValue
        else { return }
        guard let engine = environment.syncEngine else {
            updateAttachment(id: itemId) { $0.state = .failed(message: "Not connected") }
            return
        }
        updateAttachment(id: itemId) { $0.state = .uploading(progress: 0.55) }

        // The engine finishes the upload, and updates the stored draft, whether or not this is still open.
        Task { @MainActor [weak self] in
            do {
                let uploaded = try await engine.draftSync.uploadAttachment(value)
                guard let self, !self.isClosed else { return }
                self.updateAttachment(id: itemId) { $0.state = .uploaded(blobId: uploaded.blobId) }
            } catch {
                guard let self, !self.isClosed, self.attachments.contains(where: { $0.id == itemId }) else { return }
                var message = ComposeAttachmentError.message(for: error)
                if case SyncEngineError.attachedFileMissing = error {
                    message = ComposeAttachmentError.fileMissing(item.filename).message
                    self.validationError = message
                }
                self.updateAttachment(id: itemId) { $0.state = .failed(message: message) }
            }
        }
    }

    private func updateAttachment(id: UUID, mutate: (inout ComposeAttachmentItem) -> Void) {
        guard let idx = attachments.firstIndex(where: { $0.id == id }) else { return }
        mutate(&attachments[idx])
    }

    // MARK: - Local-First Draft Auto-Save

    func scheduleAutoSave(environment: AppEnvironment) {
        guard isReady, !isClosed else { return }
        // Closing an empty message asks nothing, so don't create a draft of one. A draft that already
        // exists is still saved when emptied.
        guard hasAnyContent || hasSavedDraftLocally || serverEmailId != nil,
              let accountId = environment.accountId,
              let engine = environment.syncEngine
        else { return }

        hasSavedDraftLocally = true
        draftSaveStatus = .saving

        // Single serialized debounced auto-save task with generation counter.
        // Defers building `LocalDraftRecord` until typing pauses and leaves HTML compilation
        // to `DraftSyncManager` off the main actor.
        autoSaveGeneration &+= 1
        let gen = autoSaveGeneration
        let isOffline = environment.isOffline

        autoSaveDebounceTask?.cancel()
        autoSaveDebounceTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(450))
            guard !Task.isCancelled,
                  let self,
                  !self.isClosed,
                  self.autoSaveGeneration == gen
            else { return }

            let draftRecord = self.makeLocalDraftRecord(accountId: accountId)
            await engine.draftSync.scheduleAutoSave(draftRecord)
        }

        statusBadgeResetTask?.cancel()
        statusBadgeResetTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(2100))
            guard !Task.isCancelled, let self, !self.isClosed else { return }
            if self.draftSaveStatus == .saving {
                self.draftSaveStatus = isOffline ? .offline : .savedLocal
            }
        }
    }

    enum Closing {
        /// Saves the message, once its files are copied, and has it uploaded.
        case save
        case discard
        /// Saves what the user changed, if there is something of it to keep.
        case leave
    }

    /// The one way out of an open message, other than sending it. Nothing is changed or saved after it, as
    /// the draft may be opened again; what is left to upload is the engine's to finish.
    /// - Returns: `false` if the message could not be saved, and stays open.
    @discardableResult
    func close(_ closing: Closing, environment: AppEnvironment) async -> Bool {
        guard !isClosed else { return true }
        guard isReady else {
            // Not what could be saved.
            guard closing != .save else { return false }
            // Overtakes whatever is still loading.
            loadAttempt += 1
            isClosed = true
            return true
        }
        if closing != .discard {
            commitAllPendingRecipientInputs(environment: environment, triggerAutoSave: false)
            await waitForCopies()
        }
        if closing == .save {
            await refreshFromEditorSnapshot()
        }
        // Closed another way during the wait.
        guard !isClosed else { return true }
        isClosed = true
        copiesChanged()
        statusBadgeResetTask?.cancel()
        // If it is past waiting, its snapshot is still older than the one saved here, and so ignored.
        autoSaveDebounceTask?.cancel()

        var isSaved = true
        if let accountId = environment.accountId, let engine = environment.syncEngine {
            let isStored = hasSavedDraftLocally || serverEmailId != nil
            switch closing {
            case .discard:
                await discard(engine: engine)
            case .save:
                isSaved = await save(accountId: accountId, engine: engine)
            case .leave where isDirty && (hasAnyContent || isStored):
                isSaved = await save(accountId: accountId, engine: engine)
            case .leave:
                break
            }
        }
        guard isSaved || closing == .leave else {
            isClosed = false
            draftSaveStatus = .idle
            validationError = "The draft could not be saved."
            return false
        }
        attachmentHold?.releaseAll()
        return true
    }

    /// Until each attached file is copied. Removing it, or closing the message another way, ends the wait.
    private func waitForCopies() async {
        await withTaskCancellationHandler {
            while !isClosed, !Task.isCancelled, attachments.contains(where: { copiesUnderWay.contains($0.id) }) {
                await withCheckedContinuation { copyWaiters.append($0) }
            }
        } onCancel: {
            Task { @MainActor in self.copiesChanged() }
        }
    }

    private func copiesChanged() {
        let waiters = copyWaiters
        copyWaiters = []
        waiters.forEach { $0.resume() }
    }

    private func save(accountId: String, engine: SyncEngine) async -> Bool {
        let record = makeLocalDraftRecord(accountId: accountId)
        let threading = threadingContext.inReplyTo.isEmpty ? nil : threadingContext
        do {
            _ = try await engine.draftSync.saveLocalDraft(record)
        } catch {
            return false
        }
        isDirty = false
        // What fails here is retried from the stored draft.
        Task { _ = try? await engine.draftSync.syncDraftNow(clientId: record.clientId, threading: threading) }
        return true
    }

    private func discard(engine: SyncEngine) async {
        await engine.draftSync.retireDraft(clientId: localDraftId)
        if hasSavedDraftLocally {
            try? await engine.draftSync.discardDraft(clientId: localDraftId)
        } else if let serverEmailId {
            // Server draft opened without a local_drafts row: delete permanently via outbox
            _ = try? await engine.outbox.deletePermanently(emailIds: [serverEmailId], from: .drafts)
        }
        isDirty = false
    }

    func makeLocalDraftRecord(accountId: String) -> LocalDraftRecord {
        let resolvedFrom: String? = {
            guard let identity = selectedIdentity else { return unavailableSender }
            // An alias that is still being typed isn't an address yet.
            if ComposeHelpers.isWildcard(identity), !ComposeHelpers.isValidWildcardLocalPart(wildcardLocalPart) {
                return nil
            }
            return effectiveFromEmail.trimmingCharacters(in: .whitespacesAndNewlines)
        }()

        let trimmedHTML = bodyHTMLInner.trimmingCharacters(in: .whitespacesAndNewlines)
        let fullHTMLDocument: String? = (isBodyEmpty && trimmedHTML.isEmpty)
            ? nil
            : Self.wrapFastmailHTMLDocument(bodyInnerHTML: bodyHTMLInner)

        var record = LocalDraftRecord(
            accountId: accountId,
            clientId: localDraftId,
            serverEmailId: serverEmailId,
            threadId: threadId,
            identityId: selectedIdentityId,
            inReplyToEmailId: inReplyToEmailId,
            subject: subject,
            toJson: StorageJSON.encode(toRecipients),
            ccJson: StorageJSON.encode(ccRecipients),
            bccJson: StorageJSON.encode(bccRecipients),
            bodyMarkdown: bodyMarkdown,
            bodyHtml: fullHTMLDocument,
            attachmentsJson: StorageJSON.encode(attachments.compactMap(\.asEmailAttachmentValue)),
            scheduledSendAt: nil,
            updatedAt: Date().timeIntervalSince1970,
            fromEmail: resolvedFrom,
            replyToJson: draftReplyToJson
        )
        record.revision = LocalDraftRecord.nextRevision()
        return record
    }

    // MARK: - Validation & Send (Undo Send HOLDFOR + Scheduled Send HOLDUNTIL)

    func validateForSend(environment: AppEnvironment) -> Bool {
        // Never trigger auto-save from inside `validateForSend`.
        commitAllPendingRecipientInputs(environment: environment, triggerAutoSave: false)

        let allRecipients = toRecipients + ccRecipients + bccRecipients
        // The identity's Bcc is not someone the user chose to write to.
        guard !(toRecipients + ccRecipients + typedBccRecipients).isEmpty else {
            validationError = "Add at least one recipient before sending."
            return false
        }

        let invalidRecipients = allRecipients.filter { !ComposeHelpers.isValidEmail($0.email) }
        if let firstInvalid = invalidRecipients.first {
            validationError = "Invalid email address: \(firstInvalid.email)"
            return false
        }

        if let unavailableSender {
            // Unless the server has said so, sending finds out: the stored identities may be behind.
            guard !isSenderGone else {
                validationError = SyncEngineError.senderUnavailable(unavailableSender).localizedDescription
                return false
            }
        } else {
            guard let identity = selectedIdentity else {
                validationError = "Your addresses haven't been loaded yet."
                return false
            }

            if ComposeHelpers.isWildcard(identity) {
                if !ComposeHelpers.isValidWildcardLocalPart(wildcardLocalPart) {
                    validationError = "Enter a valid alias name (letters, numbers, ., _, +, -) before @\(ComposeHelpers.wildcardDomain(identity) ?? "")."
                    return false
                }
            }

            let composedFrom = effectiveFromEmail.trimmingCharacters(in: .whitespacesAndNewlines)
            guard ComposeHelpers.isValidEmail(composedFrom),
                  ComposeHelpers.matches(identity, emailAddress: composedFrom)
            else {
                validationError = "Invalid sender address: \(composedFrom)"
                return false
            }
        }

        if hasUploadingAttachments {
            validationError = "Please wait for attachments to finish uploading."
            return false
        }

        if hasFailedAttachments {
            validationError = "Remove or retry failed attachments before sending."
            return false
        }

        validationError = nil
        return true
    }

    /// Sends with Undo Send (`HOLDFOR`), immediately dismissing Compose and showing the floating `UndoToastView`.
    func sendWithUndo(
        environment: AppEnvironment,
        router: AppRouter,
        dismiss: DismissAction
    ) {
        guard isReady, !isSending, !isClosed else {
            endSendPreparation()
            return
        }
        guard validateForSend(environment: environment) else {
            endSendPreparation()
            return
        }
        guard let accountId = environment.accountId,
              let engine = environment.syncEngine
        else {
            validationError = "Account not connected."
            endSendPreparation()
            return
        }

        isClosed = true
        isSending = true
        isPreparingSend = false
        autoSaveDebounceTask?.cancel()
        autoSaveDebounceTask = nil
        statusBadgeResetTask?.cancel()
        statusBadgeResetTask = nil

        let draftSnapshot = makeLocalDraftRecord(accountId: accountId)
        let fromOverride = effectiveFromEmail.trimmingCharacters(in: .whitespacesAndNewlines)
        let sender = shownSender(accountId: accountId)
        let threading = threadingContext.inReplyTo.isEmpty ? nil : threadingContext
        let isOffline = environment.isOffline
        let delay = environment.settings.undoSendDelaySeconds
        let bannerDuration = TimeInterval(max(3, delay - 2))
        let coordinator = SendUndoCoordinator()
        let bannerEnd = Date().addingTimeInterval(bannerDuration)
        let (windows, windowFound) = AsyncStream<Date>.makeStream()
        let undo = UndoableSend { windowFound.yield($0) }

        // Retire any pending draft auto-save/remote-sync timers BEFORE submitting so no stale
        // draft copy can be written or uploaded after Send.
        let outcome = environment.makeOutcomeHold(on: engine)
        let sendTask = Task<SendSubmissionResult, Error> {
            try await engine.submissionManager.send(
                draft: draftSnapshot,
                mode: .undoSend(holdForSeconds: delay),
                fromEmailOverride: fromOverride.isEmpty ? nil : fromOverride,
                sender: sender,
                threading: threading,
                isOffline: isOffline,
                undo: undo,
                hold: outcome
            )
        }

        // Dismiss Compose immediately for crisp, zero-lag UX
        dismiss()

        // Monitor send completion/failure coordinated with Undo so Compose never opens twice.
        // Whoever may still have to store the draft has the hold on its files: this, until the send has
        // stored it or its failure has, and Undo. It ends with the last of them.
        let hold = attachmentHold
        attachmentHold = nil
        Task { @MainActor in
            defer {
                // The task waiting for the window keeps the undo offer alive, and so the hold.
                windowFound.finish()
                withExtendedLifetime(hold) {}
            }
            do {
                // The local draft stays until the outbox has really sent it.
                _ = try await sendTask.value
            } catch {
                guard coordinator.markFailedIfActive() else { return }
                await Self.handleSendFailure(
                    error: error,
                    actionVerb: "send",
                    originalDraft: draftSnapshot,
                    outcome: outcome,
                    engine: engine,
                    environment: environment,
                    router: router,
                    coordinator: coordinator
                )
            }
        }

        let showBanner: @MainActor (TimeInterval) -> Void = { duration in
            router.showUndoBanner(
                message: isOffline ? "Queued to send..." : "Sending...",
                systemImage: "paperplane.fill",
                undoTitle: "Undo",
                duration: duration,
                onUndo: {
                    guard coordinator.beginUndo() else { return }
                    router.showUndoBanner(
                        message: "Canceling send...",
                        systemImage: "arrow.uturn.backward",
                        duration: 8.0
                    )
                    Task { @MainActor in
                        await Self.performUndoSend(
                            undo: undo,
                            originalDraft: draftSnapshot,
                            engine: engine,
                            environment: environment,
                            router: router,
                            coordinator: coordinator
                        )
                        withExtendedLifetime(hold) {}
                    }
                }
            )
        }
        // Display floating Undo Send countdown banner immediately
        showBanner(bannerDuration)

        // A server may hold mail for less than the user's setting: end the offer with the real window.
        Task { @MainActor in
            for await end in windows {
                if end < bannerEnd.addingTimeInterval(-1), coordinator.outcome == .active {
                    showBanner(max(0.1, end.timeIntervalSinceNow))
                }
                break
            }
        }
    }

    /// Sends as a Scheduled Send (`HOLDUNTIL`), dismissing Compose with a confirmation toast.
    func sendScheduled(
        at date: Date,
        environment: AppEnvironment,
        router: AppRouter,
        dismiss: DismissAction
    ) {
        guard isReady, !isSending, !isClosed else {
            endSendPreparation()
            return
        }
        guard validateForSend(environment: environment) else {
            endSendPreparation()
            return
        }
        guard let accountId = environment.accountId,
              let engine = environment.syncEngine
        else {
            validationError = "Account not connected."
            endSendPreparation()
            return
        }

        isClosed = true
        isSending = true
        isPreparingSend = false
        autoSaveDebounceTask?.cancel()
        autoSaveDebounceTask = nil
        statusBadgeResetTask?.cancel()
        statusBadgeResetTask = nil

        var draftSnapshot = makeLocalDraftRecord(accountId: accountId)
        draftSnapshot.scheduledSendAt = date.timeIntervalSince1970
        let capturedDraft = draftSnapshot
        let fromOverride = effectiveFromEmail.trimmingCharacters(in: .whitespacesAndNewlines)
        let sender = shownSender(accountId: accountId)
        let threading = threadingContext.inReplyTo.isEmpty ? nil : threadingContext
        let isOffline = environment.isOffline
        let coordinator = SendUndoCoordinator()
        let undo = UndoableSend()

        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        let formattedWhen = formatter.string(from: date)

        let outcome = environment.makeOutcomeHold(on: engine)
        let sendTask = Task<SendSubmissionResult, Error> {
            try await engine.submissionManager.send(
                draft: capturedDraft,
                mode: .scheduled(sendAt: date),
                fromEmailOverride: fromOverride.isEmpty ? nil : fromOverride,
                sender: sender,
                threading: threading,
                isOffline: isOffline,
                undo: undo,
                hold: outcome
            )
        }

        dismiss()

        let hold = attachmentHold
        attachmentHold = nil
        Task { @MainActor in
            defer { withExtendedLifetime(hold) {} }
            do {
                // The local draft stays until the outbox has really sent it.
                _ = try await sendTask.value
            } catch {
                guard coordinator.markFailedIfActive() else { return }
                await Self.handleSendFailure(
                    error: error,
                    actionVerb: "schedule",
                    originalDraft: capturedDraft,
                    outcome: outcome,
                    engine: engine,
                    environment: environment,
                    router: router,
                    coordinator: coordinator
                )
            }
        }

        router.showUndoBanner(
            message: "Scheduled for \(formattedWhen)",
            systemImage: "clock.badge.checkmark",
            undoTitle: "Undo",
            duration: 6.0,
            onUndo: {
                guard coordinator.beginUndo() else { return }
                router.showUndoBanner(
                    message: "Canceling scheduled send...",
                    systemImage: "arrow.uturn.backward",
                    duration: 8.0
                )
                Task { @MainActor in
                    await Self.performUndoSend(
                        undo: undo,
                        originalDraft: capturedDraft,
                        engine: engine,
                        environment: environment,
                        router: router,
                        coordinator: coordinator
                    )
                    withExtendedLifetime(hold) {}
                }
            }
        )
    }

    private static func friendlySendErrorMessage(for error: Error) -> String {
        let raw = error.localizedDescription
        if raw.localizedCaseInsensitiveContains("blobNotFound") {
            return "One or more attachments are no longer available on the server."
        }
        if case SyncEngineError.attachmentsNotUploaded = error {
            return "Not all attachments have been uploaded."
        }
        return raw
    }

    private static func handleSendFailure(
        error: Error,
        actionVerb: String,
        originalDraft: LocalDraftRecord,
        outcome: OutcomeHold,
        engine: SyncEngine,
        environment: AppEnvironment,
        router: AppRouter,
        coordinator: SendUndoCoordinator
    ) async {
        var restored = originalDraft
        restored.clientId = UUID().uuidString
        restored.scheduledSendAt = nil
        restored.updatedAt = Date().timeIntervalSince1970

        let friendlyError = friendlySendErrorMessage(for: error)
        do {
            let saved = try await engine.draftSync.saveLocalDraft(restored, replacing: originalDraft.clientId)
            await environment.tellOutcome(of: outcome) {
                router.showUndoBanner(
                    message: "Couldn't \(actionVerb): \(friendlyError)",
                    systemImage: "exclamationmark.triangle.fill",
                    undoTitle: "Edit Draft",
                    duration: 8.0,
                    onUndo: {
                        guard coordinator.claimComposePresentation() else { return }
                        router.presentCompose(
                            .editDraft(
                                localDraftId: saved.clientId,
                                serverEmailId: saved.serverEmailId,
                                threadId: saved.threadId
                            )
                        )
                    }
                )
            }
        } catch let saveError {
            // If it is recorded, the banner tells it, and offers the draft as it was sent.
            guard (try? await outcome.isAnythingUntold()) != true else { return }
            router.showUndoBanner(
                message: "Couldn't \(actionVerb) or restore draft: \(saveError.localizedDescription)",
                systemImage: "exclamationmark.triangle.fill",
                duration: 8.0
            )
        }
    }

    /// Undoes the send: shows *"Already sent"* if `.alreadySent`, or reopens
    /// `ComposeSheetView(.editDraft(...))` on the restored draft at most once.
    private static func performUndoSend(
        undo: UndoableSend,
        originalDraft: LocalDraftRecord,
        engine: SyncEngine,
        environment: AppEnvironment,
        router: AppRouter,
        coordinator: SendUndoCoordinator
    ) async {
        let outcome = environment.makeOutcomeHold(on: engine)
        do {
            // Doesn't wait for the send to finish: a stalled one must not use up the undo window.
            let cancelResult = try await engine.submissionManager.undoSend(undo, draft: originalDraft, hold: outcome)

            coordinator.markUndone()

            switch cancelResult {
            case .alreadySent, .noLongerScheduled:
                await environment.tellOutcome(of: outcome) {
                    router.showUndoBanner(
                        message: "Already sent",
                        systemImage: "checkmark.circle",
                        duration: 3.0
                    )
                }

            case .canceled, .canceledOffline:
                // The draft is back under its own ID, complete.
                await environment.tellOutcome(of: outcome) {
                    if coordinator.claimComposePresentation() {
                        router.presentCompose(
                            .editDraft(localDraftId: originalDraft.clientId, threadId: originalDraft.threadId)
                        )
                    }
                }

            case .unconfirmed:
                // The failure banner says so.
                break

            case .cancelPending:
                // The outbox finds out and reports which way it went; the draft comes back if it is canceled.
                router.showUndoBanner(
                    message: "Will cancel if it hasn't been sent yet",
                    systemImage: "hourglass",
                    duration: 4.0
                )
                _ = try? await engine.flushOutbox()
            }
        } catch {
            coordinator.markUndone()
            router.showUndoBanner(
                message: "Could not undo send: \(error.localizedDescription)",
                systemImage: "exclamationmark.circle",
                duration: 4.5
            )
        }
    }

    // MARK: - Private Formatting & Contact Indexing Helpers

    private nonisolated static func buildMergedContacts(
        accountId: String,
        in db: Database
    ) throws -> [ComposeContactSuggestion] {
        struct MutableEntry {
            var id: String
            var displayName: String
            var email: String
            var source: ComposeContactSource
            var interactionCount: Int
            var lastUsedAt: Double
        }

        var map: [String: MutableEntry] = [:]

        // 1. Read-only JMAP ContactCards from `contacts_cache`
        let cachedContacts = try ContactCacheRecord.fetchAll(
            db,
            sql: """
                SELECT * FROM contacts_cache
                WHERE accountId = ?
                ORDER BY frequency DESC, lastUsedAt DESC
            """,
            arguments: [accountId]
        )

        for contact in cachedContacts {
            let norm = contact.normalizedEmail.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard !norm.isEmpty else { continue }
            if var existing = map[norm] {
                if existing.displayName.isEmpty && !contact.displayName.isEmpty {
                    existing.displayName = contact.displayName
                }
                existing.interactionCount = max(existing.interactionCount, contact.frequency)
                existing.lastUsedAt = max(existing.lastUsedAt, contact.lastUsedAt ?? 0)
                map[norm] = existing
            } else {
                map[norm] = MutableEntry(
                    id: "cc:\(contact.id)",
                    displayName: contact.displayName,
                    email: contact.email,
                    source: .contactCard,
                    interactionCount: contact.frequency,
                    lastUsedAt: contact.lastUsedAt ?? 0
                )
            }
        }

        // 2. Merge cached email history participants from `emails` (bounded to recent 500 emails for instant load)
        let rows = try Row.fetchAll(
            db,
            sql: """
                SELECT fromJson, toJson, ccJson, receivedAt
                FROM emails
                WHERE accountId = ?
                ORDER BY receivedAt DESC
                LIMIT 500
            """,
            arguments: [accountId]
        )

        for row in rows {
            let receivedAt: Double = row["receivedAt"]
            let fromList = StorageJSON.parseAddresses(from: row["fromJson"])
            let toList = StorageJSON.parseAddresses(from: row["toJson"])
            let ccList = StorageJSON.parseAddresses(from: row["ccJson"])

            for addr in fromList + toList + ccList {
                let email = addr.email.trimmingCharacters(in: .whitespacesAndNewlines)
                let norm = email.lowercased()
                guard !norm.isEmpty, norm.contains("@") else { continue }
                let cleanName = addr.name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

                if var existing = map[norm] {
                    existing.interactionCount += 1
                    existing.lastUsedAt = max(existing.lastUsedAt, receivedAt)
                    if existing.displayName.isEmpty && !cleanName.isEmpty {
                        existing.displayName = cleanName
                    }
                    map[norm] = existing
                } else {
                    map[norm] = MutableEntry(
                        id: "hist:\(norm)",
                        displayName: cleanName,
                        email: email,
                        source: .emailHistory,
                        interactionCount: 1,
                        lastUsedAt: receivedAt
                    )
                }
            }
        }

        return map.values.map { entry in
            ComposeContactSuggestion(
                id: entry.id,
                displayName: entry.displayName,
                email: entry.email,
                normalizedEmail: entry.email.lowercased(),
                source: entry.source,
                interactionCount: entry.interactionCount,
                lastUsedAt: entry.lastUsedAt
            )
        }
    }

    private func deduplicateAddresses(_ addresses: [EmailAddressValue]) -> [EmailAddressValue] {
        var seen = Set<String>()
        var result: [EmailAddressValue] = []
        for addr in addresses {
            let trimmedEmail = addr.email.trimmingCharacters(in: .whitespacesAndNewlines)
            let key = trimmedEmail.lowercased()
            guard !key.isEmpty else { continue }
            if seen.insert(key).inserted {
                result.append(EmailAddressValue(name: addr.name, email: trimmedEmail))
            }
        }
        return result
    }

    private func prefixSubject(_ raw: String, with prefix: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        let lower = trimmed.lowercased()
        let lowerPrefix = prefix.lowercased()
        if lower.hasPrefix(lowerPrefix) {
            return trimmed
        }
        if lowerPrefix == "fwd:" && lower.hasPrefix("fw:") {
            return trimmed
        }
        return "\(prefix) \(trimmed)"
    }

    private func extractReadableBody(from email: EmailRecord) -> String {
        if let text = email.textBody?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty {
            return text
        }
        if let extracted = email.plainTextExtracted?.trimmingCharacters(in: .whitespacesAndNewlines), !extracted.isEmpty {
            return extracted
        }
        if let html = email.htmlBody, !html.isEmpty {
            let fallback = ComposeHelpers.plainTextFallback(from: html)
            if !fallback.isEmpty {
                return fallback
            }
        }
        return ""
    }

    private func formatQuotedReply(source: EmailRecord, bodyText: String) -> String {
        let date = Date(timeIntervalSince1970: source.sentAt ?? source.receivedAt)
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        let sender = source.parsedFrom.first.map { addr -> String in
            if let name = addr.name, !name.isEmpty {
                return "\(name) <\(addr.email)>"
            }
            return addr.email
        } ?? "Sender"

        let attribution = "On \(formatter.string(from: date)), \(sender) wrote:"
        let quotedLines = bodyText
            .replacingOccurrences(of: "\r\n", with: "\n")
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map { $0.isEmpty ? ">" : "> \($0)" }
            .joined(separator: "\n")

        return "\(attribution)\n\(quotedLines)"
    }

    private func formatForwardedBlock(source: EmailRecord, bodyText: String) -> String {
        let date = Date(timeIntervalSince1970: source.sentAt ?? source.receivedAt)
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .short

        func formatList(_ list: [EmailAddressValue]) -> String {
            list.map { addr in
                if let name = addr.name, !name.isEmpty {
                    return "\(name) <\(addr.email)>"
                }
                return addr.email
            }.joined(separator: ", ")
        }

        var lines: [String] = [
            "---------- Forwarded message ----------",
            "From: \(formatList(source.parsedFrom))",
            "Date: \(formatter.string(from: date))",
            "Subject: \(source.subject)",
            "To: \(formatList(source.parsedTo))",
        ]
        if !source.parsedCc.isEmpty {
            lines.append("Cc: \(formatList(source.parsedCc))")
        }
        lines.append("")
        lines.append(bodyText)
        return lines.joined(separator: "\n")
    }

    // MARK: - Clean Fastmail-Style HTML & Verbatim Quoting Helpers

    /// Wraps inner Squire HTML in a minimal, style-free HTML5 document matching Fastmail Web UI
    /// (zero inline styles on `<body>`, no `margin:0;padding:0`, no hardcoded font/color).
    static func wrapFastmailHTMLDocument(bodyInnerHTML: String) -> String {
        "<!DOCTYPE html><html><head><meta charset=\"utf-8\"><title></title></head><body>\(bodyInnerHTML)</body></html>"
    }

    /// Sanitizes third-party/draft HTML by stripping tracking pixels (`TrackerStripper`),
    /// sanitizing via `HTMLSanitizer(allowDirectRemoteImages: false)` (blocking scripts, event handlers,
    /// dangerous URLs, and remote image leaks), removing `<style>` blocks, optionally stripping nested
    /// `id="qt"` and unattached `cid:` `<img>` tags, and extracting the inner `<body>` contents so it
    /// nests cleanly inside Squire or `<blockquote type="cite" id="qt">`.
    static func sanitizeAndExtractBodyHTML(
        _ rawHTML: String,
        stripCIDImages: Bool = false,
        stripQuoteIds: Bool = false
    ) -> String {
        let trackerStripped = TrackerStripper().strip(rawHTML).html
        let sanitizer = HTMLSanitizer(proxyHost: nil, allowDirectRemoteImages: false)
        let sanitized = sanitizer.sanitize(trackerStripped)
        var cleaned = sanitized.replacingOccurrences(
            of: "<style\\b[^>]*>[\\s\\S]*?</style>",
            with: "",
            options: [.regularExpression, .caseInsensitive]
        )
        if stripQuoteIds {
            cleaned = cleaned.replacingOccurrences(
                of: #"\s+id\s*=\s*(?:"qt"|'qt'|qt\b)"#,
                with: "",
                options: [.regularExpression, .caseInsensitive]
            )
        }
        if stripCIDImages {
            cleaned = cleaned.replacingOccurrences(
                of: #"<img\b[^>]*\bsrc\s*=\s*(?:"cid:[^"]*"|'cid:[^']*'|cid:[^\s>]+)[^>]*>"#,
                with: "",
                options: [.regularExpression, .caseInsensitive]
            )
        }
        return extractInnerBodyHTML(from: cleaned)
    }

    private static func extractInnerBodyHTML(from html: String) -> String {
        // Extract contents between <body ...> and </body> if present.
        if let openRange = html.range(of: "<body[^>]*>", options: [.regularExpression, .caseInsensitive]) {
            let afterOpen = html[openRange.upperBound...]
            if let closeRange = afterOpen.range(of: "</body>", options: [.caseInsensitive, .backwards]) {
                return String(afterOpen[..<closeRange.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
            }
            return String(afterOpen).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return html.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func escapeHTML(_ text: String) -> String {
        text
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
    }

    /// Converts plain text into clean semantic `<div>` lines without any Markdown parsing.
    static func escapePlainTextToHTML(_ plainText: String) -> String {
        let normalized = plainText.replacingOccurrences(of: "\r\n", with: "\n")
        let lines = normalized.split(separator: "\n", omittingEmptySubsequences: false)
        return lines.map { line -> String in
            if line.isEmpty {
                return "<div><br></div>"
            }
            return "<div>\(escapeHTML(String(line)))</div>"
        }.joined()
    }

    static func signatureHTML(for identity: IdentityRecord?) -> String {
        guard let identity else { return "" }
        let rawHTML = identity.htmlSignature.trimmingCharacters(in: .whitespacesAndNewlines)
        if !rawHTML.isEmpty {
            let inner = sanitizeAndExtractBodyHTML(rawHTML)
            return inner.isEmpty ? "" : "<div data-fm-signature=\"true\">\(inner)</div>"
        }
        let rawText = identity.textSignature.trimmingCharacters(in: .whitespacesAndNewlines)
        if !rawText.isEmpty {
            return "<div data-fm-signature=\"true\">\(escapePlainTextToHTML(rawText))</div>"
        }
        return ""
    }

    /// Builds a Fastmail-compatible quoted reply block preserving the original email's sanitized HTML
    /// verbatim inside `<blockquote type="cite" id="qt">` (or HTML-escaped plain text for plain-text emails).
    static func formatQuotedReplyHTML(source: EmailRecord, plainBodyText: String) -> String {
        let date = Date(timeIntervalSince1970: source.sentAt ?? source.receivedAt)
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        let sender = source.parsedFrom.first.map { addr -> String in
            if let name = addr.name, !name.isEmpty {
                return "\(name) <\(addr.email)>"
            }
            return addr.email
        } ?? "Sender"

        let attribution = "On \(formatter.string(from: date)), \(sender) wrote:"
        let quotedInner: String
        if let rawHTML = source.htmlBody, !rawHTML.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            quotedInner = sanitizeAndExtractBodyHTML(rawHTML, stripCIDImages: true, stripQuoteIds: true)
        } else {
            quotedInner = escapePlainTextToHTML(plainBodyText)
        }
        return "<div>\(escapeHTML(attribution))</div><blockquote type=\"cite\" id=\"qt\">\(quotedInner)</blockquote>"
    }

    /// Builds a clean HTML forwarded message block preserving the original email's sanitized HTML verbatim.
    static func formatForwardedHTML(source: EmailRecord, plainBodyText: String) -> String {
        let date = Date(timeIntervalSince1970: source.sentAt ?? source.receivedAt)
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .short

        func formatList(_ list: [EmailAddressValue]) -> String {
            list.map { addr in
                if let name = addr.name, !name.isEmpty {
                    return "\(name) <\(addr.email)>"
                }
                return addr.email
            }.joined(separator: ", ")
        }

        var headerLines: [String] = [
            "---------- Forwarded message ----------",
            "From: \(formatList(source.parsedFrom))",
            "Date: \(formatter.string(from: date))",
            "Subject: \(source.subject)",
            "To: \(formatList(source.parsedTo))",
        ]
        if !source.parsedCc.isEmpty {
            headerLines.append("Cc: \(formatList(source.parsedCc))")
        }

        let headersHTML = headerLines.map { "<div>\(escapeHTML($0))</div>" }.joined()
        let forwardedInner: String
        if let rawHTML = source.htmlBody, !rawHTML.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            forwardedInner = sanitizeAndExtractBodyHTML(rawHTML, stripCIDImages: true, stripQuoteIds: true)
        } else {
            forwardedInner = escapePlainTextToHTML(plainBodyText)
        }
        return "\(headersHTML)<div><br></div><blockquote type=\"cite\" id=\"qt\">\(forwardedInner)</blockquote>"
    }
}

/// Shared `@MainActor` coordinator state preventing races between the send-failure monitor
/// and the Undo Send button so Compose is never presented twice and failure banners skip when undone.
@MainActor
private final class SendUndoCoordinator {
    enum Outcome {
        case active
        case undoing
        case undone
        case failed
    }

    private(set) var outcome: Outcome = .active
    private var didPresentCompose = false

    func beginUndo() -> Bool {
        guard outcome == .active else { return false }
        outcome = .undoing
        return true
    }

    func markUndone() {
        outcome = .undone
    }

    func markFailedIfActive() -> Bool {
        guard outcome == .active else { return false }
        outcome = .failed
        return true
    }

    func claimComposePresentation() -> Bool {
        guard !didPresentCompose else { return false }
        didPresentCompose = true
        return true
    }
}
