import Foundation
import Storage
import SyncEngine

extension ComposeViewModel {
    // MARK: - Local-First Draft Auto-Save

    func scheduleAutoSave(environment: AppEnvironment) {
        guard isReady, !isClosed else { return }
        // Closing an empty message asks nothing, so don't create a draft of one. A draft that already
        // exists is still saved when emptied.
        guard hasAnyContent || hasSavedDraftLocally || serverEmailId != nil,
              let accountId = environment.accountId,
              let engine = environment.syncEngine
        else { return }

        hasSavedDraftLocally = true
        draftSaveStatus = .saving

        // Single serialized debounced auto-save task with generation counter.
        // Defers building `LocalDraftRecord` until typing pauses and leaves HTML compilation
        // to `DraftSyncManager` off the main actor.
        autoSaveGeneration &+= 1
        let gen = autoSaveGeneration
        let isOffline = environment.isOffline

        autoSaveDebounceTask?.cancel()
        autoSaveDebounceTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(450))
            guard !Task.isCancelled,
                  let self,
                  !self.isClosed,
                  self.autoSaveGeneration == gen
            else { return }

            let draftRecord = self.makeLocalDraftRecord(accountId: accountId)
            await engine.draftSync.scheduleAutoSave(draftRecord)
        }

        statusBadgeResetTask?.cancel()
        statusBadgeResetTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(2100))
            guard !Task.isCancelled, let self, !self.isClosed else { return }
            if self.draftSaveStatus == .saving {
                self.draftSaveStatus = isOffline ? .offline : .savedLocal
            }
        }
    }

    enum Closing {
        /// Saves the message, once its files are copied, and has it uploaded.
        case save
        case discard
        /// Saves what the user changed, if there is something of it to keep.
        case leave
    }

    /// The one way out of an open message, other than sending it. Nothing is changed or saved after it, as
    /// the draft may be opened again; what is left to upload is the engine's to finish.
    /// - Returns: `false` if the message could not be saved, and stays open.
    @discardableResult
    func close(_ closing: Closing, environment: AppEnvironment) async -> Bool {
        guard !isClosed else { return true }
        guard isReady else {
            // Not what could be saved.
            guard closing != .save else { return false }
            // Overtakes whatever is still loading.
            loadAttempt += 1
            isClosed = true
            return true
        }
        if closing != .discard {
            commitAllPendingRecipientInputs(environment: environment, triggerAutoSave: false)
            await waitForCopies()
        }
        if closing == .save {
            await refreshFromEditorSnapshot()
        }
        // Closed another way during the wait.
        guard !isClosed else { return true }
        isClosed = true
        copiesChanged()
        statusBadgeResetTask?.cancel()
        // If it is past waiting, its snapshot is still older than the one saved here, and so ignored.
        autoSaveDebounceTask?.cancel()

        var isSaved = true
        if let accountId = environment.accountId, let engine = environment.syncEngine {
            let isStored = hasSavedDraftLocally || serverEmailId != nil
            switch closing {
            case .discard:
                await discard(engine: engine)
            case .save:
                isSaved = await save(accountId: accountId, engine: engine)
            case .leave where isDirty && (hasAnyContent || isStored):
                isSaved = await save(accountId: accountId, engine: engine)
            case .leave:
                break
            }
        }
        guard isSaved || closing == .leave else {
            isClosed = false
            draftSaveStatus = .idle
            validationError = "The draft could not be saved."
            return false
        }
        attachmentHold?.releaseAll()
        return true
    }

    /// Until each attached file is copied. Removing it, or closing the message another way, ends the wait.
    private func waitForCopies() async {
        await withTaskCancellationHandler {
            while !isClosed, !Task.isCancelled, attachments.contains(where: { copiesUnderWay.contains($0.id) }) {
                await withCheckedContinuation { copyWaiters.append($0) }
            }
        } onCancel: {
            Task { @MainActor in self.copiesChanged() }
        }
    }

    func copiesChanged() {
        let waiters = copyWaiters
        copyWaiters = []
        waiters.forEach { $0.resume() }
    }

    private func save(accountId: String, engine: SyncEngine) async -> Bool {
        let record = makeLocalDraftRecord(accountId: accountId)
        let threading = threadingContext.inReplyTo.isEmpty ? nil : threadingContext
        do {
            _ = try await engine.draftSync.saveLocalDraft(record)
        } catch {
            return false
        }
        isDirty = false
        // What fails here is retried from the stored draft.
        Task { _ = try? await engine.draftSync.syncDraftNow(clientId: record.clientId, threading: threading) }
        return true
    }

    private func discard(engine: SyncEngine) async {
        await engine.draftSync.retireDraft(clientId: localDraftId)
        if hasSavedDraftLocally {
            try? await engine.draftSync.discardDraft(clientId: localDraftId)
        } else if let serverEmailId {
            // Server draft opened without a local_drafts row: delete permanently via outbox
            _ = try? await engine.outbox.deletePermanently(emailIds: [serverEmailId], from: .drafts)
        }
        isDirty = false
    }

    func makeLocalDraftRecord(accountId: String) -> LocalDraftRecord {
        let resolvedFrom: String? = {
            guard let identity = selectedIdentity else { return unavailableSender }
            // An alias that is still being typed isn't an address yet.
            if ComposeHelpers.isWildcard(identity), !ComposeHelpers.isValidWildcardLocalPart(wildcardLocalPart) {
                return nil
            }
            return effectiveFromEmail.trimmingCharacters(in: .whitespacesAndNewlines)
        }()

        let trimmedHTML = bodyHTMLInner.trimmingCharacters(in: .whitespacesAndNewlines)
        let fullHTMLDocument: String? = (isBodyEmpty && trimmedHTML.isEmpty)
            ? nil
            : Self.wrapFastmailHTMLDocument(bodyInnerHTML: bodyHTMLInner)

        var record = LocalDraftRecord(
            accountId: accountId,
            clientId: localDraftId,
            serverEmailId: serverEmailId,
            threadId: threadId,
            identityId: selectedIdentityId,
            inReplyToEmailId: inReplyToEmailId,
            subject: subject,
            toJson: StorageJSON.encode(toRecipients),
            ccJson: StorageJSON.encode(ccRecipients),
            bccJson: StorageJSON.encode(bccRecipients),
            bodyMarkdown: bodyMarkdown,
            bodyHtml: fullHTMLDocument,
            attachmentsJson: StorageJSON.encode(attachments.compactMap(\.asEmailAttachmentValue)),
            scheduledSendAt: nil,
            updatedAt: Date().timeIntervalSince1970,
            fromEmail: resolvedFrom,
            replyToJson: draftReplyToJson
        )
        record.revision = LocalDraftRecord.nextRevision()
        return record
    }
}
