import Foundation
import Storage
import SwiftUI
import SyncEngine

extension ComposeViewModel {
    // MARK: - Validation & Send (Undo Send HOLDFOR + Scheduled Send HOLDUNTIL)

    func validateForSend(environment: AppEnvironment) -> Bool {
        // Never trigger auto-save from inside `validateForSend`.
        commitAllPendingRecipientInputs(environment: environment, triggerAutoSave: false)

        let allRecipients = toRecipients + ccRecipients + bccRecipients
        // The identity's Bcc is not someone the user chose to write to.
        guard !(toRecipients + ccRecipients + typedBccRecipients).isEmpty else {
            validationError = "Add at least one recipient before sending."
            return false
        }

        let invalidRecipients = allRecipients.filter { !ComposeHelpers.isValidEmail($0.email) }
        if let firstInvalid = invalidRecipients.first {
            validationError = "Invalid email address: \(firstInvalid.email)"
            return false
        }

        if let unavailableSender {
            // Unless the server has said so, sending finds out: the stored identities may be behind.
            guard !isSenderGone else {
                validationError = SyncEngineError.senderUnavailable(unavailableSender).localizedDescription
                return false
            }
        } else {
            guard let identity = selectedIdentity else {
                validationError = "Your addresses haven't been loaded yet."
                return false
            }

            if ComposeHelpers.isWildcard(identity) {
                if !ComposeHelpers.isValidWildcardLocalPart(wildcardLocalPart) {
                    validationError = "Enter a valid alias name (letters, numbers, ., _, +, -) before @\(ComposeHelpers.wildcardDomain(identity) ?? "")."
                    return false
                }
            }

            let composedFrom = effectiveFromEmail.trimmingCharacters(in: .whitespacesAndNewlines)
            guard ComposeHelpers.isValidEmail(composedFrom),
                  ComposeHelpers.matches(identity, emailAddress: composedFrom)
            else {
                validationError = "Invalid sender address: \(composedFrom)"
                return false
            }
        }

        if hasUploadingAttachments {
            validationError = "Please wait for attachments to finish uploading."
            return false
        }

        if hasFailedAttachments {
            validationError = "Remove or retry failed attachments before sending."
            return false
        }

        validationError = nil
        return true
    }

    /// Whether it can be sent is decided here. From then on Compose changes nothing more.
    private func closeToSend(environment: AppEnvironment) -> (accountId: String, engine: SyncEngine)? {
        guard isReady, !isSending, !isClosed else {
            endSendPreparation()
            return nil
        }
        guard validateForSend(environment: environment) else {
            endSendPreparation()
            return nil
        }
        guard let accountId = environment.accountId,
              let engine = environment.syncEngine
        else {
            validationError = "Account not connected."
            endSendPreparation()
            return nil
        }

        isClosed = true
        isSending = true
        isPreparingSend = false
        autoSaveDebounceTask?.cancel()
        autoSaveDebounceTask = nil
        statusBadgeResetTask?.cancel()
        statusBadgeResetTask = nil
        return (accountId, engine)
    }

    /// Sends with Undo Send (`HOLDFOR`), immediately dismissing Compose and showing the floating `UndoToastView`.
    func sendWithUndo(
        environment: AppEnvironment,
        router: AppRouter,
        dismiss: DismissAction
    ) {
        guard let (accountId, engine) = closeToSend(environment: environment) else { return }

        let draftSnapshot = makeLocalDraftRecord(accountId: accountId)
        let fromOverride = effectiveFromEmail.trimmingCharacters(in: .whitespacesAndNewlines)
        let sender = shownSender(accountId: accountId)
        let threading = threadingContext.inReplyTo.isEmpty ? nil : threadingContext
        let isOffline = environment.isOffline
        let delay = environment.settings.undoSendDelaySeconds
        let bannerDuration = TimeInterval(max(3, delay - 2))
        let coordinator = SendUndoCoordinator()
        let bannerEnd = Date().addingTimeInterval(bannerDuration)
        let (windows, windowFound) = AsyncStream<Date>.makeStream()
        let undo = UndoableSend { windowFound.yield($0) }

        // Retire any pending draft auto-save/remote-sync timers BEFORE submitting so no stale
        // draft copy can be written or uploaded after Send.
        let outcome = environment.makeOutcomeHold(on: engine)
        let sendTask = Task<SendSubmissionResult, Error> {
            try await engine.submissionManager.send(
                draft: draftSnapshot,
                mode: .undoSend(holdForSeconds: delay),
                fromEmailOverride: fromOverride.isEmpty ? nil : fromOverride,
                sender: sender,
                threading: threading,
                isOffline: isOffline,
                undo: undo,
                hold: outcome
            )
        }

        // Dismiss Compose immediately for crisp, zero-lag UX
        dismiss()

        // Monitor send completion/failure coordinated with Undo so Compose never opens twice.
        // Whoever may still have to store the draft has the hold on its files: this, until the send has
        // stored it or its failure has, and Undo. It ends with the last of them.
        let hold = attachmentHold
        attachmentHold = nil
        Task { @MainActor in
            defer {
                // The task waiting for the window keeps the undo offer alive, and so the hold.
                windowFound.finish()
                withExtendedLifetime(hold) {}
            }
            do {
                // The local draft stays until the outbox has really sent it.
                _ = try await sendTask.value
            } catch {
                guard coordinator.markFailedIfActive() else { return }
                await Self.handleSendFailure(
                    error: error,
                    actionVerb: "send",
                    originalDraft: draftSnapshot,
                    outcome: outcome,
                    engine: engine,
                    environment: environment,
                    router: router,
                    coordinator: coordinator
                )
            }
        }

        let showBanner: @MainActor (TimeInterval) -> Void = { duration in
            router.showUndoBanner(
                message: isOffline ? "Queued to send..." : "Sending...",
                systemImage: "paperplane.fill",
                undoTitle: "Undo",
                duration: duration,
                onUndo: {
                    guard coordinator.beginUndo() else { return }
                    router.showUndoBanner(
                        message: "Canceling send...",
                        systemImage: "arrow.uturn.backward",
                        duration: 8.0
                    )
                    Task { @MainActor in
                        await Self.performUndoSend(
                            undo: undo,
                            originalDraft: draftSnapshot,
                            engine: engine,
                            environment: environment,
                            router: router,
                            coordinator: coordinator
                        )
                        withExtendedLifetime(hold) {}
                    }
                }
            )
        }
        // Display floating Undo Send countdown banner immediately
        showBanner(bannerDuration)

        // A server may hold mail for less than the user's setting: end the offer with the real window.
        Task { @MainActor in
            for await end in windows {
                if end < bannerEnd.addingTimeInterval(-1), coordinator.outcome == .active {
                    showBanner(max(0.1, end.timeIntervalSinceNow))
                }
                break
            }
        }
    }

    /// Sends as a Scheduled Send (`HOLDUNTIL`), dismissing Compose with a confirmation toast.
    func sendScheduled(
        at date: Date,
        environment: AppEnvironment,
        router: AppRouter,
        dismiss: DismissAction
    ) {
        guard let (accountId, engine) = closeToSend(environment: environment) else { return }

        var draftSnapshot = makeLocalDraftRecord(accountId: accountId)
        draftSnapshot.scheduledSendAt = date.timeIntervalSince1970
        let capturedDraft = draftSnapshot
        let fromOverride = effectiveFromEmail.trimmingCharacters(in: .whitespacesAndNewlines)
        let sender = shownSender(accountId: accountId)
        let threading = threadingContext.inReplyTo.isEmpty ? nil : threadingContext
        let isOffline = environment.isOffline
        let coordinator = SendUndoCoordinator()
        let undo = UndoableSend()

        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        let formattedWhen = formatter.string(from: date)

        let outcome = environment.makeOutcomeHold(on: engine)
        let sendTask = Task<SendSubmissionResult, Error> {
            try await engine.submissionManager.send(
                draft: capturedDraft,
                mode: .scheduled(sendAt: date),
                fromEmailOverride: fromOverride.isEmpty ? nil : fromOverride,
                sender: sender,
                threading: threading,
                isOffline: isOffline,
                undo: undo,
                hold: outcome
            )
        }

        dismiss()

        let hold = attachmentHold
        attachmentHold = nil
        Task { @MainActor in
            defer { withExtendedLifetime(hold) {} }
            do {
                // The local draft stays until the outbox has really sent it.
                _ = try await sendTask.value
            } catch {
                guard coordinator.markFailedIfActive() else { return }
                await Self.handleSendFailure(
                    error: error,
                    actionVerb: "schedule",
                    originalDraft: capturedDraft,
                    outcome: outcome,
                    engine: engine,
                    environment: environment,
                    router: router,
                    coordinator: coordinator
                )
            }
        }

        router.showUndoBanner(
            message: "Scheduled for \(formattedWhen)",
            systemImage: "clock.badge.checkmark",
            undoTitle: "Undo",
            duration: 6.0,
            onUndo: {
                guard coordinator.beginUndo() else { return }
                router.showUndoBanner(
                    message: "Canceling scheduled send...",
                    systemImage: "arrow.uturn.backward",
                    duration: 8.0
                )
                Task { @MainActor in
                    await Self.performUndoSend(
                        undo: undo,
                        originalDraft: capturedDraft,
                        engine: engine,
                        environment: environment,
                        router: router,
                        coordinator: coordinator
                    )
                    withExtendedLifetime(hold) {}
                }
            }
        )
    }

    private static func friendlySendErrorMessage(for error: Error) -> String {
        let raw = error.localizedDescription
        if raw.localizedCaseInsensitiveContains("blobNotFound") {
            return "One or more attachments are no longer available on the server."
        }
        if case SyncEngineError.attachmentsNotUploaded = error {
            return "Not all attachments have been uploaded."
        }
        return raw
    }

    private static func handleSendFailure(
        error: Error,
        actionVerb: String,
        originalDraft: LocalDraftRecord,
        outcome: OutcomeHold,
        engine: SyncEngine,
        environment: AppEnvironment,
        router: AppRouter,
        coordinator: SendUndoCoordinator
    ) async {
        var restored = originalDraft
        restored.clientId = UUID().uuidString
        restored.scheduledSendAt = nil
        restored.updatedAt = Date().timeIntervalSince1970

        let friendlyError = friendlySendErrorMessage(for: error)
        do {
            let saved = try await engine.draftSync.saveLocalDraft(restored, replacing: originalDraft.clientId)
            await environment.tellOutcome(of: outcome) {
                router.showUndoBanner(
                    message: "Couldn't \(actionVerb): \(friendlyError)",
                    systemImage: "exclamationmark.triangle.fill",
                    undoTitle: "Edit Draft",
                    duration: 8.0,
                    onUndo: {
                        guard coordinator.claimComposePresentation() else { return }
                        router.presentCompose(
                            .editDraft(
                                localDraftId: saved.clientId,
                                serverEmailId: saved.serverEmailId,
                                threadId: saved.threadId
                            )
                        )
                    }
                )
            }
        } catch let saveError {
            // If it is recorded, the banner tells it, and offers the draft as it was sent.
            guard (try? await outcome.isAnythingUntold()) != true else { return }
            router.showUndoBanner(
                message: "Couldn't \(actionVerb) or restore draft: \(saveError.localizedDescription)",
                systemImage: "exclamationmark.triangle.fill",
                duration: 8.0
            )
        }
    }

    /// Undoes the send: shows *"Already sent"* if `.alreadySent`, or reopens
    /// `ComposeSheetView(.editDraft(...))` on the restored draft at most once.
    private static func performUndoSend(
        undo: UndoableSend,
        originalDraft: LocalDraftRecord,
        engine: SyncEngine,
        environment: AppEnvironment,
        router: AppRouter,
        coordinator: SendUndoCoordinator
    ) async {
        let outcome = environment.makeOutcomeHold(on: engine)
        do {
            // Doesn't wait for the send to finish: a stalled one must not use up the undo window.
            let cancelResult = try await engine.submissionManager.undoSend(undo, draft: originalDraft, hold: outcome)

            coordinator.markUndone()

            switch cancelResult {
            case .alreadySent, .noLongerScheduled:
                await environment.tellOutcome(of: outcome) {
                    router.showUndoBanner(
                        message: "Already sent",
                        systemImage: "checkmark.circle",
                        duration: 3.0
                    )
                }

            case .canceled, .canceledOffline:
                // The draft is back under its own ID, complete.
                await environment.tellOutcome(of: outcome) {
                    if coordinator.claimComposePresentation() {
                        router.presentCompose(
                            .editDraft(localDraftId: originalDraft.clientId, threadId: originalDraft.threadId)
                        )
                    }
                }

            case .unconfirmed:
                // The failure banner says so.
                break

            case .cancelPending:
                // The outbox finds out and reports which way it went; the draft comes back if it is canceled.
                router.showUndoBanner(
                    message: "Will cancel if it hasn't been sent yet",
                    systemImage: "hourglass",
                    duration: 4.0
                )
                _ = try? await engine.flushOutbox()
            }
        } catch {
            coordinator.markUndone()
            router.showUndoBanner(
                message: "Could not undo send: \(error.localizedDescription)",
                systemImage: "exclamationmark.circle",
                duration: 4.5
            )
        }
    }
}

/// Shared `@MainActor` coordinator state preventing races between the send-failure monitor
/// and the Undo Send button so Compose is never presented twice and failure banners skip when undone.
@MainActor
private final class SendUndoCoordinator {
    enum Outcome {
        case active
        case undoing
        case undone
        case failed
    }

    private(set) var outcome: Outcome = .active
    private var didPresentCompose = false

    func beginUndo() -> Bool {
        guard outcome == .active else { return false }
        outcome = .undoing
        return true
    }

    func markUndone() {
        outcome = .undone
    }

    func markFailedIfActive() -> Bool {
        guard outcome == .active else { return false }
        outcome = .failed
        return true
    }

    func claimComposePresentation() -> Bool {
        guard !didPresentCompose else { return false }
        didPresentCompose = true
        return true
    }
}
