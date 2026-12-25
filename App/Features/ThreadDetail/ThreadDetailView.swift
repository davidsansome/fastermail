import DesignSystem
import HTMLRendering
import Storage
import SwiftUI
import UIKit

/// Fastmail-inspired local-first thread detail view with expandable conversation cards,
/// hardened pre-warmed `WKWebView` body rendering, DKIM-gated unsubscribe, attachments,
/// and optimistic action toolbar.
public struct ThreadDetailView: View {
    @Environment(AppEnvironment.self) var environment
    @Environment(AppRouter.self) var router
    @Environment(\.horizontalSizeClass) var horizontalSizeClass
    @Environment(\.colorScheme) var colorScheme
    @Environment(\.scenePhase) private var scenePhase

    public let threadId: String?

    @State var emails: [EmailRecord] = []
    @State var priorMessagesByEmailId: [String: [PriorThreadMessage]] = [:]
    @State var mailboxes: [MailboxRecord] = []
    @State var digests: [String: EmailDigest] = [:]
    @State var stamp: ThreadStamp?
    /// Derived from `emails` and `mailboxes`, and replaced with them.
    @State var facts = ThreadFacts(emails: [], mailboxes: [])
    @State private var settingsCache = ThreadRenderSettingsCache()
    @State var shownAccountId: String?
    @State var shownThreadId: String?
    /// The header stands in for the document until it is on screen.
    @State var showsOpeningHeader = false
    @State var hasLoadedOnce = false
    @State var expandedEmailIds: Set<String> = []
    @State var quotedOpenEmailIds: Set<String> = []
    @State var recipientsOpenEmailIds: Set<String> = []
    @State var loadRemoteImagesEmailIds: Set<String> = []
    @State var directImagesEmailIds: Set<String> = []
    @State var initializedExpansionThreadId: String?
    @State var initialScrollTargetEmailId: String?
    @State var renderCacheWarmTask: Task<Void, Never>?
    @State var autoScrolledThreadId: String?
    /// The messages seen since the thread opened, the newest one then, and those unread when first seen.
    @State var seenEmailIds: Set<String> = []
    @State var openedNewestReceivedAt: Double = 0
    @State var openingUnreadIds: Set<String> = []
    /// Earlier messages arrived, so each load targets the opening position again until the user takes over.
    @State var retargetsScrollOnLoad = false
    @State var userInteractedWithExpansion = false
    @State var autoRead = AutoReadState()
    @State var bodyVisit = MessageBodyVisit()
    @State var unsubscribedEmailIds: Set<String> = []
    @State var forceLightModeEmailIds: Set<String> = []

    @State var webViewController = ThreadWebViewController()
    @State var renderedDocument: RenderedThreadDocument?
    @State var renderedDocumentKey: ThreadRenderState.BuildKey?
    /// The document on screen was already out of date when it went up, so its key alone doesn't make it right.
    /// Later changes don't count, as they are made in the page.
    @State var renderedDocumentIsOutdated = false
    /// The `documentBuildKey` of the view as it now is. A task has the appearance and size of the view it was
    /// started from, and can't tell from its own that they have changed.
    @State var wantedDocumentKey: ThreadRenderState.BuildKey?
    @State var renderedBodySignatures: [String: BodyContentSignature] = [:]
    @State var hydratedBodyEmailIds: Set<String> = []
    @State var inFlightRenderKey: AnyHashable?
    @State var inFlightRenderTask: Task<Void, Never>?
    @State var inFlightRenderToken: UUID?
    @State var lazyHydrationTask: Task<Void, Never>?
    @State var observingKey: ObservationKey?
    @State var inPlaceUpdateGenerationByEmailId: [String: Int] = [:]
    @State var inPlaceUpdateTasksByEmailId: [String: Task<Void, Never>] = [:]
    @State var webViewRenderFailure: String?
    @State var webViewReloadGeneration: Int = 0
    @State var terminationRetryCount: Int = 0
    @State var terminationRetryTask: Task<Void, Never>?
    @State var attachmentPrefetchTask: Task<Void, Never>?
    @State var prefetchedAttachmentEmailIds: Set<String> = []

    @State var unsubscribeCoordinator = MessageUnsubscribeCoordinator()
    @State var activeUnsubscribeEmailId: String?
    @State var trackerSheetInfo: TrackerSheetInfo?

    enum PickerSheetMode: Identifiable {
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

    @State var activePickerSheet: PickerSheetMode?
    /// The plan shown in the open confirmation dialog; confirming carries out this and nothing newer.
    @State var pendingDeletePlan: ThreadDeletePlan?
    @State var pendingDiscardDraftEmail: EmailRecord?
    /// The draft last opened in Compose from here, if there was nothing else in the thread.
    @State var editedDraft: EditedDraft?
    @State var suspiciousLinkWarning: SuspiciousLinkWarning?
    @State var discardDraftErrorMessage: String?
    @State var loader = ThreadLoader()

    public init(threadId: String?) {
        self.threadId = threadId
    }

    // MARK: - Derived Thread State

    var deletePlan: ThreadDeletePlan {
        facts.deletePlan(for: router.threadSourceDestination)
    }

    var renderSettings: ThreadRenderSettings {
        settingsCache.settings(
            environment: environment,
            isDarkMode: colorScheme == .dark,
            isCompactWidth: isFullWidthCompact
        )
    }

    var renderState: ThreadRenderState {
        ThreadRenderState(
            settings: renderSettings,
            threadId: threadId,
            emails: emails,
            mailboxes: mailboxes,
            expandedIds: expandedEmailIds,
            quotedOpenIds: quotedOpenEmailIds,
            recipientsOpenIds: recipientsOpenEmailIds,
            forceLightModeIds: forceLightModeEmailIds,
            bodyFetches: bodyVisit.fetches,
            isOffline: environment.isOffline,
            loadRemoteImagesIds: loadRemoteImagesEmailIds,
            directImagesIds: directImagesEmailIds,
            reloadGeneration: webViewReloadGeneration,
            digests: digests
        )
    }

    struct BodyContentSignature: Equatable {
        let bodyFetched: Bool
        let bodyHash: UInt64
        let attachmentKey: String
    }

    func digest(for email: EmailRecord) -> EmailDigest {
        digests[email.id] ?? EmailDigest(email)
    }

    func bodySignature(for email: EmailRecord) -> BodyContentSignature {
        let digest = digest(for: email)
        return BodyContentSignature(
            bodyFetched: email.bodyFetched,
            bodyHash: digest.bodyHash,
            attachmentKey: ThreadRenderState.attachmentKey(
                for: digest,
                attachmentCache: environment.attachmentCache
            )
        )
    }

    struct TrackerSheetInfo: Identifiable, Equatable {
        let id: String
        let blockedCount: Int
        let blockedDomains: [String]
    }

    private var activeUnsubscribeEmail: EmailRecord? {
        if let id = activeUnsubscribeEmailId, let match = emails.first(where: { $0.id == id }) {
            return match
        }
        return emails.last { $0.id == facts.latestUnsubscribableId }
    }

    var documentBuildKey: ThreadRenderState.BuildKey {
        ThreadRenderState.BuildKey(
            threadId: threadId,
            heading: facts.heading,
            settings: renderSettings,
            askedRemoteImages: !loadRemoteImagesEmailIds.isEmpty,
            askedDirectImages: !directImagesEmailIds.isEmpty,
            reloadGeneration: webViewReloadGeneration
        )
    }

    /// Follows the document on screen, which lags behind the settings while it is rebuilt.
    private var loadsImagesDirectly: Bool {
        let shown = renderedDocumentKey ?? documentBuildKey
        return shown.imageProxy == .unavailable && shown.needsRemoteProxyCSP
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
            // There from the first frame, so it doesn't pop in once the thread has loaded.
            if threadId != nil, !emails.isEmpty || !hasLoadedOnce {
                bottomActionToolbar
                    .disabled(emails.isEmpty)
            }
        }
        .sheet(item: $activePickerSheet) { sheetMode in
            if threadId != nil {
                LabelFolderPickerSheet(
                    emails: emails,
                    mailboxes: mailboxes,
                    mode: sheetMode.mailboxMode
                )
                .presentationDetents([.medium, .large])
            }
        }
        .confirmationDialog(
            pendingDeletePlan?.confirmationTitle ?? "",
            isPresented: Binding(
                get: { pendingDeletePlan != nil },
                set: { if !$0 { pendingDeletePlan = nil } }
            ),
            titleVisibility: .visible,
            presenting: pendingDeletePlan
        ) { plan in
            Button(plan.confirmationButtonTitle, role: .destructive) {
                performDelete(plan)
            }
            Button("Cancel", role: .cancel) {}
        } message: { plan in
            Text(plan.confirmationMessage)
        }
        .onChange(of: threadId) {
            pendingDeletePlan = nil
        }
        .confirmationDialog(
            "Discard Draft?",
            isPresented: Binding(
                get: { pendingDiscardDraftEmail != nil },
                set: { if !$0 { pendingDiscardDraftEmail = nil } }
            ),
            titleVisibility: .visible
        ) {
            Button("Discard Draft", role: .destructive) {
                if let draftEmail = pendingDiscardDraftEmail {
                    pendingDiscardDraftEmail = nil
                    discardDraft(for: draftEmail)
                }
            }
            .accessibilityIdentifier("threadDetail.discardDraft.confirm")
            Button("Cancel", role: .cancel) {
                pendingDiscardDraftEmail = nil
            }
        } message: {
            Text("This unsent draft will be permanently deleted.")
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
        .alert(
            "Couldn’t Discard Draft",
            isPresented: Binding(
                get: { discardDraftErrorMessage != nil },
                set: { if !$0 { discardDraftErrorMessage = nil } }
            )
        ) {
            Button("OK", role: .cancel) {
                discardDraftErrorMessage = nil
            }
        } message: {
            if let message = discardDraftErrorMessage {
                Text(message)
            }
        }
        .sheet(item: $trackerSheetInfo) { info in
            NavigationStack {
                VStack(alignment: .leading, spacing: DesignMetrics.spacingMD) {
                    HStack(spacing: DesignMetrics.spacingSM) {
                        Image(systemName: "shield.lefthalf.filled.badge.checkmark")
                            .font(.headline)
                            .foregroundStyle(ThemePalette.trackerPillText)
                        Text(TrackerBlockedPillView.formattedLabel(for: info.blockedCount))
                            .font(Typography.messageHeaderTitle)
                            .foregroundStyle(ThemePalette.textPrimary)
                    }

                    Text("Fastermail stripped tracking pixels before loading this message so the sender cannot see when you opened it.")
                        .font(Typography.messageHeaderValue)
                        .foregroundStyle(ThemePalette.textSecondary)

                    if !info.blockedDomains.isEmpty {
                        VStack(alignment: .leading, spacing: DesignMetrics.spacingXS + 2) {
                            Text("BLOCKED DOMAINS")
                                .font(Typography.sectionHeader)
                                .foregroundStyle(ThemePalette.textTertiary)

                            ForEach(info.blockedDomains, id: \.self) { domain in
                                HStack(spacing: DesignMetrics.spacingSM) {
                                    Image(systemName: "nosign")
                                        .font(.caption2)
                                        .foregroundStyle(ThemePalette.destructive)
                                    Text(domain)
                                        .font(Typography.monoCaption)
                                        .foregroundStyle(ThemePalette.textPrimary)
                                    Spacer(minLength: 0)
                                }
                                .padding(.horizontal, DesignMetrics.spacingSM)
                                .padding(.vertical, DesignMetrics.spacingXS + 2)
                                .background(
                                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                                        .fill(ThemePalette.backgroundSecondary.opacity(0.75))
                                )
                            }
                        }
                    }

                    Spacer(minLength: 0)
                }
                .padding(DesignMetrics.spacingLG)
                .navigationTitle("Blocked Trackers")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button("Done") { trackerSheetInfo = nil }
                    }
                }
            }
            .presentationDetents([.medium])
            .accessibilityIdentifier("threadDetail.trackerSheet.\(info.id)")
        }
        .modifier(OptionalUnsubscribeAlertsModifier(
            coordinator: unsubscribeCoordinator,
            email: activeUnsubscribeEmail,
            decision: activeUnsubscribeEmail.map { facts.unsubscribeDecision(for: $0.id) } ?? .unavailable,
            onMarkUnsubscribed: { emailId in
                unsubscribedEmailIds.insert(emailId)
            }
        ))
        .onAppear {
            if let threadId {
                ThreadPerfLogger.ensureTrace(threadId: threadId, source: "detail_onAppear")
                ThreadPerfLogger.log(
                    threadId: threadId,
                    stage: "detail_on_appear",
                    details: "hasObservation=\(loader.isOpen)"
                )
            }
            if !loader.isOpen {
                startObservingThread(source: "onAppear")
            }
        }
        .task(id: ObservationKey(accountId: environment.accountId, threadId: threadId)) {
            startObservingThread(source: "task")
        }
        // Usually done already by the last sync. Offline, the stored messages are all we can show, and
        // this runs again on reconnect.
        .task(id: CompletionKey(accountId: environment.accountId, threadId: threadId, isOffline: environment.isOffline)) {
            if let threadId, !environment.isOffline {
                try? await environment.syncEngine?.completeThread(threadId: threadId)
            }
        }
        .task(id: draftToFollow) {
            await followEditedDraft()
        }
        // Loading gives up after a few failed reads, so returning to the app tries again.
        .onChange(of: scenePhase) { _, phase in
            guard phase == .active else { return }
            settingsCache.retryIfProxyUnavailable()
            if !loader.isOpen {
                startObservingThread(source: "foreground")
            }
        }
        // A body that failed to load is asked for again on reconnecting and on returning to the app.
        .onChange(of: !environment.isOffline && scenePhase == .active) { _, canRetry in
            if canRetry, loader.isOpen {
                bodyVisit.fetches.reconnected()
                askForMissingBodies(of: emails, retryingFailed: true)
            }
        }
        // What a message without its body says depends on it.
        .onChange(of: environment.isOffline) {
            for email in emails where [.failed, .offline].contains(bodyStatus(of: email)) {
                updateSingleMessageBodyInPlace(for: email)
            }
        }
        .task(id: documentBuildKey) {
            // Cancelling a task that hasn't begun doesn't keep it from running.
            guard !Task.isCancelled else { return }
            wantedDocumentKey = documentBuildKey
            // The rule list for a new proxy state has to be in before a page that relies on it.
            if let shown = renderedDocumentKey,
               shown.imageProxy != documentBuildKey.imageProxy || shown.workerBaseURL != documentBuildKey.workerBaseURL {
                await environment.reconfigureContentRuleList()
                guard !Task.isCancelled else { return }
            }
            await rebuildThreadDocumentOffMainThread()
        }
        .onDisappear {
            loader.close()
            observingKey = nil
            terminationRetryTask?.cancel()
            terminationRetryTask = nil
            attachmentPrefetchTask?.cancel()
            attachmentPrefetchTask = nil
            inFlightRenderTask?.cancel()
            inFlightRenderTask = nil
            inFlightRenderKey = nil
            inFlightRenderToken = nil
            lazyHydrationTask?.cancel()
            lazyHydrationTask = nil
            // How the bodies stand is still on screen on coming back.
            startBodyVisit(continuing: bodyVisit.fetches)
            // In-place updates go on: the page is still there on coming back, and wouldn't get them again.
            renderCacheWarmTask?.cancel()
            renderCacheWarmTask = nil
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("threadDetail.root")
    }

    struct ObservationKey: Equatable {
        let accountId: String?
        let threadId: String?
    }

    private struct CompletionKey: Equatable {
        let accountId: String?
        let threadId: String?
        let isOffline: Bool
    }

    var isFullWidthCompact: Bool {
        horizontalSizeClass == .compact
    }

    // MARK: - Thread Content

    @ViewBuilder
    private func threadContent(threadId: String) -> some View {
        if emails.isEmpty {
            if hasLoadedOnce, editedDraft == nil {
                EmptyMailboxView(
                    systemImage: "tray",
                    title: "Conversation unavailable",
                    message: "This conversation may have been moved or deleted.",
                    accessibilityIdentifier: "threadDetail.unavailable"
                )
            } else {
                openingPlaceholder(threadId: threadId)
            }
        } else if let renderFailure = webViewRenderFailure {
            VStack(spacing: DesignMetrics.spacingMD) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.title2)
                    .foregroundStyle(ThemePalette.warning)
                Text("Conversation couldn’t be displayed")
                    .font(Typography.messageHeaderTitle)
                    .foregroundStyle(ThemePalette.textPrimary)
                Text(renderFailure)
                    .font(Typography.messageHeaderValue)
                    .foregroundStyle(ThemePalette.textSecondary)
                    .multilineTextAlignment(.center)
                Button("Reload Conversation") {
                    webViewRenderFailure = nil
                    terminationRetryCount = 0
                    terminationRetryTask?.cancel()
                    terminationRetryTask = nil
                    webViewReloadGeneration += 1
                }
                .font(Typography.labelPill)
                .foregroundStyle(ThemePalette.accent)
            }
            .padding(DesignMetrics.spacingXL)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(ThemePalette.backgroundPrimary)
            .accessibilityIdentifier("threadDetail.webViewFallback")
        } else if let document = renderedDocument {
            ZStack {
                ThreadWebView(
                    threadId: threadId,
                    documentKey: renderedDocumentKey ?? documentBuildKey,
                    actionNonce: document.actionNonce,
                    page: document.page,
                    dates: environment.dates.display,
                    inlineParts: facts.inlineCIDParts,
                    webViewPool: environment.webViewPool,
                    loadsImagesDirectly: loadsImagesDirectly,
                    attachmentCache: environment.attachmentCache,
                    syncEngine: environment.syncEngine,
                    controller: webViewController,
                    retargetsOpeningPosition: retargetsScrollOnLoad && !userInteractedWithExpansion,
                    onAction: { action in
                        handleThreadWebAction(action)
                    },
                    onExternalLink: { url in
                        handleExternalLinkTap(url)
                    },
                    onBuildMessageMenu: { emailId in
                        buildNativeMessageMenu(for: emailId)
                    },
                    onDocumentLoaded: {
                        terminationRetryCount = 0
                        performInitialAutoScrollIfNeeded(for: threadId)
                        scheduleLazyCollapsedHydration()
                        showSenderPictures()
                        guard showsOpeningHeader else { return }
                        Task {
                            await webViewController.waitForPaint()
                            hideOpeningHeader(for: threadId)
                        }
                    },
                    onNeedsRebuild: {
                        handleWebContentTerminationRecovery()
                    },
                    onRenderFailed: { message in
                        webViewRenderFailure = message
                    }
                )
                .id(webViewReloadGeneration)
                .background(ThemePalette.backgroundPrimary)
                .accessibilityIdentifier("threadDetail.scrollView")

                if showsOpeningHeader {
                    openingPlaceholder(threadId: threadId)
                        .allowsHitTesting(false)
                        // In case the load is never reported.
                        .task(id: threadId) {
                            try? await Task.sleep(for: .seconds(3))
                            guard !Task.isCancelled else { return }
                            hideOpeningHeader(for: threadId)
                        }
                }
            }
        } else {
            openingPlaceholder(threadId: threadId)
        }
    }

    /// The subject and senders in the place the document's header will take, while the thread loads.
    private func openingPlaceholder(threadId: String) -> some View {
        let header = router.openingHeader.flatMap { $0.threadId == threadId ? $0 : nil }
        return ThreadOpeningPlaceholder(
            subject: header?.subject ?? emails.first?.subject,
            senders: header?.senders
        )
        // Each thread waits afresh before it counts as slow.
        .id(threadId)
    }

    private func hideOpeningHeader(for threadId: String) {
        guard shownThreadId == threadId, showsOpeningHeader else { return }
        ThreadPerfLogger.log(threadId: threadId, stage: "content_shown")
        showsOpeningHeader = false
    }
}

private struct OptionalUnsubscribeAlertsModifier: ViewModifier {
    let coordinator: MessageUnsubscribeCoordinator
    let email: EmailRecord?
    let decision: UnsubscribeDecision
    let onMarkUnsubscribed: (String) -> Void

    func body(content: Content) -> some View {
        if let email {
            content.messageUnsubscribeAlerts(
                coordinator: coordinator,
                email: email,
                decision: decision,
                onMarkUnsubscribed: {
                    onMarkUnsubscribed(email.id)
                }
            )
        } else {
            content
        }
    }
}
