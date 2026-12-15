import DesignSystem
import GRDB
import HTMLRendering
import JMAPClient
import Storage
import SwiftUI
import SyncEngine
import UIKit

/// Fastmail-inspired local-first thread detail view with expandable conversation cards,
/// hardened pre-warmed `WKWebView` body rendering, DKIM-gated unsubscribe, attachments,
/// and optimistic action toolbar.
public struct ThreadDetailView: View {
    @Environment(AppEnvironment.self) private var environment
    @Environment(AppRouter.self) private var router
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass

    public let threadId: String?

    @State private var emails: [EmailRecord] = []
    @State private var priorMessagesByEmailId: [String: [PriorThreadMessage]] = [:]
    @State private var mailboxes: [MailboxRecord] = []
    @State private var hasLoadedOnce = false
    @State private var expandedEmailIds: Set<String> = []
    @State private var initializedExpansionThreadId: String?
    @State private var autoScrolledThreadId: String?
    @State private var postBodyAutoScrolledThreadId: String?
    @State private var userInteractedWithExpansion = false
    @State private var autoMarkedReadThreadId: String?
    @State private var fetchingBodyIds: Set<String> = []
    @State private var unsubscribedEmailIds: Set<String> = []
    @State private var forceLightModeEmailIds: Set<String> = []

    private enum PickerSheetMode: Identifiable {
        case labels
        case moveTo

        var id: String {
            switch self {
            case .labels: return "labels"
            case .moveTo: return "moveTo"
            }
        }

        var mailboxMode: MailboxMode {
            switch self {
            case .labels: return .labels
            case .moveTo: return .folders
            }
        }
    }

    @State private var activePickerSheet: PickerSheetMode?
    @State private var showDeleteConfirmation = false
    @State private var suspiciousLinkWarning: SuspiciousLinkWarning?
    @State private var observationCancellable: AnyDatabaseCancellable?

    public init(threadId: String?) {
        self.threadId = threadId
    }

    // MARK: - Derived Thread State

    private var mailboxesById: [String: MailboxRecord] {
        Dictionary(uniqueKeysWithValues: mailboxes.map { ($0.id, $0) })
    }

    private var threadSubject: String {
        let raw = emails.first?.subject.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return raw.isEmpty ? "(No Subject)" : raw
    }

    private var isThreadUnread: Bool {
        emails.contains(where: \.isUnread)
    }

    private var isThreadPinned: Bool {
        emails.contains(where: \.isPinned)
    }

    private var isThreadInJunk: Bool {
        let lookup = mailboxesById
        return emails.contains { $0.isMarkedSpam(mailboxesById: lookup) }
    }

    private var isThreadInTrash: Bool {
        let lookup = mailboxesById
        return !emails.isEmpty && emails.allSatisfy { $0.isInTrash(mailboxesById: lookup) }
    }

    private var isPermanentDeleteContext: Bool {
        isThreadInTrash || isThreadInJunk
    }

    /// Label/folder pills displayed under the thread subject.
    private var displayedThreadLabels: [DisplayMailboxItem] {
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

    // MARK: - Body

    public var body: some View {
        Group {
            if let threadId {
                threadContent(threadId: threadId)
            } else {
                EmptyMailboxView(
                    systemImage: "envelope.open",
                    title: "Select a conversation",
                    message: "Choose a message from the list to read, reply, or organize it.",
                    accessibilityIdentifier: "threadDetail.empty"
                )
            }
        }
        .background(ThemePalette.backgroundPrimary)
        .navigationBarTitleDisplayMode(.inline)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if threadId != nil, !emails.isEmpty {
                bottomActionToolbar
            }
        }
        .sheet(item: $activePickerSheet) { sheetMode in
            if let threadId {
                LabelFolderPickerSheet(
                    threadId: threadId,
                    emails: emails,
                    mailboxes: mailboxes,
                    mode: sheetMode.mailboxMode
                )
                .presentationDetents([.medium, .large])
            }
        }
        .confirmationDialog(
            isPermanentDeleteContext ? "Delete Conversation Forever?" : "Move Conversation to Trash?",
            isPresented: $showDeleteConfirmation,
            titleVisibility: .visible
        ) {
            Button(isPermanentDeleteContext ? "Delete Forever" : "Move to Trash", role: .destructive) {
                performDelete()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(
                isPermanentDeleteContext
                    ? "This conversation will be permanently removed from your account."
                    : "All messages in this conversation will be moved to Trash."
            )
        }
        .alert(
            "Check Link Destination",
            isPresented: Binding(
                get: { suspiciousLinkWarning != nil },
                set: { if !$0 { suspiciousLinkWarning = nil } }
            )
        ) {
            Button("Open in Safari", role: .destructive) {
                if let url = suspiciousLinkWarning?.destinationURL {
                    UIApplication.shared.open(url)
                }
                suspiciousLinkWarning = nil
            }
            .accessibilityIdentifier("threadDetail.phishingAlert.openAnyway")

            Button("Cancel", role: .cancel) {
                suspiciousLinkWarning = nil
            }
            .accessibilityIdentifier("threadDetail.phishingAlert.cancel")
        } message: {
            if let warning = suspiciousLinkWarning {
                Text("\(warning.reason)\n\nFull URL:\n\(warning.destinationURL.absoluteString)")
            }
        }
        .task(id: ObservationKey(accountId: environment.accountId, threadId: threadId)) {
            startObservingThread()
        }
        .onDisappear {
            observationCancellable?.cancel()
            observationCancellable = nil
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("threadDetail.root")
    }

    private struct ObservationKey: Equatable {
        let accountId: String?
        let threadId: String?
    }

    private struct AutoScrollKey: Equatable {
        let threadId: String?
        let initializedThreadId: String?
        let emailCount: Int
    }

    /// Groups consecutive collapsed messages into unified zero-gap stacked containers,
    /// while keeping each expanded message as a standalone card with stable identity.
    private enum ThreadRenderBlock: Identifiable {
        case collapsedRun([EmailRecord])
        case expanded(EmailRecord)

        var id: String {
            switch self {
            case .collapsedRun(let run):
                return "collapsed-\(run.first?.id ?? "")"
            case .expanded(let email):
                return "expanded-\(email.id)"
            }
        }
    }

    private var threadRenderBlocks: [ThreadRenderBlock] {
        var blocks: [ThreadRenderBlock] = []
        var pendingCollapsed: [EmailRecord] = []

        for email in emails {
            if expandedEmailIds.contains(email.id) {
                if !pendingCollapsed.isEmpty {
                    blocks.append(.collapsedRun(pendingCollapsed))
                    pendingCollapsed.removeAll(keepingCapacity: true)
                }
                blocks.append(.expanded(email))
            } else {
                pendingCollapsed.append(email)
            }
        }

        if !pendingCollapsed.isEmpty {
            blocks.append(.collapsedRun(pendingCollapsed))
        }

        return blocks
    }

    // MARK: - Thread Content

    @ViewBuilder
    private func threadContent(threadId: String) -> some View {
        if emails.isEmpty {
            if hasLoadedOnce {
                EmptyMailboxView(
                    systemImage: "tray",
                    title: "Conversation unavailable",
                    message: "This conversation may have been moved or deleted.",
                    accessibilityIdentifier: "threadDetail.unavailable"
                )
            } else {
                VStack(spacing: DesignMetrics.spacingMD) {
                    ProgressView()
                        .tint(ThemePalette.accent)
                    Text("Loading conversation…")
                        .font(Typography.emptyStateBody)
                        .foregroundStyle(ThemePalette.textSecondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(ThemePalette.backgroundPrimary)
                .accessibilityIdentifier("threadDetail.loading")
            }
        } else {
            ScrollViewReader { scrollProxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: DesignMetrics.spacingMD) {
                        threadHeader

                        ForEach(threadRenderBlocks) { block in
                            switch block {
                            case .collapsedRun(let collapsedEmails):
                                CollapsedMessageStackView(emails: collapsedEmails) { email in
                                    toggleExpansion(for: email)
                                }
                            case .expanded(let email):
                                let priorMessages = priorMessagesByEmailId[email.id] ?? []
                                MessageCardView(
                                    email: email,
                                    priorMessages: priorMessages,
                                    hasReplyHeader: !priorMessages.isEmpty,
                                    canCollapse: emails.count > 1,
                                    isExpanded: true,
                                    isLoadingBody: fetchingBodyIds.contains(email.id),
                                    isUnsubscribed: unsubscribedEmailIds.contains(email.id),
                                    forceLightMode: forceLightModeEmailIds.contains(email.id),
                                    onToggleExpand: {
                                        toggleExpansion(for: email)
                                    },
                                    onToggleLightMode: {
                                        withAnimation(.easeInOut(duration: 0.2)) {
                                            if forceLightModeEmailIds.contains(email.id) {
                                                forceLightModeEmailIds.remove(email.id)
                                            } else {
                                                forceLightModeEmailIds.insert(email.id)
                                            }
                                        }
                                    },
                                    onMarkUnsubscribed: {
                                        unsubscribedEmailIds.insert(email.id)
                                    },
                                    onReply: {
                                        router.presentCompose(.reply(emailId: email.id, threadId: email.threadId))
                                    },
                                    onReplyAll: {
                                        router.presentCompose(.replyAll(emailId: email.id, threadId: email.threadId))
                                    },
                                    onForward: {
                                        router.presentCompose(.forward(emailId: email.id, threadId: email.threadId))
                                    },
                                    onSuspiciousLink: { warning in
                                        suspiciousLinkWarning = warning
                                    },
                                    onInitialBodyMeasured: {
                                        guard postBodyAutoScrolledThreadId != threadId,
                                              !userInteractedWithExpansion,
                                              initializedExpansionThreadId == threadId,
                                              let firstExpandedIndex = emails.firstIndex(where: { expandedEmailIds.contains($0.id) }),
                                              firstExpandedIndex > 0,
                                              emails[firstExpandedIndex].id == email.id else {
                                            return
                                        }
                                        postBodyAutoScrolledThreadId = threadId
                                        let anchorEmailId = emails[firstExpandedIndex - 1].id
                                        Task { @MainActor in
                                            await Task.yield()
                                            scrollProxy.scrollTo(anchorEmailId, anchor: .top)
                                        }
                                    }
                                )
                                .id(email.id)
                            }
                        }
                    }
                    .padding(.horizontal, DesignMetrics.spacingLG)
                    .padding(.top, DesignMetrics.spacingMD)
                    .padding(.bottom, DesignMetrics.spacingXL)
                }
                .background(ThemePalette.backgroundPrimary)
                .accessibilityIdentifier("threadDetail.scrollView")
                .task(
                    id: AutoScrollKey(
                        threadId: threadId,
                        initializedThreadId: initializedExpansionThreadId,
                        emailCount: emails.count
                    )
                ) {
                    guard autoScrolledThreadId != threadId,
                          !userInteractedWithExpansion,
                          initializedExpansionThreadId == threadId,
                          !emails.isEmpty else {
                        return
                    }
                    autoScrolledThreadId = threadId

                    guard let firstExpandedIndex = emails.firstIndex(where: { expandedEmailIds.contains($0.id) }),
                          firstExpandedIndex > 0 else {
                        return
                    }

                    // Position the immediately preceding collapsed row at the top (~52pt above the first
                    // expanded message) so collapsed context peeks visibly above it.
                    let anchorEmailId = emails[firstExpandedIndex - 1].id
                    await Task.yield()
                    try? await Task.sleep(for: .milliseconds(60))
                    guard !Task.isCancelled, !userInteractedWithExpansion else { return }
                    scrollProxy.scrollTo(anchorEmailId, anchor: .top)
                }
            }
        }
    }

    // MARK: - Thread Subject & Label Pills Header

    private var threadHeader: some View {
        VStack(alignment: .leading, spacing: DesignMetrics.spacingSM) {
            HStack(alignment: .top, spacing: DesignMetrics.spacingSM) {
                Text(threadSubject)
                    .font(Typography.messageSubject)
                    .foregroundStyle(ThemePalette.textPrimary)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityIdentifier("threadDetail.subject")

                if emails.count > 1 {
                    UnreadCountBadgeView(
                        count: emails.count,
                        kind: .messageCount,
                        accessibilityIdentifier: "threadDetail.messageCountBadge"
                    )
                    .padding(.top, 3)
                }
            }

            if isThreadPinned || !displayedThreadLabels.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: DesignMetrics.spacingXS + 2) {
                        if isThreadPinned {
                            PinBadgeView(
                                style: .pill(title: "Pinned"),
                                accessibilityIdentifier: "threadDetail.pinnedBadge"
                            )
                        }

                        ForEach(displayedThreadLabels) { item in
                            Button {
                                activePickerSheet = .labels
                            } label: {
                                LabelPillView(
                                    title: item.mailbox.name,
                                    color: item.pillColor,
                                    systemImage: item.isSystemMailbox ? item.systemImage : nil,
                                    accessibilityIdentifier: "threadDetail.labelPill.\(item.mailbox.id)"
                                )
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }
        }
        .padding(.bottom, DesignMetrics.spacingXS)
    }

    // MARK: - Bottom Fastmail Action Toolbar

    private var bottomActionToolbar: some View {
        VStack(spacing: 0) {
            Rectangle()
                .fill(ThemePalette.separator)
                .frame(height: DesignMetrics.hairlineWidth)

            HStack(spacing: 0) {
                toolbarActionItem(
                    title: "Labels",
                    systemImage: "tag",
                    tint: ThemePalette.textPrimary,
                    id: "threadDetail.action.labels"
                ) {
                    activePickerSheet = .labels
                }

                toolbarActionItem(
                    title: "Delete",
                    systemImage: "trash",
                    tint: ThemePalette.destructive,
                    id: "threadDetail.action.delete"
                ) {
                    if environment.settings.confirmBeforeDelete || isPermanentDeleteContext {
                        showDeleteConfirmation = true
                    } else {
                        performDelete()
                    }
                }

                toolbarActionItem(
                    title: "Archive",
                    systemImage: "archivebox",
                    tint: ThemePalette.textPrimary,
                    id: "threadDetail.action.archive"
                ) {
                    performArchive()
                }

                bottomMoreMenu
            }
            .padding(.horizontal, DesignMetrics.spacingSM)
            .padding(.top, DesignMetrics.spacingXS)
            .padding(.bottom, DesignMetrics.spacingXS)
        }
        .background(ThemePalette.backgroundElevated)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("threadDetail.bottomToolbar")
    }

    private var bottomMoreMenu: some View {
        Menu {
            Button {
                activePickerSheet = .moveTo
            } label: {
                Label("Move to…", systemImage: "folder")
            }
            .accessibilityIdentifier("threadDetail.more.moveTo")

            if isThreadUnread {
                Button {
                    performMarkRead()
                } label: {
                    Label("Mark read", systemImage: "envelope.open")
                }
                .accessibilityIdentifier("threadDetail.more.markRead")
            } else {
                Button {
                    performMarkUnread()
                } label: {
                    Label("Mark unread", systemImage: "envelope.badge")
                }
                .accessibilityIdentifier("threadDetail.more.markUnread")
            }

            Button {
                performTogglePin()
            } label: {
                Label(
                    isThreadPinned ? "Unpin" : "Pin",
                    systemImage: isThreadPinned ? "pin.slash" : "pin"
                )
            }
            .accessibilityIdentifier("threadDetail.more.pin")

            Divider()

            if isThreadInJunk {
                Button {
                    performMarkNotSpam()
                } label: {
                    Label("Mark Not Spam", systemImage: "checkmark.shield")
                }
                .accessibilityIdentifier("threadDetail.more.markNotSpam")
            } else {
                Button(role: .destructive) {
                    performReportSpam()
                } label: {
                    Label("Report Spam", systemImage: "exclamationmark.octagon")
                }
                .accessibilityIdentifier("threadDetail.more.reportSpam")
            }

            if emails.count > 1 {
                Divider()

                let allExpanded = expandedEmailIds.count >= emails.count
                Button {
                    userInteractedWithExpansion = true
                    withAnimation(.easeInOut(duration: 0.2)) {
                        if allExpanded, let last = emails.last {
                            expandedEmailIds = [last.id]
                        } else {
                            expandedEmailIds = Set(emails.map(\.id))
                            triggerMissingBodyFetches(for: emails)
                        }
                    }
                } label: {
                    Label(
                        allExpanded ? "Collapse All" : "Expand All",
                        systemImage: allExpanded ? "rectangle.compress.vertical" : "rectangle.expand.vertical"
                    )
                }
                .accessibilityIdentifier("threadDetail.more.toggleExpandAll")
            }
        } label: {
            VStack(spacing: DesignMetrics.spacingXXS + 1) {
                Image(systemName: "ellipsis.circle")
                    .font(.body.weight(.medium))
                Text("More")
                    .font(Typography.labelPill)
                    .lineLimit(1)
            }
            .foregroundStyle(ThemePalette.textPrimary)
            .frame(maxWidth: .infinity, minHeight: DesignMetrics.minimumTapTarget)
            .contentShape(Rectangle())
        }
        .accessibilityLabel("More")
        .accessibilityIdentifier("threadDetail.action.more")
    }

    private func toolbarActionItem(
        title: String,
        systemImage: String,
        tint: Color,
        id: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            VStack(spacing: DesignMetrics.spacingXXS + 1) {
                Image(systemName: systemImage)
                    .font(.body.weight(.medium))
                Text(title)
                    .font(Typography.labelPill)
                    .lineLimit(1)
            }
            .foregroundStyle(tint)
            .frame(maxWidth: .infinity, minHeight: DesignMetrics.minimumTapTarget)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
        .accessibilityIdentifier(id)
    }

    // MARK: - Local-First Observation & Background Hydration

    private func startObservingThread() {
        observationCancellable?.cancel()
        observationCancellable = nil

        guard let accountId = environment.accountId, let threadId else {
            emails = []
            mailboxes = []
            expandedEmailIds = []
            initializedExpansionThreadId = nil
            autoScrolledThreadId = nil
            postBodyAutoScrolledThreadId = nil
            userInteractedWithExpansion = false
            autoMarkedReadThreadId = nil
            forceLightModeEmailIds = []
            hasLoadedOnce = false
            return
        }

        if initializedExpansionThreadId != threadId {
            expandedEmailIds = []
            initializedExpansionThreadId = nil
            autoScrolledThreadId = nil
            postBodyAutoScrolledThreadId = nil
            userInteractedWithExpansion = false
            autoMarkedReadThreadId = nil
            fetchingBodyIds = []
            forceLightModeEmailIds = []
            hasLoadedOnce = false
        }

        // Immediate synchronous local SQLite read so the thread appears on frame 0 with zero flicker.
        if let initial = try? environment.database.reader.read({ db -> ([EmailRecord], [MailboxRecord]) in
            let fetchedEmails = try EmailRecord.fetchAll(
                db,
                sql: "SELECT * FROM emails WHERE accountId = ? AND threadId = ? ORDER BY receivedAt ASC",
                arguments: [accountId, threadId]
            )
            let fetchedMailboxes = try MailboxRecord.fetchAll(
                db,
                sql: "SELECT * FROM mailboxes WHERE accountId = ? ORDER BY sortOrder ASC, name ASC",
                arguments: [accountId]
            )
            return (fetchedEmails, fetchedMailboxes)
        }) {
            applyLoadedSnapshot(emails: initial.0, mailboxes: initial.1, threadId: threadId)
        }

        let observation = ValueObservation.tracking { db -> ([EmailRecord], [MailboxRecord]) in
            let fetchedEmails = try EmailRecord.fetchAll(
                db,
                sql: "SELECT * FROM emails WHERE accountId = ? AND threadId = ? ORDER BY receivedAt ASC",
                arguments: [accountId, threadId]
            )
            let fetchedMailboxes = try MailboxRecord.fetchAll(
                db,
                sql: "SELECT * FROM mailboxes WHERE accountId = ? ORDER BY sortOrder ASC, name ASC",
                arguments: [accountId]
            )
            return (fetchedEmails, fetchedMailboxes)
        }

        observationCancellable = observation.start(
            in: environment.database.reader,
            scheduling: .async(onQueue: .main),
            onError: { _ in },
            onChange: { [threadId] loadedEmails, loadedMailboxes in
                Task { @MainActor in
                    applyLoadedSnapshot(emails: loadedEmails, mailboxes: loadedMailboxes, threadId: threadId)
                }
            }
        )
    }

    private func applyLoadedSnapshot(
        emails loadedEmails: [EmailRecord],
        mailboxes loadedMailboxes: [MailboxRecord],
        threadId: String
    ) {
        self.emails = loadedEmails
        var priorsMap: [String: [PriorThreadMessage]] = Dictionary(minimumCapacity: loadedEmails.count)
        var runningPriors: [PriorThreadMessage] = []
        runningPriors.reserveCapacity(loadedEmails.count)
        for email in loadedEmails {
            priorsMap[email.id] = runningPriors
            runningPriors.append(
                PriorThreadMessage(
                    id: email.id,
                    textBody: email.textBody ?? (email.preview.isEmpty ? nil : email.preview),
                    htmlBody: email.htmlBody,
                    senderEmail: email.primarySender.email.isEmpty ? nil : email.primarySender.email,
                    subject: email.subject
                )
            )
        }
        self.priorMessagesByEmailId = priorsMap
        self.mailboxes = loadedMailboxes
        self.hasLoadedOnce = true

        guard !loadedEmails.isEmpty else { return }

        // 1. Default expansion: expand the latest unread message (or last message if all read).
        if initializedExpansionThreadId != threadId {
            initializedExpansionThreadId = threadId
            if let latestUnread = loadedEmails.last(where: \.isUnread) {
                expandedEmailIds = [latestUnread.id]
            } else if let last = loadedEmails.last {
                expandedEmailIds = [last.id]
            }
        } else {
            // Prune deleted IDs and ensure single-message threads remain expanded.
            let validIds = Set(loadedEmails.map(\.id))
            expandedEmailIds.formIntersection(validIds)
            if loadedEmails.count == 1, let only = loadedEmails.first {
                expandedEmailIds.insert(only.id)
            }
        }

        // 2. Automatically mark unread threads read on open (optimistic local write).
        if autoMarkedReadThreadId != threadId, loadedEmails.contains(where: \.isUnread) {
            autoMarkedReadThreadId = threadId
            if let engine = environment.syncEngine {
                Task {
                    _ = try? await engine.outbox.markThreadRead(threadId: threadId, isRead: true)
                    _ = try? await engine.flushOutbox()
                }
            }
        }

        // 3. Kick off non-blocking background body fetch for any message with `bodyFetched == false`.
        triggerMissingBodyFetches(for: loadedEmails)
    }

    private func triggerMissingBodyFetches(for loadedEmails: [EmailRecord]) {
        guard let engine = environment.syncEngine else { return }

        // Prioritize currently expanded messages first so visible bodies hydrate immediately.
        let prioritized = loadedEmails
            .filter { !$0.bodyFetched && !fetchingBodyIds.contains($0.id) }
            .sorted { lhs, rhs in
                let lExp = expandedEmailIds.contains(lhs.id)
                let rExp = expandedEmailIds.contains(rhs.id)
                if lExp != rExp { return lExp }
                return lhs.receivedAt > rhs.receivedAt
            }

        for email in prioritized {
            let emailId = email.id
            fetchingBodyIds.insert(emailId)
            Task {
                defer {
                    Task { @MainActor in
                        fetchingBodyIds.remove(emailId)
                    }
                }
                _ = try? await engine.fetchEmailBody(emailId: emailId)
            }
        }
    }

    private func toggleExpansion(for email: EmailRecord) {
        userInteractedWithExpansion = true
        withAnimation(.easeInOut(duration: 0.22)) {
            if expandedEmailIds.contains(email.id) {
                if emails.count > 1 {
                    expandedEmailIds.remove(email.id)
                }
            } else {
                expandedEmailIds.insert(email.id)
                if !email.bodyFetched {
                    triggerMissingBodyFetches(for: [email])
                }
            }
        }
    }

    // MARK: - Optimistic Thread Actions (with Real Undo)

    private func clearSelectionIfCompact() {
        if horizontalSizeClass == .compact {
            router.selectedThreadID = nil
        }
    }

    private func performArchive() {
        guard let threadId, let engine = environment.syncEngine else { return }
        let snapshot = captureMailboxSnapshot(emails)

        Task {
            _ = try? await engine.outbox.archiveThread(threadId: threadId)
            router.showUndoBanner(
                message: "Conversation archived",
                systemImage: "archivebox",
                onUndo: {
                    Task {
                        await restoreMailboxSnapshot(snapshot, using: engine)
                    }
                }
            )
            clearSelectionIfCompact()
            _ = try? await engine.flushOutbox()
        }
    }

    private func performDelete() {
        guard let threadId, let engine = environment.syncEngine else { return }

        if isPermanentDeleteContext {
            let ids = emails.map(\.id)
            Task {
                _ = try? await engine.outbox.deletePermanently(emailIds: ids)
                router.showUndoBanner(
                    message: "Deleted permanently",
                    systemImage: "trash",
                    duration: 3.5
                )
                clearSelectionIfCompact()
                _ = try? await engine.flushOutbox()
            }
            return
        }

        let snapshot = captureMailboxSnapshot(emails)
        Task {
            _ = try? await engine.outbox.moveThreadToTrash(threadId: threadId)
            router.showUndoBanner(
                message: "Moved to Trash",
                systemImage: "trash",
                onUndo: {
                    Task {
                        await restoreMailboxSnapshot(snapshot, using: engine)
                    }
                }
            )
            clearSelectionIfCompact()
            _ = try? await engine.flushOutbox()
        }
    }

    private func performTogglePin() {
        guard let threadId, let engine = environment.syncEngine else { return }
        let nextPinned = !isThreadPinned

        Task {
            _ = try? await engine.outbox.setThreadPinned(threadId: threadId, isPinned: nextPinned)
            router.showUndoBanner(
                message: nextPinned ? "Conversation pinned" : "Conversation unpinned",
                systemImage: nextPinned ? "pin.fill" : "pin.slash",
                duration: 3.0,
                onUndo: {
                    Task {
                        _ = try? await engine.outbox.setThreadPinned(threadId: threadId, isPinned: !nextPinned)
                        _ = try? await engine.flushOutbox()
                    }
                }
            )
            _ = try? await engine.flushOutbox()
        }
    }

    private func performMarkRead() {
        guard let threadId, let engine = environment.syncEngine else { return }

        Task {
            _ = try? await engine.outbox.markThreadRead(threadId: threadId, isRead: true)
            router.showUndoBanner(
                message: "Marked as read",
                systemImage: "envelope.open",
                onUndo: {
                    Task {
                        _ = try? await engine.outbox.markThreadRead(threadId: threadId, isRead: false)
                        _ = try? await engine.flushOutbox()
                    }
                }
            )
            _ = try? await engine.flushOutbox()
        }
    }

    private func performMarkUnread() {
        guard let threadId, let engine = environment.syncEngine else { return }

        Task {
            _ = try? await engine.outbox.markThreadRead(threadId: threadId, isRead: false)
            router.showUndoBanner(
                message: "Marked as unread",
                systemImage: "envelope.badge",
                onUndo: {
                    Task {
                        _ = try? await engine.outbox.markThreadRead(threadId: threadId, isRead: true)
                        _ = try? await engine.flushOutbox()
                    }
                }
            )
            clearSelectionIfCompact()
            _ = try? await engine.flushOutbox()
        }
    }

    private func performReportSpam() {
        guard let engine = environment.syncEngine else { return }
        let ids = emails.map(\.id)
        guard !ids.isEmpty else { return }
        let snapshot = captureMailboxSnapshot(emails)

        Task {
            _ = try? await engine.outbox.reportSpam(emailIds: ids)
            router.showUndoBanner(
                message: "Reported as spam",
                systemImage: "exclamationmark.octagon",
                onUndo: {
                    Task {
                        await restoreMailboxSnapshot(snapshot, using: engine, clearJunk: true)
                    }
                }
            )
            clearSelectionIfCompact()
            _ = try? await engine.flushOutbox()
        }
    }

    private func performMarkNotSpam() {
        guard let engine = environment.syncEngine else { return }
        let ids = emails.map(\.id)
        guard !ids.isEmpty else { return }
        let snapshot = captureMailboxSnapshot(emails)

        Task {
            _ = try? await engine.outbox.markNotSpam(emailIds: ids)
            router.showUndoBanner(
                message: "Moved to Inbox",
                systemImage: "checkmark.shield",
                onUndo: {
                    Task {
                        await restoreMailboxSnapshot(snapshot, using: engine, restoreJunk: true)
                    }
                }
            )
            clearSelectionIfCompact()
            _ = try? await engine.flushOutbox()
        }
    }

    private struct EmailMailboxSnapshot: Sendable {
        let emailId: String
        let previousMailboxIds: Set<String>
    }

    private func captureMailboxSnapshot(_ records: [EmailRecord]) -> [EmailMailboxSnapshot] {
        records.map { EmailMailboxSnapshot(emailId: $0.id, previousMailboxIds: $0.parsedMailboxIds) }
    }

    private func restoreMailboxSnapshot(
        _ snapshots: [EmailMailboxSnapshot],
        using engine: SyncEngine,
        clearJunk: Bool = false,
        restoreJunk: Bool = false
    ) async {
        let accountId = engine.accountId
        for item in snapshots {
            let currentMailboxes = (try? await engine.database.reader.read { db -> Set<String> in
                let rec = try EmailRecord.fetchOne(accountId: accountId, id: item.emailId, in: db)
                return rec?.parsedMailboxIds ?? []
            }) ?? []

            var patch = PatchObject()
            for mb in currentMailboxes where !item.previousMailboxIds.contains(mb) {
                patch.setMailbox(mb, included: false)
            }
            for mb in item.previousMailboxIds where !currentMailboxes.contains(mb) {
                patch.setMailbox(mb, included: true)
            }
            if clearJunk {
                patch.setKeyword(EmailKeyword.junk, present: false)
            }
            if restoreJunk {
                patch.setKeyword(EmailKeyword.notJunk, present: false)
                patch.setKeyword(EmailKeyword.junk, present: true)
            }

            if !patch.isEmpty {
                _ = try? await engine.outbox.enqueueEmailPatch(emailIds: [item.emailId], patch: patch)
            }
        }
        _ = try? await engine.flushOutbox()
    }
}
