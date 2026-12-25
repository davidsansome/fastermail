import Foundation
import GRDB
import HTMLRendering
import Storage
import SwiftUI

extension ThreadDetailView {
    // MARK: - Local-First Observation & Background Hydration

    /// Turns to another thread, or to none. Nothing of the last one may be shown, or acted on, while this one
    /// loads.
    private func showNothing(of threadId: String?, accountId: String?) {
        shownThreadId = threadId
        shownAccountId = accountId
        startBodyVisit()
        emails = []
        editedDraft = nil
        mailboxes = []
        digests = [:]
        stamp = nil
        facts = ThreadFacts(emails: [], mailboxes: [])
        priorMessagesByEmailId = [:]
        showsOpeningHeader = false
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
        showDocument(nil)
        inFlightRenderTask?.cancel()
        inFlightRenderTask = nil
        inFlightRenderKey = nil
        inFlightRenderToken = nil
        lazyHydrationTask?.cancel()
        lazyHydrationTask = nil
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

    func startObservingThread(source: String = "unknown") {
        let key = ObservationKey(accountId: environment.accountId, threadId: threadId)
        if observingKey == key, loader.isOpen {
            return
        }

        loader.close()
        observingKey = key

        guard let accountId = environment.accountId, let threadId else {
            observingKey = nil
            showNothing(of: nil, accountId: nil)
            return
        }

        if shownThreadId != threadId || shownAccountId != accountId {
            showNothing(of: threadId, accountId: accountId)
        }

        ThreadPerfLogger.ensureTrace(threadId: threadId, source: "startObservingThread_\(source)")
        ThreadPerfLogger.log(
            threadId: threadId,
            stage: "start_observation",
            details: "source=\(source) alreadyInitialized=\(initializedExpansionThreadId == threadId)"
        )

        // A prepared thread appears on frame 0; anything else is loaded off the main thread.
        let openStart = ThreadPerfLogger.nowNs()
        let prepared = loader.open(
            accountId: accountId,
            threadId: threadId,
            showing: emails.isEmpty ? nil : stamp,
            reader: environment.database.reader,
            onFailure: {
                // Nothing stored could be read. What is already shown stays.
                guard shownThreadId == threadId else { return }
                hasLoadedOnce = true
            }
        ) { thread in
            // `self` is as it was when captured, so the check has to be against state.
            guard shownThreadId == threadId, environment.accountId == accountId else { return }
            applyLoadedSnapshot(thread, threadId: threadId, source: "grdb_obs")
        }
        if let prepared {
            applyLoadedSnapshot(prepared, threadId: threadId, source: "prepared_\(source)")
        }
        // Opening the thread, or coming back to it, is one more try.
        askForMissingBodies(of: emails, retryingFailed: true)
        ThreadPerfLogger.log(
            threadId: threadId,
            stage: "main_open",
            durationMs: ThreadPerfLogger.elapsedMs(since: openStart),
            details: "prepared=\(prepared != nil)"
        )
    }

    /// `editedDraft`, once the thread has lost it.
    var draftToFollow: EditedDraft? {
        emails.isEmpty && hasLoadedOnce && router.composeContext == nil ? editedDraft : nil
    }

    /// Each upload of a draft replaces its email, and the new one may be in a thread of its own. Shows that
    /// once it is stored. If the draft was sent or discarded there is nothing left to show.
    func followEditedDraft() async {
        guard let draft = draftToFollow, let threadId, let accountId = environment.accountId else { return }
        await follow(environment.database.reader) { db in
            try draft.fate(accountId: accountId, in: db)
        } onChange: { fate in
            guard draftToFollow == draft, shownThreadId == threadId else { return }
            switch fate {
            case .awaited: break
            case .stored(let newThreadId): router.replaceOpenThread(threadId, with: newThreadId)
            case .finished: router.replaceOpenThread(threadId, with: nil)
            case .deletedElsewhere: editedDraft = nil
            }
        }
    }

    private func applyLoadedSnapshot(_ thread: LoadedThread, threadId: String, source: String) {
        let loadedEmails = thread.content.emails
        let loadedMailboxes = thread.content.mailboxes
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
        for email in loadedEmails where email.bodyFetched {
            bodyVisit.fetches.arrived(email.id)
        }
        self.digests = thread.digests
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
                    senderEmail: email.primarySender.email.isEmpty ? nil : email.primarySender.email
                )
            )
        }
        self.priorMessagesByEmailId = priorsMap
        self.mailboxes = loadedMailboxes
        self.stamp = thread.stamp
        #if DEBUG
        let debugSessionURL = environment.launchConfiguration.jmapSessionURL
        #else
        let debugSessionURL: URL? = nil
        #endif
        self.facts = ThreadFacts(
            emails: loadedEmails, mailboxes: loadedMailboxes, debugLoopbackSessionURL: debugSessionURL
        )
        self.hasLoadedOnce = true

        guard !loadedEmails.isEmpty else { return }
        if let editedDraft, router.composeContext == nil, !loadedEmails.contains(where: { $0.id == editedDraft.emailId }) {
            // Its new copy is here.
            self.editedDraft = nil
        }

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
        askForMissingBodies(of: loadedEmails)

        // 3b. Prefetch inline CID images & small attachments for hydrated messages at utility priority.
        triggerAttachmentPrefetchIfNeeded(for: loadedEmails)

        // 4. A document already rendered goes up at once; otherwise the `documentBuildKey` task renders one
        // off the main thread.
        if renderedDocument == nil {
            showsOpeningHeader = true
            _ = applyCachedDocumentIfAvailable()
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
}

/// A draft opened in Compose, and the email that was its copy on the server.
struct EditedDraft: Equatable, Sendable {
    let clientId: String
    let emailId: String

    /// What has become of it, once that email is gone.
    enum Fate: Equatable, Sendable {
        /// There is a new copy, not synced yet.
        case awaited
        case stored(threadId: String)
        /// Sent or discarded.
        case finished
        case deletedElsewhere
    }

    func fate(accountId: String, in db: Database) throws -> Fate {
        guard let draft = try LocalDraftRecord.fetchOne(accountId: accountId, clientId: clientId, in: db) else {
            return .finished
        }
        guard let copyId = draft.serverEmailId, copyId != emailId else { return .deletedElsewhere }
        let threadId = try EmailRecord.fetchOne(accountId: accountId, id: copyId, in: db)?.threadId
        return threadId.map { .stored(threadId: $0) } ?? .awaited
    }
}
