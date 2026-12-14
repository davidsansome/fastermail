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
                if environment.isAuthenticated {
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
                environment.start()
            }
            .onChange(of: scenePhase) { _, newPhase in
                environment.handleScenePhaseChange(newPhase)
            }
            .onOpenURL { url in
                _ = environment.router.handleURL(url)
            }
        }
    }
}
