import DesignSystem
import SwiftUI
import SyncEngine

/// Asks for a new API token for the signed-in account, whose old one is no longer accepted.
struct SignInAgainView: View {
    @Environment(AppEnvironment.self) private var environment
    @Environment(\.dismiss) private var dismiss

    @State private var token = ""
    @State private var errorMessage: String?
    @State private var signIn: Task<Void, Never>?
    @FocusState private var isFocused: Bool

    private var canSubmit: Bool {
        signIn == nil && !token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    SecureField("API token", text: $token)
                        .textContentType(.password)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                        .submitLabel(.go)
                        .focused($isFocused)
                        .onSubmit(submit)
                        .accessibilityIdentifier("signInAgain.tokenField")
                    if let errorMessage {
                        Text(errorMessage)
                            .foregroundStyle(ThemePalette.destructive)
                            .accessibilityIdentifier("signInAgain.error")
                    }
                } header: {
                    Text(environment.accountEmail ?? "Fastmail")
                        .textCase(nil)
                } footer: {
                    Text("""
                    Fastmail no longer accepts the API token for this account. Create a new one in Fastmail Settings → \
                    Privacy & Security → Integrations → API tokens.

                    Your mail, drafts and unsent changes stay on this device.
                    """)
                }
                .listRowBackground(ThemePalette.backgroundElevated)
            }
            .scrollContentBackground(.hidden)
            .background(ThemePalette.backgroundPrimary)
            .navigationTitle("Sign In Again")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    if signIn != nil {
                        ProgressView()
                    } else {
                        Button("Sign In", action: submit)
                            .disabled(!canSubmit)
                            .accessibilityIdentifier("signInAgain.submitButton")
                    }
                }
            }
        }
        .onAppear { isFocused = true }
        .onDisappear { signIn?.cancel() }
    }

    private func submit() {
        guard canSubmit else { return }
        errorMessage = nil
        signIn = Task {
            defer { signIn = nil }
            do {
                try await environment.signInAgain(apiToken: token)
                dismiss()
            } catch {
                guard !Task.isCancelled, !(error is CancellationError) else { return }
                errorMessage = SyncStatus.failure(error).needsSignIn
                    ? "Fastmail didn’t accept this token." : error.localizedDescription
            }
        }
    }
}
