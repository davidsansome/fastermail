import Foundation
import JMAPClient
import Storage

/// Supported outbox mutation types persisted in `pending_mutations.mutationType`.
public enum MutationType: String, Codable, Sendable, Hashable {
    case emailPatch
    case emailDestroy
    case mailboxCreate
    case mailboxUpdate
    case mailboxDestroy
    case draftSync
    case submitEmail
    /// The cancel of a submission, until it is known what came of it. `inFlight` while the caller waits, else
    /// `needsReconcile`; never `queued`.
    case cancelSubmission

    /// The primary JMAP `SyncDataType` whose `sync_states` token tracks this mutation's `ackedNewState`.
    public var syncDataType: SyncDataType {
        switch self {
        case .emailPatch, .emailDestroy, .draftSync:
            return .email
        case .mailboxCreate, .mailboxUpdate, .mailboxDestroy:
            return .mailbox
        case .submitEmail, .cancelSubmission:
            return .emailSubmission
        }
    }

    /// True if this mutation is purely idempotent on replay without server-state reconciliation.
    public var isIdempotentPatchOrDestroy: Bool {
        switch self {
        case .emailPatch, .emailDestroy, .mailboxUpdate, .mailboxDestroy:
            return true
        case .mailboxCreate, .draftSync, .submitEmail, .cancelSubmission:
            return false
        }
    }
}

/// Entity types tracked in `id_mappings`.
public enum IDMappingEntityType: String, Sendable {
    case mailbox = "Mailbox"
    case email = "Email"
    case emailSubmission = "EmailSubmission"
}

// MARK: - Typed Mutation Payloads

/// JMAP patch-path mutation for one or more emails (`Email/set update`).
/// Keys in `patches` are strictly RFC 6901 JSON Pointer patch paths (e.g. `keywords/$seen`, `mailboxIds/<id>`).
public struct EmailPatchPayload: Codable, Sendable, Equatable {
    public let emailIds: [String]
    public let patches: [String: JSONValue]

    public init(emailIds: [String], patches: [String: JSONValue]) {
        self.emailIds = emailIds
        self.patches = patches
    }
}

/// Where the user saw the mail they asked to delete for good. Only mail still in no other mailbox is destroyed.
public enum DeletionSource: Sendable, Equatable {
    case mailbox(String)
    /// For a conversation or search result, which is in no one mailbox.
    case trashAndSpam
    case drafts
}

/// Permanent deletion mutation for one or more emails (`Email/set destroy`).
public struct EmailDestroyPayload: Codable, Sendable, Equatable {
    /// What the row still deletes locally.
    public var emailIds: [String]
    /// The mailboxes the mail is being deleted from. An email is destroyed only while it is in no other.
    /// Missing in rows queued by older versions.
    public let fromMailboxIds: [String]?
    /// The mail was not stored here when queued, so it is only stored if spared and wanted anyway.
    var isServerOnly: Bool?
    /// Server IDs already destroyed, so a retry doesn't ask again.
    var destroyedIds: [String]?
    /// Server IDs spared, so no longer in `emailIds`: the mail has only left `fromMailboxIds`, or wasn't in them.
    var sparedIds: [String]?
    /// Those of `sparedIds` still to be stored again.
    var restoreIds: [String]?
    /// How often the mail changed under every attempt, to space the next one.
    var timesOvertaken: Int?

    public init(emailIds: [String], fromMailboxIds: [String]? = nil) {
        self.emailIds = emailIds
        self.fromMailboxIds = fromMailboxIds
    }
}

struct CancelSubmissionPayload: Codable, Sendable, Equatable {
    let submissionId: String
    /// It was to be scheduled again, so the user has to hear that it won't go out.
    var isToBeSentAgain = false
    /// The email the user would hear of: the submission's, or what an upload has since replaced it with.
    var unsentEmailId: String?
    /// Nothing is left to hear: before this was finished, the email was deleted, or sent again, and how that went
    /// is told by that send.
    var isUnsentSettled: Bool?
    /// Known to be a send held for undo, which leaves its email in Sent. Otherwise mail in Sent has been sent.
    let isUndoSend: Bool
    /// The server has been asked, whether or not it has heard.
    var hasBeenAsked = false
}

/// Offline-first mailbox creation payload (`Mailbox/set create`).
public struct MailboxCreatePayload: Codable, Sendable, Equatable {
    public let clientId: String
    public let name: String
    public let parentId: String?
    public let sortOrder: Int?
    public let localColor: String?
    public let isSubscribed: Bool
    public let sidebarVisibility: SidebarVisibility?

    public init(
        clientId: String,
        name: String,
        parentId: String? = nil,
        sortOrder: Int? = nil,
        localColor: String? = nil,
        isSubscribed: Bool = true,
        sidebarVisibility: SidebarVisibility? = nil
    ) {
        self.clientId = clientId
        self.name = name
        self.parentId = parentId
        self.sortOrder = sortOrder
        self.localColor = localColor
        self.isSubscribed = isSubscribed
        self.sidebarVisibility = sidebarVisibility
    }
}

/// Mailbox update payload (`Mailbox/set update` via patch paths).
public struct MailboxUpdatePayload: Codable, Sendable, Equatable {
    public let mailboxId: String
    public let patches: [String: JSONValue]

    public init(mailboxId: String, patches: [String: JSONValue]) {
        self.mailboxId = mailboxId
        self.patches = patches
    }
}

/// Mailbox destroy payload (`Mailbox/set destroy`).
public struct MailboxDestroyPayload: Codable, Sendable, Equatable {
    public let mailboxId: String
    public let onDestroyRemoveEmails: Bool

    public init(mailboxId: String, onDestroyRemoveEmails: Bool = false) {
        self.mailboxId = mailboxId
        self.onDestroyRemoveEmails = onDestroyRemoveEmails
    }
}

/// Draft sync payload bundling create-new + destroy-old in a single `Email/set`.
public struct DraftSyncPayload: Codable, Sendable, Equatable {
    public var localDraftId: String
    /// Counts the saves since the row was made, so that an upload knows whether it sent the latest.
    public var revision: Int?
    public var threading: ComposeThreadingContext?
    // The attempt under way, or in doubt.
    public var sentRevision: Int?
    public var creationId: String?
    public var messageIdHeader: String?

    public init(
        localDraftId: String,
        threading: ComposeThreadingContext? = nil,
        creationId: String? = nil,
        messageIdHeader: String? = nil
    ) {
        self.localDraftId = localDraftId
        self.threading = threading
        self.creationId = creationId
        self.messageIdHeader = messageIdHeader
    }

    /// Whether the draft was saved after the attempt read it.
    var isOutdated: Bool { (revision ?? 0) != (sentRevision ?? 0) }
}

/// Send mode metadata for `SubmitEmailPayload`.
public enum SubmitSendMode: Codable, Sendable, Equatable {
    /// Send immediately without `FUTURERELEASE`.
    case immediate
    /// Undo send. `undoDeadline` is when the Undo offer ends; see `releaseAt` for when the mail goes.
    case undoSend(undoDeadline: Date, holdForBufferSeconds: Int)
    /// Scheduled send at `sendAt` UTC timestamp (`HOLDUNTIL`, clamped to `maxDelayedSend`).
    case scheduled(sendAt: Date)

    var isScheduled: Bool {
        if case .scheduled = self { true } else { false }
    }

    /// When a held send is released. For an undo send that is later than the Undo offer ends, leaving time
    /// to cancel a late tap.
    var releaseAt: Date? {
        switch self {
        case .immediate: nil
        case .undoSend(let undoDeadline, let buffer): undoDeadline.addingTimeInterval(TimeInterval(buffer))
        case .scheduled(let sendAt): sendAt
        }
    }
}

/// Outbox payload for creating (if needed) and submitting an email via `EmailSubmission/set`.
public struct SubmitEmailPayload: Codable, Sendable, Equatable {
    public let localDraftId: String?
    public let emailCreationId: String
    public let existingServerEmailId: String?
    public let previousDraftServerEmailId: String?
    public let emailCreate: EmailCreate?
    public var identityId: String
    public let identityEmail: String
    public let rcptTo: [String]
    public let messageIdHeader: String
    public var sendMode: SubmitSendMode
    public let draftsMailboxId: String
    public let sentMailboxId: String
    public let scheduledMailboxId: String?
    /// Server-assigned `EmailSubmission.id` recorded once acked/reconciled so Undo can cancel via JMAP. Only ever
    /// one proven to be of this send's email.
    public var serverSubmissionId: String?
    /// Persisted cancel intent for `inFlight`/`needsReconcile` submissions so reconciliation cancels instead of resending.
    public var cancelRequested: Bool?
    /// Set in the write made just before the request. Until then, an undo can simply delete the row.
    var requestStarted: Bool?
    /// The draft as it was sent, to give back if the send is undone.
    var draft: LocalDraftRecord?
    /// Set when a lookup could not tell whether it was sent.
    var isUnconfirmed: Bool?
    /// Set once another identity has taken the place of one the server refused, which is done only once.
    var isIdentityReplaced: Bool?
    /// The identity the server refused, until the current ones could be fetched to look for another.
    var refusedIdentityId: String?
    /// Set when it failed because `identityEmail` can't be sent from.
    var isSenderUnavailable: Bool?
    /// Set if a submission that may have been this send's was about to be canceled.
    var mayHaveHadSubmission: Bool?

    /// The server has accepted it, or may have: a lookup decides, and it isn't sent again before that.
    var mustNotBeSent: Bool { serverSubmissionId != nil || mayHaveHadSubmission == true }

    public var isCancelRequested: Bool {
        cancelRequested == true
    }

    public init(
        localDraftId: String? = nil,
        emailCreationId: String,
        existingServerEmailId: String? = nil,
        previousDraftServerEmailId: String? = nil,
        emailCreate: EmailCreate? = nil,
        identityId: String,
        identityEmail: String,
        rcptTo: [String],
        messageIdHeader: String,
        sendMode: SubmitSendMode,
        draftsMailboxId: String,
        sentMailboxId: String,
        scheduledMailboxId: String? = nil,
        serverSubmissionId: String? = nil,
        cancelRequested: Bool? = nil
    ) {
        self.localDraftId = localDraftId
        self.emailCreationId = emailCreationId
        self.existingServerEmailId = existingServerEmailId
        self.previousDraftServerEmailId = previousDraftServerEmailId
        self.emailCreate = emailCreate
        self.identityId = identityId
        self.identityEmail = identityEmail
        self.rcptTo = rcptTo
        self.messageIdHeader = messageIdHeader
        self.sendMode = sendMode
        self.draftsMailboxId = draftsMailboxId
        self.sentMailboxId = sentMailboxId
        self.scheduledMailboxId = scheduledMailboxId
        self.serverSubmissionId = serverSubmissionId
        self.cancelRequested = cancelRequested
    }
}

extension SubmitEmailPayload {
    /// The same send, submitting an email the server already has instead of creating one.
    func reusingServerEmail(_ serverEmailId: String) -> SubmitEmailPayload {
        var payload = SubmitEmailPayload(
            localDraftId: localDraftId,
            emailCreationId: emailCreationId,
            existingServerEmailId: serverEmailId,
            previousDraftServerEmailId: nil,
            // Not used to create it again, but to rebuild the draft if need be.
            emailCreate: emailCreate,
            identityId: identityId,
            identityEmail: identityEmail,
            rcptTo: rcptTo,
            messageIdHeader: messageIdHeader,
            sendMode: sendMode,
            draftsMailboxId: draftsMailboxId,
            sentMailboxId: sentMailboxId,
            scheduledMailboxId: scheduledMailboxId,
            serverSubmissionId: serverSubmissionId,
            cancelRequested: cancelRequested
        )
        payload.requestStarted = requestStarted
        payload.draft = draft
        payload.isUnconfirmed = isUnconfirmed
        payload.isIdentityReplaced = isIdentityReplaced
        payload.refusedIdentityId = refusedIdentityId
        payload.isSenderUnavailable = isSenderUnavailable
        payload.mayHaveHadSubmission = mayHaveHadSubmission
        return payload
    }
}

/// Snapshot of pre-request JMAP state tokens captured atomically when a mutation transitions to `inFlight`.
struct PreRequestStateSnapshot: Codable, Sendable, Equatable {
    var states: [String: String]

    init(_ states: [String: String] = [:]) {
        self.states = states
    }

    func state(for type: SyncDataType) -> String? {
        states[type.rawValue]
    }

    func encodeToString() -> String? {
        guard !states.isEmpty else { return nil }
        return StorageJSON.encode(states)
    }

    static func decode(from raw: String?, fallbackType: SyncDataType) -> PreRequestStateSnapshot {
        guard let raw, !raw.isEmpty else { return PreRequestStateSnapshot() }
        if let dict = StorageJSON.decode([String: String].self, from: raw) {
            return PreRequestStateSnapshot(dict)
        }
        return PreRequestStateSnapshot([fallbackType.rawValue: raw])
    }
}

/// A permanently failed change, or the outcome of a delayed undo, that the user should hear about.
public struct OutboxFailure: Sendable, Equatable {
    /// The raw value is the `attemptId` of the `failed` row holding the outcome until it is told.
    public enum UndoOutcome: String, Sendable, Equatable {
        case canceled = "undo-canceled"
        case alreadySent = "undo-too-late"
        /// The server refused to cancel, so it may still send it.
        case cancelFailed = "undo-refused"
    }

    /// Outbox rows to pass to `acknowledgeFailures` once told.
    public let ids: [String]
    public let isUnsentEmail: Bool
    /// The `local_drafts.clientId` of a failed send or draft upload.
    public let draftId: String?
    /// The email exists only as that local draft, which no list shows.
    public let isLocalOnly: Bool
    /// Set when this is not a failure but how an undone send turned out.
    public var undo: UndoOutcome? = nil
    /// Set for a send that may or may not have gone out: its subject.
    public var unconfirmedSubject: String? = nil
    /// Set for a send that failed because this address can't be sent from any more.
    public var unavailableSender: String? = nil
}

/// What the outbox has to tell the user at one moment.
public struct UntoldOutcomes: Sendable, Equatable {
    public var failures: [OutboxFailure] = []
    /// Rows with nothing left to tell, to be marked as told.
    var settledIds: [String] = []

    public init() {}

    public var isEmpty: Bool { failures.isEmpty && settledIds.isEmpty }
}

/// Summary returned after flushing the mutation outbox.
public struct OutboxFlushResult: Sendable, Equatable {
    public let processedCount: Int
    public let ackedCount: Int
    public let reconciledCount: Int
    public let retriedCount: Int
    public let failedCount: Int

    public init(
        processedCount: Int = 0,
        ackedCount: Int = 0,
        reconciledCount: Int = 0,
        retriedCount: Int = 0,
        failedCount: Int = 0
    ) {
        self.processedCount = processedCount
        self.ackedCount = ackedCount
        self.reconciledCount = reconciledCount
        self.retriedCount = retriedCount
        self.failedCount = failedCount
    }
}
