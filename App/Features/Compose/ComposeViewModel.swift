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

    private(set) var isLoaded: Bool = false
    private(set) var isDirty: Bool = false
    private(set) var isSending: Bool = false
    private(set) var isPreparingSend: Bool = false
    private(set) var draftSaveStatus: DraftSaveStatus = .idle
    var validationError: String?

    private var hasSavedDraftLocally: Bool = false
    private var suppressDirtyTracking: Bool = true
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
            || !bccRecipients.isEmpty
            || !toInputText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || !ccInputText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || !bccInputText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || !subject.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || !bodyWithoutSignatureIsEmpty
            || !attachments.isEmpty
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
        bodyHTMLInner = snapshot.html
        isBodyEmpty = snapshot.isEmpty
        updateBodyMarkdown(snapshot.plainText, environment: environment)
    }

    func refreshFromEditorSnapshot() async {
        if let snapshot = await editorController.captureSnapshot() {
            let didChange = snapshot.html != bodyHTMLInner || snapshot.plainText != bodyMarkdown
            bodyHTMLInner = snapshot.html
            isBodyEmpty = snapshot.isEmpty
            bodyMarkdown = snapshot.plainText
            editorController.recordKnownHTML(snapshot.html)
            if didChange && !suppressDirtyTracking && !isClosed {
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
        !isSending && !isPreparingSend && !isClosed && !hasUploadingAttachments
    }

    /// Synchronously claims the send/schedule critical section BEFORE awaiting `refreshFromEditorSnapshot()`
    /// so rapid double-taps cannot spawn concurrent sends.
    func beginSendPreparation() -> Bool {
        guard !isSending, !isPreparingSend, !isClosed else { return false }
        isPreparingSend = true
        return true
    }

    func endSendPreparation() {
        isPreparingSend = false
    }

    // MARK: - Initial Load

    func loadInitialData(environment: AppEnvironment) async {
        guard !isLoaded else { return }
        suppressDirtyTracking = true
        defer {
            suppressDirtyTracking = false
            isLoaded = true
        }

        guard let accountId = environment.accountId else {
            applyFallbackContextOnly()
            return
        }

        // Load identities, account limits, and offline autocomplete index in one fast read transaction.
        let snapshot = try? await environment.database.reader.read {
            db -> (
                identities: [IdentityRecord],
                maxDelayedSend: Int?,
                maxSizeUpload: Int64?,
                maxSizeAttachments: Int64?,
                contacts: [ComposeContactSuggestion]
            ) in
            let ids = try IdentityRecord.fetchAll(
                db,
                sql: "SELECT * FROM identities WHERE accountId = ? ORDER BY mayDelete ASC, id ASC",
                arguments: [accountId]
            )

            var dbMaxDelayed: Int?
            var dbMaxUpload: Int64?
            var dbMaxAttach: Int64?
            if let limitsJson = try String.fetchOne(
                db,
                sql: "SELECT limitsJson FROM accounts WHERE accountId = ?",
                arguments: [accountId]
            ),
               let limits = StorageJSON.decode([String: Int64].self, from: limitsJson) {
                if let val = limits["maxDelayedSend"] {
                    dbMaxDelayed = Int(val)
                }
                if let val = limits["maxSizeUpload"], val > 0 {
                    dbMaxUpload = val
                }
                if let val = limits["maxSizeAttachmentsPerEmail"], val > 0 {
                    dbMaxAttach = val
                }
            }

            let mergedContacts = try Self.buildMergedContacts(accountId: accountId, in: db)
            return (ids, dbMaxDelayed, dbMaxUpload, dbMaxAttach, mergedContacts)
        }

        if let snapshot {
            identities = snapshot.identities
            contactIndex = snapshot.contacts
            if let dbMax = snapshot.maxDelayedSend {
                maxDelayedSendSeconds = dbMax
                supportsDelayedSend = dbMax > 0
            }
            if let dbMaxUpload = snapshot.maxSizeUpload {
                maxSizeUploadBytes = dbMaxUpload
            }
            if let dbMaxAttach = snapshot.maxSizeAttachments {
                maxSizeAttachmentsPerEmailBytes = dbMaxAttach
            }
        }

        // Prefer live cached JMAPSession limits if available
        if let client = environment.jmapClient,
           let session = await client.currentSession() {
            let sessionMax = session.maxDelayedSend(for: accountId)
            maxDelayedSendSeconds = sessionMax
            supportsDelayedSend = sessionMax > 0
            if session.maxSizeUpload > 0 {
                maxSizeUploadBytes = session.maxSizeUpload
            }
            if let mailCap = session.mailCapability(for: accountId), mailCap.maxSizeAttachmentsPerEmail > 0 {
                maxSizeAttachmentsPerEmailBytes = mailCap.maxSizeAttachmentsPerEmail
            }
        }

        // Ensure sensible default identity
        let defaultIdentity = resolveDefaultIdentity(accountEmail: environment.accountEmail)
        selectedIdentityId = defaultIdentity?.id
        if let defaultIdentity, ComposeHelpers.isWildcard(defaultIdentity) {
            wildcardLocalPart = defaultWildcardLocalPart(accountEmail: environment.accountEmail)
        }

        // Hydrate mode-specific content
        switch context.mode {
        case .new:
            applyPrepopulatedContextFields()
            insertInitialSignatureIfPresent()

        case .mailto:
            applyPrepopulatedContextFields()
            insertInitialSignatureIfPresent()
            isDirty = hasAnyContent

        case .reply(let emailId):
            await hydrateReplyOrForward(emailId: emailId, mode: .reply, environment: environment)

        case .replyAll(let emailId):
            await hydrateReplyOrForward(emailId: emailId, mode: .replyAll, environment: environment)

        case .forward(let emailId):
            await hydrateReplyOrForward(emailId: emailId, mode: .forward, environment: environment)

        case .editDraft(let draftId, let emailId):
            await hydrateDraft(
                localDraftId: draftId,
                serverEmailId: emailId,
                environment: environment
            )
        }
    }

    private func applyFallbackContextOnly() {
        applyPrepopulatedContextFields()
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
            editorController.setHTML(bodyHTMLInner, moveCursorToStart: false)
        }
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

    private func hydrateReplyOrForward(
        emailId: String,
        mode: QuoteHydrationMode,
        environment: AppEnvironment
    ) async {
        guard let accountId = environment.accountId else { return }

        var email = try? await environment.database.reader.read { db in
            try EmailRecord.fetchOne(accountId: accountId, id: emailId, in: db)
        }

        // Fetch full body on demand if not yet cached locally and we're online
        if let existing = email, !existing.bodyFetched, !environment.isOffline,
           let engine = environment.syncEngine {
            if let fetched = try? await engine.fetchEmailBody(emailId: emailId) {
                email = fetched
            }
        } else if email == nil, !environment.isOffline, let engine = environment.syncEngine {
            email = try? await engine.fetchEmailBody(emailId: emailId)
        }

        guard let source = email else {
            applyPrepopulatedContextFields()
            insertInitialSignatureIfPresent()
            return
        }

        threadId = source.threadId

        // Determine if this message is the user's own sent mail (belongs to Sent mailbox OR sent from an exact identity).
        let sentMailboxId = try? await environment.database.reader.read { db in
            try String.fetchOne(
                db,
                sql: "SELECT id FROM mailboxes WHERE accountId = ? AND LOWER(role) = ? LIMIT 1",
                arguments: [accountId, StorageConstants.MailboxRole.sent]
            )
        }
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
            threadingContext = await loadThreadingContext(for: source, accountId: accountId, environment: environment)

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

            let bodyText = extractReadableBody(from: source)
            let quotedBlock = formatQuotedReply(source: source, bodyText: bodyText)
            let quotedHTML = Self.formatQuotedReplyHTML(source: source, plainBodyText: bodyText)
            setInitialBodyWithSignature(trailingBlock: quotedBlock, trailingHTML: quotedHTML)

        case .replyAll:
            inReplyToEmailId = source.id
            threadingContext = await loadThreadingContext(for: source, accountId: accountId, environment: environment)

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

            let bodyText = extractReadableBody(from: source)
            let quotedBlock = formatQuotedReply(source: source, bodyText: bodyText)
            let quotedHTML = Self.formatQuotedReplyHTML(source: source, plainBodyText: bodyText)
            setInitialBodyWithSignature(trailingBlock: quotedBlock, trailingHTML: quotedHTML)

        case .forward:
            inReplyToEmailId = nil
            threadingContext = ComposeThreadingContext()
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

    private func hydrateDraft(
        localDraftId requestedLocalId: String?,
        serverEmailId requestedServerId: String?,
        environment: AppEnvironment
    ) async {
        guard let accountId = environment.accountId else { return }

        // 1. Try loading from `local_drafts` first (by localDraftId, or by serverEmailId)
        let localDraft: LocalDraftRecord? = try? await environment.database.reader.read { db in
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

        if let draft = localDraft {
            localDraftId = draft.clientId
            serverEmailId = draft.serverEmailId ?? requestedServerId
            threadId = draft.threadId
            inReplyToEmailId = draft.inReplyToEmailId
            if let id = draft.identityId, identities.contains(where: { $0.id == id }) {
                selectedIdentityId = id
            }
            toRecipients = deduplicateAddresses(StorageJSON.parseAddresses(from: draft.toJson))
            ccRecipients = deduplicateAddresses(StorageJSON.parseAddresses(from: draft.ccJson))
            bccRecipients = deduplicateAddresses(StorageJSON.parseAddresses(from: draft.bccJson))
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
                if wildcardLocalPart.isEmpty, let sId = serverEmailId {
                    await restoreWildcardLocalPartFromServerEmail(emailId: sId, accountId: accountId, environment: environment)
                }
                if !ComposeHelpers.isValidWildcardLocalPart(wildcardLocalPart) {
                    wildcardLocalPart = defaultWildcardLocalPart(accountEmail: environment.accountEmail)
                }
            }

            if let replyId = inReplyToEmailId {
                if let parent = try? await environment.database.reader.read({ db in
                    try EmailRecord.fetchOne(accountId: accountId, id: replyId, in: db)
                }) {
                    threadingContext = await loadThreadingContext(for: parent, accountId: accountId, environment: environment)
                }
            } else if let sId = serverEmailId {
                await restoreThreadingFromServerDraft(emailId: sId, accountId: accountId, environment: environment)
            }
            return
        }

        // 2. Fall back to loading server draft `EmailRecord` (e.g., opened from Drafts mailbox or Undo Send restore)
        guard let requestedServerId else {
            insertInitialSignatureIfPresent()
            return
        }

        var serverEmail = try? await environment.database.reader.read { db in
            try EmailRecord.fetchOne(accountId: accountId, id: requestedServerId, in: db)
        }
        if let existing = serverEmail, !existing.bodyFetched, !environment.isOffline,
           let engine = environment.syncEngine {
            if let fetched = try? await engine.fetchEmailBody(emailId: requestedServerId) {
                serverEmail = fetched
            }
        } else if serverEmail == nil, !environment.isOffline, let engine = environment.syncEngine {
            serverEmail = try? await engine.fetchEmailBody(emailId: requestedServerId)
        }

        guard let draftEmail = serverEmail else {
            insertInitialSignatureIfPresent()
            return
        }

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

        // Restore RFC 5322 In-Reply-To & References from the server draft so reply drafts
        // started on another client preserve conversation threading when synced/sent.
        await applyRestoredThreading(from: draftEmail, accountId: accountId, environment: environment)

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

    private func restoreWildcardLocalPartFromServerEmail(
        emailId: String,
        accountId: String,
        environment: AppEnvironment
    ) async {
        guard isSelectedIdentityWildcard, wildcardLocalPart.isEmpty else { return }
        if let email = try? await environment.database.reader.read({ db in
            try EmailRecord.fetchOne(accountId: accountId, id: emailId, in: db)
        }),
           let fromAddr = email.parsedFrom.first,
           let identity = selectedIdentity,
           ComposeHelpers.matches(identity, emailAddress: fromAddr.email) {
            let local = ComposeHelpers.localPart(of: fromAddr.email)
            if ComposeHelpers.isValidWildcardLocalPart(local) {
                wildcardLocalPart = local
            }
        }
    }

    private func restoreThreadingFromServerDraft(
        emailId: String,
        accountId: String,
        environment: AppEnvironment
    ) async {
        guard let draftEmail = try? await environment.database.reader.read({ db in
            try EmailRecord.fetchOne(accountId: accountId, id: emailId, in: db)
        }) else { return }
        await applyRestoredThreading(from: draftEmail, accountId: accountId, environment: environment)
    }

    private func applyRestoredThreading(
        from draftEmail: EmailRecord,
        accountId: String,
        environment: AppEnvironment
    ) async {
        let restoredInReplyTo = draftEmail.parsedInReplyTo
            .map { SyncRecordMapper.normalizeMessageID($0) }
            .filter { !$0.isEmpty }
        let restoredRefs = draftEmail.parsedReferences
            .map { SyncRecordMapper.normalizeMessageID($0) }
            .filter { !$0.isEmpty }

        guard !restoredInReplyTo.isEmpty || !restoredRefs.isEmpty else { return }

        threadingContext = ComposeThreadingContext(
            inReplyTo: restoredInReplyTo,
            references: restoredRefs
        )

        // Best-effort locate the parent email row locally so `inReplyToEmailId` is populated too.
        if let parentMsgId = restoredInReplyTo.first {
            let parentId = try? await environment.database.reader.read { db in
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
            if let parentId {
                inReplyToEmailId = parentId
            }
        }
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
        guard !suppressDirtyTracking, !isClosed else { return }
        isDirty = true
        guard let accountId = environment.accountId,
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
                threading: threading.inReplyTo.isEmpty ? nil : threading,
                queueIfOffline: true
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
                _ = try? await engine.outbox.deletePermanently(emailIds: [serverEmailId])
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
            fromEmail: resolvedFrom
        )
    }

    // MARK: - Validation & Send (Undo Send HOLDFOR + Scheduled Send HOLDUNTIL)

    func validateForSend(environment: AppEnvironment) -> Bool {
        // Never trigger auto-save from inside `validateForSend`.
        commitAllPendingRecipientInputs(environment: environment, triggerAutoSave: false)

        let allRecipients = toRecipients + ccRecipients + bccRecipients
        guard !allRecipients.isEmpty else {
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
        guard !isSending, !isClosed else {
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

        // Retire any pending draft auto-save/remote-sync timers BEFORE submitting so no stale
        // draft copy can be written or uploaded after Send.
        let sendTask = Task<SendSubmissionResult, Error> {
            try await engine.submissionManager.send(
                draft: draftSnapshot,
                mode: .undoSend(holdForSeconds: delay),
                fromEmailOverride: fromOverride.isEmpty ? nil : fromOverride,
                threading: threading,
                isOffline: isOffline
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

        // Display floating Undo Send countdown banner immediately
        router.showUndoBanner(
            message: isOffline ? "Queued to send..." : "Sending...",
            systemImage: "paperplane.fill",
            undoTitle: "Undo",
            duration: bannerDuration,
            onUndo: {
                guard coordinator.beginUndo() else { return }
                router.showUndoBanner(
                    message: "Canceling send...",
                    systemImage: "arrow.uturn.backward",
                    duration: 8.0
                )
                Task { @MainActor in
                    await Self.performUndoSend(
                        sendTask: sendTask,
                        originalDraft: draftSnapshot,
                        database: environment.database,
                        engine: engine,
                        router: router,
                        coordinator: coordinator
                    )
                }
            }
        )
    }

    /// Sends as a Scheduled Send (`HOLDUNTIL`), dismissing Compose with a confirmation toast.
    func sendScheduled(
        at date: Date,
        environment: AppEnvironment,
        router: AppRouter,
        dismiss: DismissAction
    ) {
        guard !isSending, !isClosed else {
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
                isOffline: isOffline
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
                        sendTask: sendTask,
                        originalDraft: capturedDraft,
                        database: environment.database,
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
            let saved = try await engine.draftSync.saveLocalDraft(restored)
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

    /// Executes safe two-step `cancelSubmission`: shows *"Already sent"* if `.alreadySent`,
    /// or restores the draft (preserving Bcc + `fromEmail` + metadata with a fresh `clientId`)
    /// and reopens `ComposeSheetView(.editDraft(...))` at most once.
    private static func performUndoSend(
        sendTask: Task<SendSubmissionResult, Error>,
        originalDraft: LocalDraftRecord,
        database: AppGroupDatabase,
        engine: SyncEngine,
        router: AppRouter,
        coordinator: SendUndoCoordinator
    ) async {
        let sendResult: SendSubmissionResult
        do {
            sendResult = try await sendTask.value
        } catch {
            // The original send failed while Undo was already requested: restore the draft cleanly once
            // without showing a duplicate failure banner.
            var restoredDraft = originalDraft
            restoredDraft.clientId = UUID().uuidString
            restoredDraft.scheduledSendAt = nil
            restoredDraft.updatedAt = Date().timeIntervalSince1970
            coordinator.markUndone()
            do {
                let saved = try await engine.draftSync.saveLocalDraft(restoredDraft)
                if coordinator.claimComposePresentation() {
                    router.presentCompose(
                        .editDraft(
                            localDraftId: saved.clientId,
                            serverEmailId: saved.serverEmailId,
                            threadId: saved.threadId
                        )
                    )
                }
            } catch let saveError {
                router.showUndoBanner(
                    message: "Send failed and draft could not be saved: \(saveError.localizedDescription)",
                    systemImage: "exclamationmark.triangle.fill",
                    duration: 6.0
                )
            }
            return
        }

        do {
            let cancelResult: CancelSubmissionResult
            switch sendResult.state {
            case .submittedOnline(let submissionId, _):
                cancelResult = try await engine.submissionManager.cancelSubmission(submissionId: submissionId)
            case .queuedOffline(let mutationId):
                cancelResult = try await engine.submissionManager.cancelOfflineSubmission(mutationId: mutationId)
            }

            coordinator.markUndone()

            switch cancelResult {
            case .alreadySent, .noLongerScheduled:
                router.showUndoBanner(
                    message: "Already sent",
                    systemImage: "checkmark.circle",
                    duration: 3.0
                )

            case .canceled(let restoredEmailId):
                var restoredDraft = originalDraft
                restoredDraft.clientId = UUID().uuidString
                restoredDraft.serverEmailId = restoredEmailId
                restoredDraft.scheduledSendAt = nil
                restoredDraft.updatedAt = Date().timeIntervalSince1970
                do {
                    let saved = try await engine.draftSync.saveLocalDraft(restoredDraft)
                    if coordinator.claimComposePresentation() {
                        router.presentCompose(
                            .editDraft(
                                localDraftId: saved.clientId,
                                serverEmailId: restoredEmailId,
                                threadId: saved.threadId
                            )
                        )
                    }
                } catch let saveError {
                    router.showUndoBanner(
                        message: "Canceled send, but local draft save failed: \(saveError.localizedDescription)",
                        systemImage: "exclamationmark.triangle.fill",
                        undoTitle: "Open Draft",
                        duration: 6.0,
                        onUndo: {
                            guard coordinator.claimComposePresentation() else { return }
                            router.presentCompose(
                                .editDraft(
                                    localDraftId: nil,
                                    serverEmailId: restoredEmailId,
                                    threadId: restoredDraft.threadId
                                )
                            )
                        }
                    )
                }

            case .cancelPending:
                // The outbox finds out and reports which way it went; the local draft stays until then.
                router.showUndoBanner(
                    message: "Will cancel if it hasn't been sent yet",
                    systemImage: "hourglass",
                    duration: 4.0
                )
                _ = try? await engine.flushOutbox()

            case .canceledOffline:
                // The queued send left its local draft behind; it may know a newer server copy.
                let queuedDraft = try? await database.reader.read { db in
                    try LocalDraftRecord.fetchOne(
                        db,
                        sql: "SELECT * FROM local_drafts WHERE accountId = ? AND clientId = ?",
                        arguments: [originalDraft.accountId, originalDraft.clientId]
                    )
                }
                var restoredDraft = originalDraft
                restoredDraft.serverEmailId = queuedDraft?.serverEmailId ?? originalDraft.serverEmailId
                restoredDraft.clientId = UUID().uuidString
                restoredDraft.scheduledSendAt = nil
                restoredDraft.updatedAt = Date().timeIntervalSince1970
                do {
                    let saved = try await engine.draftSync.saveLocalDraft(restoredDraft)
                    // Replaced by the restored copy, so don't leave a second draft.
                    _ = try? await database.writer.write { db in
                        try db.execute(
                            sql: "DELETE FROM local_drafts WHERE accountId = ? AND clientId = ?",
                            arguments: [originalDraft.accountId, originalDraft.clientId]
                        )
                    }
                    if coordinator.claimComposePresentation() {
                        router.presentCompose(
                            .editDraft(
                                localDraftId: saved.clientId,
                                serverEmailId: saved.serverEmailId,
                                threadId: saved.threadId
                            )
                        )
                    }
                } catch let saveError {
                    router.showUndoBanner(
                        message: "Canceled queued send, but draft could not be saved: \(saveError.localizedDescription)",
                        systemImage: "exclamationmark.triangle.fill",
                        duration: 6.0
                    )
                }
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
        return email.preview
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
