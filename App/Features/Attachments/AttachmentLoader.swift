import DesignSystem
import Foundation
import MIMEParser
import Observation
import Storage
import SyncEngine

/// Categorized in-app viewer route for an attachment.
///
/// Security invariant: `.html`/`.htm`/`.xhtml` and `.svg` files MUST NEVER be routed to
/// QuickLook (`QLPreviewController`). HTML attachments route through `HTMLRenderingPipeline`
/// inside a sandboxed JavaScript-disabled `WKWebView`, and SVG files display a safe blocked
/// metadata notice without WebKit SVG execution.
public enum AttachmentViewerKind: Equatable, Sendable {
    case pdf
    case office
    case eml
    case image
    case html
    case blockedSVG
    case genericQuickLook

    private static let svgExtensions: Set<String> = ["svg", "svgz"]
    private static let svgMIMETypes: Set<String> = ["image/svg+xml", "image/svg"]

    private static let htmlExtensions: Set<String> = ["html", "htm", "xhtml", "xht", "mhtml", "mht"]
    private static let htmlMIMETypes: Set<String> = [
        "text/html",
        "application/xhtml+xml",
        "multipart/related",
    ]

    private static let emlExtensions: Set<String> = ["eml"]
    private static let emlMIMETypes: Set<String> = ["message/rfc822", "message/global"]

    private static let pdfExtensions: Set<String> = ["pdf"]
    private static let pdfMIMETypes: Set<String> = ["application/pdf", "application/x-pdf"]

    private static let officeExtensions: Set<String> = [
        "doc", "docx", "docm", "dot", "dotx",
        "xls", "xlsx", "xlsm", "xlt", "xltx",
        "ppt", "pptx", "pptm",
        "rtf", "csv", "tsv",
        "pages", "numbers", "key",
    ]

    private static let imageExtensions: Set<String> = [
        "png", "jpg", "jpeg", "gif", "webp", "heic", "heif", "bmp", "tif", "tiff",
    ]

    /// Classifies an attachment using both filename extension and MIME type, applying security
    /// blocks for SVG and HTML regardless of whether the danger signal appears in the filename
    /// or the MIME header.
    public static func classify(
        filename: String,
        mimeType: String,
        hasParsedEmail: Bool
    ) -> AttachmentViewerKind {
        if hasParsedEmail {
            return .eml
        }

        let safeName = AttachmentChipView.sanitizedFilename(filename)
        let ext = (safeName as NSString).pathExtension.lowercased()
        let normalizedMIME = normalizeMIMEType(mimeType)

        // 1. Security Guard: NEVER allow SVG or HTML into QuickLook or raw image/WebKit SVG views.
        if svgExtensions.contains(ext) || svgMIMETypes.contains(normalizedMIME) {
            return .blockedSVG
        }
        if htmlExtensions.contains(ext) || htmlMIMETypes.contains(normalizedMIME) {
            return .html
        }

        // 2. Embedded RFC 5322 email (.eml / message/rfc822).
        if emlExtensions.contains(ext) || emlMIMETypes.contains(normalizedMIME) {
            return .eml
        }

        // 3. Extension-first routing for concrete file types (matches AttachmentFileKind security).
        if !ext.isEmpty {
            if pdfExtensions.contains(ext) {
                return .pdf
            }
            if officeExtensions.contains(ext) {
                return .office
            }
            if imageExtensions.contains(ext) {
                return .image
            }
            return .genericQuickLook
        }

        // 4. MIME-type fallback only when filename has no extension.
        if pdfMIMETypes.contains(normalizedMIME) {
            return .pdf
        }
        if isOfficeMIMEType(normalizedMIME) {
            return .office
        }
        if normalizedMIME.hasPrefix("image/") {
            return .image
        }

        return .genericQuickLook
    }

    /// Defense-in-depth guard checked directly by `QuickLookAttachmentView` before instantiating
    /// `QLPreviewController`.
    public static func isBlockedFromQuickLook(url: URL, mimeType: String) -> Bool {
        let ext = url.pathExtension.lowercased()
        let normalizedMIME = normalizeMIMEType(mimeType)
        return svgExtensions.contains(ext)
            || svgMIMETypes.contains(normalizedMIME)
            || htmlExtensions.contains(ext)
            || htmlMIMETypes.contains(normalizedMIME)
            || emlExtensions.contains(ext)
            || emlMIMETypes.contains(normalizedMIME)
    }

    private static func normalizeMIMEType(_ raw: String) -> String {
        raw
            .split(separator: ";")
            .first?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased() ?? ""
    }

    private static func isOfficeMIMEType(_ mime: String) -> Bool {
        mime == "application/msword"
            || mime.contains("wordprocessingml")
            || mime == "application/vnd.ms-excel"
            || mime.contains("spreadsheetml")
            || mime == "application/vnd.ms-powerpoint"
            || mime.contains("presentationml")
            || mime == "application/rtf"
            || mime == "text/rtf"
            || mime == "text/csv"
    }
}

/// Resolved attachment content ready for presentation in its format-specific viewer.
public struct ResolvedAttachment: Sendable {
    public let localURL: URL?
    public let parsedEmail: ParsedEmail?
    public let kind: AttachmentViewerKind
}

/// Thread-safe RAII token guaranteeing an `AttachmentDiskCache` pin is released exactly once
/// even if a SwiftUI view is torn down without firing `onDisappear`.
private final class CachePinToken: @unchecked Sendable {
    private let lock = NSLock()
    private var cache: AttachmentDiskCache?
    private var blobId: String?

    init(cache: AttachmentDiskCache, blobId: String) {
        self.cache = cache
        self.blobId = blobId
    }

    func release() {
        let target: (AttachmentDiskCache, String)?
        lock.lock()
        if let cache, let blobId {
            target = (cache, blobId)
            self.cache = nil
            self.blobId = nil
        } else {
            target = nil
        }
        lock.unlock()

        if let (cache, blobId) = target {
            cache.unpin(blobId: blobId)
        }
    }

    deinit {
        release()
    }
}

/// Manages on-demand downloading, offline `.eml` parsing, and open-file LRU cache pinning for
/// `AttachmentViewerSheet`.
@Observable
@MainActor
public final class AttachmentLoader {
    public enum State: Sendable {
        case idle
        case loading(statusMessage: String)
        case ready(ResolvedAttachment)
        case failed(message: String, isOffline: Bool)
    }

    public private(set) var state: State = .idle

    private var pinToken: CachePinToken?
    private var activeLoadID: UUID?

    public init() {}

    /// Resolves `attachment` from an already-parsed email, local file URL, `AttachmentDiskCache`,
    /// or on-demand JMAP download via `SyncEngine.downloadAttachment(...)`, while pinning the blob
    /// in `AttachmentDiskCache` so background LRU eviction can never delete an open file.
    public func load(attachment: AttachmentPresentation, environment: AppEnvironment) async {
        let loadID = UUID()
        activeLoadID = loadID

        let kind = AttachmentViewerKind.classify(
            filename: attachment.filename,
            mimeType: attachment.mimeType,
            hasParsedEmail: attachment.parsedEmail != nil
        )

        let cache = environment.attachmentCache

        // Fast path 1: Already-parsed recursive `.eml` passed directly.
        if let parsedEmail = attachment.parsedEmail {
            if !attachment.blobId.isEmpty, cache.contains(blobId: attachment.blobId) {
                pinExistingBlobIfApplicable(blobId: attachment.blobId, cache: cache)
            }
            state = .ready(
                ResolvedAttachment(
                    localURL: attachment.localURL,
                    parsedEmail: parsedEmail,
                    kind: .eml
                )
            )
            return
        }

        // Fast path 2: Atomic cache lookup + LRU pin (zero TOCTOU race with concurrent eviction,
        // even when the caller pre-resolved a cached `localURL`).
        if !attachment.blobId.isEmpty, let cachedURL = cache.pinnedURL(forBlobId: attachment.blobId) {
            // `pinnedURL(forBlobId:)` already incremented the pin count atomically.
            replacePinToken(with: CachePinToken(cache: cache, blobId: attachment.blobId))
            await finishResolving(localURL: cachedURL, kind: kind, loadID: loadID)
            return
        }

        // Fast path 3: Non-cached local URL already provided (e.g., temp file extracted from an `.eml`).
        if let providedURL = attachment.localURL,
           FileManager.default.fileExists(atPath: providedURL.path) {
            await finishResolving(localURL: providedURL, kind: kind, loadID: loadID)
            return
        }

        // Cache miss for blocked SVG: we can still display the safe blocked metadata notice offline.
        if kind == .blockedSVG && (environment.isOffline || environment.syncEngine == nil) {
            state = .ready(ResolvedAttachment(localURL: nil, parsedEmail: nil, kind: .blockedSVG))
            return
        }

        // Cache miss: verify connectivity before attempting network download.
        if environment.isOffline {
            state = .failed(
                message: "This attachment isn’t cached on your device yet. Reconnect to download “\(AttachmentChipView.sanitizedFilename(attachment.filename))”.",
                isOffline: true
            )
            return
        }

        guard let syncEngine = environment.syncEngine else {
            state = .failed(
                message: "Unable to download attachment because no mail account is active.",
                isOffline: false
            )
            return
        }

        state = .loading(statusMessage: "Downloading \(AttachmentChipView.sanitizedFilename(attachment.filename))…")

        // Pin BEFORE storing the downloaded file so background eviction cannot race the moment
        // `downloadAttachment` commits the blob into `AttachmentDiskCache`.
        if !attachment.blobId.isEmpty {
            cache.pin(blobId: attachment.blobId)
            replacePinToken(with: CachePinToken(cache: cache, blobId: attachment.blobId))
        }

        do {
            let localURL = try await syncEngine.downloadAttachment(
                blobId: attachment.blobId,
                filename: attachment.filename,
                contentType: attachment.mimeType
            )
            guard activeLoadID == loadID, !Task.isCancelled else {
                releasePin()
                return
            }
            await finishResolving(localURL: localURL, kind: kind, loadID: loadID)
        } catch is CancellationError {
            releasePin()
        } catch {
            releasePin()
            guard activeLoadID == loadID else { return }
            let offlineError = environment.isOffline || Self.isNetworkOfflineError(error)
            let message = offlineError
                ? "Couldn’t download this attachment while offline. Check your connection and try again."
                : "Couldn’t download attachment: \(error.localizedDescription)"
            state = .failed(message: message, isOffline: offlineError)
        }
    }

    /// Releases the active `AttachmentDiskCache` pin (idempotent; call from `.onDisappear`).
    public func releasePin() {
        pinToken?.release()
        pinToken = nil
    }

    // MARK: - Private Helpers

    private func pinExistingBlobIfApplicable(blobId: String, cache: AttachmentDiskCache) {
        guard !blobId.isEmpty else { return }
        if pinToken != nil { return }
        cache.pin(blobId: blobId)
        pinToken = CachePinToken(cache: cache, blobId: blobId)
    }

    private func replacePinToken(with newToken: CachePinToken) {
        pinToken?.release()
        pinToken = newToken
    }

    private func finishResolving(localURL: URL, kind: AttachmentViewerKind, loadID: UUID) async {
        guard kind == .eml else {
            state = .ready(ResolvedAttachment(localURL: localURL, parsedEmail: nil, kind: kind))
            return
        }

        state = .loading(statusMessage: "Opening attached email…")
        do {
            let parsed = try await Self.parseEMLOffMainThread(at: localURL)
            guard activeLoadID == loadID, !Task.isCancelled else { return }
            state = .ready(ResolvedAttachment(localURL: localURL, parsedEmail: parsed, kind: .eml))
        } catch is CancellationError {
            return
        } catch {
            guard activeLoadID == loadID else { return }
            state = .failed(
                message: "Couldn’t parse attached email (.eml): \(error.localizedDescription)",
                isOffline: false
            )
        }
    }

    private nonisolated static func parseEMLOffMainThread(at url: URL) async throws -> ParsedEmail {
        try await Task.detached(priority: .userInitiated) {
            let data = try Data(contentsOf: url, options: [.mappedIfSafe])
            let parser = MIMEParser()
            return try parser.parse(data)
        }.value
    }

    private static func isNetworkOfflineError(_ error: Error) -> Bool {
        let nsError = error as NSError
        if nsError.domain == NSURLErrorDomain {
            switch nsError.code {
            case NSURLErrorNotConnectedToInternet,
                 NSURLErrorNetworkConnectionLost,
                 NSURLErrorCannotFindHost,
                 NSURLErrorCannotConnectToHost,
                 NSURLErrorDNSLookupFailed,
                 NSURLErrorDataNotAllowed,
                 NSURLErrorInternationalRoamingOff:
                return true
            default:
                return false
            }
        }
        return false
    }
}

/// Manages a short-lived temporary directory for binary attachments extracted from `.eml` files
/// so QuickLook, PDFKit, and `ImageAttachmentView` can read them with proper extensions offline
/// and clean them up cleanly when the `.eml` popup closes.
internal final class ScopedTempAttachmentStore: @unchecked Sendable {
    private let lock = NSLock()
    private let directoryURL: URL
    private var isCleanedUp = false

    init() {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("FastermailEMLAttachments", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        self.directoryURL = base
    }

    func write(data: Data, filename: String, mimeType: String, index: Int) throws -> URL {
        let fm = FileManager.default
        let safeBase = AttachmentDiskCache.sanitizeFilename(filename)
        let finalFilename = Self.ensureExtension(for: safeBase, mimeType: mimeType)
        let slotDir = directoryURL.appendingPathComponent("part-\(index)", isDirectory: true)
        let fileURL = slotDir.appendingPathComponent(finalFilename, isDirectory: false)

        lock.lock()
        defer { lock.unlock() }
        try fm.createDirectory(at: slotDir, withIntermediateDirectories: true, attributes: nil)
        try data.write(to: fileURL, options: [.atomic])
        return fileURL
    }

    func cleanup() {
        lock.lock()
        guard !isCleanedUp else {
            lock.unlock()
            return
        }
        isCleanedUp = true
        lock.unlock()
        try? FileManager.default.removeItem(at: directoryURL)
    }

    deinit {
        cleanup()
    }

    private static func ensureExtension(for filename: String, mimeType: String) -> String {
        let ext = (filename as NSString).pathExtension
        guard ext.isEmpty else { return filename }

        let normalized = mimeType
            .split(separator: ";")
            .first?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased() ?? ""

        let fallbackExt: String? = switch normalized {
        case "application/pdf": "pdf"
        case "application/msword": "doc"
        case "application/vnd.openxmlformats-officedocument.wordprocessingml.document": "docx"
        case "application/vnd.ms-excel": "xls"
        case "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet": "xlsx"
        case "message/rfc822": "eml"
        case "image/png": "png"
        case "image/jpeg": "jpg"
        case "image/gif": "gif"
        case "image/webp": "webp"
        case "image/heic": "heic"
        case "text/plain": "txt"
        case "text/html": "html"
        default: nil
        }

        if let fallbackExt {
            return "\(filename).\(fallbackExt)"
        }
        return filename
    }
}
