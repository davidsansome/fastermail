import Foundation
import Synchronization
import GRDB
import JMAPClient
import Storage
import Testing
import UIKit
@testable import Fastermail

/// Answers every request in this suite from a closure.
private final class AvatarTestURLProtocol: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var handler: (@Sendable (URLRequest) -> (Int, Data))?
    nonisolated(unsafe) static var requests: [URL] = []
    private static let lock = NSLock()

    static var session: URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [AvatarTestURLProtocol.self]
        return URLSession(configuration: config)
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        let url = request.url!
        let (status, data) = Self.lock.withLock {
            Self.requests.append(url)
            return Self.handler?(request) ?? (500, Data())
        }
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }
}

@Suite("Avatar Store Tests", .serialized)
@MainActor
struct AvatarStoreTests {
    private static let red = UIColor(red: 1, green: 0, blue: 0, alpha: 1)
    private static let blue = UIColor(red: 0, green: 0, blue: 1, alpha: 1)

    private static func png(_ color: UIColor, size: CGSize = CGSize(width: 40, height: 40)) -> Data {
        UIGraphicsImageRenderer(size: size).pngData { context in
            color.setFill()
            context.fill(CGRect(origin: .zero, size: size))
        }
    }

    /// Red, green and blue in the middle of the picture, 0–255.
    private static func centre(of data: Data) throws -> [Int] {
        let image = try #require(UIImage(data: data)?.cgImage)
        var pixel = [UInt8](repeating: 0, count: 4)
        let context = try #require(CGContext(
            data: &pixel, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.draw(image, in: CGRect(
            x: -image.width / 2, y: -image.height / 2, width: image.width, height: image.height
        ))
        return pixel.prefix(3).map(Int.init)
    }

    private static func isMostly(_ channel: Int, _ pixel: [Int]) -> Bool {
        pixel.enumerated().allSatisfy { $0.offset == channel ? $0.element > 180 : $0.element < 80 }
    }

    private static let svg = Data("""
    <svg xmlns="http://www.w3.org/2000/svg" version="1.2" baseProfile="tiny-ps" viewBox="0 0 100 100">
    <title>Brand</title><rect width="100" height="100" fill="#00f"/></svg>
    """.utf8)

    private func makeStore(
        contactPhoto: String? = nil,
        bimiFrom: String = "news@brand.example",
        bimi: String? = nil,
        gravatarStatus: Int = 404,
        siteIcon: Data? = nil,
        inJunk: Bool = false
    ) async throws -> (AvatarStore, URL) {
        let database = try AppGroupDatabase.openInMemory()
        try await database.writer.write { db in
            try AccountRecord(accountId: "acc", displayName: "Test", email: "t@example.com").insert(db)
            try MailboxRecord(accountId: "acc", id: "junk", name: "Spam", role: "junk").insert(db)
            try MailboxRecord(accountId: "acc", id: "inbox", name: "Inbox", role: "inbox").insert(db)
            try EmailRecord(
                accountId: "acc", id: "e1", threadId: "t1", receivedAt: 1_750_000_000, subject: "Hi",
                keywordsJson: "{}", mailboxIdsJson: inJunk ? #"{"junk":true}"# : #"{"inbox":true}"#
            ).upsert(in: db)
            if let contactPhoto {
                try ContactCacheRecord(
                    accountId: "acc", id: "c1", displayName: "News", email: "News@brand.example", photoBlobId: contactPhoto
                ).insert(db)
            }
        }
        var email: [String: Any] = ["id": "e1", "from": [["email": bimiFrom]]]
        email[EmailProperty.headerBIMIIndicator] = bimi ?? NSNull()
        let jmap = try JSONSerialization.data(withJSONObject: [
            "sessionState": "s",
            "methodResponses": [["Email/get", ["accountId": "acc", "state": "1", "list": [email], "notFound": []], "0"]],
        ] as [String: Any])
        let session = try JSONSerialization.data(withJSONObject: [
            "capabilities": ["urn:ietf:params:jmap:core": [String: Int](), "urn:ietf:params:jmap:mail": [String: Int]()],
            "accounts": ["acc": ["name": "t", "isPersonal": true, "isReadOnly": false, "accountCapabilities": ["urn:ietf:params:jmap:mail": [String: Int]()]]],
            "primaryAccounts": ["urn:ietf:params:jmap:mail": "acc"],
            "username": "t",
            "apiUrl": "https://jmap.test/api",
            "downloadUrl": "https://jmap.test/download/{accountId}/{blobId}/{name}?type={type}",
            "uploadUrl": "https://jmap.test/upload/{accountId}",
            "eventSourceUrl": "https://jmap.test/events",
            "state": "s",
        ] as [String: Any])
        let red = Self.png(Self.red)
        AvatarTestURLProtocol.requests = []
        AvatarTestURLProtocol.handler = { request in
            let url = request.url!
            switch (url.host, url.path) {
            case ("gravatar.com", _): return (gravatarStatus, red)
            case ("worker.test", _): return siteIcon.map { (200, $0) } ?? (404, Data())
            case (_, "/api"):
                // Use the call id the client sent.
                let body = request.httpBodyStream.map(Self.read) ?? request.httpBody ?? Data()
                let calls = (try? JSONSerialization.jsonObject(with: body) as? [String: Any])?["methodCalls"] as? [[Any]]
                let id = calls?.first?.last as? String ?? "0"
                let text = String(decoding: jmap, as: UTF8.self).replacingOccurrences(of: #""0"]"#, with: "\"\(id)\"]")
                return (200, Data(text.utf8))
            case (_, let path) where path.hasPrefix("/download"): return (200, red)
            default: return (200, session)
            }
        }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("avatars-\(UUID().uuidString)")
        let store = AvatarStore(directory: directory, urlSession: AvatarTestURLProtocol.session)
        let client = JMAPClient(
            configuration: JMAPClientConfiguration(sessionURL: URL(string: "https://jmap.test/session")!),
            authProvider: BearerTokenAuthProvider(token: "test"),
            urlSession: AvatarTestURLProtocol.session
        )
        store.activate(.init(id: "acc", client: client, reader: database.reader))
        return (store, directory)
    }

    nonisolated private static func read(_ stream: InputStream) -> Data {
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while case let count = stream.read(&buffer, maxLength: buffer.count), count > 0 {
            data.append(contentsOf: buffer.prefix(count))
        }
        return data
    }

    private let request = AvatarRequest(emailId: "e1", sender: .init(name: "Brand", email: "news@brand.example"))
    private var gravatarRequests: Int { AvatarTestURLProtocol.requests.count { $0.host == "gravatar.com" } }

    @Test("A BIMI logo wins over a contact photo and Gravatar")
    func bimiFirst() async throws {
        let (store, directory) = try await makeStore(
            contactPhoto: "blob", bimi: " " + Self.svg.base64EncodedString(options: [.lineLength64Characters]), gravatarStatus: 200
        )
        defer { try? FileManager.default.removeItem(at: directory) }
        let picture = try #require(await store.picture(for: request))
        #expect(Self.isMostly(2, try Self.centre(of: picture.pngData)))
        #expect(gravatarRequests == 0)
        #expect(store.cachedPicture(for: request) != nil)
    }

    @Test("A logo is ignored when the message is from someone other than the sender shown")
    func bimiForAnotherSender() async throws {
        let (store, directory) = try await makeStore(bimiFrom: "someone@else.example", bimi: Self.svg.base64EncodedString())
        defer { try? FileManager.default.removeItem(at: directory) }
        #expect(await store.picture(for: request) == nil)
    }

    @Test("A contact photo wins over Gravatar")
    func contactPhoto() async throws {
        let (store, directory) = try await makeStore(contactPhoto: "blob", gravatarStatus: 200)
        defer { try? FileManager.default.removeItem(at: directory) }
        #expect(await store.picture(for: request) != nil)
        #expect(gravatarRequests == 0)
    }

    @Test("Signing out mid-request leaves no picture behind, whatever the request finds")
    func signOutMidRequest() async throws {
        let (store, directory) = try await makeStore(gravatarStatus: 200)
        let started = Mutex(false)
        let respond = AvatarTestURLProtocol.handler
        AvatarTestURLProtocol.handler = { request in
            if request.url?.host == "gravatar.com" {
                started.withLock { $0 = true }
                Thread.sleep(forTimeInterval: 0.3)
            }
            return respond?(request) ?? (500, Data())
        }
        let running = Task { await store.picture(for: request) }
        try await waitUntil { started.withLock { $0 } }
        store.signOut()
        #expect(await running.value == nil)
        #expect(store.cachedPicture(for: request) == nil)
        #expect(!FileManager.default.fileExists(atPath: directory.path))
    }

    @Test("Gravatar is asked once, and a missing picture is remembered")
    func gravatar() async throws {
        let (found, directory) = try await makeStore(gravatarStatus: 200)
        defer { try? FileManager.default.removeItem(at: directory) }
        #expect(await found.picture(for: request) != nil)

        let (missing, other) = try await makeStore(gravatarStatus: 404)
        defer { try? FileManager.default.removeItem(at: other) }
        missing.siteIconURL = { _ in URL(string: "https://worker.test/icon") }
        #expect(await missing.picture(for: request) == nil)
        missing.resetLookups()
        #expect(await missing.picture(for: request) == nil)
        #expect(gravatarRequests == 1)
    }

    @Test("The website's icon is the last resort, unless it's tiny")
    func siteIcon() async throws {
        let (store, directory) = try await makeStore(siteIcon: Self.png(Self.blue))
        defer { try? FileManager.default.removeItem(at: directory) }
        store.siteIconURL = { URL(string: "https://worker.test/icon?domain=\($0)") }
        let picture = try #require(await store.picture(for: request))
        #expect(Self.isMostly(2, try Self.centre(of: picture.pngData)))
        #expect(gravatarRequests == 1)
        #expect(AvatarTestURLProtocol.requests.last?.query() == "domain=brand.example")

        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let tiny = UIGraphicsImageRenderer(size: CGSize(width: 16, height: 16), format: format).pngData { _ in }
        let (other, otherDirectory) = try await makeStore(siteIcon: tiny)
        defer { try? FileManager.default.removeItem(at: otherDirectory) }
        other.siteIconURL = { _ in URL(string: "https://worker.test/icon") }
        #expect(await other.picture(for: request) == nil)
    }

    @Test("Gravatar isn't asked when turned off, nor anyone for spam or a misleading sender")
    func noLookup() async throws {
        let (store, directory) = try await makeStore(gravatarStatus: 200)
        defer { try? FileManager.default.removeItem(at: directory) }
        store.isLookupEnabled = { false }
        #expect(await store.picture(for: request) == nil)

        let (junk, other) = try await makeStore(gravatarStatus: 200, inJunk: true)
        defer { try? FileManager.default.removeItem(at: other) }
        #expect(await junk.picture(for: request) == nil)

        let misleading = AvatarRequest(emailId: "e1", sender: .init(name: "boss@work.example", email: "news@brand.example"))
        #expect(await junk.picture(for: misleading) == nil)
        #expect(AvatarTestURLProtocol.requests.isEmpty)
    }

    @Test("Senders pretending to be another address or Fastmail are suspicious")
    func suspiciousSenders() {
        func isSuspicious(_ name: String?, _ email: String) -> Bool {
            AvatarRequest(emailId: "e", sender: .init(name: name, email: email)).isSuspicious
        }
        #expect(isSuspicious("ceo@bank.example", "x@evil.example"))
        #expect(isSuspicious("Fastmail Support", "x@evil.example"))
        #expect(isSuspicious("Nobody", ""))
        #expect(!isSuspicious("Fastmail Team", "news@fastmail.com"))
        #expect(!isSuspicious("Me@Example.com", "me@example.com"))
        #expect(!isSuspicious(nil, "me@example.com"))
    }

    @Test("Gravatar URLs use the SHA-256 of the address")
    func gravatarURL() {
        // printf 'test@example.com' | shasum -a 256
        #expect(AvatarStore.gravatarURL(email: "test@example.com").path
            == "/avatar/973dfe463ec85785f5f95af5ba3906eedb2d931c24e69824a89ea65dba4e813b")
    }

    @Test("Pictures are cropped to an opaque square, and other data is refused")
    func normalize() throws {
        let data = try #require(AvatarStore.normalize(Self.png(Self.blue, size: CGSize(width: 90, height: 30)), background: .white))
        let image = try #require(UIImage(data: data)?.cgImage)
        #expect(image.width == image.height)
        #expect(Self.isMostly(2, try Self.centre(of: data)))
        #expect(AvatarStore.normalize(Data("<html>".utf8), background: .white) == nil)
        #expect(AvatarStore.decodeBIMIIndicator("bm90IGFuIHN2Zw==") == nil)
    }

    @Test("A broken SVG isn't drawn")
    func brokenSVG() async {
        #expect(await SVGLogoRenderer().render(svg: Data("<svg <broken".utf8)) == nil)
    }

    @Test("Inline images with no useful type are recognised from their data")
    func inlineImageType() {
        #expect(ThreadWebView.Coordinator.imageMIMEType(of: Self.png(Self.red)) == "image/png")
        #expect(ThreadWebView.Coordinator.imageMIMEType(of: Data("<svg/>".utf8)) == nil)
    }

    @Test("Inline images added just after the page asks for them are found")
    func lateInlinePart() async {
        let lookup = InlinePartLookup()
        async let part = lookup.part(forContentID: "logo@x")
        try? await Task.sleep(for: .milliseconds(100))
        lookup.update([EmailAttachmentValue(partId: "1", blobId: "b", name: nil, type: "image/png", size: 1, cid: "<Logo@x>")])
        #expect(await part?.blobId == "b")
    }
}
