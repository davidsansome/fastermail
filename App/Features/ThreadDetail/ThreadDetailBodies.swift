import DesignSystem
import Storage
import SwiftUI
import SyncEngine

extension ThreadDetailView {
    func startBodyVisit(continuing fetches: MessageBodyFetches = MessageBodyFetches()) {
        bodyVisit.end()
        bodyVisit = MessageBodyVisit(continuing: fetches)
    }

    /// Downloads the bodies that aren't stored: first those of expanded messages, and then the others.
    /// - Parameter retryingFailed: for the events that call for another try, unlike a change to the thread.
    func askForMissingBodies(of candidates: [EmailRecord], retryingFailed: Bool = false) {
        let expandedIds = candidates
            .filter { email in
                !email.bodyFetched && expandedEmailIds.contains(email.id)
                    && bodyVisit.fetches.shouldAsk(for: email.id, .shown, retryingFailed: retryingFailed)
            }
            .sorted { $0.receivedAt > $1.receivedAt }
            .map(\.id)
        guard !expandedIds.isEmpty else {
            askForCollapsedBodies(of: candidates, retryingFailed: retryingFailed)
            return
        }
        askForBodies(expandedIds, .shown) {
            askForCollapsedBodies(of: candidates, retryingFailed: retryingFailed)
        }
    }

    private func askForCollapsedBodies(of candidates: [EmailRecord], retryingFailed: Bool) {
        // Those the user is looking at come first, and if they fail, so would these.
        let isExpandedWaiting = emails.contains {
            expandedEmailIds.contains($0.id) && ![.complete, .notFound].contains(bodyStatus(of: $0))
        }
        guard !isExpandedWaiting else { return }
        let missingIds = Set(candidates.filter { email in
            !email.bodyFetched && bodyVisit.fetches.shouldAsk(for: email.id, .collapsed, retryingFailed: retryingFailed)
        }.map(\.id))
        let ids = ThreadLazyHydrationOrder.orderedCollapsedIds(
            emailIds: candidates.map(\.id),
            expandedIds: expandedEmailIds
        ).filter(missingIds.contains)
        guard !ids.isEmpty else { return }
        askForBodies(ids, .collapsed) {}
    }

    private func askForBodies(
        _ ids: [String],
        _ kind: MessageBodyFetches.Kind,
        then next: @escaping @MainActor () -> Void
    ) {
        guard let engine = environment.syncEngine else { return }
        let visit = bodyVisit
        let visitThreadId = threadId
        let startNs = ThreadPerfLogger.nowNs()
        ThreadPerfLogger.log(threadId: visitThreadId, stage: "body_fetch_start", details: "kind=\(kind) count=\(ids.count)")
        visit.fetches.begin(ids, kind)
        // Those that failed before now say that they are loading.
        for email in emails where ids.contains(email.id) && bodyStatus(of: email) == .retrying {
            updateSingleMessageBodyInPlace(for: email)
        }
        visit.run(priority: kind == .shown ? .userInitiated : .utility) {
            await engine.loadBodies(emailIds: ids)
        } finish: { reasons in
            ThreadPerfLogger.log(
                threadId: visitThreadId,
                stage: "body_fetch_done",
                durationMs: ThreadPerfLogger.elapsedMs(since: startNs),
                details: "kind=\(kind) count=\(ids.count) missing=\(reasons.count)"
            )
            // It may have arrived some other way since.
            let there = Set(emails.filter(\.bodyFetched).map(\.id))
            let missing = reasons.filter { !there.contains($0.key) }
            let askAgain = visit.fetches.finish(ids, kind, missing: missing)
            for email in emails where missing[email.id] != nil && expandedEmailIds.contains(email.id) {
                updateSingleMessageBodyInPlace(for: email)
            }
            announceRetryOutcome(for: ids, missing: missing)
            if askAgain.isEmpty {
                next()
            } else {
                askForMissingBodies(of: emails.filter { askAgain.contains($0.id) }, retryingFailed: true)
            }
        }
    }

    func bodyStatus(of email: EmailRecord) -> MessageBodyStatus {
        bodyVisit.fetches.status(id: email.id, bodyFetched: email.bodyFetched, isOffline: environment.isOffline)
    }

    func retryBody(of email: EmailRecord) {
        guard !email.bodyFetched, expandedEmailIds.contains(email.id) else { return }
        bodyVisit.announcedRetryIds.insert(email.id)
        askForMissingBodies(of: [email], retryingFailed: true)
    }

    /// The page changes in place, which VoiceOver doesn't mention, so the user who asked is told.
    private func announceRetryOutcome(for ids: [String], missing: [String: MissingBodyReason]) {
        for id in ids where bodyVisit.announcedRetryIds.remove(id) != nil {
            guard let email = emails.first(where: { $0.id == id }) else { continue }
            let note = missing[id] == nil ? nil : renderState.renderItem(for: email).bodyNote
            AccessibilityNotification.Announcement(note ?? "Message loaded").post()
        }
    }
}
