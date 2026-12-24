import DesignSystem
import Foundation
import GRDB
import HTMLRendering
import Observation
import Storage

/// App-level settings that affect how every thread renders.
struct ThreadRenderSettings: Sendable {
    let accountId: String?
    let accountEmail: String?
    let isDarkMode: Bool
    let isCompactWidth: Bool
    let trackerBlockingEnabled: Bool
    let loadRemoteImagesAutomatically: Bool
    let workerBaseURL: String
    let proxyKeyFingerprint: String
    let imageProxy: ImageProxy
    let attachmentCache: AttachmentDiskCache

    @MainActor
    init(environment: AppEnvironment, isDarkMode: Bool, isCompactWidth: Bool) {
        accountId = environment.accountId
        accountEmail = environment.accountEmail
        self.isDarkMode = isDarkMode
        self.isCompactWidth = isCompactWidth
        trackerBlockingEnabled = environment.settings.trackerBlockingEnabled
        loadRemoteImagesAutomatically = environment.settings.loadRemoteImagesAutomatically
        workerBaseURL = environment.settings.workerBaseURLString
        proxyKeyFingerprint = ThreadProxyFactory.proxyKeyFingerprint(environment: environment)
        imageProxy = ThreadProxyFactory.imageProxy(environment: environment)
        attachmentCache = environment.attachmentCache
    }
}

/// A thread's stored emails, oldest first, and the account's mailboxes.
struct ThreadContent: Equatable, Sendable {
    let emails: [EmailRecord]
    let mailboxes: [MailboxRecord]

    static func fetch(accountId: String, threadId: String, in db: Database) throws -> ThreadContent {
        ThreadContent(
            emails: try EmailRecord.fetchAll(
                db,
                sql: "SELECT * FROM emails WHERE accountId = ? AND threadId = ? ORDER BY receivedAt ASC",
                arguments: [accountId, threadId]
            ),
            mailboxes: try MailboxRecord.fetchAll(
                db,
                sql: "SELECT * FROM mailboxes WHERE accountId = ? ORDER BY sortOrder ASC, name ASC, id ASC",
                arguments: [accountId]
            )
        )
    }
}

/// What a thread's heading and build key take from its stored content. Parsing every email and building
/// the mailbox tree, so the open thread works it out once per load.
struct ThreadHeading: Sendable {
    let emailIds: [String]
    let subject: String
    /// Label/folder pills displayed under the thread subject.
    let labels: [DisplayMailboxItem]
    let labelSignature: String
    let draftSignature: String

    init(emails: [EmailRecord], mailboxes: [MailboxRecord]) {
        emailIds = emails.map(\.id)
        let raw = emails.first?.subject.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        subject = raw.isEmpty ? "(No Subject)" : raw

        var appliedIds = Set<String>()
        for email in emails {
            appliedIds.formUnion(email.parsedMailboxIds)
        }
        let matching = DisplayMailboxItem.buildHierarchy(from: mailboxes).filter { item in
            guard appliedIds.contains(item.mailbox.id) else { return false }
            let role = item.mailbox.role?.lowercased()
            // Always show custom labels, plus Inbox / Junk / Trash / Scheduled so location is clear.
            return role == nil
                || role == StorageConstants.MailboxRole.inbox
                || role == StorageConstants.MailboxRole.junk
                || role == StorageConstants.MailboxRole.trash
                || role == StorageConstants.MailboxRole.scheduled
        }
        // Order custom labels before Inbox so semantic labels stand out.
        labels = matching.sorted { lhs, rhs in
            if lhs.isSystemMailbox != rhs.isSystemMailbox {
                return !lhs.isSystemMailbox
            }
            return lhs.mailbox.sortOrder < rhs.mailbox.sortOrder
        }
        labelSignature = labels
            .map { "\($0.mailbox.id):\($0.mailbox.name):\($0.mailbox.localColor ?? "")" }
            .joined(separator: "|")
        draftSignature = emails.map { "\($0.id):\($0.isDraft ? 1 : 0)" }.joined(separator: ",")
    }
}

extension ThreadRenderState.BuildKey {
    /// Costs nothing to speak of: the parsing is in `heading`, and the Keychain reads in `settings`.
    init(
        threadId: String?,
        heading: ThreadHeading,
        settings: ThreadRenderSettings,
        askedRemoteImages: Bool,
        askedDirectImages: Bool,
        reloadGeneration: Int
    ) {
        self.init(
            threadId: threadId,
            emailIds: heading.emailIds,
            subject: heading.subject,
            labelSignature: heading.labelSignature,
            draftSignature: heading.draftSignature,
            isDarkMode: settings.isDarkMode,
            isCompactWidth: settings.isCompactWidth,
            trackerBlockingEnabled: settings.trackerBlockingEnabled,
            loadRemoteImagesAutomatically: settings.loadRemoteImagesAutomatically,
            needsRemoteProxyCSP: settings.imageProxy.loads(
                automatically: settings.loadRemoteImagesAutomatically,
                asked: askedRemoteImages,
                askedDirectly: askedDirectImages
            ),
            imageProxy: settings.imageProxy.mode,
            workerBaseURL: settings.workerBaseURL,
            proxyKeyFingerprint: settings.proxyKeyFingerprint,
            reloadGeneration: reloadGeneration
        )
    }
}

/// The open thread's `ThreadRenderSettings`, made again only when something they come from changes, so
/// that the view's body doesn't read the Keychain each time it is evaluated.
@MainActor
@Observable
final class ThreadRenderSettingsCache {
    /// All observable, so the view that asks is still redrawn when one changes.
    struct Inputs: Equatable {
        let accountId: String?
        let accountEmail: String?
        let isDarkMode: Bool
        let isCompactWidth: Bool
        let trackerBlockingEnabled: Bool
        let loadRemoteImagesAutomatically: Bool
        let imageProxyEnabled: Bool
        let workerBaseURL: String
        /// The app's copy of the Keychain's key, set whenever one is stored.
        let deviceProxyKey: String

        @MainActor
        init(environment: AppEnvironment, isDarkMode: Bool, isCompactWidth: Bool) {
            accountId = environment.accountId
            accountEmail = environment.accountEmail
            self.isDarkMode = isDarkMode
            self.isCompactWidth = isCompactWidth
            trackerBlockingEnabled = environment.settings.trackerBlockingEnabled
            loadRemoteImagesAutomatically = environment.settings.loadRemoteImagesAutomatically
            imageProxyEnabled = environment.settings.imageProxyEnabled
            workerBaseURL = environment.settings.workerBaseURLString
            deviceProxyKey = environment.settings.deviceProxyKey
        }
    }

    /// Observed, so that asking for a retry redraws the view.
    private var retries = 0
    @ObservationIgnored private var cached: (inputs: Inputs, retries: Int, settings: ThreadRenderSettings)?

    /// For returning to the app: a Keychain that couldn't be read may be readable now.
    func retryIfProxyUnavailable() {
        if cached?.settings.imageProxy.mode == .unavailable {
            retries += 1
        }
    }

    func settings(
        environment: AppEnvironment,
        isDarkMode: Bool,
        isCompactWidth: Bool
    ) -> ThreadRenderSettings {
        let inputs = Inputs(environment: environment, isDarkMode: isDarkMode, isCompactWidth: isCompactWidth)
        let retries = retries
        if let cached, cached.inputs == inputs, cached.retries == retries {
            return cached.settings
        }
        let settings = ThreadRenderSettings(
            environment: environment, isDarkMode: isDarkMode, isCompactWidth: isCompactWidth
        )
        cached = (inputs, retries, settings)
        return settings
    }
}

/// What the open thread's controls take from its stored content, worked out once per load rather than
/// each time the view's body is evaluated.
struct ThreadFacts: Sendable {
    let heading: ThreadHeading
    let isUnread: Bool
    let isPinned: Bool
    let isInJunk: Bool
    /// Whether any message is in the Inbox, so that there is something to archive.
    let isInInbox: Bool
    let canReportSpam: Bool
    let inlineCIDParts: [EmailAttachmentValue]
    /// Only the messages that offer a way to unsubscribe.
    private let unsubscribeDecisions: [String: UnsubscribeDecision]
    let latestUnsubscribableId: String?
    private let deletePlanElsewhere: ThreadDeletePlan
    /// By the Trash or Spam mailbox being viewed.
    private let deletePlans: [String: ThreadDeletePlan]

    init(emails: [EmailRecord], mailboxes: [MailboxRecord], debugLoopbackSessionURL: URL? = nil) {
        heading = ThreadHeading(emails: emails, mailboxes: mailboxes)
        isUnread = emails.contains(where: \.isUnread)
        isPinned = emails.contains(where: \.isPinned)
        let mailboxesById = Dictionary(mailboxes.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let inboxId = mailboxes.first { $0.role?.lowercased() == StorageConstants.MailboxRole.inbox }?.id
        isInInbox = inboxId.map { id in emails.contains { $0.parsedMailboxIds.contains(id) } } ?? false
        isInJunk = emails.contains { $0.isMarkedSpam(mailboxesById: mailboxesById) }
        canReportSpam = !SpamActionScope.reportable(emails, mailboxes: mailboxes).isEmpty

        var seen = Set<String>()
        inlineCIDParts = emails.flatMap(\.allInlineCIDParts).filter { part in
            let id = CIDURLUtility.normalizeContentID(
                part.cid?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            ).lowercased()
            return seen.insert(id).inserted
        }

        var decisions: [String: UnsubscribeDecision] = [:]
        for email in emails {
            let decision = ThreadUnsubscribeEvaluator.evaluate(
                email: email, debugLoopbackSessionURL: debugLoopbackSessionURL
            )
            if decision != .unavailable {
                decisions[email.id] = decision
            }
        }
        unsubscribeDecisions = decisions
        latestUnsubscribableId = emails.last { decisions[$0.id] != nil }?.id

        deletePlanElsewhere = ThreadDeletePlan.resolve(destination: nil, emails: emails, mailboxes: mailboxes)
        deletePlans = Dictionary(
            mailboxes.filter(\.isTrashOrJunk).map {
                ($0.id, ThreadDeletePlan.resolve(destination: .mailbox(id: $0.id), emails: emails, mailboxes: mailboxes))
            },
            uniquingKeysWith: { first, _ in first }
        )
    }

    func unsubscribeDecision(for emailId: String) -> UnsubscribeDecision {
        unsubscribeDecisions[emailId] ?? .unavailable
    }

    func deletePlan(for destination: SidebarDestination?) -> ThreadDeletePlan {
        if case .mailbox(let id) = destination, let plan = deletePlans[id] {
            return plan
        }
        return deletePlanElsewhere
    }
}

/// Everything that determines a thread's rendered HTML, and the cache key identifying it.
///
/// Shared by `ThreadDetailView` and `VisibleThreadPreloader` so that a document rendered ahead of time is
/// found under exactly the key the view looks up when the thread opens.
struct ThreadRenderState: Sendable {
    struct BuildKey: Hashable, Sendable {
        let threadId: String?
        let emailIds: [String]
        let subject: String
        let labelSignature: String
        let draftSignature: String
        let isDarkMode: Bool
        let isCompactWidth: Bool
        let trackerBlockingEnabled: Bool
        let loadRemoteImagesAutomatically: Bool
        let needsRemoteProxyCSP: Bool
        let imageProxy: ImageProxy.Mode
        let workerBaseURL: String
        let proxyKeyFingerprint: String
        let reloadGeneration: Int
    }

    struct CacheKey: Hashable, Sendable {
        let build: BuildKey
        let expanded: [String]
        let quotedOpen: [String]
        let recipientsOpen: [String]
        let forceLight: [String]
        /// How each message without its body stands, so that no document outlives that.
        let missingBodies: [String]
        let loadRemoteImages: [String]
        let directImages: [String]
        let accountId: String?
        let accountEmail: String?
        let emailStates: [String]
    }

    let settings: ThreadRenderSettings
    let threadId: String?
    /// Oldest first.
    let emails: [EmailRecord]
    let mailboxes: [MailboxRecord]
    let expandedIds: Set<String>
    var quotedOpenIds: Set<String> = []
    var recipientsOpenIds: Set<String> = []
    var forceLightModeIds: Set<String> = []
    var bodyFetches = MessageBodyFetches()
    var isOffline = false
    var loadRemoteImagesIds: Set<String> = []
    /// Messages the user chose to load without the proxy while it was unavailable.
    var directImagesIds: Set<String> = []
    var reloadGeneration = 0
    /// Digests made when the emails were loaded, so their bodies aren't hashed again.
    var digests: [String: EmailDigest] = [:]

    /// The state in which `ThreadDetailView` first shows a thread, or `nil` if a body still has to be downloaded.
    static func initial(
        threadId: String,
        content: ThreadContent,
        settings: ThreadRenderSettings,
        digests: [String: EmailDigest] = [:]
    ) -> ThreadRenderState? {
        guard !content.emails.isEmpty, content.emails.allSatisfy(\.bodyFetched) else { return nil }
        let presentation = ThreadInitialPresentation.compute(
            emails: content.emails.map { (id: $0.id, isUnread: $0.isUnread, isDraft: $0.isDraft) }
        )
        return ThreadRenderState(
            settings: settings,
            threadId: threadId,
            emails: content.emails,
            mailboxes: content.mailboxes,
            expandedIds: presentation.expandedIds,
            digests: digests
        )
    }

    func digest(for email: EmailRecord) -> EmailDigest {
        digests[email.id] ?? EmailDigest(email)
    }

    func bodyStatus(of email: EmailRecord) -> MessageBodyStatus {
        bodyFetches.status(id: email.id, bodyFetched: email.bodyFetched, isOffline: isOffline)
    }

    static func attachmentKey(for digest: EmailDigest, attachmentCache: AttachmentDiskCache) -> String {
        guard !digest.visibleBlobIds.isEmpty else { return "\(digest.attachmentsHash)" }
        let cachedFlags = digest.visibleBlobIds
            .map { "\($0):\(attachmentCache.contains(blobId: $0) ? 1 : 0)" }
            .joined(separator: ",")
        return "\(digest.attachmentsHash)|\(cachedFlags)"
    }

    var heading: ThreadHeading {
        ThreadHeading(emails: emails, mailboxes: mailboxes)
    }

    var buildKey: BuildKey {
        BuildKey(
            threadId: threadId,
            heading: heading,
            settings: settings,
            askedRemoteImages: !loadRemoteImagesIds.isEmpty,
            askedDirectImages: !directImagesIds.isEmpty,
            reloadGeneration: reloadGeneration
        )
    }

    var cacheKey: CacheKey {
        CacheKey(
            build: buildKey,
            expanded: expandedIds.sorted(),
            quotedOpen: quotedOpenIds.sorted(),
            recipientsOpen: recipientsOpenIds.sorted(),
            forceLight: forceLightModeIds.sorted(),
            missingBodies: emails.filter { !$0.bodyFetched }.map { "\($0.id):\(bodyStatus(of: $0))" },
            loadRemoteImages: loadRemoteImagesIds.sorted(),
            directImages: directImagesIds.sorted(),
            accountId: settings.accountId,
            accountEmail: settings.accountEmail,
            emailStates: emails.map { email in
                let digest = digest(for: email)
                let attachments = Self.attachmentKey(for: digest, attachmentCache: settings.attachmentCache)
                return "\(email.id):\(email.isUnread):\(email.isPinned):\(email.isDraft):\(email.bodyFetched):\(digest.bodyHash):\(attachments)"
            }
        )
    }

    func renderItem(for email: EmailRecord) -> ThreadMessageRenderItem {
        let isDarkMode = settings.isDarkMode
        let senderToken = ThemePalette.labelColor(for: email.senderDisplayName)
        let summary = ThreadFormatting.recipientSummary(
            to: email.parsedTo,
            cc: email.parsedCc,
            myEmail: settings.accountEmail
        )
        let attachments = email.visibleAttachments.map { att in
            ThreadAttachmentItem(
                blobId: att.blobId,
                filename: att.name ?? "Attachment",
                byteCount: att.size,
                mimeType: att.type,
                isDownloaded: settings.attachmentCache.contains(blobId: att.blobId)
            )
        }

        return ThreadMessageRenderItem(
            emailId: email.id,
            senderName: email.senderDisplayName,
            senderEmail: email.primarySender.email,
            senderInitials: email.senderInitials,
            avatarBackgroundHex: (isDarkMode ? senderToken.background.dark : senderToken.background.light).hexString,
            avatarTextHex: (isDarkMode ? senderToken.foreground.dark : senderToken.foreground.light).hexString,
            recipientSummary: !summary.isEmpty ? summary : email.primarySender.email,
            toDisplay: email.parsedTo.isEmpty ? nil : ThreadFormatting.formattedAddressList(email.parsedTo),
            ccDisplay: email.parsedCc.isEmpty ? nil : ThreadFormatting.formattedAddressList(email.parsedCc),
            fullDateDisplay: ThreadFormatting.fullTimestamp(for: email.receivedAt),
            compactTimestamp: ThreadFormatting.compactTimestamp(for: email.receivedAt),
            collapsedSnippet: email.collapsedSnippet,
            isUnread: email.isUnread,
            isPinned: email.isPinned,
            isExpanded: expandedIds.contains(email.id),
            canCollapse: emails.count > 1,
            bodyStatus: bodyStatus(of: email),
            forceLightMode: forceLightModeIds.contains(email.id),
            showQuotedText: quotedOpenIds.contains(email.id),
            loadRemoteImages: settings.imageProxy.loads(
                automatically: settings.loadRemoteImagesAutomatically,
                asked: loadRemoteImagesIds.contains(email.id),
                askedDirectly: directImagesIds.contains(email.id)
            ),
            htmlBody: email.htmlBody,
            textBody: email.textBody,
            preview: email.preview,
            subject: email.subject,
            hasReplyHeader: email.id != emails.first?.id,
            attachments: attachments,
            isRecipientsOpen: recipientsOpenIds.contains(email.id),
            isDraft: email.isDraft
        )
    }

    func renderInput() -> ThreadDocumentRenderInput {
        let isDark = settings.isDarkMode
        let heading = heading
        return ThreadDocumentRenderInput(
            subject: heading.subject,
            labels: heading.labels.map { item in
                let token = item.pillColor
                return ThreadHTMLBadge(
                    name: item.mailbox.name,
                    backgroundHex: (isDark ? token.background.dark : token.background.light).hexString,
                    textHex: (isDark ? token.foreground.dark : token.foreground.light).hexString
                )
            },
            isDarkMode: isDark,
            isCompactWidth: settings.isCompactWidth,
            trackerBlockingEnabled: settings.trackerBlockingEnabled,
            imageProxy: settings.imageProxy,
            messages: emails.map(renderItem(for:))
        )
    }
}
