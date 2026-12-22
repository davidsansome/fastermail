import DesignSystem
import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

#if canImport(UIKit)
@MainActor
final class FastermailAppDelegate: NSObject, UIApplicationDelegate {
    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        // iOS drops the tap that launched the app unless the notification delegate is set by now.
        PushAndBackgroundCoordinator.active?.registerNotificationCategoriesAndDelegate()
        return true
    }

    func application(
        _ application: UIApplication,
        didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data
    ) {
        PushAndBackgroundCoordinator.active?.didRegisterForRemoteNotifications(deviceToken: deviceToken)
    }

    func application(
        _ application: UIApplication,
        didFailToRegisterForRemoteNotificationsWithError error: Error
    ) {
        PushAndBackgroundCoordinator.active?.didFailToRegisterForRemoteNotifications(error: error)
    }

    func application(
        _ application: UIApplication,
        didReceiveRemoteNotification userInfo: [AnyHashable: Any],
        fetchCompletionHandler completionHandler: @escaping (UIBackgroundFetchResult) -> Void
    ) {
        guard let coordinator = PushAndBackgroundCoordinator.active else {
            completionHandler(.noData)
            return
        }
        Task { @MainActor in
            let result = await coordinator.handleRemoteNotification(userInfo: userInfo)
            completionHandler(result)
        }
    }
}
#endif

@main
struct FastermailApp: App {
    #if canImport(UIKit)
    @UIApplicationDelegateAdaptor(FastermailAppDelegate.self) private var appDelegate
    #endif
    @Environment(\.scenePhase) private var scenePhase
    @State private var environment: AppEnvironment

    init() {
        let env = AppEnvironment.makeLive()
        _environment = State(initialValue: env)
    }

    var body: some Scene {
        WindowGroup {
            Group {
                if let fatalError = environment.fatalStorageErrorMessage {
                    ContentUnavailableView(
                        "Storage Unavailable",
                        systemImage: "exclamationmark.triangle",
                        description: Text(fatalError)
                    )
                } else if environment.isAuthenticated {
                    RootNavigationView()
                } else if environment.isAwaitingKeychain {
                    ProgressView()
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background(ThemePalette.backgroundPrimary)
                        .accessibilityIdentifier("launch.waiting")
                } else {
                    OnboardingView()
                }
            }
            .environment(environment)
            .environment(environment.router)
            .environment(environment.settings)
            .tint(ThemePalette.accent)
            .onAppear {
                Self.applyAppearanceModeToWindows(environment.settings.appearanceMode)
                if environment.fatalStorageErrorMessage == nil {
                    environment.start()
                }
            }
            .onChange(of: environment.isAuthenticated) { wasAuthenticated, isAuthenticated in
                if !wasAuthenticated && isAuthenticated && environment.fatalStorageErrorMessage == nil {
                    Task { @MainActor in
                        await environment.pushCoordinator.bootstrapPushOnAuthenticatedLaunch()
                    }
                }
            }
            .onChange(of: environment.settings.appearanceMode) { _, newMode in
                Self.applyAppearanceModeToWindows(newMode)
            }
            .onChange(of: scenePhase) { _, newPhase in
                if environment.fatalStorageErrorMessage == nil {
                    environment.handleScenePhaseChange(newPhase)
                }
            }
            .onOpenURL { url in
                if environment.fatalStorageErrorMessage == nil {
                    _ = environment.handleIncomingURL(url)
                }
            }
        }
    }

    @MainActor
    private static func applyAppearanceModeToWindows(_ mode: AppearanceMode) {
        #if canImport(UIKit)
        let style = mode.uiUserInterfaceStyle
        for scene in UIApplication.shared.connectedScenes {
            guard let windowScene = scene as? UIWindowScene else { continue }
            for window in windowScene.windows {
                window.overrideUserInterfaceStyle = style
            }
        }
        #endif
    }
}
