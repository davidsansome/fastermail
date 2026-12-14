import DesignSystem
import SwiftUI

@main
struct FastermailApp: App {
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
                } else {
                    OnboardingView()
                }
            }
            .environment(environment)
            .environment(environment.router)
            .environment(environment.settings)
            .tint(ThemePalette.accent)
            .onAppear {
                if environment.fatalStorageErrorMessage == nil {
                    environment.start()
                }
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
}
