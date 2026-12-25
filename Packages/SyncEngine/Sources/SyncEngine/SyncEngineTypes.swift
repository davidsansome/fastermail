import Foundation
import JMAPClient
import Storage

/// Errors thrown by `SyncEngine` and its subcomponents.
public enum SyncEngineError: Error, Sendable, Equatable {
    case mailboxNotFound(String)
    case emailNotFound(String)
    case draftNotFound(String)
    /// None of the account's identities can send as this address, the one the user chose.
    case senderUnavailable(String)
    /// The draft doesn't say who it is from.
    case noSenderChosen
    case submissionNotFound(String)
    case delayedSendNotSupported
    case missingRecipients
    /// Something attached to the message has not reached the server.
    case attachmentsNotUploaded
    /// The file of an attachment that was never uploaded is gone.
    case attachedFileMissing
    case emptyMailboxForbidden(String)
    case invalidOperation(String)
    case jmapError(JMAPError)
}

extension SyncEngineError: LocalizedError {
    /// For those shown to the user as they are.
    public var errorDescription: String? {
        switch self {
        case .senderUnavailable(let address): "You can no longer send from \(address). Choose another address."
        case .noSenderChosen: "Choose an address to send from."
        default: nil
        }
    }
}

/// Why an email that was asked for is still without its body.
public enum MissingBodyReason: Sendable, Hashable {
    /// The request failed, or the body that came was cut off.
    case failed
    /// The server no longer has the email; the next sync removes it here too.
    case notFound
}

/// JMAP data type identifiers stored in `sync_states.dataType` and matched in `StateChange`.
public enum SyncDataType: String, CaseIterable, Codable, Sendable, Hashable {
    case mailbox = "Mailbox"
    case thread = "Thread"
    case email = "Email"
    case emailSubmission = "EmailSubmission"
    case identity = "Identity"
    case contactCard = "ContactCard"
    /// Not a JMAP type: the row marks that `fetchOlderEmailsIfNeeded` has finished.
    case olderEmail = "OlderEmail"
    /// Not a JMAP type: the row marks that the stored threads are queued for completion.
    case threadSweep = "ThreadSweep"
}

/// Determinate progress reported during bootstrap, large incremental syncs, or history pagination.
public struct SyncProgress: Equatable, Sendable {
    public let completed: Int
    public let total: Int
    public let hasMore: Bool

    public init(completed: Int, total: Int, hasMore: Bool = false) {
        self.completed = max(0, completed)
        self.total = max(0, total)
        self.hasMore = hasMore
    }

    /// Clamped completion fraction in `0.0...1.0` when `total > 0`, otherwise `nil`.
    public var fraction: Double? {
        guard total > 0 else { return nil }
        return min(1.0, max(0.0, Double(completed) / Double(total)))
    }
}

/// Lifecycle status of the sync engine.
public enum SyncStatus: Sendable, Equatable {
    case idle
    case bootstrapping(completed: Int, total: Int)
    case syncing(SyncProgress? = nil)
    case listening
    case offline
    /// `needsSignIn`: the server no longer accepts the token.
    case failed(String, needsSignIn: Bool = false)

    /// What to show for an error that ended a sync.
    public static func failure(_ error: any Error) -> SyncStatus {
        switch error {
        case JMAPError.unauthorized, SyncEngineError.jmapError(.unauthorized):
            .failed("Your sign-in has expired.", needsSignIn: true)
        default:
            .failed(error.localizedDescription)
        }
    }

    public var needsSignIn: Bool {
        if case .failed(_, needsSignIn: true) = self { return true }
        return false
    }

    /// True whenever the engine is running an incremental sync pass (with or without determinate progress).
    public var isSyncing: Bool {
        if case .syncing = self { return true }
        return false
    }
}

/// Configuration for `SyncEngine`, `DeltaSyncCoordinator`, `MutationOutbox`, and compose managers.
public struct SyncEngineConfiguration: Sendable {
    /// Rolling eager sync window duration (default: 90 days).
    public var rollingWindowSeconds: TimeInterval
    /// Most emails from before the window fetched unasked: from the Inbox, again from pinned mail, and
    /// by any one delta sync.
    public var maxOlderEagerEmails: Int
    /// Maximum email IDs fetched per `Email/query` page during bootstrap.
    public var bootstrapQueryPageSize: Int
    /// Maximum body bytes fetched during NSE lightweight sync.
    public var nseMaxBodyValueBytes: Int
    /// Maximum emails fetched per NSE wake.
    public var nseFetchLimit: Int
    /// How long the extension waits for bodies before announcing without them.
    public var nseBodyFetchTimeout: Duration
    /// Emails indexed for search in one write transaction. Small, so that the app's own writes don't
    /// wait long behind one.
    public var ftsBatchSize: Int
    /// Local draft auto-save debounce interval (default: 1.5s).
    public var draftAutoSaveDebounce: TimeInterval
    /// Lazy remote draft sync idle delay (default: 10s).
    public var draftRemoteSyncIdleDelay: TimeInterval
    /// Default Undo Send `HOLDFOR` duration in seconds (UI window = `defaultUndoSendDelaySeconds - undoWindowBufferSeconds`).
    public var defaultUndoSendDelaySeconds: Int
    /// Buffer subtracted from `HOLDFOR` for the UI cancel countdown so cancel requests arrive before release (default: 2s).
    public var undoWindowBufferSeconds: Int
    /// Base backoff delay in seconds for transient outbox errors.
    public var outboxBaseRetryDelay: TimeInterval
    /// Maximum backoff delay in seconds for transient outbox errors.
    public var outboxMaxRetryDelay: TimeInterval
    /// Maximum retries for a single mutation before marking it `.failed`.
    public var outboxMaxRetryCount: Int
    /// Backoff for retrying a failed sync and reconnecting the live event stream.
    public var liveRetryPolicy: JMAPEventSource.ReconnectPolicy
    /// How often the server is asked to ping the live event stream, which shows that it is still connected.
    public var livePingSeconds: Int
    /// Clock provider for deterministic testing.
    public var now: @Sendable () -> Date

    public init(
        rollingWindowSeconds: TimeInterval = 90 * 24 * 60 * 60,
        maxOlderEagerEmails: Int = 1000,
        bootstrapQueryPageSize: Int = 200,
        nseMaxBodyValueBytes: Int = 4096,
        nseFetchLimit: Int = 30,
        nseBodyFetchTimeout: Duration = .seconds(6),
        ftsBatchSize: Int = 10,
        draftAutoSaveDebounce: TimeInterval = 1.5,
        draftRemoteSyncIdleDelay: TimeInterval = 10.0,
        defaultUndoSendDelaySeconds: Int = 10,
        undoWindowBufferSeconds: Int = 2,
        outboxBaseRetryDelay: TimeInterval = 2.0,
        outboxMaxRetryDelay: TimeInterval = 300.0,
        outboxMaxRetryCount: Int = 8,
        liveRetryPolicy: JMAPEventSource.ReconnectPolicy = .init(initialDelay: 2, maxDelay: 60),
        livePingSeconds: Int = 60,
        now: @escaping @Sendable () -> Date = Date.init
    ) {
        self.rollingWindowSeconds = max(60, rollingWindowSeconds)
        self.maxOlderEagerEmails = max(0, maxOlderEagerEmails)
        self.bootstrapQueryPageSize = max(1, bootstrapQueryPageSize)
        self.nseMaxBodyValueBytes = max(256, nseMaxBodyValueBytes)
        self.nseFetchLimit = max(1, nseFetchLimit)
        self.nseBodyFetchTimeout = nseBodyFetchTimeout
        self.ftsBatchSize = max(1, ftsBatchSize)
        self.draftAutoSaveDebounce = max(0, draftAutoSaveDebounce)
        self.draftRemoteSyncIdleDelay = max(0, draftRemoteSyncIdleDelay)
        self.defaultUndoSendDelaySeconds = max(3, defaultUndoSendDelaySeconds)
        self.undoWindowBufferSeconds = max(0, undoWindowBufferSeconds)
        self.outboxBaseRetryDelay = max(0.05, outboxBaseRetryDelay)
        self.outboxMaxRetryDelay = max(outboxBaseRetryDelay, outboxMaxRetryDelay)
        self.outboxMaxRetryCount = max(1, outboxMaxRetryCount)
        self.liveRetryPolicy = liveRetryPolicy
        self.livePingSeconds = max(1, livePingSeconds)
        self.now = now
    }

    public static let `default` = SyncEngineConfiguration()
}

/// Summary returned after initial 90-day bootstrap sync.
public struct SyncBootstrapResult: Sendable, Equatable {
    public let mailboxCount: Int
    public let emailCount: Int
    public let identityCount: Int
    public let contactCount: Int
    public let submissionCount: Int
    public let oldestEagerSyncDate: Date

    public init(
        mailboxCount: Int,
        emailCount: Int,
        identityCount: Int,
        contactCount: Int,
        submissionCount: Int,
        oldestEagerSyncDate: Date
    ) {
        self.mailboxCount = mailboxCount
        self.emailCount = emailCount
        self.identityCount = identityCount
        self.contactCount = contactCount
        self.submissionCount = submissionCount
        self.oldestEagerSyncDate = oldestEagerSyncDate
    }
}

/// Summary returned after an incremental delta sync pass.
public struct DeltaSyncResult: Sendable, Equatable {
    public let mailboxesUpdated: Int
    public let mailboxesDestroyed: Int
    public let emailsCreatedOrUpdated: Int
    public let emailsDestroyed: Int
    public let outOfWindowUpdatesIgnored: Int
    public let submissionsUpdated: Int
    public let scheduledSubmissionsFinalized: Int
    public let identitiesUpdated: Int
    public let contactsUpdated: Int
    public let contactsSupported: Bool
    public let recalculatedTypes: Set<SyncDataType>

    public init(
        mailboxesUpdated: Int = 0,
        mailboxesDestroyed: Int = 0,
        emailsCreatedOrUpdated: Int = 0,
        emailsDestroyed: Int = 0,
        outOfWindowUpdatesIgnored: Int = 0,
        submissionsUpdated: Int = 0,
        scheduledSubmissionsFinalized: Int = 0,
        identitiesUpdated: Int = 0,
        contactsUpdated: Int = 0,
        contactsSupported: Bool = true,
        recalculatedTypes: Set<SyncDataType> = []
    ) {
        self.mailboxesUpdated = mailboxesUpdated
        self.mailboxesDestroyed = mailboxesDestroyed
        self.emailsCreatedOrUpdated = emailsCreatedOrUpdated
        self.emailsDestroyed = emailsDestroyed
        self.outOfWindowUpdatesIgnored = outOfWindowUpdatesIgnored
        self.submissionsUpdated = submissionsUpdated
        self.scheduledSubmissionsFinalized = scheduledSubmissionsFinalized
        self.identitiesUpdated = identitiesUpdated
        self.contactsUpdated = contactsUpdated
        self.contactsSupported = contactsSupported
        self.recalculatedTypes = recalculatedTypes
    }
}

/// Summary returned after on-demand older mail pagination.
public struct PaginationResult: Sendable, Equatable {
    public let fetchedCount: Int
    public let hasMore: Bool
    public let oldestReceivedAt: Date?

    public init(fetchedCount: Int, hasMore: Bool, oldestReceivedAt: Date?) {
        self.fetchedCount = fetchedCount
        self.hasMore = hasMore
        self.oldestReceivedAt = oldestReceivedAt
    }
}

/// Standard JMAP `Email/get` property sets used across bootstrap, delta, body fetch, and NSE.
public enum SyncEmailProperties: Sendable {
    /// Metadata + security/unsubscribe headers fetched during bootstrap & delta sync.
    public static let metadata: [String] = [
        EmailProperty.id,
        EmailProperty.blobId,
        EmailProperty.threadId,
        EmailProperty.mailboxIds,
        EmailProperty.keywords,
        EmailProperty.size,
        EmailProperty.receivedAt,
        EmailProperty.messageId,
        EmailProperty.inReplyTo,
        EmailProperty.references,
        EmailProperty.from,
        EmailProperty.to,
        EmailProperty.cc,
        EmailProperty.bcc,
        EmailProperty.replyTo,
        EmailProperty.subject,
        EmailProperty.sentAt,
        EmailProperty.hasAttachment,
        EmailProperty.preview,
        EmailProperty.headerListUnsubscribeAsURLs,
        EmailProperty.headerListUnsubscribePost,
        EmailProperty.headerAuthenticationResultsAll,
        EmailProperty.headerDKIMSignatureAll,
    ]

    /// Just enough to decide whether an email that isn't stored should be.
    public static let eagerSyncCheck: [String] = [
        EmailProperty.id,
        EmailProperty.mailboxIds,
        EmailProperty.keywords,
        EmailProperty.receivedAt,
    ]

    /// What can change about a stored email.
    public static let mutable: [String] = [
        EmailProperty.id,
        EmailProperty.mailboxIds,
        EmailProperty.keywords,
    ]

    /// Full message properties fetched on-demand when opening an email or thread.
    public static let fullBody: [String] = metadata + [
        EmailProperty.bodyStructure,
        EmailProperty.bodyValues,
        EmailProperty.textBody,
        EmailProperty.htmlBody,
        EmailProperty.attachments,
    ]

    /// Body-only properties for prefetching emails whose metadata is already stored.
    public static let bodyOnly: [String] = [
        EmailProperty.id,
        EmailProperty.bodyStructure,
        EmailProperty.bodyValues,
        EmailProperty.textBody,
        EmailProperty.htmlBody,
        EmailProperty.attachments,
    ]

    /// Used by the Notification Service Extension: all the metadata, since opening a row it inserted only
    /// downloads the body, plus the capped text body.
    public static let nse: [String] = metadata + [
        EmailProperty.bodyValues,
        EmailProperty.textBody,
    ]
}
