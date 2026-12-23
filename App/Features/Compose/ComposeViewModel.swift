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
    var selectedIdentityId: String?
    var wildcardLocalPart: String = ""
    private(set) var appliedSignature: String?
    private(set) var appliedSignatureRange: NSRange?

    // MARK: - Recipients & Autocomplete

    var toRecipients: [EmailAddressValue] = []
    var ccRecipients: [EmailAddressValue] = []
    var bccRecipients: [EmailAddressValue] = []

    var toInputText: String = ""
    var ccInputText: String = ""
    var bccInputText: String = ""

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
    var subject: String = ""
    var bodyMarkdown: String = ""
    var bodyHTMLInner: String = ""
    var isBodyEmpty: Bool = true

    // MARK: - Attachments

    var attachments: [ComposeAttachmentItem] = []

    // MARK: - Scheduling & Capabilities

    private(set) var maxDelayedSendSeconds: Int = 2_592_000 // Default 30 days until session checked
    private(set) var supportsDelayedSend: Bool = true
    private(set) var maxSizeUploadBytes: Int64 = 50_000_000
    private(set) var maxSizeAttachmentsPerEmailBytes: Int64 = 50_000_000

    // MARK: - Status & Lifecycle

    /// Only a `ready` message can be typed in, sent, scheduled or saved.
    private(set) var phase: ComposePhase = .loading
    var isReady: Bool { phase == .ready }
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
    private var isClosed: Bool = false
    private var autoSaveDebounceTask: Task<Void, Never>?
    private var autoSaveGeneration: UInt64 = 0
    private var statusBadgeResetTask: Task<Void, Never>?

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
        if let selectedIdentityId,
           let found = identities.first(where: { $0.id == selectedIdentityId }) {
            return found
        }
        return identities.first
    }

    var isSelectedIdentityWildcard: Bool {
        selectedIdentity.map(ComposeHelpers.isWildcard) ?? false
    }

    var selectedWildcardDomain: String? {
        selectedIdentity.flatMap(ComposeHelpers.wildcardDomain)
    }

    var effectiveFromEmail: String {
        guard let identity = selectedIdentity else {
            return ""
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
            let didChange = snapshot.html != bodyHTMLInner || snapshot.plainText != bodyMarkdown
            bodyHTMLInner = snapshot.html
            isBodyEmpty = snapshot.isEmpty
            bodyMarkdown = snapshot.plainText
            editorController.recordKnownHTML(snapshot.html)
            if didChange && !isClosed {
                isDirty = true
            }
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

        markDirtyAndScheduleAutoSave(environment: environment)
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

    /// Loads what is missing once back online, and says so once offline.
    func connectionChanged(environment: AppEnvironment) async {
        switch phase {
        case .ready, .missing(.notFound):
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
        guard !isReady else { return }
        loadAttempt += 1
        let attempt = loadAttempt
        phase = .loading
        reconnectedWhileLoading = false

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
        }
    }

    private func readAccount(_ accountId: String, environment: AppEnvironment) async -> Account {
        var account = (try? await environment.database.reader.read { db in
            var account = Account()
            account.identities = try IdentityRecord.fetchAll(
                db,
                sql: "SELECT * FROM identities WHERE accountId = ? ORDER BY mayDelete ASC, id ASC",
                arguments: [accountId]
            )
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
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
        )
        let isInSentMailbox = sentMailboxId.map { source.parsedMailboxIds.contains($0) } ?? false
        let fromMatchesExactOwn = !source.parsedFrom.isEmpty && source.parsedFrom.allSatisfy {
            exactOwnEmails.contains($0.email.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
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
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
                .filter { !$0.isEmpty && !$0.hasPrefix("*@") }
        )
        func isSelfAddress(_ addr: EmailAddressValue) -> Bool {
            let lower = addr.email.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            return ownEmails.contains(lower)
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
        if let id = draft.identityId, identities.contains(where: { $0.id == id }) {
            selectedIdentityId = id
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
        let storedAtts = StorageJSON.decode([EmailAttachmentValue].self, from: draft.attachmentsJson) ?? []
        attachments = storedAtts.map { att in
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

        if let match = ComposeHelpers.bestMatchingIdentity(in: identities, for: draftEmail.parsedFrom) {
            selectedIdentityId = match.identity.id
            if ComposeHelpers.isWildcard(match.identity) {
                let local = ComposeHelpers.localPart(of: match.matchedEmail)
                wildcardLocalPart = ComposeHelpers.isValidWildcardLocalPart(local)
                    ? local
                    : defaultWildcardLocalPart(accountEmail: environment.accountEmail)
            } else {
                wildcardLocalPart = ""
            }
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
        guard identity.id != selectedIdentity?.id else { return }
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
        validationError = nil
        markDirtyAndScheduleAutoSave(environment: environment)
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
            markDirtyAndScheduleAutoSave(environment: environment)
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
        markDirtyAndScheduleAutoSave(environment: environment)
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
            if !item.state.isFailed {
                total += item.byteCount
            }
        }
    }

    func attachFiles(urls: [URL], environment: AppEnvironment) {
        guard isReady else { return }
        let maxSingle = maxSizeUploadBytes
        let maxTotal = maxSizeAttachmentsPerEmailBytes

        for url in urls {
            let filename = ComposeHelpers.sanitizeAttachmentFilename(
                url.lastPathComponent.isEmpty ? "attachment" : url.lastPathComponent
            )
            let mimeType = UTType(filenameExtension: url.pathExtension)?.preferredMIMEType ?? "application/octet-stream"

            let placeholder = ComposeAttachmentItem(
                filename: filename,
                mimeType: mimeType,
                byteCount: 0,
                state: .uploading(progress: 0.08)
            )
            let itemId = placeholder.id
            attachments.append(placeholder)

            Task { @MainActor [weak self] in
                guard let self else { return }
                let existingBytes = self.currentTotalAttachmentBytes

                // Inspect file size and copy to a private temporary file strictly OFF the main actor,
                // so large files never block UI or hit Jetsam via `Data(contentsOf:)`.
                let preparationResult: Result<(tempURL: URL, byteCount: Int64), Error> = await Task.detached(
                    priority: .userInitiated
                ) {
                    let accessed = url.startAccessingSecurityScopedResource()
                    defer {
                        if accessed { url.stopAccessingSecurityScopedResource() }
                    }
                    do {
                        let resourceValues = try url.resourceValues(forKeys: [.fileSizeKey])
                        let byteCount = Int64(resourceValues.fileSize ?? 0)
                        if maxSingle > 0 && byteCount > maxSingle {
                            let limitText = ByteCountFormatter.string(fromByteCount: maxSingle, countStyle: .file)
                            throw NSError(
                                domain: "FastermailCompose",
                                code: 413,
                                userInfo: [NSLocalizedDescriptionKey: "File exceeds the \(limitText) upload limit."]
                            )
                        }
                        if maxTotal > 0 && (existingBytes + byteCount) > maxTotal {
                            let limitText = ByteCountFormatter.string(fromByteCount: maxTotal, countStyle: .file)
                            throw NSError(
                                domain: "FastermailCompose",
                                code: 413,
                                userInfo: [NSLocalizedDescriptionKey: "Total attachments exceed the \(limitText) limit."]
                            )
                        }

                        let tempDir = FileManager.default.temporaryDirectory
                            .appendingPathComponent("fastermail-compose-uploads", isDirectory: true)
                        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
                        let tempURL = tempDir.appendingPathComponent("\(UUID().uuidString)-\(filename)")
                        if FileManager.default.fileExists(atPath: tempURL.path) {
                            try FileManager.default.removeItem(at: tempURL)
                        }
                        try FileManager.default.copyItem(at: url, to: tempURL)

                        let finalSize: Int64
                        if byteCount > 0 {
                            finalSize = byteCount
                        } else {
                            let attrs = try FileManager.default.attributesOfItem(atPath: tempURL.path)
                            finalSize = (attrs[.size] as? NSNumber)?.int64Value ?? 0
                        }
                        if maxSingle > 0 && finalSize > maxSingle {
                            try? FileManager.default.removeItem(at: tempURL)
                            let limitText = ByteCountFormatter.string(fromByteCount: maxSingle, countStyle: .file)
                            throw NSError(
                                domain: "FastermailCompose",
                                code: 413,
                                userInfo: [NSLocalizedDescriptionKey: "File exceeds the \(limitText) upload limit."]
                            )
                        }
                        if maxTotal > 0 && (existingBytes + finalSize) > maxTotal {
                            try? FileManager.default.removeItem(at: tempURL)
                            let limitText = ByteCountFormatter.string(fromByteCount: maxTotal, countStyle: .file)
                            throw NSError(
                                domain: "FastermailCompose",
                                code: 413,
                                userInfo: [NSLocalizedDescriptionKey: "Total attachments exceed the \(limitText) limit."]
                            )
                        }
                        return .success((tempURL, finalSize))
                    } catch {
                        return .failure(error)
                    }
                }.value

                guard !self.isClosed else {
                    if case .success(let prepared) = preparationResult {
                        try? FileManager.default.removeItem(at: prepared.tempURL)
                    }
                    return
                }

                switch preparationResult {
                case .success(let prepared):
                    self.updateAttachment(id: itemId) { item in
                        item = ComposeAttachmentItem(
                            id: item.id,
                            filename: item.filename,
                            mimeType: item.mimeType,
                            byteCount: prepared.byteCount,
                            state: .uploading(progress: 0.25),
                            pendingFileURL: prepared.tempURL,
                            cid: item.cid,
                            disposition: item.disposition
                        )
                    }
                    self.markDirtyAndScheduleAutoSave(environment: environment)
                    self.startFileUpload(
                        itemId: itemId,
                        fileURL: prepared.tempURL,
                        filename: filename,
                        mimeType: mimeType,
                        environment: environment
                    )

                case .failure(let error):
                    self.updateAttachment(id: itemId) { item in
                        item.state = .failed(message: error.localizedDescription)
                    }
                    self.validationError = error.localizedDescription
                }
            }
        }
    }

    func attachPhotoItems(_ items: [PhotosPickerItem], environment: AppEnvironment) {
        guard isReady else { return }
        let maxSingle = maxSizeUploadBytes
        let maxTotal = maxSizeAttachmentsPerEmailBytes

        for (index, pickerItem) in items.enumerated() {
            let contentType = pickerItem.supportedContentTypes.first ?? .jpeg
            let ext = contentType.preferredFilenameExtension ?? "jpg"
            let mimeType = contentType.preferredMIMEType ?? "image/jpeg"
            let filename = "Photo-\(Int(Date().timeIntervalSince1970))-\(index + 1).\(ext)"

            let placeholder = ComposeAttachmentItem(
                filename: filename,
                mimeType: mimeType,
                byteCount: 0,
                state: .uploading(progress: 0.1)
            )
            let itemId = placeholder.id
            attachments.append(placeholder)

            Task { @MainActor [weak self] in
                guard let self else { return }
                do {
                    guard let data = try await pickerItem.loadTransferable(type: Data.self) else {
                        self.updateAttachment(id: itemId) { item in
                            item.state = .failed(message: "Could not read photo")
                        }
                        return
                    }
                    let byteCount = Int64(data.count)
                    if maxSingle > 0 && byteCount > maxSingle {
                        let limitText = ByteCountFormatter.string(fromByteCount: maxSingle, countStyle: .file)
                        let msg = "Photo exceeds the \(limitText) upload limit."
                        self.updateAttachment(id: itemId) { $0.state = .failed(message: msg) }
                        self.validationError = msg
                        return
                    }
                    if maxTotal > 0 && (self.currentTotalAttachmentBytes + byteCount) > maxTotal {
                        let limitText = ByteCountFormatter.string(fromByteCount: maxTotal, countStyle: .file)
                        let msg = "Total attachments exceed the \(limitText) limit."
                        self.updateAttachment(id: itemId) { $0.state = .failed(message: msg) }
                        self.validationError = msg
                        return
                    }
                    guard !self.isClosed else { return }
                    self.updateAttachment(id: itemId) { item in
                        item = ComposeAttachmentItem(
                            id: item.id,
                            filename: item.filename,
                            mimeType: item.mimeType,
                            byteCount: byteCount,
                            state: .uploading(progress: 0.35),
                            pendingData: data,
                            cid: item.cid,
                            disposition: item.disposition
                        )
                    }
                    self.startUpload(
                        itemId: itemId,
                        data: data,
                        filename: filename,
                        mimeType: mimeType,
                        environment: environment
                    )
                } catch {
                    self.updateAttachment(id: itemId) { item in
                        item.state = .failed(message: error.localizedDescription)
                    }
                }
            }
        }
    }

    func retryAttachment(_ item: ComposeAttachmentItem, environment: AppEnvironment) {
        if let fileURL = item.pendingFileURL {
            updateAttachment(id: item.id) { current in
                current.state = .uploading(progress: 0.2)
            }
            startFileUpload(
                itemId: item.id,
                fileURL: fileURL,
                filename: item.filename,
                mimeType: item.mimeType,
                environment: environment
            )
            return
        }
        guard let data = item.pendingData else { return }
        updateAttachment(id: item.id) { current in
            current.state = .uploading(progress: 0.2)
        }
        startUpload(
            itemId: item.id,
            data: data,
            filename: item.filename,
            mimeType: item.mimeType,
            environment: environment
        )
    }

    func removeAttachment(_ item: ComposeAttachmentItem, environment: AppEnvironment) {
        if let tempURL = item.pendingFileURL {
            try? FileManager.default.removeItem(at: tempURL)
        }
        attachments.removeAll { $0.id == item.id }
        markDirtyAndScheduleAutoSave(environment: environment)
    }

    private func cleanupPendingTempFiles() {
        for item in attachments {
            if let tempURL = item.pendingFileURL {
                try? FileManager.default.removeItem(at: tempURL)
            }
        }
    }

    private func startFileUpload(
        itemId: UUID,
        fileURL: URL,
        filename: String,
        mimeType: String,
        environment: AppEnvironment
    ) {
        guard let engine = environment.syncEngine else {
            updateAttachment(id: itemId) { item in
                item.state = .failed(message: "Not connected")
            }
            return
        }

        Task { @MainActor [weak self] in
            guard let self else { return }
            self.updateAttachment(id: itemId) { item in
                item.state = .uploading(progress: 0.55)
            }
            do {
                let uploaded = try await engine.draftSync.uploadAttachment(
                    fileURL: fileURL,
                    filename: filename,
                    contentType: mimeType
                )
                try? FileManager.default.removeItem(at: fileURL)
                guard !self.isClosed else { return }
                self.updateAttachment(id: itemId) { item in
                    item.state = .uploaded(blobId: uploaded.blobId)
                    item.pendingFileURL = nil
                }
                self.markDirtyAndScheduleAutoSave(environment: environment)
            } catch {
                guard !self.isClosed else {
                    try? FileManager.default.removeItem(at: fileURL)
                    return
                }
                self.updateAttachment(id: itemId) { item in
                    item.state = .failed(message: error.localizedDescription)
                }
            }
        }
    }

    private func startUpload(
        itemId: UUID,
        data: Data,
        filename: String,
        mimeType: String,
        environment: AppEnvironment
    ) {
        guard let engine = environment.syncEngine else {
            updateAttachment(id: itemId) { item in
                item.state = .failed(message: "Not connected")
            }
            return
        }

        Task { @MainActor [weak self] in
            guard let self else { return }
            self.updateAttachment(id: itemId) { item in
                item.state = .uploading(progress: 0.55)
            }
            do {
                let uploaded = try await engine.draftSync.uploadAttachment(
                    data: data,
                    filename: filename,
                    contentType: mimeType
                )
                guard !self.isClosed else { return }
                self.updateAttachment(id: itemId) { item in
                    item.state = .uploaded(blobId: uploaded.blobId)
                    item.pendingData = nil
                }
                self.markDirtyAndScheduleAutoSave(environment: environment)
            } catch {
                guard !self.isClosed else { return }
                self.updateAttachment(id: itemId) { item in
                    item.state = .failed(message: error.localizedDescription)
                }
            }
        }
    }

    private func updateAttachment(id: UUID, mutate: (inout ComposeAttachmentItem) -> Void) {
        guard let idx = attachments.firstIndex(where: { $0.id == id }) else { return }
        mutate(&attachments[idx])
    }

    // MARK: - Local-First Draft Auto-Save

    func markDirtyAndScheduleAutoSave(environment: AppEnvironment) {
        guard isReady, !isClosed else { return }
        isDirty = true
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

    func saveDraftAndSyncNow(environment: AppEnvironment) async {
        guard isReady else { return }
        commitAllPendingRecipientInputs(environment: environment, triggerAutoSave: false)
        await refreshFromEditorSnapshot()
        autoSaveDebounceTask?.cancel()
        autoSaveDebounceTask = nil
        guard let accountId = environment.accountId,
              let engine = environment.syncEngine
        else { return }

        let record = makeLocalDraftRecord(accountId: accountId)
        let threading = threadingContext
        draftSaveStatus = .saving
        do {
            _ = try await engine.draftSync.saveLocalDraft(record)
            let syncedId = try await engine.draftSync.syncDraftNow(
                clientId: record.clientId,
                threading: threading.inReplyTo.isEmpty ? nil : threading
            )
            if let syncedId {
                serverEmailId = syncedId
                draftSaveStatus = .syncedRemote
            } else {
                draftSaveStatus = .offline
            }
            isDirty = false
        } catch {
            draftSaveStatus = environment.isOffline ? .offline : .savedLocal
        }
    }

    func discardDraft(environment: AppEnvironment) async {
        guard isReady else { return }
        isClosed = true
        autoSaveDebounceTask?.cancel()
        autoSaveDebounceTask = nil
        statusBadgeResetTask?.cancel()
        statusBadgeResetTask = nil
        cleanupPendingTempFiles()
        guard let engine = environment.syncEngine else { return }

        await engine.draftSync.retireDraft(clientId: localDraftId)
        if hasSavedDraftLocally || serverEmailId != nil {
            if !hasSavedDraftLocally, let serverEmailId {
                // Server draft opened without a local_drafts row: delete permanently via outbox
                _ = try? await engine.outbox.deletePermanently(emailIds: [serverEmailId], from: .drafts)
            } else {
                try? await engine.draftSync.discardDraft(clientId: localDraftId)
            }
        }
        isDirty = false
    }

    func makeLocalDraftRecord(accountId: String) -> LocalDraftRecord {
        let readyAttachments = attachments.compactMap(\.asEmailAttachmentValue)
        let resolvedFrom: String? = {
            guard let identity = selectedIdentity else { return nil }
            let candidate = effectiveFromEmail.trimmingCharacters(in: .whitespacesAndNewlines)
            guard ComposeHelpers.isValidEmail(candidate),
                  ComposeHelpers.matches(identity, emailAddress: candidate)
            else { return nil }
            return candidate
        }()

        let trimmedHTML = bodyHTMLInner.trimmingCharacters(in: .whitespacesAndNewlines)
        let fullHTMLDocument: String? = (isBodyEmpty && trimmedHTML.isEmpty)
            ? nil
            : Self.wrapFastmailHTMLDocument(bodyInnerHTML: bodyHTMLInner)

        return LocalDraftRecord(
            accountId: accountId,
            clientId: localDraftId,
            serverEmailId: serverEmailId,
            threadId: threadId,
            identityId: selectedIdentity?.id,
            inReplyToEmailId: inReplyToEmailId,
            subject: subject,
            toJson: StorageJSON.encode(toRecipients),
            ccJson: StorageJSON.encode(ccRecipients),
            bccJson: StorageJSON.encode(bccRecipients),
            bodyMarkdown: bodyMarkdown,
            bodyHtml: fullHTMLDocument,
            attachmentsJson: StorageJSON.encode(readyAttachments),
            scheduledSendAt: nil,
            updatedAt: Date().timeIntervalSince1970,
            fromEmail: resolvedFrom,
            replyToJson: draftReplyToJson
        )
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

        guard let identity = selectedIdentity else {
            validationError = "Select a sender identity before sending."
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
        cleanupPendingTempFiles()

        let draftSnapshot = makeLocalDraftRecord(accountId: accountId)
        let fromOverride = effectiveFromEmail.trimmingCharacters(in: .whitespacesAndNewlines)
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
        let sendTask = Task<SendSubmissionResult, Error> {
            try await engine.submissionManager.send(
                draft: draftSnapshot,
                mode: .undoSend(holdForSeconds: delay),
                fromEmailOverride: fromOverride.isEmpty ? nil : fromOverride,
                threading: threading,
                isOffline: isOffline,
                undo: undo
            )
        }

        // Dismiss Compose immediately for crisp, zero-lag UX
        dismiss()

        // Monitor send completion/failure coordinated with Undo so Compose never opens twice.
        Task { @MainActor in
            do {
                // The local draft stays until the outbox has really sent it.
                _ = try await sendTask.value
            } catch {
                guard coordinator.markFailedIfActive() else { return }
                await Self.handleSendFailure(
                    error: error,
                    actionVerb: "send",
                    originalDraft: draftSnapshot,
                    engine: engine,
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
                            router: router,
                            coordinator: coordinator
                        )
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
        cleanupPendingTempFiles()

        var draftSnapshot = makeLocalDraftRecord(accountId: accountId)
        draftSnapshot.scheduledSendAt = date.timeIntervalSince1970
        let capturedDraft = draftSnapshot
        let fromOverride = effectiveFromEmail.trimmingCharacters(in: .whitespacesAndNewlines)
        let threading = threadingContext.inReplyTo.isEmpty ? nil : threadingContext
        let isOffline = environment.isOffline
        let coordinator = SendUndoCoordinator()
        let undo = UndoableSend()

        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        let formattedWhen = formatter.string(from: date)

        let sendTask = Task<SendSubmissionResult, Error> {
            try await engine.submissionManager.send(
                draft: capturedDraft,
                mode: .scheduled(sendAt: date),
                fromEmailOverride: fromOverride.isEmpty ? nil : fromOverride,
                threading: threading,
                isOffline: isOffline,
                undo: undo
            )
        }

        dismiss()

        Task { @MainActor in
            do {
                // The local draft stays until the outbox has really sent it.
                _ = try await sendTask.value
            } catch {
                guard coordinator.markFailedIfActive() else { return }
                await Self.handleSendFailure(
                    error: error,
                    actionVerb: "schedule",
                    originalDraft: capturedDraft,
                    engine: engine,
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
                        router: router,
                        coordinator: coordinator
                    )
                }
            }
        )
    }

    private static func friendlySendErrorMessage(for error: Error) -> String {
        let raw = error.localizedDescription
        if raw.localizedCaseInsensitiveContains("blobNotFound") {
            return "One or more forwarded attachments are no longer available on the server."
        }
        return raw
    }

    private static func handleSendFailure(
        error: Error,
        actionVerb: String,
        originalDraft: LocalDraftRecord,
        engine: SyncEngine,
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
        } catch let saveError {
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
        router: AppRouter,
        coordinator: SendUndoCoordinator
    ) async {
        do {
            // Doesn't wait for the send to finish: a stalled one must not use up the undo window.
            let cancelResult = try await engine.submissionManager.undoSend(undo, draft: originalDraft)

            coordinator.markUndone()

            switch cancelResult {
            case .alreadySent, .noLongerScheduled:
                router.showUndoBanner(
                    message: "Already sent",
                    systemImage: "checkmark.circle",
                    duration: 3.0
                )

            case .canceled, .canceledOffline:
                // The draft is back under its own ID, complete.
                if coordinator.claimComposePresentation() {
                    router.presentCompose(
                        .editDraft(localDraftId: originalDraft.clientId, threadId: originalDraft.threadId)
                    )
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
