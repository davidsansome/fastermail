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

    // MARK: - Subject, Body & Preview

    var subject: String = ""
    var bodyMarkdown: String = ""
    var selectedBodyRange = NSRange(location: 0, length: 0)
    var isPreviewMode: Bool = false

    // MARK: - Attachments

    var attachments: [ComposeAttachmentItem] = []

    // MARK: - Scheduling & Capabilities

    private(set) var maxDelayedSendSeconds: Int = 2_592_000 // Default 30 days until session checked
    private(set) var supportsDelayedSend: Bool = true

    // MARK: - Status & Lifecycle

    private(set) var isLoaded: Bool = false
    private(set) var isDirty: Bool = false
    private(set) var isSending: Bool = false
    private(set) var draftSaveStatus: DraftSaveStatus = .idle
    var validationError: String?

    private var hasSavedDraftLocally: Bool = false
    private var suppressDirtyTracking: Bool = true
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
        var stripped = bodyMarkdown
        if let sig = appliedSignature, !sig.isEmpty {
            stripped = stripped.replacingOccurrences(of: sig, with: "")
        }
        return stripped.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var canSend: Bool {
        !isSending && !hasUploadingAttachments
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
                contacts: [ComposeContactSuggestion]
            ) in
            let ids = try IdentityRecord.fetchAll(
                db,
                sql: "SELECT * FROM identities WHERE accountId = ? ORDER BY mayDelete ASC, id ASC",
                arguments: [accountId]
            )

            var dbMaxDelayed: Int?
            if let limitsJson = try String.fetchOne(
                db,
                sql: "SELECT limitsJson FROM accounts WHERE accountId = ?",
                arguments: [accountId]
            ),
               let limits = StorageJSON.decode([String: Int64].self, from: limitsJson),
               let val = limits["maxDelayedSend"] {
                dbMaxDelayed = Int(val)
            }

            let mergedContacts = try Self.buildMergedContacts(accountId: accountId, in: db)
            return (ids, dbMaxDelayed, mergedContacts)
        }

        if let snapshot {
            identities = snapshot.identities
            contactIndex = snapshot.contacts
            if let dbMax = snapshot.maxDelayedSend {
                maxDelayedSendSeconds = dbMax
                supportsDelayedSend = dbMax > 0
            }
        }

        // Prefer live cached JMAPSession maxDelayedSend if available
        if let client = environment.jmapClient,
           let session = await client.currentSession() {
            let sessionMax = session.maxDelayedSend(for: accountId)
            maxDelayedSendSeconds = sessionMax
            supportsDelayedSend = sessionMax > 0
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
        toRecipients = context.to.compactMap(ComposeHelpers.parseAddressInput)
        ccRecipients = context.cc.compactMap(ComposeHelpers.parseAddressInput)
        bccRecipients = context.bcc.compactMap(ComposeHelpers.parseAddressInput)
        if !ccRecipients.isEmpty || !bccRecipients.isEmpty {
            showCcBcc = true
        }
        subject = context.subject
        bodyMarkdown = context.body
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
            if ComposeHelpers.isValidLocalPart(local) {
                return local
            }
        }
        return "mail"
    }

    private func insertInitialSignatureIfPresent() {
        guard let sig = selectedIdentity?.textSignature.trimmingCharacters(in: .whitespacesAndNewlines),
              !sig.isEmpty
        else {
            appliedSignature = nil
            return
        }
        bodyMarkdown = ComposeHelpers.swapSignature(in: bodyMarkdown, previousSignature: nil, newSignature: sig)
        appliedSignature = sig
        selectedBodyRange = NSRange(location: 0, length: 0)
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

        // 1. Auto-match receiving Identity (exact OR wildcard `*@domain`)
        let receivingAddresses = source.parsedTo + source.parsedCc + source.parsedFrom
        if let match = ComposeHelpers.bestMatchingIdentity(in: identities, for: receivingAddresses) {
            selectedIdentityId = match.identity.id
            if ComposeHelpers.isWildcard(match.identity) {
                wildcardLocalPart = ComposeHelpers.localPart(of: match.matchedEmail)
            } else {
                wildcardLocalPart = ""
            }
        }

        // Build self-address checker so Reply All excludes our own address(es)
        let ownEmails = Set(
            ([environment.accountEmail].compactMap { $0 } + identities.filter { !ComposeHelpers.isWildcard($0) }.map(\.email) + [effectiveFromEmail])
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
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
            } else if !fromAddrs.isEmpty, fromAddrs.allSatisfy(isSelfAddress), !toAddrs.isEmpty {
                // Replying to our own sent message -> reply to its recipients
                primaryTargets = toAddrs
            } else {
                primaryTargets = fromAddrs
            }
            toRecipients = deduplicateAddresses(primaryTargets)
            subject = prefixSubject(source.subject, with: "Re:")

            let bodyText = extractReadableBody(from: source)
            let quotedBlock = formatQuotedReply(source: source, bodyText: bodyText)
            let sig = selectedIdentity?.textSignature.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if sig.isEmpty {
                bodyMarkdown = "\n\n\(quotedBlock)"
                appliedSignature = nil
            } else {
                bodyMarkdown = "\n\n\(sig)\n\n\(quotedBlock)"
                appliedSignature = sig
            }
            selectedBodyRange = NSRange(location: 0, length: 0)

        case .replyAll:
            inReplyToEmailId = source.id
            threadingContext = await loadThreadingContext(for: source, accountId: accountId, environment: environment)

            let primaryTargets: [EmailAddressValue]
            if !replyToAddrs.isEmpty {
                primaryTargets = replyToAddrs
            } else if !fromAddrs.isEmpty, fromAddrs.allSatisfy(isSelfAddress), !toAddrs.isEmpty {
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
            let sig = selectedIdentity?.textSignature.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if sig.isEmpty {
                bodyMarkdown = "\n\n\(quotedBlock)"
                appliedSignature = nil
            } else {
                bodyMarkdown = "\n\n\(sig)\n\n\(quotedBlock)"
                appliedSignature = sig
            }
            selectedBodyRange = NSRange(location: 0, length: 0)

        case .forward:
            inReplyToEmailId = nil
            threadingContext = ComposeThreadingContext()
            subject = prefixSubject(source.subject, with: "Fwd:")

            let bodyText = extractReadableBody(from: source)
            let forwardedBlock = formatForwardedBlock(source: source, bodyText: bodyText)
            let sig = selectedIdentity?.textSignature.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if sig.isEmpty {
                bodyMarkdown = "\n\n\(forwardedBlock)"
                appliedSignature = nil
            } else {
                bodyMarkdown = "\n\n\(sig)\n\n\(forwardedBlock)"
                appliedSignature = sig
            }
            selectedBodyRange = NSRange(location: 0, length: 0)

            // Carry forward existing attachments by reusing their `blobId`s directly (zero re-upload!)
            let existingAttachments = StorageJSON.decode([EmailAttachmentValue].self, from: source.attachmentsJson) ?? []
            attachments = existingAttachments
                .filter { att in
                    let disp = att.disposition?.lowercased()
                    return !(disp == "inline" && att.cid != nil)
                }
                .map { att in
                    ComposeAttachmentItem(
                        filename: att.name ?? "attachment",
                        mimeType: att.type,
                        byteCount: att.size,
                        state: .reused(blobId: att.blobId)
                    )
                }
        }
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
            toRecipients = StorageJSON.parseAddresses(from: draft.toJson)
            ccRecipients = StorageJSON.parseAddresses(from: draft.ccJson)
            bccRecipients = StorageJSON.parseAddresses(from: draft.bccJson)
            if !ccRecipients.isEmpty || !bccRecipients.isEmpty {
                showCcBcc = true
            }
            subject = draft.subject
            bodyMarkdown = draft.bodyMarkdown
            let storedAtts = StorageJSON.decode([EmailAttachmentValue].self, from: draft.attachmentsJson) ?? []
            attachments = storedAtts.map { att in
                ComposeAttachmentItem(
                    filename: att.name ?? "attachment",
                    mimeType: att.type,
                    byteCount: att.size,
                    state: .uploaded(blobId: att.blobId)
                )
            }
            detectExistingSignature()
            hasSavedDraftLocally = true
            draftSaveStatus = draft.serverEmailId != nil ? .syncedRemote : .savedLocal

            // Check server email (if present) for wildcard local part restoration
            if let sId = serverEmailId {
                await restoreWildcardLocalPartFromServerEmail(emailId: sId, accountId: accountId, environment: environment)
            }
            if let replyId = inReplyToEmailId {
                if let parent = try? await environment.database.reader.read({ db in
                    try EmailRecord.fetchOne(accountId: accountId, id: replyId, in: db)
                }) {
                    threadingContext = await loadThreadingContext(for: parent, accountId: accountId, environment: environment)
                }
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
        toRecipients = draftEmail.parsedTo
        ccRecipients = draftEmail.parsedCc
        bccRecipients = StorageJSON.parseAddresses(from: draftEmail.bccJson)
        if !ccRecipients.isEmpty || !bccRecipients.isEmpty {
            showCcBcc = true
        }
        subject = draftEmail.subject
        bodyMarkdown = extractReadableBody(from: draftEmail)

        if let match = ComposeHelpers.bestMatchingIdentity(in: identities, for: draftEmail.parsedFrom) {
            selectedIdentityId = match.identity.id
            if ComposeHelpers.isWildcard(match.identity) {
                wildcardLocalPart = ComposeHelpers.localPart(of: match.matchedEmail)
            }
        }

        let storedAtts = StorageJSON.decode([EmailAttachmentValue].self, from: draftEmail.attachmentsJson) ?? []
        attachments = storedAtts
            .filter { !($0.disposition?.lowercased() == "inline" && $0.cid != nil) }
            .map { att in
                ComposeAttachmentItem(
                    filename: att.name ?? "attachment",
                    mimeType: att.type,
                    byteCount: att.size,
                    state: .uploaded(blobId: att.blobId)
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
            wildcardLocalPart = ComposeHelpers.localPart(of: fromAddr.email)
        }
    }

    private func detectExistingSignature() {
        guard let sig = selectedIdentity?.textSignature.trimmingCharacters(in: .whitespacesAndNewlines),
              !sig.isEmpty,
              bodyMarkdown.contains(sig)
        else {
            appliedSignature = nil
            return
        }
        appliedSignature = sig
    }

    private func loadThreadingContext(
        for parent: EmailRecord,
        accountId: String,
        environment: AppEnvironment
    ) async -> ComposeThreadingContext {
        guard let parentMsgId = parent.messageIdHeader, !parentMsgId.isEmpty else {
            return ComposeThreadingContext()
        }
        let threadMsgIds = (try? await environment.database.reader.read { db in
            try String.fetchAll(
                db,
                sql: """
                    SELECT messageIdHeader FROM emails
                    WHERE accountId = ? AND threadId = ? AND messageIdHeader IS NOT NULL
                    ORDER BY receivedAt ASC, rowid ASC
                """,
                arguments: [accountId, parent.threadId]
            )
        }) ?? []

        var refs: [String] = []
        var seen = Set<String>()
        for raw in threadMsgIds {
            let norm = SyncRecordMapper.normalizeMessageID(raw)
            if !norm.isEmpty && seen.insert(norm).inserted {
                refs.append(norm)
            }
        }
        let normalizedParent = SyncRecordMapper.normalizeMessageID(parentMsgId)
        if !normalizedParent.isEmpty && !seen.contains(normalizedParent) {
            refs.append(normalizedParent)
        }
        return ComposeThreadingContext(inReplyTo: [normalizedParent], references: refs)
    }

    // MARK: - Identity Switching & Signature Swapping

    func selectIdentity(_ identity: IdentityRecord, environment: AppEnvironment) {
        let previousSig = appliedSignature
        selectedIdentityId = identity.id

        if ComposeHelpers.isWildcard(identity) {
            if wildcardLocalPart.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                wildcardLocalPart = defaultWildcardLocalPart(accountEmail: environment.accountEmail)
            }
        } else {
            wildcardLocalPart = ""
        }

        let newSig = identity.textSignature.trimmingCharacters(in: .whitespacesAndNewlines)
        bodyMarkdown = ComposeHelpers.swapSignature(
            in: bodyMarkdown,
            previousSignature: previousSig,
            newSignature: newSig.isEmpty ? nil : newSig
        )
        appliedSignature = newSig.isEmpty ? nil : newSig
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
        // Check if user typed comma, semicolon, or newline to commit a recipient chip immediately
        if let last = value.last, last == "," || last == ";" || last == "\n" {
            let candidate = String(value.dropLast())
            setRawInputText("", for: field)
            if let parsed = ComposeHelpers.parseAddressInput(candidate) {
                addRecipient(parsed, to: field, environment: environment)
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

    func commitInput(for field: ComposeRecipientFieldKind, environment: AppEnvironment) {
        let raw = inputText(for: field).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { return }

        // Split by commas/semicolons in case multiple addresses were pasted
        let parts = raw
            .split { $0 == "," || $0 == ";" }
            .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        setRawInputText("", for: field)
        for part in parts {
            if let parsed = ComposeHelpers.parseAddressInput(part) {
                addRecipient(parsed, to: field, environment: environment)
            }
        }
    }

    func commitAllPendingRecipientInputs(environment: AppEnvironment) {
        for field in ComposeRecipientFieldKind.allCases {
            commitInput(for: field, environment: environment)
        }
    }

    func addRecipient(_ address: EmailAddressValue, to field: ComposeRecipientFieldKind, environment: AppEnvironment) {
        let key = address.email.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !key.isEmpty else { return }

        switch field {
        case .to:
            if !toRecipients.contains(where: { $0.email.lowercased() == key }) {
                toRecipients.append(address)
            }
        case .cc:
            showCcBcc = true
            if !ccRecipients.contains(where: { $0.email.lowercased() == key }) {
                ccRecipients.append(address)
            }
        case .bcc:
            showCcBcc = true
            if !bccRecipients.contains(where: { $0.email.lowercased() == key }) {
                bccRecipients.append(address)
            }
        }
        validationError = nil
        markDirtyAndScheduleAutoSave(environment: environment)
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

    // MARK: - Markdown Formatting

    func applyMarkdownAction(_ action: MarkdownFormatAction, environment: AppEnvironment) {
        let result = ComposeHelpers.applyMarkdown(action, to: bodyMarkdown, selectedRange: selectedBodyRange)
        bodyMarkdown = result.text
        selectedBodyRange = result.newRange
        markDirtyAndScheduleAutoSave(environment: environment)
    }

    // MARK: - Attachments (Files & Photos)

    func attachFiles(urls: [URL], environment: AppEnvironment) {
        for url in urls {
            let accessed = url.startAccessingSecurityScopedResource()
            defer {
                if accessed { url.stopAccessingSecurityScopedResource() }
            }

            let filename = url.lastPathComponent.isEmpty ? "attachment" : url.lastPathComponent
            let mimeType = UTType(filenameExtension: url.pathExtension)?.preferredMIMEType ?? "application/octet-stream"

            do {
                let data = try Data(contentsOf: url, options: [.mappedIfSafe])
                let item = ComposeAttachmentItem(
                    filename: filename,
                    mimeType: mimeType,
                    byteCount: Int64(data.count),
                    state: .uploading(progress: 0.15),
                    pendingData: data
                )
                attachments.append(item)
                markDirtyAndScheduleAutoSave(environment: environment)
                startUpload(itemId: item.id, data: data, filename: filename, mimeType: mimeType, environment: environment)
            } catch {
                let item = ComposeAttachmentItem(
                    filename: filename,
                    mimeType: mimeType,
                    byteCount: 0,
                    state: .failed(message: error.localizedDescription)
                )
                attachments.append(item)
            }
        }
    }

    func attachPhotoItems(_ items: [PhotosPickerItem], environment: AppEnvironment) {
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
                    self.updateAttachment(id: itemId) { item in
                        item = ComposeAttachmentItem(
                            id: item.id,
                            filename: item.filename,
                            mimeType: item.mimeType,
                            byteCount: Int64(data.count),
                            state: .uploading(progress: 0.35),
                            pendingData: data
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
        attachments.removeAll { $0.id == item.id }
        markDirtyAndScheduleAutoSave(environment: environment)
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
                self.updateAttachment(id: itemId) { item in
                    item.state = .uploaded(blobId: uploaded.blobId)
                    item.pendingData = nil
                }
                self.markDirtyAndScheduleAutoSave(environment: environment)
            } catch {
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
        guard !suppressDirtyTracking else { return }
        isDirty = true
        guard let accountId = environment.accountId,
              let engine = environment.syncEngine
        else { return }

        let draftRecord = makeLocalDraftRecord(accountId: accountId)
        hasSavedDraftLocally = true
        draftSaveStatus = .saving

        let isOffline = environment.isOffline
        Task {
            await engine.draftSync.scheduleAutoSave(draftRecord)
        }

        statusBadgeResetTask?.cancel()
        statusBadgeResetTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(1650))
            guard !Task.isCancelled, let self else { return }
            if self.draftSaveStatus == .saving {
                self.draftSaveStatus = isOffline ? .offline : .savedLocal
            }
        }
    }

    func saveDraftAndSyncNow(environment: AppEnvironment) async {
        commitAllPendingRecipientInputs(environment: environment)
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
        statusBadgeResetTask?.cancel()
        guard let engine = environment.syncEngine else { return }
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
        let compiled = MarkdownToEmailHTML().compile(bodyMarkdown)
        let readyAttachments = attachments.compactMap(\.asEmailAttachmentValue)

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
            bodyHtml: compiled.html,
            attachmentsJson: StorageJSON.encode(readyAttachments),
            scheduledSendAt: nil,
            updatedAt: Date().timeIntervalSince1970
        )
    }

    // MARK: - Validation & Send (Undo Send HOLDFOR + Scheduled Send HOLDUNTIL)

    func validateForSend(environment: AppEnvironment) -> Bool {
        commitAllPendingRecipientInputs(environment: environment)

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

        if let identity = selectedIdentity, ComposeHelpers.isWildcard(identity) {
            if !ComposeHelpers.isValidLocalPart(wildcardLocalPart) {
                validationError = "Enter a valid alias name before @\(ComposeHelpers.wildcardDomain(identity) ?? "")."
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
        guard validateForSend(environment: environment) else { return }
        guard let accountId = environment.accountId,
              let engine = environment.syncEngine
        else {
            validationError = "Account not connected."
            return
        }

        isSending = true
        statusBadgeResetTask?.cancel()

        let draftSnapshot = makeLocalDraftRecord(accountId: accountId)
        let fromOverride = effectiveFromEmail
        let threading = threadingContext.inReplyTo.isEmpty ? nil : threadingContext
        let isOffline = environment.isOffline
        let delay = environment.settings.undoSendDelaySeconds
        let bannerDuration = TimeInterval(max(3, delay - 2))

        // Kick off submission BEFORE dismissing so Undo can await the result cleanly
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

        // Monitor failure so if submission rejects (e.g. forbiddenFrom), we restore the draft & notify
        Task { @MainActor in
            do {
                _ = try await sendTask.value
            } catch {
                var restored = draftSnapshot
                restored.updatedAt = Date().timeIntervalSince1970
                _ = try? await engine.draftSync.saveLocalDraft(restored)
                router.showUndoBanner(
                    message: "Couldn't send: \(error.localizedDescription)",
                    systemImage: "exclamationmark.triangle.fill",
                    undoTitle: "Edit Draft",
                    duration: 8.0,
                    onUndo: {
                        router.presentCompose(
                            .editDraft(
                                localDraftId: restored.clientId,
                                serverEmailId: restored.serverEmailId,
                                threadId: restored.threadId
                            )
                        )
                    }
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
                Task { @MainActor in
                    await Self.performUndoSend(
                        sendTask: sendTask,
                        originalDraft: draftSnapshot,
                        engine: engine,
                        router: router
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
        guard validateForSend(environment: environment) else { return }
        guard let accountId = environment.accountId,
              let engine = environment.syncEngine
        else {
            validationError = "Account not connected."
            return
        }

        isSending = true
        statusBadgeResetTask?.cancel()

        var draftSnapshot = makeLocalDraftRecord(accountId: accountId)
        draftSnapshot.scheduledSendAt = date.timeIntervalSince1970
        let capturedDraft = draftSnapshot
        let fromOverride = effectiveFromEmail
        let threading = threadingContext.inReplyTo.isEmpty ? nil : threadingContext
        let isOffline = environment.isOffline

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
                _ = try await sendTask.value
            } catch {
                var restored = capturedDraft
                restored.scheduledSendAt = nil
                restored.updatedAt = Date().timeIntervalSince1970
                _ = try? await engine.draftSync.saveLocalDraft(restored)
                router.showUndoBanner(
                    message: "Couldn't schedule: \(error.localizedDescription)",
                    systemImage: "exclamationmark.triangle.fill",
                    undoTitle: "Edit Draft",
                    duration: 8.0,
                    onUndo: {
                        router.presentCompose(
                            .editDraft(
                                localDraftId: restored.clientId,
                                serverEmailId: restored.serverEmailId,
                                threadId: restored.threadId
                            )
                        )
                    }
                )
            }
        }

        router.showUndoBanner(
            message: "Scheduled for \(formattedWhen)",
            systemImage: "clock.badge.checkmark",
            undoTitle: "Undo",
            duration: 6.0,
            onUndo: {
                Task { @MainActor in
                    await Self.performUndoSend(
                        sendTask: sendTask,
                        originalDraft: capturedDraft,
                        engine: engine,
                        router: router
                    )
                }
            }
        )
    }

    /// Executes safe two-step `cancelSubmission`: shows *"Already sent"* if `.alreadySent`,
    /// or restores the draft (preserving Bcc + metadata) and reopens `ComposeSheetView(.editDraft(...))`!
    private static func performUndoSend(
        sendTask: Task<SendSubmissionResult, Error>,
        originalDraft: LocalDraftRecord,
        engine: SyncEngine,
        router: AppRouter
    ) async {
        do {
            let sendResult = try await sendTask.value
            let cancelResult: CancelSubmissionResult
            switch sendResult.state {
            case .submittedOnline(let submissionId, _):
                cancelResult = try await engine.submissionManager.cancelSubmission(submissionId: submissionId)
            case .queuedOffline(let mutationId):
                cancelResult = try await engine.submissionManager.cancelOfflineSubmission(mutationId: mutationId)
            }

            switch cancelResult {
            case .alreadySent:
                router.showUndoBanner(
                    message: "Already sent",
                    systemImage: "checkmark.circle",
                    duration: 3.0
                )

            case .canceled(let restoredEmailId):
                var restoredDraft = originalDraft
                restoredDraft.serverEmailId = restoredEmailId
                restoredDraft.scheduledSendAt = nil
                restoredDraft.updatedAt = Date().timeIntervalSince1970
                _ = try? await engine.draftSync.saveLocalDraft(restoredDraft)

                router.presentCompose(
                    .editDraft(
                        localDraftId: restoredDraft.clientId,
                        serverEmailId: restoredEmailId,
                        threadId: restoredDraft.threadId
                    )
                )

            case .canceledOffline:
                var restoredDraft = originalDraft
                restoredDraft.scheduledSendAt = nil
                restoredDraft.updatedAt = Date().timeIntervalSince1970
                _ = try? await engine.draftSync.saveLocalDraft(restoredDraft)

                router.presentCompose(
                    .editDraft(
                        localDraftId: restoredDraft.clientId,
                        serverEmailId: restoredDraft.serverEmailId,
                        threadId: restoredDraft.threadId
                    )
                )
            }
        } catch {
            router.showUndoBanner(
                message: "Could not undo send",
                systemImage: "exclamationmark.circle",
                duration: 3.5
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
            let key = addr.email.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard !key.isEmpty else { continue }
            if seen.insert(key).inserted {
                result.append(addr)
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
}
