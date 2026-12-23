import DesignSystem
import Foundation
import GRDB
import HTMLRendering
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
            mailboxes: try fetchMailboxes(accountId: accountId, in: db)
        )
    }

    static func fetchMailboxes(accountId: String, in db: Database) throws -> [MailboxRecord] {
        try MailboxRecord.fetchAll(
            db,
            sql: "SELECT * FROM mailboxes WHERE accountId = ? ORDER BY sortOrder ASC, name ASC",
            arguments: [accountId]
        )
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
        let loadingBodies: [String]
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
    var fetchingBodyIds: Set<String> = []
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

    var subject: String {
        let raw = emails.first?.subject.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return raw.isEmpty ? "(No Subject)" : raw
    }

    /// Label/folder pills displayed under the thread subject.
    var displayedLabels: [DisplayMailboxItem] {
        var appliedIds = Set<String>()
        for email in emails {
            appliedIds.formUnion(email.parsedMailboxIds)
        }

        let allItems = DisplayMailboxItem.buildHierarchy(from: mailboxes)
        let matching = allItems.filter { item in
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
        return matching.sorted { lhs, rhs in
            if lhs.isSystemMailbox != rhs.isSystemMailbox {
                return !lhs.isSystemMailbox
            }
            return lhs.mailbox.sortOrder < rhs.mailbox.sortOrder
        }
    }

    static func attachmentKey(for digest: EmailDigest, attachmentCache: AttachmentDiskCache) -> String {
        guard !digest.visibleBlobIds.isEmpty else { return "\(digest.attachmentsHash)" }
        let cachedFlags = digest.visibleBlobIds
            .map { "\($0):\(attachmentCache.contains(blobId: $0) ? 1 : 0)" }
            .joined(separator: ",")
        return "\(digest.attachmentsHash)|\(cachedFlags)"
    }

    var buildKey: BuildKey {
        BuildKey(
            threadId: threadId,
            emailIds: emails.map(\.id),
            subject: subject,
            labelSignature: displayedLabels
                .map { "\($0.mailbox.id):\($0.mailbox.name):\($0.mailbox.localColor ?? "")" }
                .joined(separator: "|"),
            draftSignature: emails.map { "\($0.id):\($0.isDraft ? 1 : 0)" }.joined(separator: ","),
            isDarkMode: settings.isDarkMode,
            isCompactWidth: settings.isCompactWidth,
            trackerBlockingEnabled: settings.trackerBlockingEnabled,
            loadRemoteImagesAutomatically: settings.loadRemoteImagesAutomatically,
            needsRemoteProxyCSP: settings.imageProxy.loads(
                automatically: settings.loadRemoteImagesAutomatically,
                asked: !loadRemoteImagesIds.isEmpty,
                askedDirectly: !directImagesIds.isEmpty
            ),
            imageProxy: settings.imageProxy.mode,
            workerBaseURL: settings.workerBaseURL,
            proxyKeyFingerprint: settings.proxyKeyFingerprint,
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
            loadingBodies: fetchingBodyIds.sorted(),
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
            isLoadingBody: fetchingBodyIds.contains(email.id) && !email.bodyFetched,
            bodyFetched: email.bodyFetched,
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
        return ThreadDocumentRenderInput(
            subject: subject,
            labels: displayedLabels.map { item in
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
