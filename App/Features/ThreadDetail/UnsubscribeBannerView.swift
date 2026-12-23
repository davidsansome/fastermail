import Darwin
import DesignSystem
import HTMLRendering
import Observation
import Storage
import SwiftUI
import UIKit

/// Coordinates DKIM-gated List-Unsubscribe confirmation dialogs, RFC 8058 one-click POSTs,
/// `mailto:` compose handoff, and Safari fallback alerts for a single message.
@MainActor
@Observable
final class MessageUnsubscribeCoordinator {
    var isSubmitting = false
    var showOneClickConfirm = false
    var pendingWebLinkURL: URL?
    var errorMessage: String?

    func triggerUnsubscribe(decision: UnsubscribeDecision, router: AppRouter) {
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

    func oneClickConfirmationMessage(
        decision: UnsubscribeDecision,
        environment: AppEnvironment
    ) -> String {
        if case .oneClickPost(let url, let fallbackMailto, _) = decision {
            let targetHost = url.host ?? "the unsubscribe endpoint"
            switch ThreadProxyFactory.imageProxy(environment: environment) {
            case .ready:
                return "Fastermail will send a private RFC 8058 one-click unsubscribe request via your proxy to \(targetHost)."
            case .off:
                return "Fastermail will send an RFC 8058 one-click unsubscribe request directly to \(targetHost)."
            case .unavailable:
                return fallbackMailto == nil
                    ? Self.proxyUnavailableMessage
                    : "The private proxy is unavailable, so this opens an unsubscribe email instead."
            }
        }
        return "Send a one-click unsubscribe request?"
    }

    private static let proxyUnavailableMessage =
        "The private proxy is unavailable, so Fastermail can't unsubscribe without revealing your IP address. Try again later, or turn off Safe Image Proxy in Settings."

    func performOneClickUnsubscribe(
        targetURL: URL,
        fallbackMailto: URL?,
        email: EmailRecord,
        environment: AppEnvironment,
        router: AppRouter,
        onMarkUnsubscribed: @escaping () -> Void
    ) async {
        isSubmitting = true
        errorMessage = nil
        defer { isSubmitting = false }

        do {
            let requestURL: URL
            switch ThreadProxyFactory.imageProxy(environment: environment) {
            case .ready(let rewriter):
                guard let proxied = rewriter.proxiedUnsubscribeURL(for: targetURL) else {
                    errorMessage = "Invalid unsubscribe URL."
                    return
                }
                requestURL = proxied
            case .unavailable:
                // Never direct: the proxy is there to keep the IP address from the sender.
                if isAllowedDebugLoopback(targetURL, environment: environment) {
                    requestURL = targetURL
                } else if let fallbackMailto {
                    _ = router.handleURL(fallbackMailto)
                    return
                } else {
                    errorMessage = Self.proxyUnavailableMessage
                    return
                }
            case .off:
                if targetURL.scheme?.lowercased() == "https" {
                    guard let host = targetURL.host, !host.isEmpty else {
                        errorMessage = "Invalid unsubscribe URL."
                        return
                    }
                    if Self.isPrivateOrLoopbackHost(host) && !isAllowedDebugLoopback(targetURL, environment: environment) {
                        errorMessage = "Blocked direct unsubscribe request to a private or loopback address."
                        return
                    }
                    requestURL = targetURL
                } else if isAllowedDebugLoopback(targetURL, environment: environment) {
                    requestURL = targetURL
                } else {
                    errorMessage = "One-click unsubscribe requires HTTPS or a configured proxy."
                    return
                }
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

    private func isAllowedDebugLoopback(_ targetURL: URL, environment: AppEnvironment) -> Bool {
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

/// Attaches the confirmation dialog, Safari web-link alert, and error alert for List-Unsubscribe
/// actions triggered from a message's header menu.
private struct MessageUnsubscribeAlertsModifier: ViewModifier {
    @Environment(AppEnvironment.self) private var environment
    @Environment(AppRouter.self) private var router

    @Bindable var coordinator: MessageUnsubscribeCoordinator
    let email: EmailRecord
    let decision: UnsubscribeDecision
    let onMarkUnsubscribed: () -> Void

    func body(content: Content) -> some View {
        content
            .confirmationDialog(
                "Unsubscribe from \(email.senderDisplayName)?",
                isPresented: $coordinator.showOneClickConfirm,
                titleVisibility: .visible
            ) {
                Button("Unsubscribe", role: .destructive) {
                    if case .oneClickPost(let targetURL, let fallbackMailto, _) = decision {
                        Task {
                            await coordinator.performOneClickUnsubscribe(
                                targetURL: targetURL,
                                fallbackMailto: fallbackMailto,
                                email: email,
                                environment: environment,
                                router: router,
                                onMarkUnsubscribed: onMarkUnsubscribed
                            )
                        }
                    }
                }
                .accessibilityIdentifier("threadDetail.unsubscribeConfirmButton")

                Button("Cancel", role: .cancel) {}
            } message: {
                // Reads the Keychain, and this closure also runs while the dialog is closed.
                if coordinator.showOneClickConfirm {
                    Text(coordinator.oneClickConfirmationMessage(decision: decision, environment: environment))
                }
            }
            .alert(
                "Open Unsubscribe Page?",
                isPresented: Binding(
                    get: { coordinator.pendingWebLinkURL != nil },
                    set: { if !$0 { coordinator.pendingWebLinkURL = nil } }
                )
            ) {
                Button("Open in Safari") {
                    if let url = coordinator.pendingWebLinkURL {
                        UIApplication.shared.open(url)
                    }
                    coordinator.pendingWebLinkURL = nil
                }
                Button("Cancel", role: .cancel) {
                    coordinator.pendingWebLinkURL = nil
                }
            } message: {
                if let host = coordinator.pendingWebLinkURL?.host {
                    Text("This sender does not support verified one-click unsubscribe. Open \(host) in Safari to manage your subscription?")
                } else {
                    Text("Open the sender's unsubscribe page in Safari?")
                }
            }
            .alert(
                "Unsubscribe Failed",
                isPresented: Binding(
                    get: { coordinator.errorMessage != nil },
                    set: { if !$0 { coordinator.errorMessage = nil } }
                )
            ) {
                Button("OK", role: .cancel) {
                    coordinator.errorMessage = nil
                }
            } message: {
                if let errorMessage = coordinator.errorMessage {
                    Text(errorMessage)
                }
            }
    }
}

extension View {
    func messageUnsubscribeAlerts(
        coordinator: MessageUnsubscribeCoordinator,
        email: EmailRecord,
        decision: UnsubscribeDecision,
        onMarkUnsubscribed: @escaping () -> Void
    ) -> some View {
        modifier(
            MessageUnsubscribeAlertsModifier(
                coordinator: coordinator,
                email: email,
                decision: decision,
                onMarkUnsubscribed: onMarkUnsubscribed
            )
        )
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
