import DesignSystem
import GRDB
import Storage
import SwiftUI
import SyncEngine
import UIKit

/// Universal iPhone + iPad navigation shell.
///
/// Renders a 3-column `NavigationSplitView` on iPad (Sidebar | ThreadList | ThreadDetail)
/// and a `NavigationStack` rooted at `ThreadListView` with a slide-in `SidebarView` drawer
/// on iPhone / compact width, plus global sheets (Compose, Attachments, Search, Settings),
/// bottom `UndoToastView`, top `OfflineBannerView`, and iPad keyboard shortcuts.
public struct RootNavigationView: View {
    @Environment(AppEnvironment.self) private var environment
    @Environment(AppRouter.self) private var router
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass

    @State private var drawerDragOffset: CGFloat = 0
    @State private var isDraggingDrawer: Bool = false
    @State private var reportedBottomBarHeight: CGFloat = 0
    @State private var isDetailToolbarActive: Bool = false
    @State private var detailPopClearanceBannerID: UUID?
    @State private var windowAnchor = WindowAnchor()

    private static let drawerAnimation: Animation = .spring(response: 0.32, dampingFraction: 0.88)
    /// Fallback height matching `ThreadDetailView.bottomActionToolbar` and `SidebarView.bottomQuickBar`
    /// (`1pt` hairline + `4pt` top + `44pt` buttons + `4pt` bottom + Dynamic Type headroom).
    private static let standardBottomToolbarHeight: CGFloat = 58

    public init() {}

    private var isAnySheetPresented: Bool {
        router.composeContext != nil
            || router.presentedAttachment != nil
            || router.isSearchPresented
            || router.isSettingsPresented
            || router.isSignInPresented
    }

    private var effectiveToastBottomPadding: CGFloat {
        var bottomBarHeight = reportedBottomBarHeight
        if router.selectedThreadID != nil
            || isDetailToolbarActive
            || (horizontalSizeClass == .compact && router.isSidebarDrawerOpen)
            || (detailPopClearanceBannerID != nil && detailPopClearanceBannerID == router.activeUndoBanner?.id)
        {
            bottomBarHeight = max(bottomBarHeight, Self.standardBottomToolbarHeight)
        }
        if bottomBarHeight > 0 {
            return bottomBarHeight + DesignMetrics.spacingMD
        }
        return DesignMetrics.spacingLG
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

        return Group {
            if horizontalSizeClass == .compact {
                compactNavigationShell
            } else {
                regularNavigationShell
            }
        }
        .background(ThemePalette.backgroundPrimary)
        .background(windowAnchor.view)
        .background {
            if !isAnySheetPresented {
                keyboardShortcutsLayer
            }
        }
        .onChange(of: horizontalSizeClass) { _, newSizeClass in
            if newSizeClass != .compact && router.isSidebarDrawerOpen {
                drawerDragOffset = 0
                isDraggingDrawer = false
                router.closeSidebarDrawer()
            }
        }
        .onChange(of: router.selectedThreadID) { oldThreadID, newThreadID in
            if horizontalSizeClass == .compact && newThreadID != nil && router.isSidebarDrawerOpen {
                drawerDragOffset = 0
                isDraggingDrawer = false
                router.closeSidebarDrawer()
            }
            if newThreadID != nil {
                isDetailToolbarActive = true
                detailPopClearanceBannerID = nil
            } else {
                if oldThreadID != nil, let bannerID = router.activeUndoBanner?.id {
                    detailPopClearanceBannerID = bannerID
                }
                isDetailToolbarActive = false
            }
        }
        .onChange(of: [router.activeUndoBanner == nil, environment.isBannerCovered]) {
            environment.reportOutboxFailures()
        }
        .onChange(of: router.activeUndoBanner?.id) { _, newBannerID in
            if newBannerID == nil || newBannerID != detailPopClearanceBannerID {
                if router.selectedThreadID == nil {
                    detailPopClearanceBannerID = nil
                }
            }
        }
        .onPreferenceChange(ToastBottomBarHeightPreferenceKey.self) { height in
            reportedBottomBarHeight = height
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
        .sheet(isPresented: $bindableRouter.isSignInPresented) {
            SignInAgainView()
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
                .padding(.bottom, effectiveToastBottomPadding)
                .frame(maxWidth: 480)
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(.spring(response: 0.3, dampingFraction: 0.85), value: router.activeUndoBanner?.id)
        .animation(.easeInOut(duration: 0.2), value: effectiveToastBottomPadding)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("rootNavigation")
    }

    private var regularNavigationShell: some View {
        @Bindable var bindableRouter = router

        return NavigationSplitView(columnVisibility: $bindableRouter.columnVisibility) {
            SidebarView()
        } content: {
            ThreadListView(destination: router.selectedDestination)
        } detail: {
            ThreadDetailView(threadId: router.selectedThreadID)
        }
        .navigationSplitViewStyle(.balanced)
        .modifier(StatusBannered())
    }

    private var compactNavigationShell: some View {
        GeometryReader { proxy in
            let drawerWidth = min(max(proxy.size.width * 0.82, 260), 330)
            let baseOffset: CGFloat = router.isSidebarDrawerOpen ? 0 : -drawerWidth
            let clampedOffset = min(0, max(-drawerWidth, baseOffset + drawerDragOffset))
            let progress = drawerWidth > 0 ? max(0, min(1, 1 + (clampedOffset / drawerWidth))) : 0
            let isDrawerInteractive = router.isSidebarDrawerOpen || isDraggingDrawer

            ZStack(alignment: .leading) {
                NavigationStack {
                    ThreadListView(destination: router.selectedDestination)
                }
                .modifier(StatusBannered())
                .allowsHitTesting(!router.isSidebarDrawerOpen)
                .accessibilityHidden(router.isSidebarDrawerOpen)

                // Leading-edge swipe-to-open strip when at the root ThreadListView
                if !router.isSidebarDrawerOpen && router.selectedThreadID == nil && !isAnySheetPresented {
                    Color.clear
                        .frame(width: 18)
                        .frame(maxHeight: .infinity)
                        .contentShape(Rectangle())
                        .gesture(
                            DragGesture(minimumDistance: 8, coordinateSpace: .global)
                                .onChanged { value in
                                    guard value.translation.width > 0,
                                          abs(value.translation.width) > abs(value.translation.height)
                                    else { return }
                                    isDraggingDrawer = true
                                    drawerDragOffset = min(drawerWidth, max(0, value.translation.width))
                                }
                                .onEnded { value in
                                    let shouldOpen = value.translation.width > drawerWidth * 0.28
                                        || value.predictedEndTranslation.width > drawerWidth * 0.45
                                    withAnimation(Self.drawerAnimation) {
                                        isDraggingDrawer = false
                                        drawerDragOffset = 0
                                        if shouldOpen {
                                            router.openSidebarDrawer()
                                        }
                                    }
                                }
                        )
                        .accessibilityHidden(true)
                }

                // Dimming backdrop behind the slide-in sidebar drawer
                if progress > 0.001 {
                    Color.black
                        .opacity(0.38 * progress)
                        .ignoresSafeArea()
                        .onTapGesture {
                            dismissSidebarDrawer()
                        }
                        .gesture(drawerCloseDragGesture(drawerWidth: drawerWidth))
                        .accessibilityLabel("Close sidebar")
                        .accessibilityAddTraits(.isButton)
                        .accessibilityIdentifier("sidebarDrawer.backdrop")
                }

                // Slide-in SidebarView drawer
                NavigationStack {
                    SidebarView(
                        isDrawerPresentation: true,
                        onDismissDrawer: {
                            dismissSidebarDrawer()
                        }
                    )
                }
                .frame(width: drawerWidth)
                .background(ThemePalette.sidebarBackground.ignoresSafeArea())
                .overlay(alignment: .trailing) {
                    Rectangle()
                        .fill(ThemePalette.separator)
                        .frame(width: DesignMetrics.hairlineWidth)
                        .ignoresSafeArea()
                }
                .shadow(
                    color: ThemePalette.shadow.opacity(Double(progress) * 0.65),
                    radius: 16,
                    x: 4,
                    y: 0
                )
                .offset(x: clampedOffset)
                .simultaneousGesture(drawerCloseDragGesture(drawerWidth: drawerWidth))
                .allowsHitTesting(isDrawerInteractive)
                .accessibilityHidden(!router.isSidebarDrawerOpen)
                .accessibilityIdentifier("sidebarDrawer.container")
            }
            .animation(Self.drawerAnimation, value: router.isSidebarDrawerOpen)
        }
    }

    private func drawerCloseDragGesture(drawerWidth: CGFloat) -> some Gesture {
        DragGesture(minimumDistance: 16, coordinateSpace: .global)
            .onChanged { value in
                guard router.isSidebarDrawerOpen,
                      value.translation.width < 0,
                      abs(value.translation.width) > abs(value.translation.height) * 1.5
                else { return }
                isDraggingDrawer = true
                drawerDragOffset = max(-drawerWidth, min(0, value.translation.width))
            }
            .onEnded { value in
                guard isDraggingDrawer else { return }
                let shouldClose = -value.translation.width > drawerWidth * 0.28
                    || -value.predictedEndTranslation.width > drawerWidth * 0.45
                withAnimation(Self.drawerAnimation) {
                    isDraggingDrawer = false
                    drawerDragOffset = 0
                    if shouldClose {
                        router.closeSidebarDrawer()
                    }
                }
            }
    }

    private func dismissSidebarDrawer() {
        withAnimation(Self.drawerAnimation) {
            isDraggingDrawer = false
            drawerDragOffset = 0
            router.closeSidebarDrawer()
        }
    }


    // MARK: - iPad Hardware Keyboard Shortcuts

    private var keyboardShortcutsLayer: some View {
        Group {
            shortcut("Compose", key: "c") { router.presentCompose(.new()) }
            shortcut("Search", key: "/") { router.isSearchPresented = true }
            shortcut("Archive", key: "e") {
                router.archiveOpenThread(
                    engine: environment.syncEngine, closesOpenThread: horizontalSizeClass == .compact
                )
            }
            shortcut("Reply", key: "r") { presentReplyShortcut { .reply(emailId: $0, threadId: $1) } }
            shortcut("Reply All", key: "a") { presentReplyShortcut { .replyAll(emailId: $0, threadId: $1) } }
            shortcut("Forward", key: "f") { presentReplyShortcut { .forward(emailId: $0, threadId: $1) } }
            shortcut("Pin", key: "s") { performPinShortcut() }
        }
        // Holding a key down is one press.
        .buttonRepeatBehavior(.disabled)
        .opacity(0)
        .frame(width: 0, height: 0)
        .accessibilityHidden(true)
    }

    private func shortcut(_ title: String, key: KeyEquivalent, action: @escaping () -> Void) -> some View {
        Button(title) {
            guard !isCovered else { return }
            action()
        }
        .keyboardShortcut(key, modifiers: [])
    }

    /// Whether something covers the app. Keys reach the shortcuts even then, except under a menu. Many
    /// sheets and alerts belong to views further down, so `isAnySheetPresented` doesn't know of them.
    private var isCovered: Bool {
        router.isSidebarDrawerOpen || windowAnchor.isWindowCovered
    }

    /// The message that the reply and forward keys act on: the newest that isn't a draft.
    static func latestReplyableEmailId(threadId: String, accountId: String, in db: Database) throws -> String? {
        try Row.fetchAll(
            db,
            sql: """
                SELECT id, keywordsJson FROM emails
                WHERE accountId = ? AND threadId = ?
                ORDER BY receivedAt DESC
            """,
            arguments: [accountId, threadId]
        )
        .first { StorageJSON.parseKeywords(from: $0["keywordsJson"])["$draft"] != true }?["id"]
    }

    private func presentReplyShortcut(_ context: (_ emailId: String, _ threadId: String) -> ComposeContext) {
        guard let accountId = environment.accountId,
              let threadId = router.selectedThreadID,
              let emailId = try? environment.database.reader.read({
                  try Self.latestReplyableEmailId(threadId: threadId, accountId: accountId, in: $0)
              })
        else { return }
        router.presentCompose(context(emailId, threadId))
    }

    private func performPinShortcut() {
        guard let threadId = router.selectedThreadID, let engine = environment.syncEngine else { return }
        Task { await router.setPinned(nil, threadId: threadId, engine: engine) }
    }
}

/// Knows which window the view it is put in belongs to: on iPad the app can have several.
@MainActor
final class WindowAnchor {
    private let uiView = UIView()

    /// Whether a sheet, alert or popover is up in that window.
    var isWindowCovered: Bool {
        uiView.window?.rootViewController?.presentedViewController != nil
    }

    /// Put this in the background of the view.
    var view: some View { Representable(uiView: uiView) }

    private struct Representable: UIViewRepresentable {
        let uiView: UIView

        func makeUIView(context: Context) -> UIView { uiView }
        func updateUIView(_ uiView: UIView, context: Context) {}
    }
}

/// Reports the rendered height of a visible bottom action bar (e.g., `ThreadListView.bulkActionToolbar`)
/// so `RootNavigationView`'s floating `UndoToastView` always clears it cleanly.
struct ToastBottomBarHeightPreferenceKey: PreferenceKey {
    static let defaultValue: CGFloat = 0

    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

/// Puts the offline or sync failure banner above the content. A view of its own, as the sync status
/// changes with every sync and the rest of the screen shouldn't be evaluated again for it.
private struct StatusBannered: ViewModifier {
    @Environment(AppEnvironment.self) private var environment
    @Environment(AppRouter.self) private var router

    private var syncErrorMessage: String? {
        guard !environment.isOffline else { return nil }
        if let message = environment.syncFailure {
            return message.isEmpty ? "Unable to sync mail right now." : message
        }
        return nil
    }

    func body(content: Content) -> some View {
        VStack(spacing: 0) {
            statusBanners
            content
        }
        .animation(.easeInOut(duration: 0.2), value: environment.isOffline)
        .animation(.easeInOut(duration: 0.2), value: syncErrorMessage)
    }

    @ViewBuilder
    private var statusBanners: some View {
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
                if environment.isSignInExpired {
                    router.isSignInPresented = true
                } else {
                    Task { await environment.triggerSync() }
                }
            } label: {
                Text(environment.isSignInExpired ? "Sign In" : "Retry")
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
            .accessibilityIdentifier(environment.isSignInExpired ? "syncErrorBannerView.signInButton" : "syncErrorBannerView.retryButton")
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
}
