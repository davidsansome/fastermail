import HTMLRendering
import Storage
import SwiftUI

extension ThreadDetailView {
    private func messageBodyCacheKey(
        for email: EmailRecord,
        priors: [PriorThreadMessage],
        isDarkMode: Bool,
        loadRemoteImages: Bool
    ) -> RenderedMessageBodyCacheKey {
        RenderedMessageBodyCacheKey(
            accountId: environment.accountId,
            emailId: email.id,
            contentHash: digest(for: email).bodyHash,
            priorBodiesHash: ThreadContentHash.priorMessagesHash(priors, digests: digests),
            isDarkMode: isDarkMode,
            forceLightMode: forceLightModeEmailIds.contains(email.id),
            loadRemoteImages: loadRemoteImages,
            trackerBlockingEnabled: environment.settings.trackerBlockingEnabled,
            isCompactWidth: isFullWidthCompact,
            imageProxy: renderSettings.imageProxy.mode,
            workerBaseURL: renderSettings.workerBaseURL,
            proxyKeyFingerprint: renderSettings.proxyKeyFingerprint
        )
    }

    // MARK: - Single-WebView Document Building & In-Place DOM Updates

    /// What a full render works from. Cheap: turning `state` into HTML is left to a background task.
    private func makeDocumentRenderInput() -> (
        state: ThreadRenderState,
        signatures: [String: BodyContentSignature],
        buildKey: ThreadRenderState.BuildKey
    )? {
        guard threadId != nil, !emails.isEmpty else { return nil }
        let state = renderState
        let signatures = Dictionary(
            uniqueKeysWithValues: emails.map { email in
                (email.id, bodySignature(for: email))
            }
        )
        return (state, signatures, state.buildKey)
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
                    expandedEmailIds.contains(email.id) && email.bodyFetched
                }
                .map(\.id)
        )
    }

    func applyCachedDocumentIfAvailable() -> Bool {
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
        cancelInFlightRender()
        showDocument(
            cached, key: documentBuildKey, signatures: signatures,
            hydratedIds: initialHydratedIdsForCurrentExpanded()
        )
        ThreadPerfLogger.log(
            threadId: threadId,
            stage: "cache_lookup",
            durationMs: lookupMs,
            details: "path=frame0 result=HIT htmlBytes=\(cached.page.undated.utf8.count)"
        )
        return true
    }

    /// The one way a document goes up or comes down: with everything that belongs to it, and with the
    /// updates of the one before stopped, as they don't.
    func showDocument(
        _ document: RenderedThreadDocument?,
        key: ThreadRenderState.BuildKey? = nil,
        signatures: [String: BodyContentSignature] = [:],
        hydratedIds: Set<String> = [],
        isOutdated: Bool = false
    ) {
        cancelAllInPlaceUpdates()
        lazyHydrationTask?.cancel()
        lazyHydrationTask = nil
        if document != nil {
            webViewRenderFailure = nil
        }
        renderedDocument = document
        renderedDocumentKey = key
        renderedDocumentIsOutdated = isOutdated
        renderedBodySignatures = signatures
        hydratedBodyEmailIds = hydratedIds
        webViewController.showDocument(nonce: document?.actionNonce)
    }

    private func cancelInFlightRender() {
        inFlightRenderTask?.cancel()
        inFlightRenderTask = nil
        inFlightRenderKey = nil
        inFlightRenderToken = nil
    }

    func rebuildThreadDocumentOffMainThread() async {
        guard let prepared = makeDocumentRenderInput() else {
            cancelInFlightRender()
            showDocument(nil)
            return
        }
        if renderedDocument != nil, !renderedDocumentIsOutdated, renderedDocumentKey == prepared.buildKey {
            // Changed and changed back, as the system does with the appearance when the app is left: a render
            // for what was wanted between must not go up.
            if let rendering = inFlightRenderKey?.base as? ThreadRenderState.CacheKey, rendering.build != prepared.buildKey {
                cancelInFlightRender()
            }
            return
        }

        let cacheKey = currentRenderCacheKey()
        if let cached = ThreadDocumentRenderCache.shared.document(for: cacheKey) {
            ThreadPerfLogger.log(
                threadId: threadId,
                stage: "cache_lookup",
                details: "path=async_rebuild result=HIT htmlBytes=\(cached.page.undated.utf8.count)"
            )
            cancelInFlightRender()
            showDocument(
                cached, key: prepared.buildKey, signatures: prepared.signatures,
                hydratedIds: initialHydratedIdsForCurrentExpanded()
            )
            return
        }

        // Deduplicate concurrent identical rebuilds; cancel any stale rebuild for an older key.
        if inFlightRenderKey == cacheKey, let existingTask = inFlightRenderTask {
            await existingTask.value
            return
        }
        cancelInFlightRender()
        let renderToken = UUID()
        inFlightRenderKey = cacheKey
        inFlightRenderToken = renderToken

        let renderNum = prepared.buildKey.threadId.map { ThreadPerfLogger.nextFullRenderIndex(for: $0) } ?? 0
        let state = prepared.state
        let targetThreadId = prepared.buildKey.threadId
        let builtHydratedIds = initialHydratedIdsForCurrentExpanded()
        let scheduledNs = ThreadPerfLogger.nowNs()
        ThreadPerfLogger.log(
            threadId: targetThreadId,
            stage: "render_async_start",
            details: "renderNum=\(renderNum) msgs=\(state.emails.count) expanded=\(state.expandedIds.count) cacheResult=MISS"
        )

        let task = Task { @MainActor in
            let (doc, dispatchDelayMs, workerDurMs) = await Task.detached(priority: .userInitiated) { () -> (RenderedThreadDocument, Double, Double) in
                let workerStart = ThreadPerfLogger.nowNs()
                let delayMs = ThreadPerfLogger.elapsedMs(since: scheduledNs, to: workerStart)
                let rendered = ThreadHTMLDocumentBuilder.render(state.renderInput())
                let durMs = ThreadPerfLogger.elapsedMs(since: workerStart)
                return (rendered, delayMs, durMs)
            }.value

            guard !Task.isCancelled, self.inFlightRenderToken == renderToken else { return }
            ThreadDocumentRenderCache.shared.store(doc, for: cacheKey)
            cancelInFlightRender()
            guard wantedDocumentKey == prepared.buildKey else {
                // The task for the key now wanted sees to it, unless the mail changed and changed back before
                // the view was updated: then no task starts.
                if documentBuildKey == wantedDocumentKey {
                    await rebuildThreadDocumentOffMainThread()
                }
                return
            }

            // Anything may have changed meanwhile. An outdated document only goes up if there is nothing
            // on screen, and either way the current state is rendered next.
            let isCurrent = currentRenderCacheKey() == cacheKey
            if isCurrent || renderedDocument == nil {
                showDocument(
                    doc, key: prepared.buildKey, signatures: prepared.signatures, hydratedIds: builtHydratedIds,
                    isOutdated: !isCurrent
                )
            }
            ThreadPerfLogger.log(
                threadId: targetThreadId,
                stage: "render_async_done",
                durationMs: ThreadPerfLogger.elapsedMs(since: scheduledNs),
                details: String(
                    format: "renderNum=%d dispatchDelayMs=%.1f workerMs=%.1f htmlBytes=%d outdated=%d",
                    renderNum,
                    dispatchDelayMs,
                    workerDurMs,
                    doc.page.undated.utf8.count,
                    isCurrent ? 0 : 1
                )
            )
            if !isCurrent {
                await rebuildThreadDocumentOffMainThread()
            }
        }
        inFlightRenderTask = task
        await task.value
    }

    /// After bodies hydrate in place, re-render the full thread off-main and cache it so closing and
    /// reopening the thread paints immediately on Frame 0 instead of re-rendering from scratch.
    func scheduleRenderCacheWarmUp() {
        renderCacheWarmTask?.cancel()
        let targetThreadId = threadId
        renderCacheWarmTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(600))
            guard !Task.isCancelled, self.threadId == targetThreadId,
                  self.bodyVisit.fetches.isIdle, !self.bodyVisit.fetches.hasMissing,
                  let prepared = self.makeDocumentRenderInput() else { return }
            let cacheKey = self.currentRenderCacheKey()
            if ThreadDocumentRenderCache.shared.document(for: cacheKey) != nil { return }
            let state = prepared.state
            let doc = await Task.detached(priority: .utility) {
                ThreadHTMLDocumentBuilder.render(state.renderInput())
            }.value
            guard !Task.isCancelled, self.threadId == targetThreadId else { return }
            ThreadDocumentRenderCache.shared.store(doc, for: cacheKey)
        }
    }

    func cancelAllInPlaceUpdates() {
        renderCacheWarmTask?.cancel()
        renderCacheWarmTask = nil
        for task in inPlaceUpdateTasksByEmailId.values {
            task.cancel()
        }
        inPlaceUpdateTasksByEmailId.removeAll()
        inPlaceUpdateGenerationByEmailId.removeAll()
    }

    private static let maxWebContentTerminationRetries: Int = 2

    func handleWebContentTerminationRecovery() {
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
        // Not a preview: opening the message again is then one more try at its body.
        if email.bodyFetched {
            hydratedBodyEmailIds.insert(emailId)
        }
        var bannersInnerHTML: String? = nil
        var trackerChipInnerHTML: String? = nil
        if let existing = renderedDocument {
            var updatedMeta = existing.messageMeta
            updatedMeta[emailId] = entry.meta
            renderedDocument = RenderedThreadDocument(
                page: existing.page,
                actionNonce: existing.actionNonce,
                contentSecurityPolicy: existing.contentSecurityPolicy,
                messageMeta: updatedMeta
            )
            bannersInnerHTML = ThreadHTMLDocumentBuilder.renderBannersInnerHTML(
                for: item,
                actionNonce: existing.actionNonce,
                meta: entry.meta,
                imageProxy: renderSettings.imageProxy,
                isDarkMode: isDarkMode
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

    func updateSingleMessageBodyInPlace(
        for email: EmailRecord,
        setExpandedOnComplete: Bool? = nil
    ) {
        let isDark = colorScheme == .dark
        let item = renderState.renderItem(for: email)
        let priors = priorMessagesByEmailId[email.id] ?? []
        let trackerBlocking = environment.settings.trackerBlockingEnabled
        let proxy = renderSettings.imageProxy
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
                        email.bodyFetched ? "true" : "false",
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
    func scheduleLazyCollapsedHydration() {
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
                let proxy = self.renderSettings.imageProxy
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

    func showSenderPictures() {
        for email in emails {
            let request = AvatarRequest(emailId: email.id, sender: email.primarySender)
            Task {
                guard let picture = await environment.avatarStore.picture(for: request) else { return }
                webViewController.showAvatar(emailId: email.id, pngData: picture.pngData)
            }
        }
    }

    func performInitialAutoScrollIfNeeded(for threadId: String) {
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
}
