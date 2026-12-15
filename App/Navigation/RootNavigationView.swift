import DesignSystem
import Storage
import SwiftUI
import SyncEngine

/// Universal iPhone + iPad navigation shell.
///
/// Renders a 3-column `NavigationSplitView` on iPad (Sidebar | ThreadList | ThreadDetail)
/// and an adaptive navigation stack on iPhone, plus global sheets (Compose, Attachments,
/// Search, Settings), bottom `UndoToastView`, top `OfflineBannerView`, and iPad keyboard shortcuts.
public struct RootNavigationView: View {
    @Environment(AppEnvironment.self) private var environment
    @Environment(AppRouter.self) private var router

    public init() {}

    private var isAnySheetPresented: Bool {
        router.composeContext != nil
            || router.presentedAttachment != nil
            || router.isSearchPresented
            || router.isSettingsPresented
    }

    private var syncErrorMessage: String? {
        guard !environment.isOffline else { return nil }
        if case .failed(let message) = environment.syncStatus {
            return message.isEmpty ? "Unable to sync mail right now." : message
        }
        return nil
    }

    public var body: some View {
        ZStack {
            if environment.isAwaitingInitialInboxLoad {
                InitialSyncLoadingView(statusText: environment.initialSyncStatusText)
                    .transition(.opacity)
                    .zIndex(1)
            } else {
                mainNavigationShell
                    .transition(.opacity)
            }
        }
        .background(ThemePalette.backgroundPrimary.ignoresSafeArea())
        .animation(.easeInOut(duration: 0.25), value: environment.isAwaitingInitialInboxLoad)
    }

    private var mainNavigationShell: some View {
        @Bindable var bindableRouter = router

        return VStack(spacing: 0) {
            if environment.isOffline {
                OfflineBannerView(
                    queuedActionCount: environment.queuedOutboxCount,
                    onRetry: {
                        Task {
                            await environment.triggerSync()
                        }
                    }
                )
                .transition(.move(edge: .top).combined(with: .opacity))
            } else if let errorMessage = syncErrorMessage {
                syncErrorBanner(message: errorMessage)
                    .transition(.move(edge: .top).combined(with: .opacity))
            }

            NavigationSplitView(columnVisibility: $bindableRouter.columnVisibility) {
                SidebarView()
            } content: {
                ThreadListView(destination: router.selectedDestination)
            } detail: {
                ThreadDetailView(threadId: router.selectedThreadID)
            }
            .navigationSplitViewStyle(.balanced)
        }
        .background(ThemePalette.backgroundPrimary)
        .background {
            if !isAnySheetPresented {
                keyboardShortcutsLayer
            }
        }
        .sheet(item: $bindableRouter.composeContext) { context in
            ComposeSheetView(context: context)
        }
        .sheet(item: $bindableRouter.presentedAttachment) { attachment in
            AttachmentViewerSheet(attachment: attachment)
        }
        .sheet(isPresented: $bindableRouter.isSearchPresented) {
            SearchView()
        }
        .sheet(isPresented: $bindableRouter.isSettingsPresented) {
            SettingsView()
        }
        .overlay(alignment: .bottom) {
            if let banner = router.activeUndoBanner {
                UndoToastView(
                    presentationID: AnyHashable(banner.id),
                    message: banner.message,
                    systemImage: banner.systemImage,
                    undoTitle: banner.undoTitle,
                    duration: banner.duration,
                    onUndo: banner.onUndo.map { undo in
                        {
                            undo()
                            router.dismissUndoBanner()
                        }
                    },
                    onDismiss: {
                        router.dismissUndoBanner()
                    }
                )
                .padding(.horizontal, DesignMetrics.spacingLG)
                .padding(.bottom, DesignMetrics.spacingLG)
                .frame(maxWidth: 480)
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(.easeInOut(duration: 0.2), value: environment.isOffline)
        .animation(.easeInOut(duration: 0.2), value: syncErrorMessage)
        .animation(.spring(response: 0.3, dampingFraction: 0.85), value: router.activeUndoBanner?.id)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("rootNavigation")
    }

    private func syncErrorBanner(message: String) -> some View {
        HStack(spacing: DesignMetrics.spacingSM) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(Typography.offlineBanner)
                .foregroundStyle(ThemePalette.destructive)
                .accessibilityHidden(true)

            Text(message)
                .font(Typography.offlineBanner)
                .foregroundStyle(ThemePalette.destructive)
                .lineLimit(2)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.vertical, DesignMetrics.spacingSM)

            Button {
                Task {
                    await environment.triggerSync()
                }
            } label: {
                Text("Retry")
                    .font(Typography.labelPill)
                    .foregroundStyle(ThemePalette.destructive)
                    .padding(.horizontal, DesignMetrics.spacingSM)
                    .padding(.vertical, DesignMetrics.spacingXS)
                    .background(
                        Capsule(style: .continuous)
                            .strokeBorder(
                                ThemePalette.destructive.opacity(0.45),
                                lineWidth: DesignMetrics.hairlineWidth
                            )
                    )
                    .frame(
                        minWidth: DesignMetrics.minimumTapTarget,
                        minHeight: DesignMetrics.minimumTapTarget
                    )
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("syncErrorBannerView.retryButton")
        }
        .padding(.leading, DesignMetrics.spacingLG)
        .padding(.trailing, DesignMetrics.spacingSM)
        .background(ThemePalette.destructive.opacity(0.1))
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(ThemePalette.borderSubtle)
                .frame(height: DesignMetrics.hairlineWidth)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("syncErrorBannerView")
    }

    // MARK: - iPad Hardware Keyboard Shortcuts

    private var keyboardShortcutsLayer: some View {
        Group {
            Button("Compose") {
                router.presentCompose(.new())
            }
            .keyboardShortcut("c", modifiers: [])

            Button("Search") {
                router.isSearchPresented = true
            }
            .keyboardShortcut("/", modifiers: [])

            Button("Archive") {
                performArchiveShortcut()
            }
            .keyboardShortcut("e", modifiers: [])

            Button("Reply") {
                presentReplyShortcut(mode: .reply)
            }
            .keyboardShortcut("r", modifiers: [])

            Button("Reply All") {
                presentReplyShortcut(mode: .replyAll)
            }
            .keyboardShortcut("a", modifiers: [])

            Button("Forward") {
                presentReplyShortcut(mode: .forward)
            }
            .keyboardShortcut("f", modifiers: [])

            Button("Pin") {
                performPinShortcut()
            }
            .keyboardShortcut("s", modifiers: [])
        }
        .opacity(0)
        .frame(width: 0, height: 0)
        .accessibilityHidden(true)
    }

    private enum ThreadComposeShortcut {
        case reply
        case replyAll
        case forward
    }

    private func latestEmailIdInSelectedThread() -> String? {
        guard let accountId = environment.accountId,
              let threadId = router.selectedThreadID
        else { return nil }

        return try? environment.database.reader.read { db in
            try String.fetchOne(
                db,
                sql: """
                    SELECT id FROM emails
                    WHERE accountId = ? AND threadId = ?
                    ORDER BY receivedAt DESC
                    LIMIT 1
                """,
                arguments: [accountId, threadId]
            )
        }
    }

    private func presentReplyShortcut(mode: ThreadComposeShortcut) {
        guard let threadId = router.selectedThreadID,
              let emailId = latestEmailIdInSelectedThread()
        else { return }

        switch mode {
        case .reply:
            router.presentCompose(.reply(emailId: emailId, threadId: threadId))
        case .replyAll:
            router.presentCompose(.replyAll(emailId: emailId, threadId: threadId))
        case .forward:
            router.presentCompose(.forward(emailId: emailId, threadId: threadId))
        }
    }

    private func performArchiveShortcut() {
        guard let threadId = router.selectedThreadID,
              let engine = environment.syncEngine
        else { return }

        Task {
            _ = try? await engine.outbox.archiveThread(threadId: threadId)
            router.showUndoBanner(message: "Archived conversation", systemImage: "archivebox")
            _ = try? await engine.flushOutbox()
        }
    }

    private func performPinShortcut() {
        guard let accountId = environment.accountId,
              let threadId = router.selectedThreadID,
              let engine = environment.syncEngine
        else { return }

        Task {
            let currentlyPinned = (try? await environment.database.reader.read { db -> Bool in
                let emails = try EmailRecord.fetchAll(
                    db,
                    sql: "SELECT * FROM emails WHERE accountId = ? AND threadId = ?",
                    arguments: [accountId, threadId]
                )
                return emails.contains(where: \.isPinned)
            }) ?? false
            let nextPinned = !currentlyPinned
            _ = try? await engine.outbox.setThreadPinned(threadId: threadId, isPinned: nextPinned)
            router.showUndoBanner(
                message: nextPinned ? "Conversation pinned" : "Conversation unpinned",
                systemImage: "pin"
            )
            _ = try? await engine.flushOutbox()
        }
    }
}
