import GRDB
import Storage
import SwiftUI
import SyncEngine
import UIKit

extension ThreadDetailView {
    // MARK: - Web Action Dispatch & Native UIMenu

    func handleThreadWebAction(_ action: ThreadWebAction) {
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
            if renderSettings.imageProxy == .unavailable {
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

        case .retryBody(let emailId):
            guard let email = emails.first(where: { $0.id == emailId }) else { return }
            retryBody(of: email)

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
                !unsubscribedEmailIds.contains($0.id) && facts.unsubscribeDecision(for: $0.id) != .unavailable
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
        // Named here if there is no local draft yet, so that it can be found again: see `followEditedDraft`.
        let draftId = localDraftId ?? UUID().uuidString
        editedDraft = emails.allSatisfy(\.isDraft) ? EditedDraft(clientId: draftId, emailId: email.id) : nil
        router.presentCompose(
            .editDraft(
                localDraftId: draftId,
                serverEmailId: email.id,
                threadId: email.threadId
            )
        )
    }

    func discardDraft(for email: EmailRecord) {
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
        let decision = facts.unsubscribeDecision(for: email.id)
        guard decision != .unavailable else { return }
        activeUnsubscribeEmailId = email.id
        unsubscribeCoordinator.triggerUnsubscribe(decision: decision, router: router)
    }

    func handleExternalLinkTap(_ url: URL) {
        var anchorTexts: [String: [String]] = [:]
        if let renderedDocument {
            for meta in renderedDocument.messageMeta.values {
                anchorTexts.merge(meta.anchorTexts, uniquingKeysWith: +)
            }
        }
        suspiciousLinkWarning = router.openLink(url, anchorTexts: anchorTexts)
    }

    func buildNativeMessageMenu(for emailId: String) -> UIMenu? {
        guard let email = emails.first(where: { $0.id == emailId }) else { return nil }
        let hasMultipleRecipients = (email.parsedTo.count + email.parsedCc.count) > 1
        let unsubscribeDecision = facts.unsubscribeDecision(for: email.id)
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
                title: facts.isPinned ? "Unpin" : "Pin",
                image: UIImage(systemName: facts.isPinned ? "pin.slash" : "pin")
            ) { _ in
                performTogglePin()
            },
            UIAction(
                title: facts.isUnread ? "Mark Read" : "Mark Unread",
                image: UIImage(systemName: facts.isUnread ? "envelope.open" : "envelope.badge")
            ) { _ in
                if facts.isUnread {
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
        let unsubscribeDecision = facts.unsubscribeDecision(for: email.id)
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
            UIAlertAction(title: facts.isPinned ? "Unpin" : "Pin", style: .default) { _ in
                performTogglePin()
            }
        )
        actions.append(
            UIAlertAction(title: facts.isUnread ? "Mark Read" : "Mark Unread", style: .default) { _ in
                performSetRead(facts.isUnread)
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

    func expandMessage(_ email: EmailRecord) {
        expandedEmailIds.insert(email.id)
        if hydratedBodyEmailIds.contains(email.id) {
            webViewController.toggleMessageExpanded(emailId: email.id, expanded: true)
        } else if email.bodyFetched {
            updateSingleMessageBodyInPlace(for: email, setExpandedOnComplete: true)
        } else if bodyStatus(of: email) == .notFound {
            updateSingleMessageBodyInPlace(for: email, setExpandedOnComplete: true)
        } else {
            bodyVisit.fetches.forgetFailure(of: email.id)
            webViewController.toggleMessageExpanded(emailId: email.id, expanded: true, isBodyLoading: true)
            askForMissingBodies(of: [email])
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
}
