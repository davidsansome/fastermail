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
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.scenePhase) private var scenePhase

    public let threadId: String?

    @State private var emails: [EmailRecord] = []
    @State private var priorMessagesByEmailId: [String: [PriorThreadMessage]] = [:]
    @State private var mailboxes: [MailboxRecord] = []
    @State private var hasLoadedOnce = false
    @State private var expandedEmailIds: Set<String> = []
    @State private var quotedOpenEmailIds: Set<String> = []
    @State private var recipientsOpenEmailIds: Set<String> = []
    @State private var loadRemoteImagesEmailIds: Set<String> = []
    @State private var directImagesEmailIds: Set<String> = []
    @State private var initializedExpansionThreadId: String?
    @State private var initialScrollTargetEmailId: String?
    @State private var renderCacheWarmTask: Task<Void, Never>?
    @State private var autoScrolledThreadId: String?
    /// The messages seen since the thread opened, the newest one then, and those unread when first seen.
    @State private var seenEmailIds: Set<String> = []
    @State private var openedNewestReceivedAt: Double = 0
    @State private var openingUnreadIds: Set<String> = []
    /// Earlier messages arrived, so each load targets the opening position again until the user takes over.
    @State private var retargetsScrollOnLoad = false
    @State private var userInteractedWithExpansion = false
    @State private var autoRead = AutoReadState()
    @State private var fetchingBodyIds: Set<String> = []
    @State private var unsubscribedEmailIds: Set<String> = []
    @State private var forceLightModeEmailIds: Set<String> = []

    @State private var webViewController = ThreadWebViewController()
    @State private var renderedDocument: RenderedThreadDocument?
    @State private var renderedDocumentKey: ThreadRenderState.BuildKey?
    @State private var renderedBodySignatures: [String: BodyContentSignature] = [:]
    @State private var hydratedBodyEmailIds: Set<String> = []
    @State private var inFlightRenderKey: AnyHashable?
    @State private var inFlightRenderTask: Task<Void, Never>?
    @State private var inFlightRenderToken: UUID?
    @State private var lazyHydrationTask: Task<Void, Never>?
    @State private var collapsedBackfillTask: Task<Void, Never>?
    @State private var backfillingCollapsedIds: Set<String> = []
    @State private var observingKey: ObservationKey?
    @State private var inPlaceUpdateGenerationByEmailId: [String: Int] = [:]
    @State private var inPlaceUpdateTasksByEmailId: [String: Task<Void, Never>] = [:]
    @State private var webViewRenderFailure: String?
    @State private var webViewReloadGeneration: Int = 0
    @State private var terminationRetryCount: Int = 0
    @State private var terminationRetryTask: Task<Void, Never>?
    @State private var attachmentPrefetchTask: Task<Void, Never>?
    @State private var prefetchedAttachmentEmailIds: Set<String> = []

    @State private var unsubscribeCoordinator = MessageUnsubscribeCoordinator()
    @State private var activeUnsubscribeEmailId: String?
    @State private var trackerSheetInfo: TrackerSheetInfo?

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
    /// The plan shown in the open confirmation dialog; confirming carries out this and nothing newer.
    @State private var pendingDeletePlan: ThreadDeletePlan?
    @State private var pendingDiscardDraftEmail: EmailRecord?
    @State private var suspiciousLinkWarning: SuspiciousLinkWarning?
    @State private var discardDraftErrorMessage: String?
    @State private var observationCancellable: AnyDatabaseCancellable?

    public init(threadId: String?) {
        self.threadId = threadId
    }

    // MARK: - Derived Thread State

    private var mailboxesById: [String: MailboxRecord] {
        Dictionary(uniqueKeysWithValues: mailboxes.map { ($0.id, $0) })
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

    private var deletePlan: ThreadDeletePlan {
        ThreadDeletePlan.resolve(destination: router.threadSourceDestination, emails: emails, mailboxes: mailboxes)
    }

    private var renderState: ThreadRenderState {
        ThreadRenderState(
            settings: ThreadRenderSettings(
                environment: environment,
                isDarkMode: colorScheme == .dark,
                isCompactWidth: isFullWidthCompact
            ),
            threadId: threadId,
            emails: emails,
            mailboxes: mailboxes,
            expandedIds: expandedEmailIds,
            quotedOpenIds: quotedOpenEmailIds,
            recipientsOpenIds: recipientsOpenEmailIds,
            forceLightModeIds: forceLightModeEmailIds,
            fetchingBodyIds: fetchingBodyIds,
            loadRemoteImagesIds: loadRemoteImagesEmailIds,
            directImagesIds: directImagesEmailIds,
            reloadGeneration: webViewReloadGeneration
        )
    }

    private struct BodyContentSignature: Equatable {
        let bodyFetched: Bool
        let bodyHash: UInt64
        let attachmentKey: String
    }

    private func bodySignature(for email: EmailRecord) -> BodyContentSignature {
        BodyContentSignature(
            bodyFetched: email.bodyFetched,
            bodyHash: ThreadContentHash.bodyHash(html: email.htmlBody, text: email.textBody),
            attachmentKey: ThreadRenderState.attachmentKey(
                for: email,
                attachmentCache: environment.attachmentCache
            )
        )
    }

    private func messageBodyCacheKey(
        for email: EmailRecord,
        priors: [PriorThreadMessage],
        isDarkMode: Bool,
        loadRemoteImages: Bool
    ) -> RenderedMessageBodyCacheKey {
        RenderedMessageBodyCacheKey(
            accountId: environment.accountId,
            emailId: email.id,
            contentHash: ThreadContentHash.bodyHash(html: email.htmlBody, text: email.textBody),
            priorBodiesHash: ThreadContentHash.priorMessagesHash(priors),
            isDarkMode: isDarkMode,
            forceLightMode: forceLightModeEmailIds.contains(email.id),
            loadRemoteImages: loadRemoteImages,
            trackerBlockingEnabled: environment.settings.trackerBlockingEnabled,
            isCompactWidth: isFullWidthCompact,
            imageProxy: ThreadProxyFactory.imageProxy(environment: environment).mode,
            workerBaseURL: environment.settings.workerBaseURLString,
            proxyKeyFingerprint: ThreadProxyFactory.proxyKeyFingerprint(environment: environment)
        )
    }

    private struct TrackerSheetInfo: Identifiable, Equatable {
        let id: String
        let blockedCount: Int
        let blockedDomains: [String]
    }

    private var activeUnsubscribeEmail: EmailRecord? {
        if let id = activeUnsubscribeEmailId, let match = emails.first(where: { $0.id == id }) {
            return match
        }
        return emails.last(where: { evaluateUnsubscribeDecision(for: $0) != .unavailable })
    }

    private var mergedInlineCIDParts: [EmailAttachmentValue] {
        var seen = Set<String>()
        var merged: [EmailAttachmentValue] = []
        for email in emails {
            for part in email.allInlineCIDParts {
                guard let rawCID = part.cid?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !rawCID.isEmpty else { continue }
                let normalized = CIDURLUtility.normalizeContentID(rawCID).lowercased()
                if seen.insert(normalized).inserted {
                    merged.append(part)
                }
            }
        }
        return merged
    }

    private var documentBuildKey: ThreadRenderState.BuildKey {
        renderState.buildKey
    }

    /// Follows the document on screen, which lags behind the settings while it is rebuilt.
    private var loadsImagesDirectly: Bool {
        let shown = renderedDocumentKey ?? documentBuildKey
        return shown.imageProxy == .unavailable && shown.needsRemoteProxyCSP
    }

    private func evaluateUnsubscribeDecision(for email: EmailRecord) -> UnsubscribeDecision {
        #if DEBUG
        let debugSessionURL = environment.launchConfiguration.jmapSessionURL
        #else
        let debugSessionURL: URL? = nil
        #endif
        return ThreadUnsubscribeEvaluator.evaluate(
            email: email,
            debugLoopbackSessionURL: debugSessionURL
        )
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
            decision: activeUnsubscribeEmail.map { evaluateUnsubscribeDecision(for: $0) } ?? .unavailable,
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
                    details: "hasObservation=\(observationCancellable != nil)"
                )
            }
            if observationCancellable == nil {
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
        // A body that failed to load is asked for again on reconnecting and on returning to the app.
        .onChange(of: !environment.isOffline && scenePhase == .active) { _, canRetry in
            if canRetry {
                triggerMissingBodyFetches(for: emails)
            }
        }
        .task(id: documentBuildKey) {
            // The rule list for a new proxy state has to be in before a page that relies on it.
            if let shown = renderedDocumentKey,
               shown.imageProxy != documentBuildKey.imageProxy || shown.workerBaseURL != documentBuildKey.workerBaseURL {
                await environment.reconfigureContentRuleList()
                guard !Task.isCancelled else { return }
            }
            await rebuildThreadDocumentOffMainThread()
        }
        .onDisappear {
            observationCancellable?.cancel()
            observationCancellable = nil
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
            collapsedBackfillTask?.cancel()
            collapsedBackfillTask = nil
            backfillingCollapsedIds = []
            cancelAllInPlaceUpdates()
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("threadDetail.root")
    }

    private struct ObservationKey: Equatable {
        let accountId: String?
        let threadId: String?
    }

    private struct CompletionKey: Equatable {
        let accountId: String?
        let threadId: String?
        let isOffline: Bool
    }

    private var isFullWidthCompact: Bool {
        horizontalSizeClass == .compact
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
            ThreadWebView(
                threadId: threadId,
                documentKey: renderedDocumentKey ?? documentBuildKey,
                actionNonce: document.actionNonce,
                html: document.html,
                inlineParts: mergedInlineCIDParts,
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
    }

    // MARK: - Single-WebView Document Building & In-Place DOM Updates

    private func makeDocumentRenderInput() -> (
        input: ThreadDocumentRenderInput,
        signatures: [String: BodyContentSignature],
        buildKey: ThreadRenderState.BuildKey
    )? {
        guard threadId != nil, !emails.isEmpty else { return nil }
        let state = renderState
        let input = state.renderInput()
        let signatures = Dictionary(
            uniqueKeysWithValues: emails.map { email in
                (email.id, bodySignature(for: email))
            }
        )
        return (input, signatures, state.buildKey)
    }

    private func currentRenderCacheKey() -> AnyHashable {
        let keyStart = ThreadPerfLogger.nowNs()
        let key = AnyHashable(renderState.cacheKey)
        ThreadPerfLogger.log(
            threadId: threadId,
            stage: "cache_key_build",
            durationMs: ThreadPerfLogger.elapsedMs(since: keyStart),
            details: "emails=\(emails.count)"
        )
        return key
    }

    private func initialHydratedIdsForCurrentExpanded() -> Set<String> {
        Set(
            emails
                .filter { email in
                    expandedEmailIds.contains(email.id)
                        && (email.bodyFetched
                            || !(email.htmlBody?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
                            || !(email.textBody?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true))
                }
                .map(\.id)
        )
    }

    private func applyCachedDocumentIfAvailable() -> Bool {
        guard !emails.isEmpty else { return false }
        let key = currentRenderCacheKey()
        let lookupStart = ThreadPerfLogger.nowNs()
        guard let cached = ThreadDocumentRenderCache.shared.document(for: key) else {
            ThreadPerfLogger.log(
                threadId: threadId,
                stage: "cache_lookup",
                durationMs: ThreadPerfLogger.elapsedMs(since: lookupStart),
                details: "path=frame0 result=MISS"
            )
            return false
        }
        let lookupMs = ThreadPerfLogger.elapsedMs(since: lookupStart)
        let signatures = Dictionary(
            uniqueKeysWithValues: emails.map { email in
                (email.id, bodySignature(for: email))
            }
        )
        webViewRenderFailure = nil
        renderedDocument = cached
        renderedDocumentKey = documentBuildKey
        renderedBodySignatures = signatures
        hydratedBodyEmailIds = initialHydratedIdsForCurrentExpanded()
        ThreadPerfLogger.log(
            threadId: threadId,
            stage: "cache_lookup",
            durationMs: lookupMs,
            details: "path=frame0 result=HIT htmlBytes=\(cached.html.utf8.count)"
        )
        return true
    }

    private func renderInitialThreadDocumentSynchronouslyIfSmall() {
        guard renderedDocument == nil else { return }
        if applyCachedDocumentIfAvailable() { return }
        // Only expanded messages are rendered in the initial document (collapsed rows emit a
        // lightweight 1-line shell), so base the Frame-0 synchronous cap strictly on expanded bytes.
        let expandedBodyBytes = emails
            .filter { expandedEmailIds.contains($0.id) }
            .reduce(0) { acc, email in
                acc + (email.htmlBody?.utf8.count ?? 0) + (email.textBody?.utf8.count ?? 0)
            }
        guard expandedBodyBytes <= 96_000,
              let prepared = makeDocumentRenderInput() else {
            ThreadPerfLogger.log(
                threadId: threadId,
                stage: "render_sync_skip",
                details: "reason=expanded_over_96kb emails=\(emails.count) expanded=\(expandedEmailIds.count) expandedBodyBytes=\(expandedBodyBytes)"
            )
            return
        }
        let renderNum = threadId.map { ThreadPerfLogger.nextFullRenderIndex(for: $0) } ?? 0
        let start = ThreadPerfLogger.nowNs()
        let cacheKey = currentRenderCacheKey()
        let doc = ThreadHTMLDocumentBuilder.render(prepared.input)
        ThreadDocumentRenderCache.shared.store(doc, for: cacheKey)
        webViewRenderFailure = nil
        renderedDocument = doc
        renderedDocumentKey = prepared.buildKey
        renderedBodySignatures = prepared.signatures
        hydratedBodyEmailIds = initialHydratedIdsForCurrentExpanded()
        ThreadPerfLogger.log(
            threadId: threadId,
            stage: "render_sync_done",
            durationMs: ThreadPerfLogger.elapsedMs(since: start),
            details: "renderNum=\(renderNum) htmlBytes=\(doc.html.utf8.count) expandedBodyBytes=\(expandedBodyBytes)"
        )
    }

    private func rebuildThreadDocumentOffMainThread() async {
        guard let prepared = makeDocumentRenderInput() else {
            inFlightRenderTask?.cancel()
            inFlightRenderTask = nil
            inFlightRenderKey = nil
            inFlightRenderToken = nil
            renderedDocument = nil
            renderedDocumentKey = nil
            renderedBodySignatures = [:]
            hydratedBodyEmailIds = []
            return
        }
        if renderedDocument != nil, renderedDocumentKey == prepared.buildKey {
            return
        }

        let cacheKey = currentRenderCacheKey()
        if let cached = ThreadDocumentRenderCache.shared.document(for: cacheKey) {
            ThreadPerfLogger.log(
                threadId: threadId,
                stage: "cache_lookup",
                details: "path=async_rebuild result=HIT htmlBytes=\(cached.html.utf8.count)"
            )
            inFlightRenderTask?.cancel()
            inFlightRenderTask = nil
            inFlightRenderKey = nil
            inFlightRenderToken = nil
            webViewRenderFailure = nil
            renderedDocument = cached
            renderedDocumentKey = prepared.buildKey
            renderedBodySignatures = prepared.signatures
            hydratedBodyEmailIds = initialHydratedIdsForCurrentExpanded()
            return
        }

        // Deduplicate concurrent identical rebuilds; cancel any stale rebuild for an older key.
        if inFlightRenderKey == cacheKey, let existingTask = inFlightRenderTask {
            await existingTask.value
            return
        }
        inFlightRenderTask?.cancel()
        let renderToken = UUID()
        inFlightRenderKey = cacheKey
        inFlightRenderToken = renderToken

        let renderNum = prepared.buildKey.threadId.map { ThreadPerfLogger.nextFullRenderIndex(for: $0) } ?? 0
        let input = prepared.input
        let targetThreadId = prepared.buildKey.threadId
        let builtExpandedIds = Set(input.messages.filter(\.isExpanded).map(\.emailId))
        let builtHydratedIds = Set(
            input.messages
                .filter { msg in
                    msg.isExpanded
                        && (msg.bodyFetched
                            || !(msg.htmlBody?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
                            || !(msg.textBody?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true))
                }
                .map(\.emailId)
        )
        let scheduledNs = ThreadPerfLogger.nowNs()
        ThreadPerfLogger.log(
            threadId: targetThreadId,
            stage: "render_async_start",
            details: "renderNum=\(renderNum) msgs=\(input.messages.count) expanded=\(builtExpandedIds.count) cacheResult=MISS"
        )

        let task = Task { @MainActor in
            let (doc, dispatchDelayMs, workerDurMs) = await Task.detached(priority: .userInitiated) { () -> (RenderedThreadDocument, Double, Double) in
                let workerStart = ThreadPerfLogger.nowNs()
                let delayMs = ThreadPerfLogger.elapsedMs(since: scheduledNs, to: workerStart)
                let rendered = ThreadHTMLDocumentBuilder.render(input)
                let durMs = ThreadPerfLogger.elapsedMs(since: workerStart)
                return (rendered, delayMs, durMs)
            }.value

            guard !Task.isCancelled, self.threadId == targetThreadId, self.inFlightRenderToken == renderToken else { return }
            let totalAsyncMs = ThreadPerfLogger.elapsedMs(since: scheduledNs)
            ThreadDocumentRenderCache.shared.store(doc, for: cacheKey)
            cancelAllInPlaceUpdates()
            lazyHydrationTask?.cancel()
            lazyHydrationTask = nil
            webViewRenderFailure = nil
            renderedDocument = doc
            renderedDocumentKey = prepared.buildKey
            renderedBodySignatures = prepared.signatures
            hydratedBodyEmailIds = builtHydratedIds

            // Reconcile any email expanded, collapsed, or hydrated while this full document rebuild was in flight.
            var reconciledCount = 0
            for email in emails where expandedEmailIds.contains(email.id) {
                let currentSig = bodySignature(for: email)
                if !builtExpandedIds.contains(email.id) {
                    renderedBodySignatures[email.id] = currentSig
                    reconciledCount += 1
                    if email.bodyFetched {
                        updateSingleMessageBodyInPlace(for: email, setExpandedOnComplete: true)
                    } else {
                        webViewController.toggleMessageExpanded(emailId: email.id, expanded: true, isBodyLoading: true)
                    }
                } else if let builtSig = prepared.signatures[email.id], builtSig != currentSig {
                    renderedBodySignatures[email.id] = currentSig
                    reconciledCount += 1
                    updateSingleMessageBodyInPlace(for: email)
                }
            }
            for collapsedId in builtExpandedIds.subtracting(expandedEmailIds) {
                reconciledCount += 1
                webViewController.toggleMessageExpanded(emailId: collapsedId, expanded: false)
            }
            ThreadPerfLogger.log(
                threadId: targetThreadId,
                stage: "render_async_done",
                durationMs: totalAsyncMs,
                details: String(
                    format: "renderNum=%d dispatchDelayMs=%.1f workerMs=%.1f htmlBytes=%d reconciledInFlight=%d",
                    renderNum,
                    dispatchDelayMs,
                    workerDurMs,
                    doc.html.utf8.count,
                    reconciledCount
                )
            )
        }
        inFlightRenderTask = task
        await task.value
        if inFlightRenderToken == renderToken {
            inFlightRenderKey = nil
            inFlightRenderTask = nil
            inFlightRenderToken = nil
        }
    }

    /// After bodies hydrate in place, re-render the full thread off-main and cache it so closing and
    /// reopening the thread paints immediately on Frame 0 instead of re-rendering from scratch.
    private func scheduleRenderCacheWarmUp() {
        renderCacheWarmTask?.cancel()
        let targetThreadId = threadId
        renderCacheWarmTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(600))
            guard !Task.isCancelled, self.threadId == targetThreadId,
                  self.fetchingBodyIds.isEmpty,
                  let prepared = self.makeDocumentRenderInput() else { return }
            let cacheKey = self.currentRenderCacheKey()
            if ThreadDocumentRenderCache.shared.document(for: cacheKey) != nil { return }
            let input = prepared.input
            let doc = await Task.detached(priority: .utility) {
                ThreadHTMLDocumentBuilder.render(input)
            }.value
            guard !Task.isCancelled, self.threadId == targetThreadId else { return }
            ThreadDocumentRenderCache.shared.store(doc, for: cacheKey)
        }
    }

    private func cancelAllInPlaceUpdates() {
        renderCacheWarmTask?.cancel()
        renderCacheWarmTask = nil
        for task in inPlaceUpdateTasksByEmailId.values {
            task.cancel()
        }
        inPlaceUpdateTasksByEmailId.removeAll()
        inPlaceUpdateGenerationByEmailId.removeAll()
    }

    private static let maxWebContentTerminationRetries: Int = 2

    private func handleWebContentTerminationRecovery() {
        guard terminationRetryCount < Self.maxWebContentTerminationRetries else {
            terminationRetryTask?.cancel()
            terminationRetryTask = nil
            webViewRenderFailure = "This conversation couldn’t be displayed because the renderer stopped repeatedly."
            return
        }
        terminationRetryCount += 1
        let delayMs = terminationRetryCount == 1 ? 250 : 750
        let expectedThreadId = threadId
        terminationRetryTask?.cancel()
        terminationRetryTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(delayMs))
            guard !Task.isCancelled, self.threadId == expectedThreadId else { return }
            self.webViewReloadGeneration += 1
        }
    }

    private func applyHydratedBodyEntry(
        _ entry: RenderedMessageBodyEntry,
        for email: EmailRecord,
        item: ThreadMessageRenderItem,
        isDarkMode: Bool,
        setExpanded: Bool? = nil,
        shouldWarmDocumentCache: Bool = true
    ) {
        let emailId = email.id
        let isForceLightCard = isDarkMode && forceLightModeEmailIds.contains(emailId)
        let showQuoted = quotedOpenEmailIds.contains(emailId)
        let isBodyLoading = ThreadHTMLDocumentBuilder.isAwaitingFullBody(item)
        if !isBodyLoading {
            hydratedBodyEmailIds.insert(emailId)
        }
        var bannersInnerHTML: String? = nil
        var trackerChipInnerHTML: String? = nil
        if let existing = renderedDocument {
            var updatedMeta = existing.messageMeta
            updatedMeta[emailId] = entry.meta
            renderedDocument = RenderedThreadDocument(
                html: existing.html,
                actionNonce: existing.actionNonce,
                contentSecurityPolicy: existing.contentSecurityPolicy,
                messageMeta: updatedMeta
            )
            bannersInnerHTML = ThreadHTMLDocumentBuilder.renderBannersInnerHTML(
                emailId: emailId,
                actionNonce: existing.actionNonce,
                meta: entry.meta,
                loadRemoteImages: item.loadRemoteImages,
                imageProxy: ThreadProxyFactory.imageProxy(environment: environment),
                isDarkMode: isDarkMode,
                forceLightMode: forceLightModeEmailIds.contains(emailId)
            )
            trackerChipInnerHTML = ThreadHTMLDocumentBuilder.renderTrackerChipInnerHTML(
                emailId: emailId,
                actionNonce: existing.actionNonce,
                blockedTrackerCount: entry.meta.blockedTrackerCount
            )
        }
        webViewController.updateMessageBody(
            emailId: emailId,
            mainBodyShadowHTML: entry.mainShadowHTML,
            quotedBodyShadowHTML: entry.quotedShadowHTML,
            hasQuotedText: entry.meta.hasQuotedText,
            showQuotedText: showQuoted,
            isForceLightCard: isForceLightCard,
            bannersInnerHTML: bannersInnerHTML,
            trackerChipInnerHTML: trackerChipInnerHTML,
            attachmentsInnerHTML: ThreadHTMLDocumentBuilder.renderAttachmentsInnerHTML(
                emailId: emailId,
                actionNonce: renderedDocument?.actionNonce ?? "",
                attachments: item.attachments
            ),
            isBodyLoading: isBodyLoading,
            setExpanded: setExpanded
        )
        if shouldWarmDocumentCache {
            scheduleRenderCacheWarmUp()
        }
    }

    private func updateSingleMessageBodyInPlace(
        for email: EmailRecord,
        setExpandedOnComplete: Bool? = nil
    ) {
        let isDark = colorScheme == .dark
        let item = renderState.renderItem(for: email)
        let priors = priorMessagesByEmailId[email.id] ?? []
        let trackerBlocking = environment.settings.trackerBlockingEnabled
        let proxy = ThreadProxyFactory.imageProxy(environment: environment)
        let emailId = email.id
        let expectedThreadId = threadId
        let shouldUseBodyCache = !ThreadHTMLDocumentBuilder.isAwaitingFullBody(item) && email.bodyFetched
        let bodyCacheKey = messageBodyCacheKey(
            for: email,
            priors: priors,
            isDarkMode: isDark,
            loadRemoteImages: item.loadRemoteImages
        )

        if shouldUseBodyCache, let cachedEntry = RenderedMessageBodyCache.shared.entry(for: bodyCacheKey) {
            ThreadPerfLogger.log(
                threadId: expectedThreadId,
                stage: "inplace_hydrate_cache_hit",
                details: "email=\(ThreadPerfLogger.shortId(emailId)) setExpanded=\(setExpandedOnComplete.map { String($0) } ?? "nil")"
            )
            applyHydratedBodyEntry(
                cachedEntry,
                for: email,
                item: item,
                isDarkMode: isDark,
                setExpanded: setExpandedOnComplete
            )
            return
        }

        let generation = (inPlaceUpdateGenerationByEmailId[emailId] ?? 0) + 1
        inPlaceUpdateGenerationByEmailId[emailId] = generation
        inPlaceUpdateTasksByEmailId[emailId]?.cancel()

        let startNs = ThreadPerfLogger.nowNs()
        inPlaceUpdateTasksByEmailId[emailId] = Task {
            let (entry, workerMs) = await Task.detached(priority: .userInitiated) {
                let wStart = ThreadPerfLogger.nowNs()
                let res = ThreadHTMLDocumentBuilder.renderSingleMessageShadowBodies(
                    item,
                    priorMessages: priors,
                    isDarkMode: isDark,
                    trackerBlockingEnabled: trackerBlocking,
                    imageProxy: proxy
                )
                let built = RenderedMessageBodyEntry(
                    mainShadowHTML: res.mainShadowHTML,
                    quotedShadowHTML: res.quotedShadowHTML,
                    meta: res.meta
                )
                return (built, ThreadPerfLogger.elapsedMs(since: wStart))
            }.value

            await MainActor.run {
                guard !Task.isCancelled,
                      self.threadId == expectedThreadId,
                      self.inPlaceUpdateGenerationByEmailId[emailId] == generation else {
                    return
                }
                self.inPlaceUpdateTasksByEmailId.removeValue(forKey: emailId)
                if shouldUseBodyCache {
                    RenderedMessageBodyCache.shared.store(entry, for: bodyCacheKey)
                }
                applyHydratedBodyEntry(
                    entry,
                    for: email,
                    item: item,
                    isDarkMode: isDark,
                    setExpanded: setExpandedOnComplete
                )
                ThreadPerfLogger.log(
                    threadId: expectedThreadId,
                    stage: "inplace_hydrate_dispatched",
                    durationMs: ThreadPerfLogger.elapsedMs(since: startNs),
                    details: String(
                        format: "email=%@ workerMs=%.1f bodyFetched=%@ mainShadowBytes=%d setExpanded=%@",
                        ThreadPerfLogger.shortId(emailId),
                        workerMs,
                        item.bodyFetched ? "true" : "false",
                        entry.mainShadowHTML.utf8.count,
                        setExpandedOnComplete.map { String($0) } ?? "nil"
                    )
                )
            }
        }
    }

    /// Lazily hydrates cached collapsed messages in the background (ordered nearest-to-expanded,
    /// bottom-to-top) after initial WebView load completes, yielding briefly between messages so
    /// scrolling remains 60fps.
    private func scheduleLazyCollapsedHydration() {
        guard renderedDocument != nil, let targetThreadId = threadId else { return }
        let orderedIds = ThreadLazyHydrationOrder.orderedCollapsedIds(
            emailIds: emails.map(\.id),
            expandedIds: expandedEmailIds
        )
        let pendingIds = orderedIds.filter { id in
            guard !hydratedBodyEmailIds.contains(id),
                  let email = emails.first(where: { $0.id == id }),
                  email.bodyFetched else {
                return false
            }
            return true
        }
        guard !pendingIds.isEmpty else { return }

        lazyHydrationTask?.cancel()
        lazyHydrationTask = Task(priority: .utility) { @MainActor in
            // Let the initial paint + auto-scroll settle before starting background collapsed hydration.
            try? await Task.sleep(for: .milliseconds(120))
            guard !Task.isCancelled, self.threadId == targetThreadId else { return }

            for emailId in pendingIds {
                guard !Task.isCancelled, self.threadId == targetThreadId else { return }
                if self.hydratedBodyEmailIds.contains(emailId) { continue }
                guard let email = self.emails.first(where: { $0.id == emailId }),
                      email.bodyFetched else { continue }

                let isDark = self.colorScheme == .dark
                let item = self.renderState.renderItem(for: email)
                let priors = self.priorMessagesByEmailId[emailId] ?? []
                let trackerBlocking = self.environment.settings.trackerBlockingEnabled
                let proxy = ThreadProxyFactory.imageProxy(environment: self.environment)
                let cacheKey = self.messageBodyCacheKey(
                    for: email,
                    priors: priors,
                    isDarkMode: isDark,
                    loadRemoteImages: item.loadRemoteImages
                )

                let entry: RenderedMessageBodyEntry
                if let cached = RenderedMessageBodyCache.shared.entry(for: cacheKey) {
                    entry = cached
                } else {
                    entry = await Task.detached(priority: .utility) {
                        let res = ThreadHTMLDocumentBuilder.renderSingleMessageShadowBodies(
                            item,
                            priorMessages: priors,
                            isDarkMode: isDark,
                            trackerBlockingEnabled: trackerBlocking,
                            imageProxy: proxy
                        )
                        return RenderedMessageBodyEntry(
                            mainShadowHTML: res.mainShadowHTML,
                            quotedShadowHTML: res.quotedShadowHTML,
                            meta: res.meta
                        )
                    }.value
                    guard !Task.isCancelled, self.threadId == targetThreadId else { return }
                    RenderedMessageBodyCache.shared.store(entry, for: cacheKey)
                }

                guard !Task.isCancelled,
                      self.threadId == targetThreadId,
                      !self.hydratedBodyEmailIds.contains(emailId) else { continue }

                self.applyHydratedBodyEntry(
                    entry,
                    for: email,
                    item: item,
                    isDarkMode: isDark,
                    setExpanded: nil,
                    shouldWarmDocumentCache: false
                )

                // Brief yield between collapsed messages so scrolling stays smooth.
                try? await Task.sleep(for: .milliseconds(35))
            }
        }
    }

    private func performInitialAutoScrollIfNeeded(for threadId: String) {
        guard autoScrolledThreadId != threadId || retargetsScrollOnLoad,
              !userInteractedWithExpansion,
              !webViewController.hasUserScrolled,
              initializedExpansionThreadId == threadId,
              !emails.isEmpty else {
            return
        }
        autoScrolledThreadId = threadId

        if let target = initialScrollTargetEmailId {
            ThreadPerfLogger.log(
                threadId: threadId,
                stage: "auto_scroll_trigger",
                details: "mode=earliest_unread target=\(ThreadPerfLogger.shortId(target))"
            )
            webViewController.scrollToMessage(emailId: target, animated: false)
            return
        }

        guard let firstExpandedIndex = emails.firstIndex(where: { expandedEmailIds.contains($0.id) }),
              firstExpandedIndex > 0 else {
            ThreadPerfLogger.log(
                threadId: threadId,
                stage: "auto_scroll_trigger",
                details: "mode=none"
            )
            return
        }
        let anchorEmailId = emails[firstExpandedIndex - 1].id
        ThreadPerfLogger.log(
            threadId: threadId,
            stage: "auto_scroll_trigger",
            details: "mode=preceding_collapsed target=\(ThreadPerfLogger.shortId(anchorEmailId))"
        )
        webViewController.scrollToMessage(emailId: anchorEmailId, animated: false)
    }

    // MARK: - Web Action Dispatch & Native UIMenu

    private func handleThreadWebAction(_ action: ThreadWebAction) {
        switch action {
        case .toggleMessage(let emailId):
            guard let email = emails.first(where: { $0.id == emailId }) else { return }
            toggleExpansion(for: email)

        case .toggleQuote(let emailId):
            let nextOpen = !quotedOpenEmailIds.contains(emailId)
            if nextOpen {
                quotedOpenEmailIds.insert(emailId)
            } else {
                quotedOpenEmailIds.remove(emailId)
            }
            webViewController.toggleQuoted(emailId: emailId, expanded: nextOpen)

        case .toggleRecipients(let emailId):
            let nextOpen = !recipientsOpenEmailIds.contains(emailId)
            if nextOpen {
                recipientsOpenEmailIds.insert(emailId)
            } else {
                recipientsOpenEmailIds.remove(emailId)
            }
            webViewController.toggleRecipients(emailId: emailId, expanded: nextOpen)

        case .reply(let emailId):
            guard let email = emails.first(where: { $0.id == emailId }) else { return }
            router.presentCompose(.reply(emailId: email.id, threadId: email.threadId))

        case .menu(let emailId):
            presentFallbackMenu(for: emailId)

        case .loadImages(let emailId):
            guard let email = emails.first(where: { $0.id == emailId }) else { return }
            if ThreadProxyFactory.imageProxy(environment: environment) == .unavailable {
                let expectedThreadId = threadId
                Task {
                    // Ready before the document that needs it loads.
                    // Failing leaves the banner, to try again.
                    do {
                        try await environment.webViewPool.prepareDirectImages()
                    } catch {
                        return
                    }
                    guard threadId == expectedThreadId else { return }
                    loadImages(of: email) { directImagesEmailIds.insert(email.id) }
                }
            } else {
                loadImages(of: email) { loadRemoteImagesEmailIds.insert(email.id) }
            }

        case .showTrackers(let emailId):
            if let meta = renderedDocument?.messageMeta[emailId], meta.blockedTrackerCount > 0 {
                trackerSheetInfo = TrackerSheetInfo(
                    id: emailId,
                    blockedCount: meta.blockedTrackerCount,
                    blockedDomains: meta.blockedDomains
                )
            }

        case .toggleLightMode(let emailId):
            guard let email = emails.first(where: { $0.id == emailId }) else { return }
            toggleLightMode(for: email)

        case .attachment(let emailId, let blobId):
            guard let email = emails.first(where: { $0.id == emailId }),
                  let attachment = email.visibleAttachments.first(where: { $0.blobId == blobId }) else {
                return
            }
            let displayName = attachment.name ?? "Attachment"
            let localURL = environment.attachmentCache.url(forBlobId: attachment.blobId)
            router.presentAttachment(
                AttachmentPresentation(
                    blobId: attachment.blobId,
                    filename: displayName,
                    mimeType: attachment.type,
                    size: attachment.size,
                    localURL: localURL
                )
            )

        case .editDraft(let emailId):
            guard let email = emails.first(where: { $0.id == emailId }) else { return }
            resumeDraft(for: email)

        case .discardDraft(let emailId):
            guard let email = emails.first(where: { $0.id == emailId }) else { return }
            pendingDiscardDraftEmail = email

        case .unsubscribe:
            if let email = emails.last(where: {
                !unsubscribedEmailIds.contains($0.id) && evaluateUnsubscribeDecision(for: $0) != .unavailable
            }) {
                triggerUnsubscribe(for: email)
            }
        }
    }

    private func loadImages(of email: EmailRecord, allowing allow: () -> Void) {
        let hadRemoteCSP = documentBuildKey.needsRemoteProxyCSP
        allow()
        // Otherwise the change flips `needsRemoteProxyCSP`, which rebuilds the document with a
        // policy that lets images in.
        if hadRemoteCSP {
            updateSingleMessageBodyInPlace(for: email)
        }
    }

    private func resumeDraft(for email: EmailRecord) {
        let localDraftId: String?
        if let accountId = environment.accountId {
            localDraftId = try? environment.database.reader.read { db in
                try String.fetchOne(
                    db,
                    sql: "SELECT clientId FROM local_drafts WHERE accountId = ? AND serverEmailId = ? LIMIT 1",
                    arguments: [accountId, email.id]
                )
            }
        } else {
            localDraftId = nil
        }
        router.presentCompose(
            .editDraft(
                localDraftId: localDraftId,
                serverEmailId: email.id,
                threadId: email.threadId
            )
        )
    }

    private func discardDraft(for email: EmailRecord) {
        let emailId = email.id
        let accountId = environment.accountId
        let isOnlyMessageInThread = emails.count <= 1
        let engine = environment.syncEngine
        // A draft the user has trashed is deleted from there.
        let isInBin = mailboxes.contains { $0.isTrashOrJunk && email.parsedMailboxIds.contains($0.id) }
        let source: DeletionSource = isInBin ? .trashAndSpam : .drafts

        Task {
            do {
                if let accountId {
                    if let engine {
                        let matchingClientIds = try await environment.database.reader.read { db in
                            try String.fetchAll(
                                db,
                                sql: "SELECT clientId FROM local_drafts WHERE accountId = ? AND serverEmailId = ?",
                                arguments: [accountId, emailId]
                            )
                        }
                        // Each queues the removal of its server copy along with its own.
                        for clientId in matchingClientIds {
                            try await engine.draftSync.discardDraft(clientId: clientId)
                        }
                        // Enqueue permanent deletion BEFORE removing any other local draft row so a failed
                        // enqueue never leaves an orphaned live draft hidden from the user.
                        _ = try await engine.outbox.deletePermanently(emailIds: [emailId], from: source)
                    } else {
                        try await environment.database.writer.write { db in
                            _ = try EmailRecord.deleteEmails(accountId: accountId, ids: [emailId], in: db)
                        }
                    }

                    try await environment.database.writer.write { db in
                        try db.execute(
                            sql: "DELETE FROM local_drafts WHERE accountId = ? AND serverEmailId = ?",
                            arguments: [accountId, emailId]
                        )
                    }

                    if let engine {
                        _ = try? await engine.flushOutbox()
                    }
                } else if let engine {
                    _ = try await engine.outbox.deletePermanently(emailIds: [emailId], from: source)
                    _ = try? await engine.flushOutbox()
                }

                router.showUndoBanner(
                    message: "Draft discarded",
                    systemImage: "trash",
                    duration: 3.0
                )
                if isOnlyMessageInThread {
                    clearSelectionIfCompact()
                }
            } catch {
                discardDraftErrorMessage = error.localizedDescription
            }
        }
    }

    private func toggleLightMode(for email: EmailRecord) {
        if forceLightModeEmailIds.contains(email.id) {
            forceLightModeEmailIds.remove(email.id)
        } else {
            forceLightModeEmailIds.insert(email.id)
        }
        updateSingleMessageBodyInPlace(for: email)
    }

    private func triggerUnsubscribe(for email: EmailRecord) {
        let decision = evaluateUnsubscribeDecision(for: email)
        guard decision != .unavailable else { return }
        activeUnsubscribeEmailId = email.id
        unsubscribeCoordinator.triggerUnsubscribe(decision: decision, router: router)
    }

    private func handleExternalLinkTap(_ url: URL) {
        guard let scheme = url.scheme?.lowercased() else { return }

        if scheme == "mailto" {
            _ = router.handleURL(url)
            return
        }
        if scheme == "tel" {
            UIApplication.shared.open(url)
            return
        }
        if scheme == "http" || scheme == "https" {
            var mergedAnchorTexts: [String: [String]] = [:]
            if let metas = renderedDocument?.messageMeta.values {
                for meta in metas {
                    for (key, texts) in meta.anchorTexts {
                        mergedAnchorTexts[key, default: []].append(contentsOf: texts)
                    }
                }
            }
            if let warning = LinkPhishingInspector.inspect(url: url, anchorTextMap: mergedAnchorTexts) {
                suspiciousLinkWarning = warning
            } else {
                UIApplication.shared.open(url)
            }
        }
    }

    private func buildNativeMessageMenu(for emailId: String) -> UIMenu? {
        guard let email = emails.first(where: { $0.id == emailId }) else { return nil }
        let hasMultipleRecipients = (email.parsedTo.count + email.parsedCc.count) > 1
        let unsubscribeDecision = evaluateUnsubscribeDecision(for: email)
        let isUnsubscribed = unsubscribedEmailIds.contains(email.id)
        let isForceLight = forceLightModeEmailIds.contains(email.id)

        var replyGroup: [UIMenuElement] = [
            UIAction(title: "Reply", image: UIImage(systemName: "arrowshape.turn.up.left")) { _ in
                router.presentCompose(.reply(emailId: email.id, threadId: email.threadId))
            }
        ]
        if hasMultipleRecipients {
            replyGroup.append(
                UIAction(title: "Reply All", image: UIImage(systemName: "arrowshape.turn.up.left.2")) { _ in
                    router.presentCompose(.replyAll(emailId: email.id, threadId: email.threadId))
                }
            )
        }
        replyGroup.append(
            UIAction(title: "Forward", image: UIImage(systemName: "arrowshape.turn.up.right")) { _ in
                router.presentCompose(.forward(emailId: email.id, threadId: email.threadId))
            }
        )

        var statusGroup: [UIMenuElement] = [
            UIAction(
                title: isThreadPinned ? "Unpin" : "Pin",
                image: UIImage(systemName: isThreadPinned ? "pin.slash" : "pin")
            ) { _ in
                performTogglePin()
            },
            UIAction(
                title: isThreadUnread ? "Mark Read" : "Mark Unread",
                image: UIImage(systemName: isThreadUnread ? "envelope.open" : "envelope.badge")
            ) { _ in
                if isThreadUnread {
                    performSetRead(true)
                } else {
                    performSetRead(false)
                }
            },
        ]

        if colorScheme == .dark {
            statusGroup.append(
                UIAction(
                    title: isForceLight ? "Use Dark Mode" : "View in Light Mode",
                    image: UIImage(systemName: isForceLight ? "moon" : "sun.max")
                ) { _ in
                    toggleLightMode(for: email)
                }
            )
        }

        if unsubscribeDecision != .unavailable {
            let unsubAction = UIAction(
                title: isUnsubscribed ? "Unsubscribed" : "Unsubscribe",
                image: UIImage(systemName: isUnsubscribed ? "checkmark.circle" : "bell.slash"),
                attributes: isUnsubscribed ? [.disabled] : []
            ) { _ in
                triggerUnsubscribe(for: email)
            }
            statusGroup.append(unsubAction)
        }

        let destructiveGroup: [UIMenuElement] = [
            UIAction(
                title: deletePlan.menuTitle,
                image: UIImage(systemName: "trash"),
                attributes: .destructive
            ) { _ in
                requestDelete()
            }
        ]

        var menuSections: [UIMenuElement] = []

        if email.isDraft {
            let draftGroup: [UIMenuElement] = [
                UIAction(title: "Resume Draft", image: UIImage(systemName: "square.and.pencil")) { _ in
                    resumeDraft(for: email)
                },
                UIAction(
                    title: "Discard Draft",
                    image: UIImage(systemName: "trash"),
                    attributes: .destructive
                ) { _ in
                    pendingDiscardDraftEmail = email
                },
            ]
            menuSections.append(UIMenu(options: .displayInline, children: draftGroup))
        }

        menuSections.append(contentsOf: [
            UIMenu(options: .displayInline, children: replyGroup),
            UIMenu(options: .displayInline, children: statusGroup),
            UIMenu(options: .displayInline, children: destructiveGroup),
        ])

        return UIMenu(children: menuSections)
    }

    private func presentFallbackMenu(for emailId: String) {
        guard let email = emails.first(where: { $0.id == emailId }) else { return }
        let hasMultipleRecipients = (email.parsedTo.count + email.parsedCc.count) > 1
        let unsubscribeDecision = evaluateUnsubscribeDecision(for: email)
        let isUnsubscribed = unsubscribedEmailIds.contains(email.id)
        let isForceLight = forceLightModeEmailIds.contains(email.id)

        var actions: [UIAlertAction] = []
        if email.isDraft {
            actions.append(
                UIAlertAction(title: "Resume Draft", style: .default) { _ in
                    resumeDraft(for: email)
                }
            )
            actions.append(
                UIAlertAction(title: "Discard Draft", style: .destructive) { _ in
                    pendingDiscardDraftEmail = email
                }
            )
        }
        actions.append(
            UIAlertAction(title: "Reply", style: .default) { _ in
                router.presentCompose(.reply(emailId: email.id, threadId: email.threadId))
            }
        )
        if hasMultipleRecipients {
            actions.append(
                UIAlertAction(title: "Reply All", style: .default) { _ in
                    router.presentCompose(.replyAll(emailId: email.id, threadId: email.threadId))
                }
            )
        }
        actions.append(
            UIAlertAction(title: "Forward", style: .default) { _ in
                router.presentCompose(.forward(emailId: email.id, threadId: email.threadId))
            }
        )
        actions.append(
            UIAlertAction(title: isThreadPinned ? "Unpin" : "Pin", style: .default) { _ in
                performTogglePin()
            }
        )
        actions.append(
            UIAlertAction(title: isThreadUnread ? "Mark Read" : "Mark Unread", style: .default) { _ in
                performSetRead(isThreadUnread)
            }
        )
        if colorScheme == .dark {
            actions.append(
                UIAlertAction(title: isForceLight ? "Use Dark Mode" : "View in Light Mode", style: .default) { _ in
                    toggleLightMode(for: email)
                }
            )
        }
        if unsubscribeDecision != .unavailable && !isUnsubscribed {
            actions.append(
                UIAlertAction(title: "Unsubscribe", style: .default) { _ in
                    triggerUnsubscribe(for: email)
                }
            )
        }
        actions.append(
            UIAlertAction(
                title: deletePlan.menuTitle,
                style: .destructive
            ) { _ in
                requestDelete()
            }
        )

        webViewController.presentFallbackActionSheet(for: emailId, title: email.senderDisplayName, actions: actions)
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
                    title: deletePlan.toolbarTitle,
                    systemImage: "trash",
                    tint: ThemePalette.destructive,
                    id: "threadDetail.action.delete"
                ) {
                    requestDelete()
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
                    performSetRead(true)
                } label: {
                    Label("Mark read", systemImage: "envelope.open")
                }
                .accessibilityIdentifier("threadDetail.more.markRead")
            } else {
                Button {
                    performSetRead(false)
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
            } else if !SpamActionScope.reportable(emails, mailboxes: mailboxes).isEmpty {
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
                    if allExpanded, let last = emails.last {
                        let previousIds = expandedEmailIds
                        expandedEmailIds = [last.id]
                        for email in emails where previousIds.contains(email.id) && email.id != last.id {
                            webViewController.toggleMessageExpanded(emailId: email.id, expanded: false)
                        }
                    } else {
                        for email in emails where !expandedEmailIds.contains(email.id) {
                            expandMessage(email)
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

    private func startObservingThread(source: String = "unknown") {
        let key = ObservationKey(accountId: environment.accountId, threadId: threadId)
        if observingKey == key, observationCancellable != nil {
            return
        }

        observationCancellable?.cancel()
        observationCancellable = nil
        observingKey = key

        guard let accountId = environment.accountId, let threadId else {
            observingKey = nil
            emails = []
            mailboxes = []
            expandedEmailIds = []
            quotedOpenEmailIds = []
            recipientsOpenEmailIds = []
            loadRemoteImagesEmailIds = []
            directImagesEmailIds = []
            initializedExpansionThreadId = nil
            autoScrolledThreadId = nil
            retargetsScrollOnLoad = false
            webViewController.hasUserScrolled = false
            userInteractedWithExpansion = false
            autoRead.reset()
            forceLightModeEmailIds = []
            renderedDocument = nil
            renderedDocumentKey = nil
            renderedBodySignatures = [:]
            hydratedBodyEmailIds = []
            inFlightRenderTask?.cancel()
            inFlightRenderTask = nil
            inFlightRenderKey = nil
            inFlightRenderToken = nil
            lazyHydrationTask?.cancel()
            lazyHydrationTask = nil
            collapsedBackfillTask?.cancel()
            collapsedBackfillTask = nil
            backfillingCollapsedIds = []
            terminationRetryCount = 0
            terminationRetryTask?.cancel()
            terminationRetryTask = nil
            attachmentPrefetchTask?.cancel()
            attachmentPrefetchTask = nil
            prefetchedAttachmentEmailIds = []
            cancelAllInPlaceUpdates()
            hasLoadedOnce = false
            return
        }

        if initializedExpansionThreadId != threadId {
            expandedEmailIds = []
            quotedOpenEmailIds = []
            recipientsOpenEmailIds = []
            loadRemoteImagesEmailIds = []
            directImagesEmailIds = []
            initializedExpansionThreadId = nil
            autoScrolledThreadId = nil
            retargetsScrollOnLoad = false
            webViewController.hasUserScrolled = false
            userInteractedWithExpansion = false
            autoRead.reset()
            fetchingBodyIds = []
            forceLightModeEmailIds = []
            renderedDocument = nil
            renderedDocumentKey = nil
            renderedBodySignatures = [:]
            hydratedBodyEmailIds = []
            inFlightRenderTask?.cancel()
            inFlightRenderTask = nil
            inFlightRenderKey = nil
            inFlightRenderToken = nil
            lazyHydrationTask?.cancel()
            lazyHydrationTask = nil
            collapsedBackfillTask?.cancel()
            collapsedBackfillTask = nil
            backfillingCollapsedIds = []
            terminationRetryCount = 0
            terminationRetryTask?.cancel()
            terminationRetryTask = nil
            attachmentPrefetchTask?.cancel()
            attachmentPrefetchTask = nil
            prefetchedAttachmentEmailIds = []
            cancelAllInPlaceUpdates()
            webViewRenderFailure = nil
            hasLoadedOnce = false
        }

        ThreadPerfLogger.ensureTrace(threadId: threadId, source: "startObservingThread_\(source)")
        ThreadPerfLogger.log(
            threadId: threadId,
            stage: "start_observation",
            details: "source=\(source) alreadyInitialized=\(initializedExpansionThreadId == threadId)"
        )

        // Immediate synchronous local SQLite read so the thread appears on frame 0 with zero flicker.
        let dbSyncStart = ThreadPerfLogger.nowNs()
        if let initial = try? environment.database.reader.read({ db in
            try ThreadContent.fetch(accountId: accountId, threadId: threadId, in: db)
        }) {
            let dbSyncMs = ThreadPerfLogger.elapsedMs(since: dbSyncStart)
            ThreadPerfLogger.log(
                threadId: threadId,
                stage: "db_sync_read",
                durationMs: dbSyncMs,
                details: "source=\(source) emails=\(initial.emails.count) mailboxes=\(initial.mailboxes.count)"
            )
            applyLoadedSnapshot(emails: initial.emails, mailboxes: initial.mailboxes, threadId: threadId, source: "sync_\(source)")
        }

        // Any write to any email reports again, and search indexing makes many.
        let observation = ValueObservation.tracking { db in
            try ThreadContent.fetch(accountId: accountId, threadId: threadId, in: db)
        }.removeDuplicates()

        observationCancellable = observation.start(
            in: environment.database.reader,
            scheduling: .async(onQueue: .main),
            onError: { _ in },
            onChange: { [threadId] content in
                Task { @MainActor in
                    ThreadPerfLogger.log(
                        threadId: threadId,
                        stage: "db_observation_change",
                        details: "emails=\(content.emails.count) mailboxes=\(content.mailboxes.count)"
                    )
                    applyLoadedSnapshot(emails: content.emails, mailboxes: content.mailboxes, threadId: threadId, source: "grdb_obs")
                }
            }
        )
    }

    private func applyLoadedSnapshot(
        emails loadedEmails: [EmailRecord],
        mailboxes loadedMailboxes: [MailboxRecord],
        threadId: String,
        source: String = "unknown"
    ) {
        #if DEBUG
        let snapStart = ThreadPerfLogger.nowNs()
        let snapIndex = ThreadPerfLogger.nextSnapshotIndex(for: threadId)
        let prevCount = self.emails.count
        let prevUnreadCount = self.emails.filter(\.isUnread).count
        let prevFetchedCount = self.emails.filter(\.bodyFetched).count
        var totalHTMLBytes = 0
        var totalTextBytes = 0
        var fetchedCount = 0
        var unreadCount = 0
        #endif

        self.emails = loadedEmails
        var priorsMap: [String: [PriorThreadMessage]] = Dictionary(minimumCapacity: loadedEmails.count)
        var runningPriors: [PriorThreadMessage] = []
        runningPriors.reserveCapacity(loadedEmails.count)
        for email in loadedEmails {
            #if DEBUG
            totalHTMLBytes += email.htmlBody?.utf8.count ?? 0
            totalTextBytes += email.textBody?.utf8.count ?? 0
            if email.bodyFetched { fetchedCount += 1 }
            if email.isUnread { unreadCount += 1 }
            #endif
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
        #if DEBUG
        let presStart = ThreadPerfLogger.nowNs()
        #endif
        if initializedExpansionThreadId != threadId {
            initializedExpansionThreadId = threadId
            let presentation = ThreadInitialPresentation.compute(
                emails: loadedEmails.map { (id: $0.id, isUnread: $0.isUnread, isDraft: $0.isDraft) }
            )
            expandedEmailIds = presentation.expandedIds
            initialScrollTargetEmailId = presentation.scrollTargetEmailId
            seenEmailIds = Set(loadedEmails.map(\.id))
            openedNewestReceivedAt = loadedEmails.map(\.receivedAt).max() ?? 0
            openingUnreadIds = Set(loadedEmails.filter(\.isUnread).map(\.id))
        } else {
            // Prune deleted IDs and ensure single-message threads remain expanded.
            let validIds = Set(loadedEmails.map(\.id))
            expandedEmailIds.formIntersection(validIds)
            if loadedEmails.count == 1, let only = loadedEmails.first {
                expandedEmailIds.insert(only.id)
            }
            applyEarlierMessages(in: loadedEmails, threadId: threadId)
        }
        #if DEBUG
        let presMs = ThreadPerfLogger.elapsedMs(since: presStart)
        let missingCount = loadedEmails.count - fetchedCount
        ThreadPerfLogger.log(
            threadId: threadId,
            stage: "snapshot_applied",
            durationMs: ThreadPerfLogger.elapsedMs(since: snapStart),
            details: String(
                format: "snap=%d source=%@ emails=%d(prev=%d) fetched=%d(prev=%d) missing=%d unread=%d(prev=%d) expanded=%d htmlBytes=%d textBytes=%d presMs=%.2f",
                snapIndex,
                source,
                loadedEmails.count,
                prevCount,
                fetchedCount,
                prevFetchedCount,
                missingCount,
                unreadCount,
                prevUnreadCount,
                expandedEmailIds.count,
                totalHTMLBytes,
                totalTextBytes,
                presMs
            )
        )
        #endif

        // 2. Automatically mark unread threads read on open (optimistic local write).
        if loadedEmails.contains(where: \.isUnread), autoRead.claim(threadId: threadId) {
            autoMarkRead(threadId: threadId) { _ = try await $0.markThreadRead(threadId: threadId, isRead: true) }
        }

        // 3. Kick off non-blocking batched background body fetch for any message with `bodyFetched == false`.
        triggerMissingBodyFetches(for: loadedEmails)

        // 3b. Prefetch inline CID images & small attachments for hydrated messages at utility priority.
        triggerAttachmentPrefetchIfNeeded(for: loadedEmails)

        // 4. Synchronously render small threads on Frame 0 so WKWebView starts parsing & painting
        // during the NavigationStack push transition (eliminating the post-push blank gap).
        if renderedDocument == nil {
            renderInitialThreadDocumentSynchronouslyIfSmall()
        } else {
            // Hydrate expanded (or already-hydrated) messages immediately in-place; defer collapsed
            // messages to the low-priority lazy hydration queue so expanded messages appear first.
            var hasNewlyFetchedCollapsed = false
            for email in loadedEmails {
                let sig = bodySignature(for: email)
                if let previousSig = renderedBodySignatures[email.id], previousSig != sig {
                    renderedBodySignatures[email.id] = sig
                    if expandedEmailIds.contains(email.id) || hydratedBodyEmailIds.contains(email.id) {
                        updateSingleMessageBodyInPlace(for: email)
                    } else if email.bodyFetched {
                        hasNewlyFetchedCollapsed = true
                    }
                }
            }
            if hasNewlyFetchedCollapsed {
                scheduleLazyCollapsedHydration()
            }
            // Unread→read (auto-mark-read) and other flag changes alter rendered HTML; keep the cache current
            // so reopening the thread still hits on Frame 0.
            scheduleRenderCacheWarmUp()
        }
    }

    /// Completing the thread adds messages that were part of it when it opened, so they are treated as
    /// if they had been stored then.
    private func applyEarlierMessages(in loadedEmails: [EmailRecord], threadId: String) {
        let earlier = ThreadEarlierMessages.find(
            in: loadedEmails,
            seenIds: seenEmailIds,
            openedNewestReceivedAt: openedNewestReceivedAt
        )
        seenEmailIds.formUnion(loadedEmails.map(\.id))
        guard !earlier.isEmpty else { return }

        let unreadIds = earlier.filter(\.isUnread).map(\.id)
        openingUnreadIds.formUnion(unreadIds)
        if !userInteractedWithExpansion, !webViewController.hasUserScrolled {
            let presentation = ThreadInitialPresentation.compute(
                emails: loadedEmails.map { (id: $0.id, isUnread: openingUnreadIds.contains($0.id), isDraft: $0.isDraft) }
            )
            expandedEmailIds = presentation.expandedIds
            initialScrollTargetEmailId = presentation.scrollTargetEmailId
            retargetsScrollOnLoad = true
        }
        // If nothing was unread until now, the automatic mark-read below covers these.
        if autoRead.state == .marked(threadId: threadId), !unreadIds.isEmpty {
            autoMarkRead(threadId: threadId) { _ = try await $0.markRead(emailIds: unreadIds, isRead: true) }
        }
    }

    private func triggerMissingBodyFetches(for loadedEmails: [EmailRecord]) {
        guard let engine = environment.syncEngine else { return }

        let uncached = loadedEmails.filter { !$0.bodyFetched && !fetchingBodyIds.contains($0.id) }
        guard !uncached.isEmpty else { return }

        let missingExpandedEmails = uncached
            .filter { expandedEmailIds.contains($0.id) }
            .sorted { $0.receivedAt > $1.receivedAt }
        let missingExpandedIds = missingExpandedEmails.map(\.id)

        let collapsedOrder = ThreadLazyHydrationOrder.orderedCollapsedIds(
            emailIds: loadedEmails.map(\.id),
            expandedIds: expandedEmailIds
        )
        let uncachedSet = Set(uncached.map(\.id))
        let missingCollapsedIds = collapsedOrder.filter { uncachedSet.contains($0) }

        let fetchThreadId = threadId
        ThreadPerfLogger.log(
            threadId: fetchThreadId,
            stage: "body_fetch_start",
            details: "missingTotal=\(uncached.count) missingExpanded=\(missingExpandedIds.count) missingCollapsed=\(missingCollapsedIds.count)"
        )

        if !missingExpandedIds.isEmpty {
            fetchingBodyIds.formUnion(missingExpandedIds)
            // Track expanded emails lacking actual body content so a failed or offline fetch
            // always clears any pulsing `is-body-loading` skeleton without depending on
            // `fetchingBodyIds` mutation order.
            let skeletonIds = Set(
                missingExpandedEmails
                    .filter { email in
                        let hasHTML = !(email.htmlBody?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
                        let hasText = !(email.textBody?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
                        return !hasHTML && !hasText
                    }
                    .map(\.id)
            )
            let fetchStartNs = ThreadPerfLogger.nowNs()

            Task(priority: .userInitiated) {
                var fetchFailed = false
                do {
                    try await engine.fetchEmailBodies(emailIds: missingExpandedIds)
                } catch {
                    fetchFailed = true
                }
                let fetchMs = ThreadPerfLogger.elapsedMs(since: fetchStartNs)
                ThreadPerfLogger.log(
                    threadId: fetchThreadId,
                    stage: "body_fetch_done",
                    durationMs: fetchMs,
                    details: "phase=expanded count=\(missingExpandedIds.count) failed=\(fetchFailed)"
                )
                await MainActor.run {
                    fetchingBodyIds.subtract(missingExpandedIds)
                    guard self.threadId == fetchThreadId else { return }
                    if fetchFailed || environment.isOffline {
                        for email in emails where skeletonIds.contains(email.id) && !email.bodyFetched {
                            updateSingleMessageBodyInPlace(for: email)
                        }
                    } else if !missingCollapsedIds.isEmpty {
                        scheduleCollapsedBodyBackfill(ids: missingCollapsedIds, for: fetchThreadId)
                    }
                }
            }
        } else if !missingCollapsedIds.isEmpty {
            scheduleCollapsedBodyBackfill(ids: missingCollapsedIds, for: fetchThreadId)
        }
    }

    private func scheduleCollapsedBodyBackfill(ids: [String], for targetThreadId: String?) {
        guard let engine = environment.syncEngine, !ids.isEmpty else { return }
        let toFetch = ids.filter { !fetchingBodyIds.contains($0) && !backfillingCollapsedIds.contains($0) }
        guard !toFetch.isEmpty else { return }

        backfillingCollapsedIds.formUnion(toFetch)
        let fetchStartNs = ThreadPerfLogger.nowNs()
        collapsedBackfillTask?.cancel()
        collapsedBackfillTask = Task(priority: .utility) {
            var fetchFailed = false
            do {
                try await engine.fetchEmailBodies(emailIds: toFetch)
            } catch {
                fetchFailed = true
            }
            let fetchMs = ThreadPerfLogger.elapsedMs(since: fetchStartNs)
            ThreadPerfLogger.log(
                threadId: targetThreadId,
                stage: "body_fetch_done",
                durationMs: fetchMs,
                details: "phase=collapsed count=\(toFetch.count) failed=\(fetchFailed)"
            )
            await MainActor.run {
                backfillingCollapsedIds.subtract(toFetch)
            }
        }
    }

    private func triggerAttachmentPrefetchIfNeeded(for loadedEmails: [EmailRecord]) {
        guard let engine = environment.syncEngine else { return }

        let hydratedWithMedia = loadedEmails
            .filter { email in
                email.bodyFetched
                    && (email.hasAttachment || !email.allInlineCIDParts.isEmpty || !email.visibleAttachments.isEmpty)
            }
            .sorted { lhs, rhs in
                let lExp = expandedEmailIds.contains(lhs.id)
                let rExp = expandedEmailIds.contains(rhs.id)
                if lExp != rExp { return lExp }
                return lhs.receivedAt > rhs.receivedAt
            }
            .map(\.id)

        let newlyReady = hydratedWithMedia.filter { !prefetchedAttachmentEmailIds.contains($0) }
        guard !newlyReady.isEmpty else { return }

        prefetchedAttachmentEmailIds.formUnion(newlyReady)
        attachmentPrefetchTask?.cancel()
        attachmentPrefetchTask = Task(priority: .utility) {
            guard !Task.isCancelled else { return }
            await engine.prefetchAttachments(for: hydratedWithMedia)
        }
    }

    private func expandMessage(_ email: EmailRecord) {
        expandedEmailIds.insert(email.id)
        if hydratedBodyEmailIds.contains(email.id) {
            webViewController.toggleMessageExpanded(emailId: email.id, expanded: true)
        } else if email.bodyFetched {
            updateSingleMessageBodyInPlace(for: email, setExpandedOnComplete: true)
        } else {
            webViewController.toggleMessageExpanded(emailId: email.id, expanded: true, isBodyLoading: true)
            triggerMissingBodyFetches(for: [email])
        }
    }

    private func toggleExpansion(for email: EmailRecord) {
        userInteractedWithExpansion = true
        if expandedEmailIds.contains(email.id) {
            if emails.count > 1 {
                expandedEmailIds.remove(email.id)
                webViewController.toggleMessageExpanded(emailId: email.id, expanded: false)
            }
        } else {
            expandMessage(email)
        }
    }

    // MARK: - Optimistic Thread Actions (with Real Undo)

    private func clearSelectionIfCompact() {
        if horizontalSizeClass == .compact {
            router.selectedThreadID = nil
        }
    }

    /// Runs a user action through `AppRouter.perform`, so success is only shown if it was recorded.
    private func record(
        _ action: String,
        write: @escaping @MainActor (MutationOutbox) async throws -> [PendingMutationRecord?],
        onRecorded: @escaping @MainActor () -> Void = {}
    ) {
        guard let engine = environment.syncEngine else { return }
        Task {
            await router.perform(action, engine: engine, write: write, onRecorded: onRecorded)
        }
    }

    /// Silent, as the user did not ask for it. A failed write is tried again on the next load.
    private func autoMarkRead(threadId: String, write: @escaping @MainActor (MutationOutbox) async throws -> Void) {
        guard let engine = environment.syncEngine else { return }
        Task {
            do {
                try await write(engine.outbox)
                _ = try? await engine.flushOutbox()
            } catch {
                autoRead.release(threadId: threadId)
            }
        }
    }

    private func performArchive() {
        guard let threadId else { return }
        let snapshot = captureMailboxSnapshot(emails)

        record("archive the conversation", write: { try await $0.archiveThread(threadId: threadId) }) {
            router.showUndoBanner(
                message: "Conversation archived",
                systemImage: "archivebox",
                onUndo: { undoMove(snapshot) }
            )
            clearSelectionIfCompact()
        }
    }

    private func requestDelete() {
        let plan = deletePlan
        if environment.settings.confirmBeforeDelete || plan.isPermanent {
            pendingDeletePlan = plan
        } else {
            performDelete(plan)
        }
    }

    private func performDelete(_ confirmed: ThreadDeletePlan) {
        guard let plan = confirmed.revalidated(emails: emails, mailboxes: mailboxes) else { return }

        switch plan {
        case .deleteForever(let ids, _, let scope):
            let source: DeletionSource = scope.map { .mailbox($0.mailboxId) } ?? .trashAndSpam
            record("delete", write: { [try await $0.deletePermanently(emailIds: ids, from: source)] }) {
                router.showUndoBanner(message: plan.bannerMessage, systemImage: "trash", duration: 3.5)
                clearSelectionIfCompact()
            }

        case .moveToTrash(let ids):
            guard !ids.isEmpty else { return }
            let snapshot = captureMailboxSnapshot(emails.filter { ids.contains($0.id) })
            record("move to Trash", write: { try await $0.moveToTrash(emailIds: ids) }) {
                router.showUndoBanner(
                    message: plan.bannerMessage,
                    systemImage: "trash",
                    onUndo: { undoMove(snapshot) }
                )
                clearSelectionIfCompact()
            }
        }
    }

    private func performTogglePin() {
        guard let threadId else { return }
        let pin = !isThreadPinned
        let action = pin ? "pin the conversation" : "unpin the conversation"

        record(action, write: { [try await $0.setThreadPinned(threadId: threadId, isPinned: pin)] }) {
            router.showUndoBanner(
                message: pin ? "Conversation pinned" : "Conversation unpinned",
                systemImage: pin ? "pin.fill" : "pin.slash",
                duration: 3.0,
                onUndo: {
                    record("undo", write: { [try await $0.setThreadPinned(threadId: threadId, isPinned: !pin)] })
                }
            )
        }
    }

    private func performSetRead(_ isRead: Bool) {
        guard let threadId else { return }

        record(isRead ? "mark as read" : "mark as unread", write: { outbox in
            [try await setThreadRead(isRead, threadId: threadId, using: outbox)]
        }) {
            router.showUndoBanner(
                message: isRead ? "Marked as read" : "Marked as unread",
                systemImage: isRead ? "envelope.open" : "envelope.badge",
                onUndo: {
                    record("undo", write: { outbox in
                        [try await setThreadRead(!isRead, threadId: threadId, using: outbox)]
                    })
                }
            )
            if !isRead { clearSelectionIfCompact() }
        }
    }

    /// Marking unread also stops the thread on show from being marked read again at once.
    private func setThreadRead(
        _ isRead: Bool,
        threadId: String,
        using outbox: MutationOutbox
    ) async throws -> PendingMutationRecord? {
        guard !isRead else { return try await outbox.markThreadRead(threadId: threadId, isRead: true) }
        // Not `self.threadId`: an Undo outlives the thread it was offered on.
        return try await autoRead.suppressing(threadId: threadId, showing: observingKey?.threadId) {
            try await outbox.markThreadRead(threadId: threadId, isRead: false)
        }
    }

    private func performReportSpam() {
        let reportable = SpamActionScope.reportable(emails, mailboxes: mailboxes)
        let ids = reportable.map(\.id)
        guard !ids.isEmpty else { return }
        let snapshot = captureMailboxSnapshot(reportable)

        record("report as spam", write: { try await $0.reportSpam(emailIds: ids) }) {
            router.showUndoBanner(
                message: "Reported as spam",
                systemImage: "exclamationmark.octagon",
                onUndo: { undoMove(snapshot, clearJunk: true) }
            )
            clearSelectionIfCompact()
        }
    }

    private func performMarkNotSpam() {
        let (move, unmark) = SpamActionScope.notSpam(emails, mailboxes: mailboxes)
        let moveIds = move.map(\.id)
        let unmarkIds = unmark.map(\.id)
        guard !moveIds.isEmpty || !unmarkIds.isEmpty else { return }
        let snapshot = captureMailboxSnapshot(move + unmark)

        record("finish marking as not spam", write: { outbox in
            var patch = PatchObject()
            patch.setKeyword(EmailKeyword.junk, present: false)
            return [
                try await outbox.markNotSpam(emailIds: moveIds),
                try await outbox.enqueueEmailPatch(emailIds: unmarkIds, patch: patch),
            ]
        }) {
            router.showUndoBanner(
                message: moveIds.isEmpty ? "Marked as not spam" : "Moved to Inbox",
                systemImage: "checkmark.shield",
                onUndo: { undoMove(snapshot, restoreJunk: true) }
            )
            clearSelectionIfCompact()
        }
    }

    private struct EmailMailboxSnapshot: Sendable {
        let emailId: String
        let previousMailboxIds: Set<String>
    }

    private func captureMailboxSnapshot(_ records: [EmailRecord]) -> [EmailMailboxSnapshot] {
        records.map { EmailMailboxSnapshot(emailId: $0.id, previousMailboxIds: $0.parsedMailboxIds) }
    }

    private func undoMove(_ snapshot: [EmailMailboxSnapshot], clearJunk: Bool = false, restoreJunk: Bool = false) {
        record("undo everything", write: { outbox in
            try await restoreMailboxSnapshot(snapshot, using: outbox, clearJunk: clearJunk, restoreJunk: restoreJunk)
        })
    }

    private func restoreMailboxSnapshot(
        _ snapshots: [EmailMailboxSnapshot],
        using outbox: MutationOutbox,
        clearJunk: Bool,
        restoreJunk: Bool
    ) async throws -> [PendingMutationRecord?] {
        guard let accountId = environment.accountId else { return [] }
        var records: [PendingMutationRecord?] = []
        for item in snapshots {
            let currentMailboxes = try await environment.database.reader.read { db -> Set<String> in
                let rec = try EmailRecord.fetchOne(accountId: accountId, id: item.emailId, in: db)
                return rec?.parsedMailboxIds ?? []
            }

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

            records.append(try await outbox.enqueueEmailPatch(emailIds: [item.emailId], patch: patch))
        }
        return records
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
