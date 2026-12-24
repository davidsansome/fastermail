import Foundation
import JMAPClient
import Observation
import Storage
import SyncEngine

@Observable
@MainActor
final class ComposeViewModel {
    // MARK: - Core Context & Draft Identity

    let context: ComposeContext
    var localDraftId: String
    var serverEmailId: String?
    var threadId: String?
    var inReplyToEmailId: String?
    var threadingContext = ComposeThreadingContext()

    // MARK: - Identities & From State

    var identities: [IdentityRecord] = []
    var selectedIdentityId: String? {
        didSet { noteChange(selectedIdentityId != oldValue) }
    }
    var wildcardLocalPart: String = "" {
        didSet { noteChange(wildcardLocalPart != oldValue) }
    }
    /// The address the message is from, if none of the identities can send as it. Another has to be chosen.
    var unavailableSender: String?
    /// The server has said so: until then the stored identities may be behind.
    var isSenderGone = false
    /// The identity as the user saw it before it went away. If another that sends as the same address took
    /// its place, it is that one under this name and with this Reply-To.
    var keptIdentity: IdentityRecord?
    var appliedSignature: String?
    var appliedSignatureRange: NSRange?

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
    var identityBccKeys: Set<String> = []
    /// Bcc recipients the user removed, which are not added again.
    var removedBccKeys: Set<String> = []
    /// Off for a reopened draft, which keeps its recipients until the From identity changes.
    var followsIdentityBcc = false
    /// The Reply-To of a draft made elsewhere; `nil` uses the identity's.
    var draftReplyToJson: String?

    var contactIndex: [ComposeContactSuggestion] = []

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
    @ObservationIgnored var attachmentHold: DraftAttachmentStore.Hold?
    /// Attached files still being copied, by item.
    @ObservationIgnored var copiesUnderWay: Set<UUID> = []
    /// Of `waitForCopies`.
    @ObservationIgnored var copyWaiters: [CheckedContinuation<Void, Never>] = []

    // MARK: - Scheduling & Capabilities

    var maxDelayedSendSeconds: Int = 2_592_000 // Default 30 days until session checked
    var supportsDelayedSend: Bool = true
    var maxSizeUploadBytes: Int64 = 50_000_000
    var maxSizeAttachmentsPerEmailBytes: Int64 = 50_000_000

    // MARK: - Status & Lifecycle

    /// Only a `ready` message can be typed in, sent, scheduled or saved.
    var phase: ComposePhase = .loading
    var isReady: Bool { phase == .ready }
    /// The message has changed since it was opened. Set by `noteChange`, whatever made the change.
    var isDirty: Bool = false
    var isSending: Bool = false
    var isPreparingSend: Bool = false
    var draftSaveStatus: DraftSaveStatus = .idle
    var validationError: String?
    /// Counts the attempts to fill in the message. An overtaken one changes nothing.
    var loadAttempt = 0
    /// The connection came back while loading, so if that fails it is worth another request.
    var reconnectedWhileLoading = false
    /// The headers of the message to answer are stored, so it can be answered without its body.
    var isOriginalKnown = false

    var hasSavedDraftLocally: Bool = false
    /// Nothing is changed or saved any more.
    var isClosed: Bool = false
    var autoSaveDebounceTask: Task<Void, Never>?
    var autoSaveGeneration: UInt64 = 0
    var statusBadgeResetTask: Task<Void, Never>?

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

    var typedBccRecipients: [EmailAddressValue] {
        bccRecipients.filter { !identityBccKeys.contains(MailAddress.key($0.email)) }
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
}
