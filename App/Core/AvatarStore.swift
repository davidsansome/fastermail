import CryptoKit
import DesignSystem
import Foundation
import GRDB
import HTMLRendering
import ImageIO
import JMAPClient
import OSLog
import Storage
import UIKit
import UniformTypeIdentifiers

/// The message whose sender's picture is wanted.
struct AvatarRequest: Hashable, Sendable {
    let emailId: String
    let sender: EmailAddressValue

    var normalizedEmail: String {
        sender.email.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    /// Senders whose name claims to be someone else get no picture, as it would make them look genuine.
    var isSuspicious: Bool {
        let address = normalizedEmail
        guard address.contains("@") else { return true }
        let name = (sender.name ?? "").lowercased()
        if let match = name.firstMatch(of: /[^\s<>"'()\[\]]+@[^\s<>"'()\[\]]+\.[^\s<>"'()\[\]]+/) {
            return String(match.output) != address
        }
        let domain = address.split(separator: "@").last.map(String.init) ?? ""
        let isFastmail = ["fastmail.com", "fastmailteam.com", "fastmail.fm"].contains { domain == $0 || domain.hasSuffix(".\($0)") }
        return name.contains("fastmail") && !isFastmail
    }
}

/// A sender's picture, ready for a `UIImageView` or an `<img>`.
final class SenderPicture: Sendable {
    let image: UIImage
    let pngData: Data

    init?(pngData: Data) {
        guard let image = UIImage(data: pngData) else { return nil }
        self.image = image
        self.pngData = pngData
    }
}

/// Finds sender pictures the way Fastmail does: the brand's BIMI logo, then the contact's photo,
/// then Gravatar, then a logo for the sender's domain. Callers show initials when there is none.
///
/// Fastmail gets domain logos from its own server, which is meant only for its own apps. This uses the
/// icon of the domain's website instead, found by our worker.
@MainActor
final class AvatarStore {
    /// What a source says about a message. `unavailable` means it couldn't be asked, so try again later.
    enum Lookup: Equatable, Sendable {
        case found(key: String)
        case none
        case unavailable
    }

    struct Account {
        let id: String
        let client: JMAPClient
        let reader: any DatabaseReader
    }

    private static let logger = Logger(subsystem: "com.davidsansome.fastermail", category: "AvatarStore")
    private static let writes = DispatchQueue(label: "com.davidsansome.fastermail.sender-pictures", qos: .utility)
    private static let retryInterval: TimeInterval = 5 * 60
    nonisolated private static let lookupLifetime: TimeInterval = 7 * 24 * 60 * 60
    nonisolated private static let missingLifetime: TimeInterval = 24 * 60 * 60
    /// Smaller website icons would look blurred.
    private static let minSiteIconPixels = 32
    private static let maxBIMIBatch = 50
    private static let maxDownloadBytes = 5 * 1024 * 1024

    /// Whether to ask Gravatar and websites about senders with no logo or contact photo.
    var isLookupEnabled: () -> Bool = { true }
    /// Turns a Gravatar URL into one that goes through the image proxy.
    var proxiedURL: (URL) -> URL? = { $0 }

    /// The worker's address for the icon of a domain's website, or nil if there is no worker to ask.
    var siteIconURL: (String) -> URL? = { _ in nil }

    private let directory: URL
    private let urlSession: URLSession
    private var account: Account?
    private var contactPhotos: [String: String] = [:]
    private var contactObservation: AnyDatabaseCancellable?
    private var resolved: [AvatarRequest: Lookup] = [:]
    private var retryAfter: [AvatarRequest: Date] = [:]
    private var inFlight: [AvatarRequest: Task<SenderPicture?, Never>] = [:]
    private let pictures = NSCache<NSString, SenderPicture>()
    private var pendingBIMI: [String: [CheckedContinuation<BIMIHeader?, Never>]] = [:]
    private var bimiBatchTask: Task<Void, Never>?
    private let logoRenderer = SVGLogoRenderer()

    init(directory: URL = AvatarStore.defaultDirectory, urlSession: URLSession = .shared) {
        self.directory = directory
        self.urlSession = urlSession
        pictures.countLimit = 300
    }

    nonisolated static var defaultDirectory: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("SenderPictures", isDirectory: true)
    }

    func activate(_ account: Account) {
        self.account = account
        resetLookups()
        let accountId = account.id
        let observation = ValueObservation.tracking { db in
            try Row.fetchAll(
                db,
                sql: "SELECT normalizedEmail, photoBlobId FROM contacts_cache WHERE accountId = ? AND photoBlobId IS NOT NULL ORDER BY id",
                arguments: [accountId]
            ).reduce(into: [String: String]()) { photos, row in
                photos[row["normalizedEmail"]] = row["photoBlobId"]
            }
        }.removeDuplicates()
        // Immediate, so the first rows shown at launch already know about contact photos.
        contactObservation = observation.start(
            in: account.reader,
            scheduling: .immediate,
            onError: { _ in },
            onChange: { [weak self] photos in
                self?.contactPhotos = photos
                self?.resetLookups()
            }
        )
    }

    /// Forgets the account and every picture stored for it.
    func signOut() {
        account = nil
        contactObservation = nil
        contactPhotos = [:]
        removeStoredPictures()
    }

    /// Forgets every picture, and stops the requests still running from storing theirs.
    func removeStoredPictures() {
        inFlight.values.forEach { $0.cancel() }
        inFlight = [:]
        resetLookups()
        pictures.removeAllObjects()
        // After any write already on its way.
        Self.writes.sync { try? FileManager.default.removeItem(at: directory) }
    }

    /// Makes the next request for each sender look again, such as after a setting changed.
    func resetLookups() {
        resolved.removeAll()
        retryAfter.removeAll()
    }

    /// The picture if it's already in memory, for showing without a flash of initials.
    func cachedPicture(for request: AvatarRequest) -> SenderPicture? {
        guard case .found(let key) = resolved[request] else { return nil }
        return pictures.object(forKey: key as NSString)
    }

    func picture(for request: AvatarRequest) async -> SenderPicture? {
        if let cached = cachedPicture(for: request) { return cached }
        if resolved[request] == Lookup.none { return nil }
        if let date = retryAfter[request], date > Date() { return nil }
        if let task = inFlight[request] { return await task.value }

        let task = Task { await load(request) }
        inFlight[request] = task
        let picture = await task.value
        if inFlight[request] == task {
            inFlight[request] = nil
        }
        return picture
    }

    private func load(_ request: AvatarRequest) async -> SenderPicture? {
        guard let account, !request.isSuspicious else { return nil }
        if await Self.isJunk(emailId: request.emailId, account: account) { return nil }

        var lookup = await bimiLogo(for: request, account: account)
        var couldNotAsk = lookup == .unavailable
        if !lookup.isFound {
            lookup = await contactPhoto(for: request, account: account)
            couldNotAsk = couldNotAsk || lookup == .unavailable
        }
        if !lookup.isFound, isLookupEnabled() {
            lookup = await gravatar(for: request)
            couldNotAsk = couldNotAsk || lookup == .unavailable
            if !lookup.isFound {
                lookup = await siteIcon(for: request)
                couldNotAsk = couldNotAsk || lookup == .unavailable
            }
        }
        guard !Task.isCancelled, self.account?.id == account.id else { return nil }

        var picture: SenderPicture?
        if case .found(let key) = lookup {
            picture = await storedPicture(key: key)
        }
        if couldNotAsk || (lookup.isFound && picture == nil) {
            retryAfter[request] = Date().addingTimeInterval(Self.retryInterval)
        } else {
            if resolved.count > 5_000 { resolved.removeAll() }
            resolved[request] = lookup
        }
        return picture
    }

    private static func isJunk(emailId: String, account: Account) async -> Bool {
        let accountId = account.id
        return (try? await account.reader.read { db in
            try Bool.fetchOne(
                db,
                sql: """
                    SELECT EXISTS(
                        SELECT 1 FROM email_mailboxes em
                        JOIN mailboxes m ON m.accountId = em.accountId AND m.id = em.mailboxId
                        WHERE em.accountId = ? AND em.emailId = ? AND LOWER(m.role) = ?
                    )
                """,
                arguments: [accountId, emailId, StorageConstants.MailboxRole.junk]
            )
        }) ?? false
    }

    // MARK: - BIMI

    /// The parts of a message needed to show its BIMI logo.
    struct BIMIHeader: Sendable {
        let from: String?
        let indicator: String?
    }

    /// Brand logo the mail server put in the message's `BIMI-Indicator` header. The result belongs to
    /// this message only: another one claiming the same domain may not have passed authentication.
    private func bimiLogo(for request: AvatarRequest, account: Account) async -> Lookup {
        let indexKey = Self.key("bimi", request.emailId + "\n" + request.normalizedEmail)
        if let index = await readFile(indexKey) {
            guard let logoKey = String(data: index, encoding: .utf8), !logoKey.isEmpty else { return .none }
            if await storedPicture(key: logoKey) != nil { return .found(key: logoKey) }
        }
        guard let header = await bimiHeader(emailId: request.emailId) else { return .unavailable }
        guard header.from == request.normalizedEmail,
              let svg = header.indicator.flatMap(Self.decodeBIMIIndicator) else {
            await writeFile(indexKey, Data())
            return .none
        }
        let logoKey = Self.key("logo", svg)
        if await storedPicture(key: logoKey) == nil {
            guard let png = await logoRenderer.render(svg: svg) else { return .unavailable }
            await writeFile(logoKey, png)
        }
        await writeFile(indexKey, Data(logoKey.utf8))
        return .found(key: logoKey)
    }

    /// The header holds a folded base64 copy of the SVG logo.
    nonisolated static func decodeBIMIIndicator(_ raw: String) -> Data? {
        let base64 = raw.filter { !$0.isWhitespace }
        guard !base64.isEmpty, base64.utf8.count <= 512 * 1024,
              let data = Data(base64Encoded: base64),
              String(decoding: data, as: UTF8.self).contains("<svg") else { return nil }
        return data
    }

    /// Fetches the header, sharing one request between the messages that appear at about the same time.
    private func bimiHeader(emailId: String) async -> BIMIHeader? {
        await withCheckedContinuation { continuation in
            pendingBIMI[emailId, default: []].append(continuation)
            guard bimiBatchTask == nil else { return }
            bimiBatchTask = Task {
                try? await Task.sleep(for: .milliseconds(50))
                bimiBatchTask = nil
                await fetchPendingBIMI()
            }
        }
    }

    private func fetchPendingBIMI() async {
        let pending = pendingBIMI
        pendingBIMI = [:]
        let ids = Array(pending.keys)
        for start in stride(from: 0, to: ids.count, by: Self.maxBIMIBatch) {
            let batch = Array(ids[start..<min(start + Self.maxBIMIBatch, ids.count)])
            var headers: [String: BIMIHeader]?
            if let account {
                do {
                    let response = try await account.client.getEmails(
                        accountId: account.id,
                        ids: batch,
                        properties: ["id", "from", EmailProperty.headerBIMIIndicator]
                    )
                    headers = response.list.reduce(into: [:]) { headers, email in
                        headers[email.id] = BIMIHeader(
                            from: email.from?.first?.email.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
                            indicator: email.extraHeaders[EmailProperty.headerBIMIIndicator]?.stringValue
                        )
                    }
                } catch {
                    Self.logger.info("Couldn't fetch BIMI headers: \(error.localizedDescription, privacy: .public)")
                }
            }
            for id in batch {
                let header = headers.map { $0[id] ?? BIMIHeader(from: nil, indicator: nil) }
                pending[id]?.forEach { $0.resume(returning: header) }
            }
        }
    }

    // MARK: - Contacts, Gravatar and websites

    private func contactPhoto(for request: AvatarRequest, account: Account) async -> Lookup {
        guard let blobId = contactPhotos[request.normalizedEmail] else { return .none }
        let key = Self.key("contact", blobId)
        if let stored = await readFile(key) { return stored.isEmpty ? .none : .found(key: key) }
        do {
            let transfer = try await account.client.blobTransfer()
            let (data, _) = try await transfer.downloadData(accountId: account.id, blobId: blobId, type: "image/jpeg", name: "photo")
            return await store(data, key: key)
        } catch {
            Self.logger.info("Couldn't download a contact photo: \(error.localizedDescription, privacy: .public)")
            return .unavailable
        }
    }

    nonisolated static func gravatarURL(email: String) -> URL {
        URL(string: "https://gravatar.com/avatar/\(hash(Data(email.utf8)))?s=144&d=404")!
    }

    private func gravatar(for request: AvatarRequest) async -> Lookup {
        await download(
            key: Self.key("gravatar", request.normalizedEmail),
            from: proxiedURL(Self.gravatarURL(email: request.normalizedEmail))
        )
    }

    private func siteIcon(for request: AvatarRequest) async -> Lookup {
        guard let domain = request.normalizedEmail.split(separator: "@").last.map(String.init) else { return .none }
        return await download(key: Self.key("site", domain), from: siteIconURL(domain), minPixels: Self.minSiteIconPixels)
    }

    /// Fetches a picture unless a recent answer is stored. A 404 means there is none.
    private func download(key: String, from url: URL?, minPixels: Int = 1) async -> Lookup {
        if let stored = await readFile(key, maxAge: Self.lookupLifetime), !stored.isEmpty {
            return .found(key: key)
        }
        if let stored = await readFile(key, maxAge: Self.missingLifetime), stored.isEmpty {
            return .none
        }
        guard let url,
              let (data, response) = try? await urlSession.data(from: url),
              let status = (response as? HTTPURLResponse)?.statusCode else { return .unavailable }
        switch status {
        case 200:
            return await store(data, key: key, minPixels: minPixels)
        case 404:
            await writeFile(key, Data())
            return .none
        default:
            return .unavailable
        }
    }

    // MARK: - Files

    /// Saves a downloaded picture. An empty file records that there is nothing to show.
    private func store(_ data: Data, key: String, minPixels: Int = 1) async -> Lookup {
        guard data.count <= Self.maxDownloadBytes else { return .none }
        let background = ThemePalette.UIKit.senderPictureBackground
        let png = await Task.detached { Self.normalize(data, background: background, minPixels: minPixels) }.value
        await writeFile(key, png ?? Data())
        return png == nil ? .none : .found(key: key)
    }

    private func storedPicture(key: String) async -> SenderPicture? {
        if let cached = pictures.object(forKey: key as NSString) { return cached }
        guard let data = await readFile(key), let picture = SenderPicture(pngData: data) else { return nil }
        pictures.setObject(picture, forKey: key as NSString)
        return picture
    }

    private func readFile(_ key: String, maxAge: TimeInterval? = nil) async -> Data? {
        let url = directory.appendingPathComponent(key)
        return await Task.detached {
            if let maxAge {
                let modified = try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
                guard let modified, Date().timeIntervalSince(modified) < maxAge else { return nil }
            }
            return try? Data(contentsOf: url)
        }.value
    }

    private func writeFile(_ key: String, _ data: Data) async {
        // A request that was still running at sign-out must not bring the folder back.
        guard account != nil, !Task.isCancelled else { return }
        let directory = directory
        await withCheckedContinuation { continuation in
            Self.writes.async {
                try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                try? data.write(to: directory.appendingPathComponent(key), options: .atomic)
                continuation.resume()
            }
        }
    }

    nonisolated private static func key(_ source: String, _ value: String) -> String {
        key(source, Data(value.utf8))
    }

    nonisolated private static func key(_ source: String, _ value: Data) -> String {
        "\(source)-\(hash(value))"
    }

    nonisolated private static func hash(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    /// Decodes an untrusted picture into a small, opaque, square PNG. Returns nil if it can't be read or
    /// its shorter side is under `minPixels`. One with see-through corners is shrunk to fit inside the
    /// circle it's shown in.
    nonisolated static func normalize(_ data: Data, background: UIColor, minPixels: Int = 1) -> Data? {
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 512,
        ]
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              // An .ico file holds several sizes.
              let index = (0..<min(CGImageSourceGetCount(source), 20)).max(by: { pixelWidth(source, $0) < pixelWidth(source, $1) }),
              let image = CGImageSourceCreateThumbnailAtIndex(source, index, options as CFDictionary),
              min(image.width, image.height) >= minPixels else { return nil }
        let side = SVGLogoRenderer.pixelSize
        let hasClearCorner = isCornerClear(image)
        let scale = hasClearCorner
            ? side * 0.7 / CGFloat(max(image.width, image.height))
            : side / CGFloat(min(image.width, image.height))
        let size = CGSize(width: CGFloat(image.width) * scale, height: CGFloat(image.height) * scale)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        return UIGraphicsImageRenderer(size: CGSize(width: side, height: side), format: format).pngData { context in
            background.setFill()
            context.fill(CGRect(x: 0, y: 0, width: side, height: side))
            UIImage(cgImage: image).draw(in: CGRect(
                x: (side - size.width) / 2,
                y: (side - size.height) / 2,
                width: size.width,
                height: size.height
            ))
        }
    }

    nonisolated private static func pixelWidth(_ source: CGImageSource, _ index: Int) -> Int {
        let properties = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any]
        return properties?[kCGImagePropertyPixelWidth] as? Int ?? 0
    }

    nonisolated private static func isCornerClear(_ image: CGImage) -> Bool {
        var alpha: UInt8 = 255
        let context = CGContext(
            data: &alpha, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 1,
            space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.alphaOnly.rawValue
        )
        context?.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        return context != nil && alpha < 128
    }
}

private extension AvatarStore.Lookup {
    var isFound: Bool {
        if case .found = self { return true }
        return false
    }
}
