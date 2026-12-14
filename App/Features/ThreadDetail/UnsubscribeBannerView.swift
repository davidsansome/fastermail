import DesignSystem
import HTMLRendering
import Storage
import SwiftUI
import UIKit

/// Clean, non-intrusive DKIM-gated List-Unsubscribe banner displayed at the top of eligible messages.
struct UnsubscribeBannerView: View {
    @Environment(AppEnvironment.self) private var environment
    @Environment(AppRouter.self) private var router

    let email: EmailRecord
    let decision: UnsubscribeDecision
    let isUnsubscribed: Bool
    let onMarkUnsubscribed: () -> Void

    @State private var isSubmitting = false
    @State private var showOneClickConfirm = false
    @State private var pendingWebLinkURL: URL?
    @State private var errorMessage: String?

    var body: some View {
        switch decision {
        case .unavailable:
            EmptyView()
        case .oneClickPost, .mailtoFallback, .webLinkFallback:
            bannerContent
        }
    }

    private var bannerContent: some View {
        VStack(alignment: .leading, spacing: DesignMetrics.spacingXS) {
            HStack(spacing: DesignMetrics.spacingSM) {
                Image(systemName: leadingIconName)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(isUnsubscribed ? ThemePalette.success : ThemePalette.accent)
                    .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: DesignMetrics.spacingXXS) {
                    Text(primaryTitle)
                        .font(Typography.messageHeaderLabel)
                        .foregroundStyle(ThemePalette.textPrimary)
                        .lineLimit(1)

                    if let subtitle = secondarySubtitle {
                        Text(subtitle)
                            .font(Typography.messageHeaderValue)
                            .foregroundStyle(ThemePalette.textSecondary)
                            .lineLimit(1)
                    }
                }

                Spacer(minLength: DesignMetrics.spacingSM)

                trailingControl
            }

            if let errorMessage {
                Text(errorMessage)
                    .font(Typography.messageHeaderValue)
                    .foregroundStyle(ThemePalette.destructive)
                    .lineLimit(2)
            }
        }
        .padding(.horizontal, DesignMetrics.spacingMD)
        .padding(.vertical, DesignMetrics.spacingSM)
        .background(
            RoundedRectangle(cornerRadius: DesignMetrics.radiusMD, style: .continuous)
                .fill(isUnsubscribed ? ThemePalette.trackerPillBackground : ThemePalette.backgroundSecondary)
        )
        .overlay(
            RoundedRectangle(cornerRadius: DesignMetrics.radiusMD, style: .continuous)
                .strokeBorder(
                    isUnsubscribed ? ThemePalette.success.opacity(0.28) : ThemePalette.borderSubtle,
                    lineWidth: DesignMetrics.hairlineWidth
                )
        )
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("threadDetail.unsubscribeBanner.\(email.id)")
        .confirmationDialog(
            "Unsubscribe from \(email.senderDisplayName)?",
            isPresented: $showOneClickConfirm,
            titleVisibility: .visible
        ) {
            Button("Unsubscribe", role: .destructive) {
                if case .oneClickPost(let targetURL, _, _) = decision {
                    Task {
                        await performOneClickUnsubscribe(targetURL: targetURL)
                    }
                }
            }
            .accessibilityIdentifier("threadDetail.unsubscribeConfirmButton")

            Button("Cancel", role: .cancel) {}
        } message: {
            Text(oneClickConfirmationMessage)
        }
        .alert(
            "Open Unsubscribe Page?",
            isPresented: Binding(
                get: { pendingWebLinkURL != nil },
                set: { if !$0 { pendingWebLinkURL = nil } }
            )
        ) {
            Button("Open in Safari") {
                if let url = pendingWebLinkURL {
                    UIApplication.shared.open(url)
                }
                pendingWebLinkURL = nil
            }
            Button("Cancel", role: .cancel) {
                pendingWebLinkURL = nil
            }
        } message: {
            if let host = pendingWebLinkURL?.host {
                Text("This sender does not support verified one-click unsubscribe. Open \(host) in Safari to manage your subscription?")
            } else {
                Text("Open the sender's unsubscribe page in Safari?")
            }
        }
    }

    @ViewBuilder
    private var trailingControl: some View {
        if isUnsubscribed {
            HStack(spacing: DesignMetrics.spacingXS) {
                Image(systemName: "checkmark.circle.fill")
                    .font(.caption.weight(.semibold))
                Text("Unsubscribed")
                    .font(Typography.labelPill)
            }
            .foregroundStyle(ThemePalette.trackerPillText)
            .accessibilityIdentifier("threadDetail.unsubscribedState")
        } else if isSubmitting {
            ProgressView()
                .controlSize(.small)
                .tint(ThemePalette.accent)
        } else {
            Button {
                handleUnsubscribeTap()
            } label: {
                Text("Unsubscribe")
                    .font(Typography.labelPill)
                    .foregroundStyle(ThemePalette.accent)
                    .padding(.horizontal, DesignMetrics.spacingMD)
                    .padding(.vertical, DesignMetrics.spacingXS + 2)
                    .background(
                        Capsule(style: .continuous)
                            .fill(ThemePalette.accentSubtle)
                    )
                    .overlay(
                        Capsule(style: .continuous)
                            .strokeBorder(ThemePalette.accent.opacity(0.28), lineWidth: DesignMetrics.hairlineWidth)
                    )
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("threadDetail.unsubscribeButton")
        }
    }

    private var leadingIconName: String {
        if isUnsubscribed {
            return "checkmark.seal.fill"
        }
        switch decision {
        case .oneClickPost:
            return "envelope.badge.shield.half.filled"
        case .mailtoFallback:
            return "envelope.arrow.triangle.branch"
        case .webLinkFallback:
            return "safari"
        case .unavailable:
            return "envelope"
        }
    }

    private var primaryTitle: String {
        if isUnsubscribed {
            return "Unsubscribed"
        }
        switch decision {
        case .oneClickPost:
            return "Verified mailing list"
        case .mailtoFallback, .webLinkFallback:
            return "Mailing list"
        case .unavailable:
            return ""
        }
    }

    private var secondarySubtitle: String? {
        if isUnsubscribed {
            return "Removed from \(email.senderDisplayName)"
        }
        switch decision {
        case .oneClickPost(_, _, let domain):
            if let domain, !domain.isEmpty {
                return "DKIM-verified · \(domain)"
            }
            return "DKIM-verified one-click"
        case .mailtoFallback:
            return "Opens an unsubscribe email draft"
        case .webLinkFallback(let url, _):
            return url.host.map { "Opens \($0) in Safari" } ?? "Opens unsubscribe page in Safari"
        case .unavailable:
            return nil
        }
    }

    private var oneClickConfirmationMessage: String {
        if case .oneClickPost(let url, _, let domain) = decision {
            let host = domain ?? url.host ?? "the sender"
            if ThreadProxyFactory.makeRewriter(environment: environment) != nil {
                return "Fastermail will send a private RFC 8058 one-click unsubscribe request via your proxy to \(host)."
            }
            return "Fastermail will send a verified RFC 8058 one-click unsubscribe request to \(host)."
        }
        return "Send a one-click unsubscribe request?"
    }

    private func handleUnsubscribeTap() {
        errorMessage = nil
        switch decision {
        case .oneClickPost:
            showOneClickConfirm = true
        case .mailtoFallback(let mailtoURL, _, _):
            _ = router.handleURL(mailtoURL)
        case .webLinkFallback(let webURL, _):
            pendingWebLinkURL = webURL
        case .unavailable:
            break
        }
    }

    private func performOneClickUnsubscribe(targetURL: URL) async {
        isSubmitting = true
        errorMessage = nil
        defer { isSubmitting = false }

        do {
            var requestURL: URL
            if let rewriter = ThreadProxyFactory.makeRewriter(environment: environment),
               let proxied = rewriter.proxiedUnsubscribeURL(for: targetURL) {
                requestURL = proxied
            } else if targetURL.scheme?.lowercased() == "https" {
                requestURL = targetURL
            } else {
                #if DEBUG
                if let host = targetURL.host?.lowercased(),
                   host == "127.0.0.1" || host == "localhost" || host == "::1" {
                    requestURL = targetURL
                } else {
                    errorMessage = "One-click unsubscribe requires HTTPS or a configured proxy."
                    return
                }
                #else
                errorMessage = "One-click unsubscribe requires HTTPS or a configured proxy."
                return
                #endif
            }

            var request = URLRequest(url: requestURL)
            request.httpMethod = "POST"
            request.timeoutInterval = 15
            request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
            request.httpBody = Data("List-Unsubscribe=One-Click".utf8)

            let (_, response) = try await URLSession.shared.data(for: request)
            if let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) {
                onMarkUnsubscribed()
                router.showUndoBanner(
                    message: "Unsubscribed from \(email.senderDisplayName)",
                    systemImage: "checkmark.circle",
                    duration: 3.5
                )
            } else {
                let code = (response as? HTTPURLResponse)?.statusCode ?? 0
                errorMessage = "Unsubscribe request failed (HTTP \(code)). Try again."
            }
        } catch {
            errorMessage = "Could not reach unsubscribe endpoint: \(error.localizedDescription)"
        }
    }
}
