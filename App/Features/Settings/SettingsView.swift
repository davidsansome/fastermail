import DesignSystem
import SwiftUI

/// Settings sheet entry point (stub for Wave 4 Settings worker).
public struct SettingsView: View {
    @Environment(AppEnvironment.self) private var environment
    @Environment(AppSettings.self) private var settings
    @Environment(\.dismiss) private var dismiss

    public init() {}

    public var body: some View {
        NavigationStack {
            List {
                Section("Account") {
                    LabeledContent("Email", value: environment.accountEmail ?? "Not signed in")
                    LabeledContent("Mailbox Mode", value: settings.mailboxMode.rawValue.capitalized)
                }

                Section {
                    Button("Sign Out", role: .destructive) {
                        Task {
                            await environment.signOut()
                            dismiss()
                        }
                    }
                    .accessibilityIdentifier("settings.signOutButton")
                }
            }
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                        .accessibilityIdentifier("settings.doneButton")
                }
            }
        }
        .accessibilityIdentifier("settings.root")
    }
}
