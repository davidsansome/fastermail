import Darwin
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
            let senderDomain = email.primarySender.email
                .split(separator: "@")
                .last
                .map { String($0).lowercased() }
            if let domain, !domain.isEmpty,
               let senderDomain, !senderDomain.isEmpty,
               DKIMUnsubscribeValidator.areOrganizationallyAligned(domain, senderDomain) {
                return "DKIM-verified · \(domain)"
            }
            return "One-click unsubscribe available"
        case .mailtoFallback:
            return "Opens an unsubscribe email draft"
        case .webLinkFallback(let url, _):
            return url.host.map { "Opens \($0) in Safari" } ?? "Opens unsubscribe page in Safari"
        case .unavailable:
            return nil
        }
    }

    private var oneClickConfirmationMessage: String {
        if case .oneClickPost(let url, _, _) = decision {
            let targetHost = url.host ?? "the unsubscribe endpoint"
            if ThreadProxyFactory.makeRewriter(environment: environment) != nil {
                return "Fastermail will send a private RFC 8058 one-click unsubscribe request via your proxy to \(targetHost)."
            }
            return "Fastermail will send an RFC 8058 one-click unsubscribe request directly to \(targetHost)."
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
                guard let host = targetURL.host, !host.isEmpty else {
                    errorMessage = "Invalid unsubscribe URL."
                    return
                }
                if Self.isPrivateOrLoopbackHost(host) && !isAllowedDebugLoopback(targetURL) {
                    errorMessage = "Blocked direct unsubscribe request to a private or loopback address."
                    return
                }
                requestURL = targetURL
            } else {
                #if DEBUG
                if isAllowedDebugLoopback(targetURL) {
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
            request.httpShouldHandleCookies = false
            request.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
            request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
            request.httpBody = Data("List-Unsubscribe=One-Click".utf8)

            // RFC 8058 §3.2: ephemeral stateless session — no cookies, no cache, no credentials, no redirects.
            let config = URLSessionConfiguration.ephemeral
            config.httpShouldSetCookies = false
            config.httpCookieAcceptPolicy = .never
            config.urlCache = nil
            config.urlCredentialStorage = nil
            config.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData

            let delegate = OneClickNoRedirectSessionDelegate()
            let session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
            defer { session.finishTasksAndInvalidate() }

            let (_, response) = try await session.data(for: request)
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

    private func isAllowedDebugLoopback(_ targetURL: URL) -> Bool {
        #if DEBUG
        guard let sessionURL = environment.launchConfiguration.jmapSessionURL,
              let sessionHost = sessionURL.host?.lowercased(),
              (sessionHost == "127.0.0.1" || sessionHost == "localhost" || sessionHost == "::1"),
              targetURL.host?.lowercased() == sessionHost,
              targetURL.port == sessionURL.port else {
            return false
        }
        return true
        #else
        return false
        #endif
    }

    /// Rejects loopback, RFC 1918 private, link-local, CGNAT, multicast, and IPv6 ULA/loopback/link-local hosts
    /// for non-proxied one-click POST requests.
    private static func isPrivateOrLoopbackHost(_ rawHost: String) -> Bool {
        var host = rawHost.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if host.hasPrefix("[") && host.hasSuffix("]") {
            host = String(host.dropFirst().dropLast())
        }
        while host.hasSuffix(".") {
            host.removeLast()
        }
        if host.isEmpty || host == "localhost" || host.hasSuffix(".localhost")
            || host.hasSuffix(".local") || host.hasSuffix(".internal") {
            return true
        }

        // Check IPv4 literal
        var ipv4 = in_addr()
        if inet_pton(AF_INET, host, &ipv4) == 1 {
            let addr = UInt32(bigEndian: ipv4.s_addr)
            let b0 = (addr >> 24) & 0xFF
            let b1 = (addr >> 16) & 0xFF
            if b0 == 0 || b0 == 10 || b0 == 127 { return true }
            if b0 == 100 && (b1 >= 64 && b1 <= 127) { return true } // CGNAT 100.64.0.0/10
            if b0 == 169 && b1 == 254 { return true } // Link-local 169.254.0.0/16
            if b0 == 172 && (b1 >= 16 && b1 <= 31) { return true } // RFC 1918 172.16.0.0/12
            if b0 == 192 && b1 == 168 { return true } // RFC 1918 192.168.0.0/16
            if b0 >= 224 { return true } // Multicast & reserved
            return false
        }

        // Check IPv6 literal
        var ipv6 = in6_addr()
        if inet_pton(AF_INET6, host, &ipv6) == 1 {
            let bytes = withUnsafeBytes(of: &ipv6) { Array($0) }
            let isAllZero = bytes.allSatisfy { $0 == 0 }
            let isLoopback = bytes[0..<15].allSatisfy { $0 == 0 } && bytes[15] == 1
            if isAllZero || isLoopback { return true }
            // IPv4-mapped IPv6 (::ffff:a.b.c.d)
            let isV4Mapped = bytes[0..<10].allSatisfy { $0 == 0 } && bytes[10] == 0xFF && bytes[11] == 0xFF
            if isV4Mapped {
                let v4Str = "\(bytes[12]).\(bytes[13]).\(bytes[14]).\(bytes[15])"
                return isPrivateOrLoopbackHost(v4Str)
            }
            if (bytes[0] & 0xFE) == 0xFC { return true } // ULA fc00::/7
            if bytes[0] == 0xFE && (bytes[1] & 0xC0) == 0x80 { return true } // Link-local fe80::/10
            if bytes[0] == 0xFF { return true } // Multicast ff00::/8
            return false
        }

        return false
    }
}

/// Refuses all HTTP redirects during RFC 8058 one-click unsubscribe POSTs.
private final class OneClickNoRedirectSessionDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}
