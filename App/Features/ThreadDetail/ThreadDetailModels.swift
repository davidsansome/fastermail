import CryptoKit
import DesignSystem
import Foundation
import HTMLRendering
import OSLog
import Storage
import SwiftUI

// MARK: - EmailRecord Thread Detail Helpers

extension EmailRecord {
    /// Decodes all attachment parts stored in `attachmentsJson`.
    var decodedAttachments: [EmailAttachmentValue] {
        StorageJSON.decode([EmailAttachmentValue].self, from: attachmentsJson) ?? []
    }

    /// Decodes inline CID parts stored in `inlinePartsJson`.
    var decodedInlineParts: [EmailAttachmentValue] {
        StorageJSON.decode([EmailAttachmentValue].self, from: inlinePartsJson) ?? []
    }

    private static let cidReferenceRegex = try? NSRegularExpression(
        pattern: #"(?i)\bcid:([^"'\s)>,;]+)"#
    )

    /// Normalized lowercase Content-IDs referenced via `cid:` inside `htmlBody`.
    var referencedHTMLContentIDs: Set<String> {
        guard let html = htmlBody, !html.isEmpty,
              let regex = Self.cidReferenceRegex else {
            return []
        }
        let ns = html as NSString
        let matches = regex.matches(in: html, range: NSRange(location: 0, length: ns.length))
        var result = Set<String>()
        result.reserveCapacity(matches.count)
        for match in matches {
            guard match.range(at: 1).location != NSNotFound else { continue }
            let raw = ns.substring(with: match.range(at: 1))
            let decoded = raw.removingPercentEncoding ?? raw
            let normalized = CIDURLUtility.normalizeContentID(decoded).lowercased()
            if !normalized.isEmpty {
                result.insert(normalized)
            }
        }
        return result
    }

    /// Non-embedded attachments intended for the visible `AttachmentChipView` strip.
    ///
    /// Hides only inline (or unspecified disposition) image parts whose normalized `cid`
    /// is actually referenced via `cid:<normalizedCID>` (case-insensitive) inside `htmlBody`.
    /// All PDFs, Office docs, `.eml` files, non-image parts, and any image not embedded via
    /// `cid:` in `htmlBody` remain visible.
    var visibleAttachments: [EmailAttachmentValue] {
        let referencedCIDs = referencedHTMLContentIDs
        return decodedAttachments.filter { part in
            let normalizedMIME = part.type
                .split(separator: ";")
                .first?
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased() ?? ""
            guard normalizedMIME.hasPrefix("image/") else {
                return true
            }

            let disposition = part.disposition?
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()
            let isInlineOrUnspecified = (disposition == nil || disposition == "" || disposition == "inline")
            guard isInlineOrUnspecified else {
                return true
            }

            guard let rawCID = part.cid?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !rawCID.isEmpty else {
                return true
            }
            let normalizedCID = CIDURLUtility.normalizeContentID(rawCID).lowercased()
            guard !normalizedCID.isEmpty else {
                return true
            }

            return !referencedCIDs.contains(normalizedCID)
        }
    }

    /// All inline `cid:` parts merged from both `inlinePartsJson` and inline entries in `attachmentsJson`.
    var allInlineCIDParts: [EmailAttachmentValue] {
        var seen = Set<String>()
        var result: [EmailAttachmentValue] = []
        for part in decodedInlineParts + decodedAttachments {
            guard let rawCID = part.cid?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !rawCID.isEmpty else { continue }
            let normalized = CIDURLUtility.normalizeContentID(rawCID).lowercased()
            if seen.insert(normalized).inserted {
                result.append(part)
            }
        }
        return result
    }

    /// Decoded `List-Unsubscribe` URL strings from `listUnsubscribeJson`.
    var decodedListUnsubscribeURLs: [String] {
        guard let raw = listUnsubscribeJson, !raw.isEmpty else { return [] }
        if let array = StorageJSON.decode([String].self, from: raw) {
            return array
        }
        return DKIMUnsubscribeValidator.parseListUnsubscribeHeader(raw)
    }

    /// Primary sender address value.
    var primarySender: EmailAddressValue {
        parsedFrom.first ?? EmailAddressValue(name: "Unknown Sender", email: "")
    }

    /// Sender display name with clean fallback.
    var senderDisplayName: String {
        let primary = primarySender
        let trimmed = primary.displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "Unknown Sender" : trimmed
    }

    /// Two-letter (or single-letter) uppercase avatar initials for the sender.
    var senderInitials: String {
        ThreadFormatting.initials(for: primarySender)
    }

    /// Clean one-line snippet for collapsed message headers.
    var collapsedSnippet: String {
        let source = preview.trimmingCharacters(in: .whitespacesAndNewlines)
        if !source.isEmpty {
            return source.replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
        }
        if let text = textBody?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty {
            return text.replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
        }
        return "(No preview)"
    }

    /// Whether this email currently belongs to the `$junk` keyword or a junk mailbox.
    func isMarkedSpam(mailboxesById: [String: MailboxRecord]) -> Bool {
        if parsedKeywords["$junk"] == true {
            return true
        }
        return parsedMailboxIds.contains { mailboxesById[$0]?.isJunk == true }
    }

    /// Whether this email is currently in Trash.
    func isInTrash(mailboxesById: [String: MailboxRecord]) -> Bool {
        parsedMailboxIds.contains { mailboxesById[$0]?.isTrash == true }
    }
}

// MARK: - Formatting Helpers

enum ThreadFormatting {
    static func initials(for address: EmailAddressValue) -> String {
        let name = (address.name ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let basis = name.isEmpty ? address.email : name
        let cleaned = basis
            .replacingOccurrences(of: "\"", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = cleaned
            .split(whereSeparator: { $0.isWhitespace || $0 == "." || $0 == "_" || $0 == "-" })
            .map(String.init)
            .filter { !$0.isEmpty }

        if parts.count >= 2,
           let first = parts.first?.first,
           let last = parts.last?.first {
            return "\(first)\(last)".uppercased()
        }
        if let first = parts.first {
            let prefix = first.prefix(2)
            return String(prefix).uppercased()
        }
        return "?"
    }

    static func compactTimestamp(for epochSeconds: Double, now: Date = Date()) -> String {
        let date = Date(timeIntervalSince1970: epochSeconds)
        let calendar = Calendar.current
        if calendar.isDateInToday(date) {
            return date.formatted(date: .omitted, time: .shortened)
        }
        if calendar.isDate(date, equalTo: now, toGranularity: .year) {
            return date.formatted(.dateTime.month(.abbreviated).day())
        }
        return date.formatted(.dateTime.month(.abbreviated).day().year())
    }

    static func fullTimestamp(for epochSeconds: Double) -> String {
        let date = Date(timeIntervalSince1970: epochSeconds)
        return date.formatted(date: .abbreviated, time: .shortened)
    }

    static func recipientSummary(to: [EmailAddressValue], cc: [EmailAddressValue], myEmail: String?) -> String {
        let normalizedMe = myEmail?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let all = to + cc
        guard !all.isEmpty else { return "" }

        let names = all.prefix(3).map { addr -> String in
            if let normalizedMe, !normalizedMe.isEmpty, addr.email.lowercased() == normalizedMe {
                return "me"
            }
            if let name = addr.name?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty {
                return name.split(separator: " ").first.map(String.init) ?? name
            }
            return addr.email
        }

        let suffix = all.count > 3 ? " +\(all.count - 3)" : ""
        return "to " + names.joined(separator: ", ") + suffix
    }

    static func formattedAddressList(_ addresses: [EmailAddressValue]) -> String {
        addresses.map { addr in
            if let name = addr.name?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty {
                return "\(name) <\(addr.email)>"
            }
            return addr.email
        }.joined(separator: ", ")
    }
}

// MARK: - Proxy & Device Key Factory

enum ThreadProxyFactory {
    private static let logger = Logger(subsystem: "com.davidsansome.fastermail", category: "ThreadProxyFactory")
    private static let deviceIdDefaultsKey = "fastermail.proxy.deviceId"

    @MainActor
    static func resolveDeviceId(environment: AppEnvironment) -> String {
        if let stored = try? environment.keychain.string(forKey: PushKeychainKey.deviceClientId),
           !stored.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return stored.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if let stored = try? environment.keychain.string(forKey: "fastmail.deviceId"),
           !stored.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return stored.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if let cached = UserDefaults.standard.string(forKey: deviceIdDefaultsKey), !cached.isEmpty {
            return cached
        }
        let generated = "fm-ios-\(UUID().uuidString.prefix(12).lowercased())"
        UserDefaults.standard.set(generated, forKey: deviceIdDefaultsKey)
        return generated
    }

    /// Reads the per-device image proxy key strictly from Keychain (`PushKeychainKey.workerDeviceKey`),
    /// with a `#if DEBUG`-only fallback to launch-argument / in-memory debug configuration.
    @MainActor
    static func readDeviceProxyKey(environment: AppEnvironment) -> (rawKey: String, isDebugFallback: Bool)? {
        if let keychainKey = try? environment.keychain.string(forKey: PushKeychainKey.workerDeviceKey) {
            let trimmed = keychainKey.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                return (trimmed, false)
            }
        }
        #if DEBUG
        if let launchKey = environment.launchConfiguration.deviceProxyKey?.trimmingCharacters(in: .whitespacesAndNewlines),
           !launchKey.isEmpty {
            return (launchKey, true)
        }
        let inMemoryDebugKey = environment.settings.deviceProxyKey.trimmingCharacters(in: .whitespacesAndNewlines)
        if !inMemoryDebugKey.isEmpty {
            return (inMemoryDebugKey, true)
        }
        #endif
        return nil
    }

    /// Non-secret fingerprint for SwiftUI `.task(id:)` change detection without exposing key material.
    @MainActor
    static func proxyKeyFingerprint(environment: AppEnvironment) -> String {
        guard let resolved = readDeviceProxyKey(environment: environment) else {
            return ""
        }
        let digest = SHA256.hash(data: Data(resolved.rawKey.utf8))
        return digest.prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    @MainActor
    static func makeRewriter(environment: AppEnvironment) -> ImageProxyRewriter? {
        let settings = environment.settings
        guard settings.imageProxyEnabled,
              let baseURL = settings.workerBaseURL else {
            return nil
        }

        guard let resolvedKey = readDeviceProxyKey(environment: environment) else {
            return nil
        }

        let deviceId = resolveDeviceId(environment: environment)
        guard let keyData = resolveDeviceKeyData(
            rawKey: resolvedKey.rawKey,
            deviceId: deviceId,
            allowDebugMasterKeyDerivation: resolvedKey.isDebugFallback
        ) else {
            logger.error("Malformed image proxy device key (expected 32-byte base64url or 64-char hex); refusing to sign proxy requests.")
            return nil
        }

        return ImageProxyRewriter(proxyBaseURL: baseURL, deviceId: deviceId, deviceKey: keyData)
    }

    /// Resolves a configured device proxy key into raw 32-byte HMAC key material:
    /// - 32-byte base64url key (production Worker `/push/register` format)
    /// - 64-char hex key
    /// - Returns `nil` explicitly on malformed keys instead of silently hashing them in production.
    ///   Only under `#if DEBUG` with `allowDebugMasterKeyDerivation == true` (launch-arg local FakeJMAPServer)
    ///   does it derive `HMAC-SHA256(rawKey, deviceId)`.
    static func resolveDeviceKeyData(
        rawKey: String,
        deviceId: String,
        allowDebugMasterKeyDerivation: Bool = false
    ) -> Data? {
        if let decoded = Base64URL.decode(rawKey), decoded.count == 32 {
            return decoded
        }
        if rawKey.count == 64, let hexData = decodeHex(rawKey), hexData.count == 32 {
            return hexData
        }
        #if DEBUG
        if allowDebugMasterKeyDerivation && !rawKey.isEmpty {
            let masterKey = SymmetricKey(data: Data(rawKey.utf8))
            let derived = HMAC<SHA256>.authenticationCode(for: Data(deviceId.utf8), using: masterKey)
            return Data(derived)
        }
        #endif
        return nil
    }

    private static func decodeHex(_ hex: String) -> Data? {
        guard hex.count % 2 == 0 else { return nil }
        var data = Data(capacity: hex.count / 2)
        var idx = hex.startIndex
        while idx < hex.endIndex {
            let next = hex.index(idx, offsetBy: 2)
            guard let byte = UInt8(hex[idx..<next], radix: 16) else { return nil }
            data.append(byte)
            idx = next
        }
        return data
    }
}

// MARK: - DKIM-Gated List-Unsubscribe Evaluator

enum ThreadUnsubscribeEvaluator {
    /// Evaluates an `EmailRecord`'s stored unsubscribe metadata and DKIM verification status
    /// using `DKIMUnsubscribeValidator`.
    static func evaluate(
        email: EmailRecord,
        debugLoopbackSessionURL: URL? = nil
    ) -> UnsubscribeDecision {
        let urls = email.decodedListUnsubscribeURLs
        guard !urls.isEmpty else { return .unavailable }

        let validator = DKIMUnsubscribeValidator()
        let parsedURLs = urls.compactMap { raw -> URL? in
            let cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cleaned.isEmpty, let url = URL(string: cleaned), let scheme = url.scheme?.lowercased() else {
                return nil
            }
            if scheme == "https" || scheme == "http" {
                guard let host = url.host, !host.isEmpty else { return nil }
                return url
            }
            if scheme == "mailto" {
                return url
            }
            return nil
        }

        let httpsURL = parsedURLs.first { $0.scheme?.lowercased() == "https" }
        let httpURL = parsedURLs.first { $0.scheme?.lowercased() == "http" }
        let mailtoURL = parsedURLs.first { $0.scheme?.lowercased() == "mailto" }

        // Production path: SyncRecordMapper validated Authentication-Results + DKIM-Signature
        // with DKIMUnsubscribeValidator and persisted `dkimPass == true`.
        // Never substitute the unverified From-header domain as `verifiedDomain` — pass `nil`
        // unless the matched DKIM `d=` domain itself was persisted and aligned.
        if email.dkimPass == true,
           DKIMUnsubscribeValidator.isOneClickPostHeader(email.listUnsubscribePost),
           let httpsURL {
            return .oneClickPost(
                url: httpsURL,
                fallbackMailto: mailtoURL,
                verifiedDomain: nil
            )
        }

        #if DEBUG
        // Local FakeJMAPServer serves its signed-fixture one-click target over loopback `http://127.0.0.1:<port>`.
        // Allow loopback one-click POST in DEBUG builds ONLY when host & port match the debug JMAP session server
        // and the RFC 8058 `List-Unsubscribe=One-Click` header is present.
        if let sessionURL = debugLoopbackSessionURL,
           let loopbackHost = sessionURL.host?.lowercased(),
           (loopbackHost == "127.0.0.1" || loopbackHost == "localhost" || loopbackHost == "::1"),
           DKIMUnsubscribeValidator.isOneClickPostHeader(email.listUnsubscribePost),
           let target = httpsURL ?? httpURL,
           target.host?.lowercased() == loopbackHost,
           target.port == sessionURL.port {
            return .oneClickPost(
                url: target,
                fallbackMailto: mailtoURL,
                verifiedDomain: nil
            )
        }
        #endif

        // Otherwise delegate directly to DKIMUnsubscribeValidator to produce the exact fallback reason
        // (`.mailtoFallback`, `.webLinkFallback`, or `.unavailable`).
        return validator.validate(
            authenticationResults: [],
            dkimSignatures: [],
            listUnsubscribeURLs: urls,
            listUnsubscribePost: email.listUnsubscribePost
        )
    }
}

// MARK: - Mailbox Hierarchy Item (for Label/Folder Picker & Pills)

struct DisplayMailboxItem: Identifiable, Equatable, Sendable {
    let mailbox: MailboxRecord
    let depth: Int

    var id: String { mailbox.id }

    var isSystemMailbox: Bool {
        mailbox.role != nil
    }

    var systemImage: String {
        switch mailbox.role?.lowercased() {
        case StorageConstants.MailboxRole.inbox: return "tray"
        case StorageConstants.MailboxRole.archive: return "archivebox"
        case StorageConstants.MailboxRole.sent: return "paperplane"
        case StorageConstants.MailboxRole.drafts: return "doc.text"
        case StorageConstants.MailboxRole.scheduled: return "clock"
        case StorageConstants.MailboxRole.junk: return "exclamationmark.octagon"
        case StorageConstants.MailboxRole.trash: return "trash"
        default: return "tag"
        }
    }

    var pillColor: LabelColorToken {
        if let localColor = mailbox.localColor,
           let token = ThemePalette.labelColor(id: localColor) {
            return token
        }
        return ThemePalette.labelColor(for: mailbox.name)
    }

    static func buildHierarchy(from mailboxes: [MailboxRecord]) -> [DisplayMailboxItem] {
        let byParent = Dictionary(grouping: mailboxes, by: { $0.parentId ?? "" })
        let allIds = Set(mailboxes.map(\.id))

        func sortMailboxes(_ list: [MailboxRecord]) -> [MailboxRecord] {
            list.sorted { lhs, rhs in
                if lhs.sortOrder != rhs.sortOrder {
                    return lhs.sortOrder < rhs.sortOrder
                }
                return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
            }
        }

        var result: [DisplayMailboxItem] = []
        var visited = Set<String>()

        func appendChildren(parentKey: String, depth: Int) {
            for mb in sortMailboxes(byParent[parentKey] ?? []) {
                guard visited.insert(mb.id).inserted else { continue }
                result.append(DisplayMailboxItem(mailbox: mb, depth: depth))
                appendChildren(parentKey: mb.id, depth: min(depth + 1, 4))
            }
        }

        appendChildren(parentKey: "", depth: 0)

        // Append any orphan mailboxes whose parentId wasn't found locally.
        for mb in sortMailboxes(mailboxes) where !visited.contains(mb.id) {
            if let parentId = mb.parentId, !allIds.contains(parentId) {
                visited.insert(mb.id)
                result.append(DisplayMailboxItem(mailbox: mb, depth: 0))
            }
        }

        return result
    }
}
