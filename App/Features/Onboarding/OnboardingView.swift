import DesignSystem
import JMAPClient
import Storage
import SwiftUI

/// Fastmail-inspired onboarding screen for connecting a Fastmail account via API Token
/// (with a collapsible `#if DEBUG` disclosure for pointing at a local `FakeJMAPServer`).
public struct OnboardingView: View {
    @Environment(AppEnvironment.self) private var environment

    @State private var apiToken: String = ""
    @State private var showCustomURL: Bool = false
    @State private var customURLText: String = ""
    @State private var localValidationError: String?
    /// A sign-in held up until the user agrees to lose another account's unsent work.
    @State private var pendingSignIn: (token: String, url: URL?, warning: String)?
    @FocusState private var focusedField: Field?

    private enum Field: Hashable {
        case token
        case customURL
    }

    public init() {}

    private var displayedError: String? {
        localValidationError ?? environment.authErrorMessage
    }

    private var canSubmit: Bool {
        !apiToken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !environment.isConnecting
    }

    public var body: some View {
        ZStack {
            ThemePalette.backgroundPrimary
                .ignoresSafeArea()

            ScrollView {
                VStack(spacing: DesignMetrics.spacingXL) {
                    headerSection
                    formCard
                    footerNote
                }
                .padding(.horizontal, DesignMetrics.spacingLG)
                .padding(.vertical, DesignMetrics.spacingXXL)
                .frame(maxWidth: 460)
                .frame(maxWidth: .infinity)
            }
            .scrollDismissesKeyboard(.interactively)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("onboarding.root")
        .alert(
            "Delete Unsent Mail?",
            isPresented: Binding(get: { pendingSignIn != nil }, set: { if !$0 { pendingSignIn = nil } }),
            presenting: pendingSignIn
        ) { pending in
            Button("Cancel", role: .cancel) {}
            Button("Delete and Sign In", role: .destructive) {
                connect(token: pending.token, url: pending.url, discardingUnsentWork: true)
            }
        } message: { pending in
            Text(pending.warning)
        }
    }

    private var headerSection: some View {
        VStack(spacing: DesignMetrics.spacingMD) {
            ZStack {
                RoundedRectangle(cornerRadius: DesignMetrics.radiusLG + 4, style: .continuous)
                    .fill(ThemePalette.accentSubtle)
                    .frame(width: 72, height: 72)

                Image(systemName: "bolt.horizontal.fill")
                    .font(.system(size: 30, weight: .semibold))
                    .foregroundStyle(ThemePalette.accent)
            }
            .overlay(
                RoundedRectangle(cornerRadius: DesignMetrics.radiusLG + 4, style: .continuous)
                    .strokeBorder(ThemePalette.accent.opacity(0.2), lineWidth: DesignMetrics.hairlineWidth)
            )
            .accessibilityHidden(true)

            VStack(spacing: DesignMetrics.spacingXS) {
                Text("Fastermail")
                    .font(.largeTitle.weight(.bold))
                    .foregroundStyle(ThemePalette.textPrimary)
                    .accessibilityIdentifier("onboarding.title")

                Text("Offline-first JMAP mail built for speed and privacy.")
                    .font(Typography.emptyStateBody)
                    .foregroundStyle(ThemePalette.textSecondary)
                    .multilineTextAlignment(.center)
            }
        }
    }

    private var formCard: some View {
        VStack(alignment: .leading, spacing: DesignMetrics.spacingLG) {
            VStack(alignment: .leading, spacing: DesignMetrics.spacingSM) {
                Text("Fastmail API Token")
                    .font(Typography.messageHeaderTitle)
                    .foregroundStyle(ThemePalette.textPrimary)

                SecureField("fmu1-xxxxxxxx-xxxxxxxxxxxxxxxx", text: $apiToken)
                    .textContentType(.password)
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                    .submitLabel(.go)
                    .focused($focusedField, equals: .token)
                    .onSubmit {
                        if canSubmit {
                            submit()
                        }
                    }
                    .padding(.horizontal, DesignMetrics.spacingMD)
                    .frame(minHeight: DesignMetrics.minimumTapTarget)
                    .background(
                        RoundedRectangle(cornerRadius: DesignMetrics.radiusMD, style: .continuous)
                            .fill(ThemePalette.backgroundPrimary)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: DesignMetrics.radiusMD, style: .continuous)
                            .strokeBorder(
                                focusedField == .token ? ThemePalette.accent : ThemePalette.borderSubtle,
                                lineWidth: focusedField == .token ? 1.5 : DesignMetrics.hairlineWidth
                            )
                    )
                    .accessibilityIdentifier("onboarding.tokenField")

                Text("Generate a token in Fastmail Settings → Privacy & Security → Integrations → API tokens.")
                    .font(Typography.messageHeaderValue)
                    .foregroundStyle(ThemePalette.textSecondary)
            }

            #if DEBUG
            VStack(alignment: .leading, spacing: DesignMetrics.spacingSM) {
                Button {
                    withAnimation(.easeInOut(duration: 0.2)) {
                        showCustomURL.toggle()
                    }
                } label: {
                    HStack(spacing: DesignMetrics.spacingXS) {
                        Image(systemName: showCustomURL ? "chevron.down" : "chevron.right")
                            .font(.caption.weight(.semibold))
                        Text("Custom JMAP Server URL")
                            .font(Typography.messageHeaderLabel)
                        Spacer()
                    }
                    .foregroundStyle(ThemePalette.accent)
                    .frame(minHeight: DesignMetrics.minimumTapTarget)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("onboarding.customURLToggle")

                if showCustomURL {
                    TextField("http://127.0.0.1:8080/.well-known/jmap", text: $customURLText)
                        .keyboardType(.URL)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                        .submitLabel(.go)
                        .focused($focusedField, equals: .customURL)
                        .onSubmit {
                            if canSubmit {
                                submit()
                            }
                        }
                        .padding(.horizontal, DesignMetrics.spacingMD)
                        .frame(minHeight: DesignMetrics.minimumTapTarget)
                        .background(
                            RoundedRectangle(cornerRadius: DesignMetrics.radiusMD, style: .continuous)
                                .fill(ThemePalette.backgroundPrimary)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: DesignMetrics.radiusMD, style: .continuous)
                                .strokeBorder(
                                    focusedField == .customURL ? ThemePalette.accent : ThemePalette.borderSubtle,
                                    lineWidth: focusedField == .customURL ? 1.5 : DesignMetrics.hairlineWidth
                                )
                        )
                        .accessibilityIdentifier("onboarding.customURLField")
                }
            }
            #endif

            if let displayedError {
                HStack(alignment: .top, spacing: DesignMetrics.spacingSM) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(ThemePalette.destructive)
                    Text(displayedError)
                        .font(Typography.previewSnippet)
                        .foregroundStyle(ThemePalette.destructive)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(DesignMetrics.spacingMD)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    RoundedRectangle(cornerRadius: DesignMetrics.radiusMD, style: .continuous)
                        .fill(ThemePalette.destructive.opacity(0.08))
                )
                .accessibilityIdentifier("onboarding.errorBanner")
            }

            Button(action: submit) {
                HStack(spacing: DesignMetrics.spacingSM) {
                    if environment.isConnecting {
                        ProgressView()
                            .tint(ThemePalette.onAccent)
                    }
                    Text(environment.isConnecting ? "Connecting…" : "Connect Fastmail")
                        .font(Typography.buttonLabel)
                }
                .foregroundStyle(ThemePalette.onAccent)
                .frame(maxWidth: .infinity, minHeight: DesignMetrics.minimumTapTarget + 4)
                .background(
                    RoundedRectangle(cornerRadius: DesignMetrics.radiusMD, style: .continuous)
                        .fill(canSubmit ? ThemePalette.accent : ThemePalette.accent.opacity(0.45))
                )
            }
            .buttonStyle(.plain)
            .disabled(!canSubmit)
            .accessibilityIdentifier("onboarding.connectButton")
        }
        .padding(DesignMetrics.spacingLG)
        .background(
            RoundedRectangle(cornerRadius: DesignMetrics.radiusLG, style: .continuous)
                .fill(ThemePalette.backgroundElevated)
        )
        .overlay(
            RoundedRectangle(cornerRadius: DesignMetrics.radiusLG, style: .continuous)
                .strokeBorder(ThemePalette.borderSubtle, lineWidth: DesignMetrics.hairlineWidth)
        )
        .shadow(color: ThemePalette.shadow.opacity(0.5), radius: 10, x: 0, y: 4)
    }

    private var footerNote: some View {
        HStack(spacing: DesignMetrics.spacingSM) {
            Image(systemName: "lock.shield")
                .font(.footnote)
                .foregroundStyle(ThemePalette.accent)
            Text("Stored locally in your iOS Keychain. Never sent to third-party servers.")
                .font(Typography.messageHeaderValue)
                .foregroundStyle(ThemePalette.textTertiary)
        }
        .multilineTextAlignment(.center)
        .padding(.horizontal, DesignMetrics.spacingMD)
    }

    private func submit() {
        localValidationError = nil
        let trimmedToken = apiToken.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedToken.isEmpty else {
            localValidationError = AppAuthError.emptyToken.localizedDescription
            return
        }

        var resolvedURL: URL?
        #if DEBUG
        let trimmedURL = customURLText.trimmingCharacters(in: .whitespacesAndNewlines)
        if showCustomURL && !trimmedURL.isEmpty {
            guard let parsed = URL(string: trimmedURL),
                  let scheme = parsed.scheme?.lowercased(),
                  scheme == "http" || scheme == "https",
                  parsed.host != nil
            else {
                localValidationError = AppAuthError.invalidSessionURL.localizedDescription
                return
            }
            resolvedURL = parsed
        }
        #endif

        focusedField = nil
        connect(token: trimmedToken, url: resolvedURL, discardingUnsentWork: false)
    }

    private func connect(token: String, url: URL?, discardingUnsentWork: Bool) {
        Task {
            do {
                try await environment.connect(
                    apiToken: token, customSessionURL: url, discardingUnsentWork: discardingUnsentWork
                )
            } catch let error as AppAuthError {
                if case .unsentWorkOfAnotherAccount = error {
                    pendingSignIn = (token, url, error.localizedDescription)
                }
            } catch {
                // Shown from `authErrorMessage`.
            }
        }
    }
}
