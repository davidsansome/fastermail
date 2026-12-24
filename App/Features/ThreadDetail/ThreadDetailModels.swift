import CryptoKit
import DesignSystem
import Foundation
import HTMLRendering
import OSLog
import Storage
import SwiftUI
import UIKit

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
        let decoded = decodedAttachments
        guard !decoded.isEmpty else { return [] }
        let referencedCIDs = referencedHTMLContentIDs
        return decoded.filter { part in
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

// MARK: - Rendered Thread Document Cache

/// Small in-memory LRU of fully rendered thread documents so reopening a thread (including large
/// label/Sent threads over the synchronous Frame-0 size cap) skips the sanitize/render pass and
/// paints immediately. `VisibleThreadPreloader` also fills it with the threads on screen in the list, so
/// the capacity must comfortably exceed one screen of rows. Keys must capture every input that affects the rendered HTML.
@MainActor
final class ThreadDocumentRenderCache {
    static let shared = ThreadDocumentRenderCache(capacity: 40, byteLimit: 16 * 1024 * 1024)

    private let capacity: Int
    private let byteLimit: Int
    private var byteCount = 0
    private var retiredAccountIds: Set<String> = []
    private var order: [AnyHashable] = []
    private var storage: [AnyHashable: RenderedThreadDocument] = [:]

    init(capacity: Int, byteLimit: Int = .max, notificationCenter: NotificationCenter = .default) {
        self.capacity = max(1, capacity)
        self.byteLimit = byteLimit
        self.notificationCenter = notificationCenter
        memoryWarningObserver = notificationCenter.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.removeAll() }
        }
    }

    private let notificationCenter: NotificationCenter
    nonisolated(unsafe) private var memoryWarningObserver: NSObjectProtocol?

    deinit {
        if let memoryWarningObserver {
            notificationCenter.removeObserver(memoryWarningObserver)
        }
    }

    func document(for key: AnyHashable) -> RenderedThreadDocument? {
        guard let doc = storage[key] else { return nil }
        order.removeAll { $0 == key }
        order.append(key)
        return doc
    }

    func store(_ document: RenderedThreadDocument, for key: AnyHashable) {
        if let accountId = (key.base as? ThreadRenderState.CacheKey)?.accountId,
           retiredAccountIds.contains(accountId) {
            return
        }
        byteCount -= storage.removeValue(forKey: key)?.html.utf8.count ?? 0
        order.removeAll { $0 == key }
        // Keeping it would only push out everything else first.
        guard document.html.utf8.count <= byteLimit else { return }
        byteCount += document.html.utf8.count
        storage[key] = document
        order.append(key)
        while order.count > capacity || byteCount > byteLimit {
            byteCount -= storage.removeValue(forKey: order.removeFirst())?.html.utf8.count ?? 0
        }
    }

    func removeAll() {
        order.removeAll()
        storage.removeAll()
        byteCount = 0
    }

    /// From signing out of or switching from an account until it is used again, the shared caches take
    /// none of its mail, however late the render or load that brings it.
    static func retireAccount(_ accountId: String) {
        shared.retiredAccountIds.insert(accountId)
        RenderedMessageBodyCache.shared.retiredAccountIds.insert(accountId)
        PreparedThreadCache.shared.retire(accountId: accountId)
    }

    static func admitAccount(_ accountId: String) {
        shared.retiredAccountIds.remove(accountId)
        RenderedMessageBodyCache.shared.retiredAccountIds.remove(accountId)
        PreparedThreadCache.shared.admit(accountId: accountId)
    }

    /// Clears all in-memory thread and per-message render caches (call on sign-out, account switch, or memory pressure).
    static func clearAllCaches() {
        ThreadDocumentRenderCache.shared.removeAll()
        RenderedMessageBodyCache.shared.removeAll()
        PreparedThreadCache.shared.removeAll()
    }
}

// MARK: - Per-Message Shadow Body LRU Cache

struct RenderedMessageBodyEntry: Sendable, Equatable {
    let mainShadowHTML: String
    let quotedShadowHTML: String?
    let meta: RenderedThreadMessageMeta
}

struct RenderedMessageBodyCacheKey: Hashable, Sendable {
    let accountId: String?
    let emailId: String
    let contentHash: UInt64
    let priorBodiesHash: UInt64
    let isDarkMode: Bool
    let forceLightMode: Bool
    let loadRemoteImages: Bool
    let trackerBlockingEnabled: Bool
    let isCompactWidth: Bool
    let imageProxy: ImageProxy.Mode
    let workerBaseURL: String
    let proxyKeyFingerprint: String
}

/// In-memory LRU of per-message sanitized Shadow DOM bodies (~100 entries) so tapping a collapsed
/// message or reopening a thread with lazy collapsed hydration is instant even across thread switches.
@MainActor
final class RenderedMessageBodyCache {
    static let shared = RenderedMessageBodyCache(capacity: 100)

    private let capacity: Int
    private var order: [RenderedMessageBodyCacheKey] = []
    private var storage: [RenderedMessageBodyCacheKey: RenderedMessageBodyEntry] = [:]
    fileprivate var retiredAccountIds: Set<String> = []
    nonisolated(unsafe) private var memoryWarningObserver: NSObjectProtocol?

    init(capacity: Int) {
        self.capacity = max(1, capacity)
        memoryWarningObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.removeAll() }
        }
    }

    deinit {
        if let memoryWarningObserver {
            NotificationCenter.default.removeObserver(memoryWarningObserver)
        }
    }

    func entry(for key: RenderedMessageBodyCacheKey) -> RenderedMessageBodyEntry? {
        guard let value = storage[key] else { return nil }
        order.removeAll { $0 == key }
        order.append(key)
        return value
    }

    func store(_ entry: RenderedMessageBodyEntry, for key: RenderedMessageBodyCacheKey) {
        if let accountId = key.accountId, retiredAccountIds.contains(accountId) { return }
        storage[key] = entry
        order.removeAll { $0 == key }
        order.append(key)
        while order.count > capacity {
            storage.removeValue(forKey: order.removeFirst())
        }
    }

    func removeAll() {
        order.removeAll()
        storage.removeAll()
    }
}

// MARK: - Fast Content Hashing & Lazy Hydration Ordering

enum ThreadContentHash {
    /// Fast, deterministic 64-bit FNV-1a hash over UTF-8 bytes so same-length body/attachment edits
    /// invalidate render caches reliably without JSON decoding overhead.
    static func fnv1a64(_ string: String?) -> UInt64 {
        guard let string, !string.isEmpty else { return 0 }
        var hash: UInt64 = 0xcbf29ce484222325
        for byte in string.utf8 {
            hash ^= UInt64(byte)
            hash &*= 0x100000001b3
        }
        return hash
    }

    static func bodyHash(html: String?, text: String?) -> UInt64 {
        var hash = fnv1a64(html)
        hash ^= 0x9e3779b97f4a7c15
        hash &*= 0x100000001b3
        hash ^= fnv1a64(text)
        return hash
    }

    static func priorMessagesHash(_ priors: [PriorThreadMessage], digests: [String: EmailDigest] = [:]) -> UInt64 {
        var hash: UInt64 = 0xcbf29ce484222325
        for prior in priors {
            hash ^= fnv1a64(prior.id)
            hash &*= 0x100000001b3
            hash ^= digests[prior.id]?.bodyHash ?? bodyHash(html: prior.htmlBody, text: prior.textBody)
            hash &*= 0x100000001b3
        }
        return hash
    }
}

enum ThreadLazyHydrationOrder {
    /// Returns collapsed email IDs ordered nearest-to-expanded first, breaking ties bottom-to-top
    /// (newest messages first), so rows closest to the user's current reading position hydrate first.
    static func orderedCollapsedIds(
        emailIds: [String],
        expandedIds: Set<String>
    ) -> [String] {
        let expandedIndices = emailIds.enumerated().compactMap { idx, id in
            expandedIds.contains(id) ? idx : nil
        }
        let collapsed = emailIds.enumerated().filter { !expandedIds.contains($0.element) }
        guard !collapsed.isEmpty else { return [] }
        if expandedIndices.isEmpty {
            return collapsed.reversed().map(\.element)
        }
        return collapsed
            .sorted { lhs, rhs in
                let lDist = expandedIndices.map { abs($0 - lhs.offset) }.min() ?? Int.max
                let rDist = expandedIndices.map { abs($0 - rhs.offset) }.min() ?? Int.max
                if lDist != rDist {
                    return lDist < rDist
                }
                return lhs.offset > rhs.offset
            }
            .map(\.element)
    }
}

// MARK: - Initial Expansion & Scroll Target

/// Pure logic deciding which messages are expanded when a thread first opens and which
/// message the thread view should jump to. Must be evaluated BEFORE the thread is auto-marked read.
struct ThreadInitialPresentation: Equatable {
    let expandedIds: Set<String>
    /// Message to scroll to on first paint (`nil` = natural top-of-thread position / existing behavior).
    let scrollTargetEmailId: String?

    /// Rules:
    /// - 2+ unread (non-draft) messages: expand all of them and jump to the earliest unread.
    /// - 1 unread message: expand it (existing behavior).
    /// - 0 unread: expand the last message.
    static func compute(
        emails: [(id: String, isUnread: Bool, isDraft: Bool)]
    ) -> ThreadInitialPresentation {
        guard !emails.isEmpty else {
            return ThreadInitialPresentation(expandedIds: [], scrollTargetEmailId: nil)
        }
        let unread = emails.filter { $0.isUnread && !$0.isDraft }
        if unread.count >= 2 {
            return ThreadInitialPresentation(
                expandedIds: Set(unread.map(\.id)),
                scrollTargetEmailId: unread.first?.id
            )
        }
        if let only = unread.first {
            return ThreadInitialPresentation(expandedIds: [only.id], scrollTargetEmailId: nil)
        }
        if let lastUnreadAny = emails.last(where: \.isUnread) {
            return ThreadInitialPresentation(expandedIds: [lastUnreadAny.id], scrollTargetEmailId: nil)
        }
        return ThreadInitialPresentation(expandedIds: [emails[emails.count - 1].id], scrollTargetEmailId: nil)
    }
}

/// The messages an open thread gained that are no newer than what it opened with: not new mail, but
/// parts of the conversation that weren't stored yet.
enum ThreadEarlierMessages {
    static func find(in emails: [EmailRecord], seenIds: Set<String>, openedNewestReceivedAt: Double) -> [EmailRecord] {
        emails.filter { !seenIds.contains($0.id) && $0.receivedAt <= openedNewestReceivedAt }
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

/// How remote images may be fetched.
enum ImageProxy: Sendable, Equatable {
    /// The user turned the proxy off: images load straight from their senders.
    case off
    case ready(ImageProxyRewriter)
    /// The proxy is on but can't be used (no key, or no Worker URL). Nothing loads unless the user
    /// asks to load a message's images directly.
    case unavailable

    /// The state alone, for cache keys: a page built for one must never be shown in another.
    enum Mode: Hashable, Sendable {
        case off, ready, unavailable
    }

    var mode: Mode {
        switch self {
        case .off: .off
        case .ready: .ready
        case .unavailable: .unavailable
        }
    }

    var rewriter: ImageProxyRewriter? {
        if case .ready(let rewriter) = self { return rewriter }
        return nil
    }

    /// Whether a message's remote images load, given the automatic setting and what the user tapped.
    /// "Load images" tapped while the proxy worked is not permission to load without it.
    func loads(automatically: Bool, asked: Bool, askedDirectly: Bool) -> Bool {
        self == .unavailable ? askedDirectly : automatically || asked || askedDirectly
    }

    var contentRuleListBuilder: ContentRuleListBuilder {
        switch self {
        case .off:
            ContentRuleListBuilder(proxyHost: nil, allowProxiedImages: false, allowDirectHTTPSImages: true)
        case .ready(let rewriter):
            ContentRuleListBuilder(proxyBaseURL: rewriter.proxyBaseURL)
        case .unavailable:
            ContentRuleListBuilder(proxyHost: nil, allowProxiedImages: false)
        }
    }
}

enum ThreadProxyFactory {
    private static let logger = Logger(subsystem: "com.davidsansome.fastermail", category: "ThreadProxyFactory")
    private static let deviceIdDefaultsKey = "fastermail.proxy.deviceId"

    @MainActor
    static func resolveDeviceId(environment: AppEnvironment) -> String {
        // The Worker derives the key from the id it issued, so that id must sign with it.
        if let pair = WorkerProxyKey.load(from: environment.keychain) {
            return pair.deviceId
        }
        if let issued = try? environment.keychain.string(forKey: PushKeychainKey.workerDeviceId), !issued.isEmpty {
            return issued
        }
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

    /// Reads the per-device image proxy key strictly from Keychain (``WorkerProxyKey``),
    /// with a `#if DEBUG`-only fallback to launch-argument / in-memory debug configuration.
    @MainActor
    static func readDeviceProxyKey(environment: AppEnvironment) -> (rawKey: String, isDebugFallback: Bool)? {
        // The Keychain can't be observed; this mirror is what redraws views when a key arrives.
        _ = environment.settings.deviceProxyKey
        if let pair = WorkerProxyKey.load(from: environment.keychain) {
            return (pair.deviceKey, false)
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
    static func imageProxy(environment: AppEnvironment) -> ImageProxy {
        let settings = environment.settings
        guard settings.imageProxyEnabled else { return .off }
        guard let baseURL = settings.workerBaseURL,
              let resolvedKey = readDeviceProxyKey(environment: environment) else {
            return .unavailable
        }

        let deviceId = resolveDeviceId(environment: environment)
        guard let keyData = resolveDeviceKeyData(
            rawKey: resolvedKey.rawKey,
            deviceId: deviceId,
            allowDebugMasterKeyDerivation: resolvedKey.isDebugFallback
        ) else {
            logger.error("Malformed image proxy device key (expected 32-byte base64url or 64-char hex); refusing to sign proxy requests.")
            return .unavailable
        }

        return .ready(ImageProxyRewriter(proxyBaseURL: baseURL, deviceId: deviceId, deviceKey: keyData))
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
