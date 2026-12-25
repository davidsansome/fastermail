import Foundation
import JMAPClient
import SyncEngine
import UIKit

extension AppEnvironment {
    /// A banner shown now would sit behind a sheet.
    var isBannerCovered: Bool {
        router.composeContext != nil || router.isSettingsPresented || router.isSearchPresented
            || router.presentedAttachment != nil || router.isSignInPresented
    }

    /// Tells the user about outbox failures, if there are any and a banner can be seen now. Call it whenever
    /// either may have become true: what can be told has changed, the app is active again, a banner or sheet
    /// has gone, or a hold has ended. During a report it is noted, and done after.
    func reportOutboxFailures() {
        guard !untoldOutcomes.isEmpty, isActive, !isBannerCovered, router.activeUndoBanner == nil,
              let engine = syncEngine
        else { return }
        guard !isReportingFailures else {
            isReportDueAgain = true
            return
        }
        isReportingFailures = true
        Task { @MainActor [weak self] in
            defer {
                if let self {
                    isReportingFailures = false
                    // It may have read what there was before the one now to be told.
                    if isReportDueAgain {
                        isReportDueAgain = false
                        reportOutboxFailures()
                    }
                }
            }
            guard let failures = try? await engine.unreportedFailures(),
                  let self, self.syncEngine === engine, self.isActive, !self.isBannerCovered
            else { return }
            await self.showFailureBanner(for: failures, engine: engine)
        }
    }

    /// For who is about to ask for a send, its undo or a reschedule, and shows how it went (`tellOutcome`).
    func makeOutcomeHold(on engine: SyncEngine) -> OutcomeHold {
        OutcomeHold(on: engine.outbox) { [weak self] in
            Task { @MainActor in self?.reportOutboxFailures() }
        }
    }

    /// Shows how the operation of `hold` went if that can be seen. Otherwise the banner does, once it can,
    /// unless nothing was recorded for it to tell.
    func tellOutcome(of hold: OutcomeHold, isOnScreen: Bool = true, show: () -> Void) async {
        if !isActive || isBannerCovered || !isOnScreen {
            guard (try? await hold.isAnythingUntold()) == false else { return }
        }
        show()
        try? await hold.callerHasTold()
    }

    private var isActive: Bool {
        #if canImport(UIKit)
        guard UIApplication.shared.applicationState == .active else { return false }
        #endif
        return !isInBackground
    }

    private func editDraftAction(_ draftId: String?) -> (@MainActor @Sendable () -> Void)? {
        guard let draftId else { return nil }
        return { [weak self] in self?.router.presentCompose(.editDraft(localDraftId: draftId)) }
    }

    private func showFailureBanner(for failures: [OutboxFailure], engine: SyncEngine) async {
        // Never replace a banner; this runs again once it has gone.
        guard router.activeUndoBanner == nil else { return }

        func wasOffered(_ failure: OutboxFailure) -> Bool {
            offeredFailureIds.isSuperset(of: failure.ids)
        }

        // The user is waiting to hear how an undo went.
        if let result = failures.first(where: { $0.undo != nil }), let undo = result.undo {
            switch undo {
            case .canceled:
                router.showUndoBanner(
                    message: "Send canceled. It is in your drafts.",
                    systemImage: "arrow.uturn.backward",
                    undoTitle: "Edit Draft",
                    duration: 10,
                    onUndo: editDraftAction(result.draftId)
                )
            case .alreadySent:
                router.showUndoBanner(message: "Already sent", systemImage: "checkmark.circle", duration: 5)
            case .cancelFailed:
                router.showUndoBanner(
                    message: "Couldn't cancel the send. It may still go out.",
                    systemImage: "exclamationmark.triangle",
                    duration: 10
                )
            }
            try? await engine.acknowledgeFailures(ids: result.ids)
            return
        }

        if let failure = failures.first(where: { $0.unconfirmedSubject != nil }) {
            // Kept short so that the end of the message is not cut off.
            let subject = failure.unconfirmedSubject.flatMap {
                $0.isEmpty ? nil : "“\($0.count > 40 ? $0.prefix(39) + "…" : $0[...])”"
            } ?? "your email"
            router.showUndoBanner(
                message: "Couldn't confirm that \(subject) was sent."
                    + (failure.isLocalOnly ? "" : " It's still in Drafts."),
                systemImage: "exclamationmark.triangle",
                undoTitle: "Edit Draft",
                duration: 30,
                onUndo: editDraftAction(failure.draftId)
            )
            try? await engine.acknowledgeFailures(ids: failure.ids)
            return
        }

        if let failure = failures.first(where: { $0.unavailableSender != nil && !wasOffered($0) }),
           let address = failure.unavailableSender {
            router.showUndoBanner(
                message: "Email not sent. \(SyncEngineError.senderUnavailable(address).localizedDescription)",
                systemImage: "exclamationmark.triangle",
                undoTitle: "Edit Draft",
                duration: 30,
                onUndo: editDraftAction(failure.draftId)
            )
            if failure.isLocalOnly {
                offeredFailureIds.formUnion(failure.ids)
            } else {
                try? await engine.acknowledgeFailures(ids: failure.ids)
            }
            return
        }

        if let failure = failures.first(where: { $0.isLocalOnly && !wasOffered($0) }), let draftId = failure.draftId {
            // Left unacknowledged: it is offered again next session until the draft is saved, sent or discarded.
            offeredFailureIds.formUnion(failure.ids)
            router.showUndoBanner(
                message: failure.isUnsentEmail ? "Email not sent." : "A draft could not be saved.",
                systemImage: "exclamationmark.triangle",
                undoTitle: "Edit Draft",
                duration: 30
            ) { [weak self] in
                self?.router.presentCompose(.editDraft(localDraftId: draftId))
            }
            return
        }

        let saved = failures.filter { !$0.isLocalOnly }
        let unmentioned = saved.filter { !wasOffered($0) }
        if !unmentioned.isEmpty {
            router.showUndoBanner(
                message: unmentioned.contains { $0.isUnsentEmail }
                    ? "Email not sent. It is still in your drafts."
                    : "A change could not be saved.",
                systemImage: "exclamationmark.triangle",
                duration: 10
            )
        }
        // Drafts offered above and saved since need no second mention.
        if !saved.isEmpty {
            try? await engine.acknowledgeFailures(ids: saved.flatMap(\.ids))
        }
    }
}
