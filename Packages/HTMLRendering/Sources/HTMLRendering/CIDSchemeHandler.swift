import Foundation
#if canImport(WebKit)
import WebKit
#endif

/// Inline attachment payload served for a `fastermail-cid://<cid>` request.
public struct CIDBlob: Sendable, Equatable {
    public let data: Data
    public let mimeType: String

    public init(data: Data, mimeType: String) {
        self.data = data
        self.mimeType = mimeType
    }
}

/// Async source of inline `cid:` attachment bytes (in-memory, disk cache, or JMAP blob store).
public protocol CIDBlobProvider: Sendable {
    func blob(forContentID contentID: String) async throws -> CIDBlob?
}

/// Thread-safe in-memory ``CIDBlobProvider`` supporting exact and case-insensitive CID lookup.
public actor InMemoryCIDBlobProvider: CIDBlobProvider {
    private var exactStore: [String: CIDBlob] = [:]
    private var lowercasedStore: [String: CIDBlob] = [:]

    public init(_ initial: [String: CIDBlob] = [:]) {
        for (cid, blob) in initial {
            let normalized = CIDURLUtility.normalizeContentID(cid)
            exactStore[normalized] = blob
            lowercasedStore[normalized.lowercased()] = blob
        }
    }

    public func register(contentID: String, data: Data, mimeType: String) {
        let normalized = CIDURLUtility.normalizeContentID(contentID)
        let blob = CIDBlob(data: data, mimeType: mimeType)
        exactStore[normalized] = blob
        lowercasedStore[normalized.lowercased()] = blob
    }

    public func remove(contentID: String) {
        let normalized = CIDURLUtility.normalizeContentID(contentID)
        exactStore.removeValue(forKey: normalized)
        lowercasedStore.removeValue(forKey: normalized.lowercased())
    }

    public func clear() {
        exactStore.removeAll()
        lowercasedStore.removeAll()
    }

    public func blob(forContentID contentID: String) async throws -> CIDBlob? {
        let normalized = CIDURLUtility.normalizeContentID(contentID)
        if let hit = exactStore[normalized] {
            return hit
        }
        return lowercasedStore[normalized.lowercased()]
    }
}

/// Disk-backed ``CIDBlobProvider`` mapping Content-IDs to local file URLs (e.g. from `AttachmentDiskCache`).
public struct DiskCIDBlobProvider: CIDBlobProvider, Sendable {
    public struct Entry: Sendable, Equatable {
        public let fileURL: URL
        public let mimeType: String

        public init(fileURL: URL, mimeType: String) {
            self.fileURL = fileURL
            self.mimeType = mimeType
        }
    }

    private let exactEntries: [String: Entry]
    private let lowercasedEntries: [String: Entry]
    private let maxBytes: Int

    public init(entries: [String: Entry], maxBytes: Int = 25 * 1024 * 1024) {
        var exact: [String: Entry] = [:]
        var lower: [String: Entry] = [:]
        for (cid, entry) in entries {
            let normalized = CIDURLUtility.normalizeContentID(cid)
            exact[normalized] = entry
            lower[normalized.lowercased()] = entry
        }
        self.exactEntries = exact
        self.lowercasedEntries = lower
        self.maxBytes = maxBytes
    }

    public func blob(forContentID contentID: String) async throws -> CIDBlob? {
        let normalized = CIDURLUtility.normalizeContentID(contentID)
        guard let entry = exactEntries[normalized] ?? lowercasedEntries[normalized.lowercased()] else {
            return nil
        }
        let attrs = try FileManager.default.attributesOfItem(atPath: entry.fileURL.path)
        if let fileSize = attrs[.size] as? NSNumber, fileSize.intValue > maxBytes {
            throw CIDSchemeError.blobTooLarge(size: fileSize.intValue, limit: maxBytes)
        }
        let data = try Data(contentsOf: entry.fileURL, options: [.mappedIfSafe])
        if data.count > maxBytes {
            throw CIDSchemeError.blobTooLarge(size: data.count, limit: maxBytes)
        }
        return CIDBlob(data: data, mimeType: entry.mimeType)
    }
}

/// Closure-backed ``CIDBlobProvider`` for integrating custom or composite storage layers.
public struct ClosureCIDBlobProvider: CIDBlobProvider, Sendable {
    private let loader: @Sendable (String) async throws -> CIDBlob?

    public init(_ loader: @escaping @Sendable (String) async throws -> CIDBlob?) {
        self.loader = loader
    }

    public func blob(forContentID contentID: String) async throws -> CIDBlob? {
        try await loader(CIDURLUtility.normalizeContentID(contentID))
    }
}

public enum CIDSchemeError: Error, Sendable, Equatable {
    case invalidURL
    case notFound(contentID: String)
    case blobTooLarge(size: Int, limit: Int)
}

/// Pure Foundation helpers for `fastermail-cid://` URL construction, extraction, and HTML rewriting.
public enum CIDURLUtility: Sendable {
    public static let scheme = "fastermail-cid"

    private static let allowedCIDCharacters: CharacterSet = {
        var set = CharacterSet.urlHostAllowed
        set.remove(charactersIn: "/?#%")
        return set
    }()

    /// Strips surrounding angle brackets (`<...>`) and whitespace from an RFC 2392 Content-ID.
    public static func normalizeContentID(_ raw: String) -> String {
        var cid = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if cid.hasPrefix("<") && cid.hasSuffix(">") && cid.count >= 2 {
            cid = String(cid.dropFirst().dropLast())
        }
        return cid.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Constructs `fastermail-cid://<cid>` for a given Content-ID.
    public static func url(forContentID rawCID: String) -> URL? {
        let normalized = normalizeContentID(rawCID)
        guard !normalized.isEmpty else { return nil }
        let encoded = normalized.addingPercentEncoding(withAllowedCharacters: allowedCIDCharacters) ?? normalized
        return URL(string: "\(scheme)://\(encoded)")
    }

    /// Extracts the normalized Content-ID from a `fastermail-cid://<cid>` URL.
    ///
    /// Reads directly from `url.absoluteString` rather than `url.host` so CIDs containing `@`
    /// (such as `image001@mail.example.com`) are preserved intact without being split into `user`/`host`.
    public static func contentID(from url: URL) -> String? {
        guard url.scheme?.lowercased() == scheme else { return nil }
        let raw = url.absoluteString
        let prefix = "\(scheme)://"
        guard raw.lowercased().hasPrefix(prefix) else { return nil }
        var remainder = String(raw.dropFirst(prefix.count))
        if let queryIdx = remainder.firstIndex(of: "?") {
            remainder = String(remainder[..<queryIdx])
        }
        if let fragIdx = remainder.firstIndex(of: "#") {
            remainder = String(remainder[..<fragIdx])
        }
        // WebKit sometimes appends a trailing '/' after host-like authority strings.
        while remainder.hasSuffix("/") {
            remainder.removeLast()
        }
        let decoded = remainder.removingPercentEncoding ?? remainder
        let normalized = normalizeContentID(decoded)
        return normalized.isEmpty ? nil : normalized
    }

    /// Rewrites `cid:<content-id>` references in HTML (`src`, `srcset`, `background`, `poster`,
    /// and CSS `url(cid:...)`) to `fastermail-cid://<content-id>`.
    public static func rewriteCIDReferences(in html: String) -> String {
        let tokens = HTMLTokenizer.tokenize(html)
        var rewritten: [HTMLToken] = []
        rewritten.reserveCapacity(tokens.count)

        for token in tokens {
            guard let element = token.element else {
                rewritten.append(token)
                continue
            }
            let newAttrs = element.attributes.map { rewriteAttribute($0) }
            if case .rawTextElement("style", _, let content) = token {
                rewritten.append(.rawTextElement(name: "style", attributes: newAttrs, content: rewriteCSSCIDURLs(content)))
            } else {
                rewritten.append(token.withAttributes(newAttrs))
            }
        }

        return HTMLTokenizer.serialize(rewritten)
    }

    private static func rewriteAttribute(_ attr: HTMLAttribute) -> HTMLAttribute {
        guard let value = attr.value else { return attr }
        switch attr.name {
        case "src", "background", "poster":
            if let rewritten = rewriteSingleCIDString(value) {
                return HTMLAttribute(name: attr.name, value: rewritten)
            }
            return attr
        case "srcset":
            let candidates = HTMLSanitizer.parseSrcset(value)
            let mapped = candidates.map { candidate -> String in
                let urlStr = rewriteSingleCIDString(candidate.url) ?? candidate.url
                if let desc = candidate.descriptor, !desc.isEmpty {
                    return "\(urlStr) \(desc)"
                }
                return urlStr
            }
            return HTMLAttribute(name: "srcset", value: mapped.joined(separator: ", "))
        case "style":
            return HTMLAttribute(name: "style", value: rewriteCSSCIDURLs(value))
        default:
            return attr
        }
    }

    private static func rewriteSingleCIDString(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.lowercased().hasPrefix("cid:") else { return nil }
        let rawCID = String(trimmed.dropFirst(4))
        let decoded = rawCID.removingPercentEncoding ?? rawCID
        return url(forContentID: decoded)?.absoluteString
    }

    private static func rewriteCSSCIDURLs(_ css: String) -> String {
        // This runs for every style attribute.
        guard css.containsBytes("cid:", ignoringASCIICase: true) || css.utf8.contains(UInt8(ascii: "\\")) else { return css }
        let tokens = CSSTokenizer.tokenize(css)
        let bytes = Array(css.utf8)
        var out: [UInt8] = []
        var copied = 0
        var i = 0
        while i < tokens.count {
            var address = ""
            var next = i + 1
            if tokens[i].kind == .url {
                address = tokens[i].value
            } else if tokens[i].kind == .function && tokens[i].name == "url" {
                // Only a `url()` holding one string and nothing else.
                next = tokens.end(ofBlockAt: i)
                let arguments = tokens[(i + 1)..<next].filter { $0.kind != .whitespace }
                if arguments.count == 2 && arguments[0].kind == .string && arguments[1].kind == .delim(")") {
                    address = arguments[0].value
                }
            }
            if let rewritten = rewriteSingleCIDString(address) {
                out.append(contentsOf: bytes[copied..<tokens[i].range.lowerBound])
                out.append(contentsOf: "url(\"\(rewritten)\")".utf8)
                copied = tokens[next - 1].range.upperBound
            }
            i = next
        }
        guard copied > 0 else { return css }
        out.append(contentsOf: bytes[copied...])
        return String(decoding: out, as: UTF8.self)
    }
}

#if canImport(WebKit)
/// `WKURLSchemeHandler` serving `fastermail-cid://<cid>` inline email attachments
/// from an async ``CIDBlobProvider``.
///
/// Safe for reuse inside ``WebViewPool``: swap the active message's blob provider via
/// ``setProvider(_:)`` and cancel any in-flight tasks cleanly on recycle or stop.
@MainActor
public final class CIDSchemeHandler: NSObject, WKURLSchemeHandler {
    public static let scheme = CIDURLUtility.scheme

    private struct ActiveSchemeTask {
        let loadTask: Task<Void, Never>
        let taskBox: MainActorTaskBox
    }

    private var provider: (any CIDBlobProvider)?
    private var activeTasks: [ObjectIdentifier: ActiveSchemeTask] = [:]

    /// Number of in-flight `WKURLSchemeTask`s currently tracked by this handler (exposed for testing).
    internal var activeTaskCount: Int { activeTasks.count }

    /// MIME types disallowed from being served inline as executable/scriptable documents.
    private nonisolated static let blockedInlineMIMETypes: Set<String> = [
        "text/html",
        "application/xhtml+xml",
        "image/svg+xml",
        "text/javascript",
        "application/javascript",
    ]

    public init(provider: (any CIDBlobProvider)? = nil) {
        self.provider = provider
        super.init()
    }

    /// Updates the blob provider backing this handler (e.g. when a pooled `WKWebView` switches messages).
    /// No-ops without cancelling in-flight loads when the provider reference identity is unchanged (`===`).
    public func setProvider(_ provider: (any CIDBlobProvider)?) {
        if self.provider == nil && provider == nil {
            return
        }
        if let existing = self.provider, let incoming = provider,
           type(of: existing) is AnyClass,
           type(of: incoming) is AnyClass,
           (existing as AnyObject) === (incoming as AnyObject) {
            // Same reference-type provider (e.g. actor / class); preserve in-flight CID loads.
            return
        }
        cancelAllTasks()
        self.provider = provider
    }

    /// Cancels all in-flight scheme tasks and fails each active `WKURLSchemeTask` cleanly
    /// so WebKit never leaves cancelled inline-image requests hanging open.
    public func cancelAllTasks() {
        let pending = activeTasks
        activeTasks.removeAll()
        let cancelError = CancellationError()
        for entry in pending.values {
            entry.loadTask.cancel()
            entry.taskBox.task.didFailWithError(cancelError)
        }
    }

    public func webView(_ webView: WKWebView, start urlSchemeTask: any WKURLSchemeTask) {
        let taskKey = ObjectIdentifier(urlSchemeTask)
        guard let url = urlSchemeTask.request.url,
              let cid = CIDURLUtility.contentID(from: url) else {
            urlSchemeTask.didFailWithError(CIDSchemeError.invalidURL)
            return
        }

        guard let provider else {
            urlSchemeTask.didFailWithError(CIDSchemeError.notFound(contentID: cid))
            return
        }

        // Capture a non-Sendable reference safely on @MainActor; all callbacks execute on @MainActor.
        let taskBox = MainActorTaskBox(task: urlSchemeTask)
        let loadTask = Task { @MainActor [weak self] in
            do {
                let maybeBlob = try await provider.blob(forContentID: cid)
                guard !Task.isCancelled, self?.activeTasks.removeValue(forKey: taskKey) != nil else {
                    return
                }
                guard let blob = maybeBlob else {
                    taskBox.task.didFailWithError(CIDSchemeError.notFound(contentID: cid))
                    return
                }

                let safeMIME = Self.sanitizedMIMEType(blob.mimeType)
                let response = URLResponse(
                    url: url,
                    mimeType: safeMIME,
                    expectedContentLength: blob.data.count,
                    textEncodingName: nil
                )
                taskBox.task.didReceive(response)
                taskBox.task.didReceive(blob.data)
                taskBox.task.didFinish()
            } catch {
                guard !Task.isCancelled, self?.activeTasks.removeValue(forKey: taskKey) != nil else {
                    return
                }
                taskBox.task.didFailWithError(error)
            }
        }
        activeTasks[taskKey] = ActiveSchemeTask(loadTask: loadTask, taskBox: taskBox)
    }

    public func webView(_ webView: WKWebView, stop urlSchemeTask: any WKURLSchemeTask) {
        let taskKey = ObjectIdentifier(urlSchemeTask)
        if let entry = activeTasks.removeValue(forKey: taskKey) {
            entry.loadTask.cancel()
        }
    }

    internal nonisolated static func sanitizedMIMEType(_ raw: String) -> String {
        // By code points, or `text/html;` and a combining mark would pass as some other type.
        let lower = raw.unicodeScalars.split(separator: ";").first
            .map { String($0) }?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased() ?? "application/octet-stream"
        if blockedInlineMIMETypes.contains(lower) || lower.isEmpty {
            return "application/octet-stream"
        }
        return lower
    }
}

@MainActor
private final class MainActorTaskBox {
    let task: any WKURLSchemeTask
    init(task: any WKURLSchemeTask) {
        self.task = task
    }
}
#endif
