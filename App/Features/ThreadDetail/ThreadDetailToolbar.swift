import DesignSystem
import JMAPClient
import Storage
import SwiftUI
import SyncEngine

extension ThreadDetailView {
    // MARK: - Bottom Fastmail Action Toolbar

    var bottomActionToolbar: some View {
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
                    id: "threadDetail.action.archive",
                    isAvailable: emails.isEmpty || facts.isInInbox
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

            if facts.isUnread {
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
                    facts.isPinned ? "Unpin" : "Pin",
                    systemImage: facts.isPinned ? "pin.slash" : "pin"
                )
            }
            .accessibilityIdentifier("threadDetail.more.pin")

            Divider()

            if facts.isInJunk {
                Button {
                    performMarkNotSpam()
                } label: {
                    Label("Mark Not Spam", systemImage: "checkmark.shield")
                }
                .accessibilityIdentifier("threadDetail.more.markNotSpam")
            } else if facts.canReportSpam {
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
        .menuStyle(.button)
        .buttonStyle(UndimmedButtonStyle())
        .accessibilityLabel("More")
        .accessibilityIdentifier("threadDetail.action.more")
    }

    private func toolbarActionItem(
        title: String,
        systemImage: String,
        tint: Color,
        id: String,
        isAvailable: Bool = true,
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
        .buttonStyle(UndimmedButtonStyle())
        .disabled(!isAvailable)
        .opacity(isAvailable ? 1 : 0.35)
        .accessibilityLabel(title)
        .accessibilityIdentifier(id)
    }

    // MARK: - Optimistic Thread Actions (with Real Undo)

    func clearSelectionIfCompact() {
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
    func autoMarkRead(threadId: String, write: @escaping @MainActor (MutationOutbox) async throws -> Void) {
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
        router.archiveOpenThread(engine: environment.syncEngine, closesOpenThread: horizontalSizeClass == .compact)
    }

    func requestDelete() {
        let plan = deletePlan
        if environment.settings.confirmBeforeDelete || plan.isPermanent {
            pendingDeletePlan = plan
        } else {
            performDelete(plan)
        }
    }

    func performDelete(_ confirmed: ThreadDeletePlan) {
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
            move("move to Trash", ids, banner: plan.bannerMessage, systemImage: "trash") {
                try await $0.moveToTrash(emailIds: $1)
            }
        }
    }

    func performTogglePin() {
        guard let threadId, let engine = environment.syncEngine else { return }
        let pin = !facts.isPinned
        Task { await router.setPinned(pin, threadId: threadId, engine: engine) }
    }

    func performSetRead(_ isRead: Bool) {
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
        let ids = SpamActionScope.reportable(emails, mailboxes: mailboxes).map(\.id)
        guard !ids.isEmpty else { return }

        move("report as spam", ids, banner: "Reported as spam", systemImage: "exclamationmark.octagon") {
            try await $0.reportSpam(emailIds: $1)
        }
    }

    private func performMarkNotSpam() {
        let (move, unmark) = SpamActionScope.notSpam(emails, mailboxes: mailboxes)
        let moveIds = move.map(\.id)
        let unmarkIds = unmark.map(\.id)
        guard !moveIds.isEmpty || !unmarkIds.isEmpty else { return }

        self.move(
            "finish marking as not spam",
            moveIds + unmarkIds,
            banner: moveIds.isEmpty ? "Marked as not spam" : "Moved to Inbox",
            systemImage: "checkmark.shield"
        ) { outbox, _ in
            var patch = PatchObject()
            patch.setKeyword(EmailKeyword.junk, present: false)
            return [
                try await outbox.markNotSpam(emailIds: moveIds),
                try await outbox.enqueueEmailPatch(emailIds: unmarkIds, patch: patch),
            ]
        }
    }

    private func move(
        _ action: String,
        _ emailIds: [String],
        banner: String,
        systemImage: String,
        write: @escaping @MainActor (MutationOutbox, [String]) async throws -> [PendingMutationRecord?]
    ) {
        guard let engine = environment.syncEngine else { return }
        Task {
            await router.performMove(
                action, banner: banner, systemImage: systemImage, engine: engine,
                emailIds: { emailIds }, write: write
            ) {
                clearSelectionIfCompact()
            }
        }
    }
}

/// A plain button that doesn't fade while disabled: the toolbar is only disabled for the moment a
/// thread takes to load, which would show as a flicker.
private struct UndimmedButtonStyle: ButtonStyle {
    func makeBody(configuration: ButtonStyleConfiguration) -> some View {
        configuration.label.opacity(configuration.isPressed ? 0.5 : 1)
    }
}
