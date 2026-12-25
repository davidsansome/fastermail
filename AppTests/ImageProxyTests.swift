import Foundation
import GRDB
import HTMLRendering
import Network
import Storage
import Synchronization
import SyncEngine
import Testing
import WebKit
@testable import Fastermail

/// The image proxy is off, ready, or on but unavailable, and the last must never load from a sender.
@Suite("Image proxy availability", .serialized)
@MainActor
struct ImageProxyTests {
    private let deviceKey = Data(repeating: 7, count: 32)
    private var deviceKeyString: String { Base64URL.encode(deviceKey) }

    private final class Fixture {
        let environment: AppEnvironment
        let keychain = InMemoryKeychain()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("proxy-\(UUID().uuidString)")
        let host = "proxy-\(UUID().uuidString.lowercased()).local"

        @MainActor
        init() throws {
            let settings = AppSettings(defaults: UserDefaults(suiteName: "proxy-\(UUID().uuidString)")!)
            settings.workerBaseURLString = "https://\(host)"
            settings.notificationsEnabled = false
            environment = AppEnvironment(
                database: try AppGroupDatabase.openInMemory(),
                keychain: keychain,
                attachmentCache: try AttachmentDiskCache(rootDirectory: directory),
                settings: settings,
                router: AppRouter()
            )
        }

        deinit {
            PushTestURLProtocol.unregister(host: host)
            try? FileManager.default.removeItem(at: directory)
        }

        /// Signs in with a Worker that answers `/push/proxy-key` as given.
        @MainActor
        func signIn(worker: @escaping PushTestURLProtocol.Handler) throws {
            PushTestURLProtocol.register(host: host, handler: worker)
            try keychain.setString("tok", forKey: CredentialKey.apiToken)
            try keychain.setString("acc-proxy", forKey: CredentialKey.accountId)
            try keychain.setString("http://127.0.0.1:1/.well-known/jmap", forKey: CredentialKey.sessionURL)
            environment.pushCoordinator.configure(environment: environment)
            environment.pushCoordinator.setSubscriptionManager(
                PushSubscriptionManager(
                    keychain: keychain,
                    urlSession: PushTestURLProtocol.makeSession(),
                    authProvider: DevBypassWorkerAuthProvider(bypassSecret: "sec")
                )
            )
            environment.start()
        }
    }

    private nonisolated static func response(_ request: URLRequest, status: Int, _ body: [String: String]) -> (HTTPURLResponse, Data) {
        (
            HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: nil)!,
            try! JSONSerialization.data(withJSONObject: body)
        )
    }

    private func email(_ id: String, html: String) -> EmailRecord {
        EmailRecord(
            accountId: "acc-proxy",
            id: id,
            threadId: "t",
            receivedAt: 1_750_000_000,
            subject: "Pictures",
            bodyFetched: true,
            htmlBody: html
        )
    }

    private func document(
        _ fixture: Fixture,
        emails: [EmailRecord],
        asked: Set<String> = [],
        direct: Set<String> = []
    ) -> RenderedThreadDocument {
        var state = ThreadRenderState(
            settings: ThreadRenderSettings(environment: fixture.environment, isDarkMode: false, isCompactWidth: true),
            threadId: "t",
            emails: emails,
            mailboxes: [],
            expandedIds: Set(emails.map(\.id))
        )
        state.loadRemoteImagesIds = asked
        state.directImagesIds = direct
        return ThreadHTMLDocumentBuilder.render(state.renderInput())
    }

    @Test("Sender pictures are asked for without the proxy only when it is off")
    func senderPictures() throws {
        let fixture = try Fixture()
        let environment = fixture.environment
        let url = AvatarStore.gravatarURL(email: "someone@example.test")
        #expect(ThreadProxyFactory.imageProxy(environment: environment) == .unavailable)
        #expect(environment.avatarStore.proxiedURL(url) == nil)
        #expect(environment.avatarStore.siteIconURL("example.test") == nil)

        try WorkerProxyKey(deviceId: "att_device", deviceKey: deviceKeyString).store(in: fixture.keychain)
        #expect(environment.avatarStore.proxiedURL(url)?.host == fixture.host)
        #expect(environment.avatarStore.siteIconURL("example.test")?.host == fixture.host)

        environment.settings.imageProxyEnabled = false
        #expect(environment.avatarStore.proxiedURL(url) == url)
    }

    @Test("Off, ready and unavailable each give their own rewriter and rule list")
    func threeStates() throws {
        let fixture = try Fixture()
        let environment = fixture.environment
        func filters() -> [String] {
            ThreadProxyFactory.imageProxy(environment: environment).contentRuleListBuilder.buildRules().map(\.trigger.urlFilter)
        }
        func allowsRemote() -> Bool {
            filters().contains { $0.hasPrefix("^http") }
        }

        #expect(ThreadProxyFactory.imageProxy(environment: environment) == .unavailable)
        #expect(!allowsRemote())

        try WorkerProxyKey(deviceId: "att_device", deviceKey: deviceKeyString).store(in: fixture.keychain)
        #expect(ThreadProxyFactory.imageProxy(environment: environment).rewriter != nil)
        #expect(filters().contains { $0.contains(fixture.host.replacingOccurrences(of: ".", with: "\\.")) })
        #expect(!filters().contains("^https://"))

        environment.settings.workerBaseURLString = ""
        #expect(ThreadProxyFactory.imageProxy(environment: environment) == .unavailable)
        #expect(!allowsRemote())

        environment.settings.imageProxyEnabled = false
        #expect(ThreadProxyFactory.imageProxy(environment: environment) == .off)
        #expect(filters().contains("^https://"))
    }

    @Test("Unavailable: no remote reference reaches the document, automatic loading or not")
    func nothingDirectWhenUnavailable() throws {
        let fixture = try Fixture()
        let html = """
        <style>.hero { background-image: url(https://sender.example/css.png) }</style>
        <img src="https://sender.example/a.png" width="200" height="80">
        <img srcset="//sender.example/b.png 2x"><table background="https://sender.example/c.png"><tr><td>Hi</td></tr></table>
        <div style="background: url('https://sender.example/d.png')">x</div>
        """
        // "Load images" tapped while the proxy still worked is not permission to go direct.
        for asked in [Set<String>(), ["m1"]] {
            let rendered = document(fixture, emails: [email("m1", html: html)], asked: asked)
            #expect(!rendered.page.undated.contains("sender.example"))
            #expect(!rendered.contentSecurityPolicy.contains("https:"))
            #expect(rendered.page.undated.contains("Image proxy unavailable"))
            #expect(rendered.page.undated.contains("Load directly"))
        }
    }

    @Test("Loading directly affects only the chosen message")
    func overrideIsPerMessage() throws {
        let fixture = try Fixture()
        let emails = [
            email("m1", html: #"<img src="https://one.example/a.png">"#),
            email("m2", html: #"<img src="https://two.example/b.png">"#),
        ]
        let rendered = document(fixture, emails: emails, direct: ["m2"])
        #expect(rendered.page.undated.contains("https://two.example/b.png"))
        #expect(!rendered.page.undated.contains("one.example"))
        #expect(rendered.messageMeta["m1"]?.hasRemoteImages == true)
        #expect(rendered.contentSecurityPolicy.contains("https:"))
    }

    @Test("Signing in fetches the key without push, and images then go through the proxy")
    func keyArrives() async throws {
        let fixture = try Fixture()
        let key = deviceKeyString
        let paths = Mutex<[String]>([])
        try fixture.signIn { request in
            paths.withLock { $0.append(request.url!.path) }
            return Self.response(request, status: 200, ["deviceId": "att_server_device", "deviceKey": key])
        }
        let environment = fixture.environment
        try await waitUntil { ThreadProxyFactory.imageProxy(environment: environment) != .unavailable }

        #expect(paths.withLock { $0 } == ["/push/proxy-key"])
        #expect(WorkerProxyKey.load(from: fixture.keychain) == WorkerProxyKey(deviceId: "att_server_device", deviceKey: key))
        #expect(try fixture.keychain.string(forKey: PushKeychainKey.workerDeviceId) == "att_server_device")
        #expect(environment.settings.deviceProxyKey == key)
        let rendered = document(fixture, emails: [email("m1", html: #"<img src="https://sender.example/a.png">"#)])
        #expect(rendered.page.undated.contains("https://\(fixture.host)/img?did=att_server_device"))
        #expect(!rendered.page.undated.contains("https://sender.example"))

        // A later attestation forgets its deviceId; the stored key still signs with the one it was issued for.
        try fixture.keychain.delete(forKey: PushKeychainKey.workerDeviceId)
        #expect(ThreadProxyFactory.resolveDeviceId(environment: environment) == "att_server_device")
    }

    @Test("A Worker without the route is left alone for hours")
    func missingRouteIsNotHammered() async throws {
        let fixture = try Fixture()
        let requests = Mutex(0)
        try fixture.signIn { request in
            requests.withLock { $0 += 1 }
            return Self.response(request, status: 404, ["error": "Not found"])
        }
        let environment = fixture.environment
        try await waitUntil { environment.settings.proxyKeyRetryAfter != nil }
        await environment.pushCoordinator.fetchProxyKeyIfNeeded(.becameActive)
        await environment.pushCoordinator.fetchProxyKeyIfNeeded(.cameOnline)

        #expect(requests.withLock { $0 } == 1)
        #expect(ThreadProxyFactory.imageProxy(environment: environment) == .unavailable)
        #expect(try #require(environment.settings.proxyKeyRetryAfter).timeIntervalSinceNow > 3600)
    }

    @Test("Signing out during a request leaves no key behind")
    func signOutDuringRequest() async throws {
        let fixture = try Fixture()
        let key = deviceKeyString
        let started = Mutex(false)
        try fixture.signIn { request in
            guard request.url!.path == "/push/proxy-key" else {
                return Self.response(request, status: 404, [:])
            }
            started.withLock { $0 = true }
            Thread.sleep(forTimeInterval: 0.3)
            return Self.response(request, status: 200, ["deviceId": "att_server_device", "deviceKey": key])
        }
        try await waitUntil { started.withLock { $0 } }
        #expect(started.withLock { $0 })
        await fixture.environment.signOut()
        try await Task.sleep(for: .milliseconds(500))

        #expect(WorkerProxyKey.load(from: fixture.keychain) == nil)
        #expect(fixture.environment.settings.deviceProxyKey.isEmpty)
    }

    @Test("One-click unsubscribe without a key opens the email fallback instead of posting directly")
    func unsubscribeNeverGoesDirect() async throws {
        let fixture = try Fixture()
        let posts = Mutex(0)
        PushTestURLProtocol.register(host: fixture.host) { request in
            posts.withLock { $0 += 1 }
            return Self.response(request, status: 200, [:])
        }
        let coordinator = MessageUnsubscribeCoordinator()
        var marked = false
        let mailto = try #require(URL(string: "mailto:leave@sender.example"))
        await coordinator.performOneClickUnsubscribe(
            targetURL: try #require(URL(string: "https://sender.example/u")),
            fallbackMailto: mailto,
            email: email("m1", html: ""),
            environment: fixture.environment,
            router: fixture.environment.router,
            onMarkUnsubscribed: { marked = true }
        )
        // Without a fallback there is nothing safe to do but say so.
        #expect(coordinator.errorMessage == nil)
        await coordinator.performOneClickUnsubscribe(
            targetURL: try #require(URL(string: "https://sender.example/u")),
            fallbackMailto: nil,
            email: email("m1", html: ""),
            environment: fixture.environment,
            router: fixture.environment.router,
            onMarkUnsubscribed: { marked = true }
        )
        #expect(coordinator.errorMessage != nil)
        #expect(!marked)
    }

    @Test("Off and ready never share a cached page")
    func cacheKeysCarryTheState() throws {
        let fixture = try Fixture()
        try WorkerProxyKey(deviceId: "att_device", deviceKey: deviceKeyString).store(in: fixture.keychain)
        let emails = [email("m1", html: #"<img src="https://sender.example/a.png">"#)]
        func state() -> ThreadRenderState {
            ThreadRenderState(
                settings: ThreadRenderSettings(environment: fixture.environment, isDarkMode: false, isCompactWidth: true),
                threadId: "t",
                emails: emails,
                mailboxes: [],
                expandedIds: ["m1"]
            )
        }
        let ready = state()
        fixture.environment.settings.imageProxyEnabled = false
        let off = state()

        #expect(off.buildKey != ready.buildKey)
        #expect(off.cacheKey != ready.cacheKey)
    }

    @Test("A key from an earlier build keeps its deviceId when the device is attested again")
    func legacyKeyKeepsItsDeviceId() async throws {
        let fixture = try Fixture()
        try fixture.keychain.setString(deviceKeyString, forKey: PushKeychainKey.workerDeviceKey)
        try fixture.keychain.setString("att_old", forKey: PushKeychainKey.workerDeviceId)

        let provider = AppAttestWorkerAuthProvider(keychain: fixture.keychain)
        _ = await provider.handleAuthFailure(statusCode: 401, message: "stale")
        try fixture.keychain.setString("att_new", forKey: PushKeychainKey.workerDeviceId)

        #expect(ThreadProxyFactory.resolveDeviceId(environment: fixture.environment) == "att_old")
        #expect(ThreadProxyFactory.imageProxy(environment: fixture.environment).rewriter != nil)
    }

    @Test("A stored pair that isn't whole is no key")
    func brokenPairIsNoKey() throws {
        let fixture = try Fixture()
        try fixture.keychain.setString(deviceKeyString, forKey: PushKeychainKey.workerProxyKey)
        #expect(ThreadProxyFactory.imageProxy(environment: fixture.environment) == .unavailable)
    }

    @Test("No key is requested while the Worker channel is being deleted")
    func noKeyRequestDuringUnregister() async throws {
        let fixture = try Fixture()
        let keyRequests = Mutex(0)
        let deleting = Mutex(false)
        try fixture.keychain.setString("ch_1", forKey: PushKeychainKey.workerChannelId)
        try fixture.signIn { request in
            if request.url!.path == "/push/proxy-key" {
                keyRequests.withLock { $0 += 1 }
                return Self.response(request, status: 500, [:])
            }
            if request.httpMethod == "DELETE" {
                deleting.withLock { $0 = true }
                Thread.sleep(forTimeInterval: 0.3)
            }
            return Self.response(request, status: 200, [:])
        }
        let coordinator = fixture.environment.pushCoordinator
        try await waitUntil { keyRequests.withLock { $0 } == 1 }

        let unregister = Task { await coordinator.unregisterPushOnSignOut() }
        try await waitUntil { deleting.withLock { $0 } }
        #expect(deleting.withLock { $0 })
        // Coming online clears the backoff from the failure above.
        await coordinator.fetchProxyKeyIfNeeded(.cameOnline)
        await unregister.value

        #expect(keyRequests.withLock { $0 } == 1)
    }

    @Test("A message held back fetches nothing in WebKit, beside one loaded directly")
    func heldMessageFetchesNothingInWebKit() async throws {
        let fixture = try Fixture()
        let server = try await RequestRecorder()
        defer { server.stop() }
        let base = server.baseURL

        // The page's policy and rule list are left out, so only the removal of references is tested.
        func load(direct: Set<String>) async throws -> [String] {
            server.reset()
            let emails = [
                email("m1", html: "<img src=\"\(base)/allowed\" width=\"10\" height=\"10\">"),
                email("m2", html: Self.craftedHTML(base: base)),
            ]
            let html = document(fixture, emails: emails, direct: direct).page.undated
                .replacingOccurrences(of: #"<meta http-equiv="Content-Security-Policy"[^>]*>"#, with: "", options: .regularExpression)
            let webView = WKWebView(frame: CGRect(x: 0, y: 0, width: 400, height: 2000))
            let window = UIWindow(frame: webView.frame)
            window.addSubview(webView)
            window.isHidden = false
            webView.loadHTMLString(html, baseURL: nil)
            try await waitUntil { server.paths.contains("/allowed") }
            try await Task.sleep(for: .seconds(1))
            window.isHidden = true
            return server.paths
        }

        // As a control, the same inputs do reach the server once the user loads that message too.
        let control = try await load(direct: ["m1", "m2"])
        for path in ["1", "style-slash", "srcset-comma", "stale-svg", "empty-comment", "after-svg"] {
            #expect(control.contains("/b/\(path)") == (path != "stale-svg"), "\(path)")
        }
        #expect(try await load(direct: ["m1"]) == ["/allowed"])
    }

    private static func craftedHTML(base: String) -> String {
        [
            #"<div style='background: url("data:image/png;base64,\""); background-image: url("BASE/b/1")'>x</div>"#,
            #"<style>.a{background:url("data:image/png;base64,\"")}.b{background-image:url(BASE/b/2)}</style><div class="a">x</div><div class="b">x</div>"#,
            #"<div style="background-image:u\72l(BASE/b/3)">x</div>"#,
            #"<div style='background-image:-webkit-image-set("BASE/b/4" 1x)'>x</div>"#,
            #"<div style='font-family:"\""; background-image:-webkit-image-set("BASE/b/5" 1x)'>x</div>"#,
            #"<div style='--x:"BASE/b/6"; background-image:-webkit-image-set(var(--x) 1x)'>x</div>"#,
            #"<style>div{--y:"BASE/b/7"}</style><div style="background-image:-webkit-image-set(var(--y) 1x)">x</div>"#,
            #"<div style="a:url(a'); background-image:url(BASE/b/8); c:')'">x</div>"#,
            #"<div style='content:"/*"; background-image:url(BASE/b/9)'>x</div>"#,
            #"<div style="background-image:url(/**/BASE/b/10)">x</div>"#,
            "<div style=\"a:'abc\n; background-image:url(BASE/b/11)\">x</div>",
            #"<body bgcolor="red; background-image:url(BASE/b/12)">x</body>"#,
            #"<style>div.p::before{content:url(BASE/b/13)}</style><div class="p">x</div>"#,
            #"<table background="BASE/b/14"><tr><td>x</td></tr></table><img srcset="BASE/b/15 1x" src="BASE/b/16">"#,
            #"<div style="list-style:inside url( BASE/b/17 ); display:list-item">x</div>"#,
            // Where a parser could read markup differently from WebKit.
            #"<style/>div.s{background-image:url(BASE/b/style-slash)}</style><div class="s">x</div>"#,
            #"<style />div.t{background-image:url(BASE/b/style-space-slash)}</style><div class="t">x</div>"#,
            #"<img srcset="data:image/png;base64, BASE/b/srcset-comma 2x" width="10" height="10">"#,
            #"<picture><source srcset="data:image/png;base64,, BASE/b/source-comma 2x"><img src="data:image/png;base64,AA==" width="10" height="10"></picture>"#,
            #"<object><svg></object><style>div.o{background-image:url(BASE/b/stale-svg)}</style><div class="o">x</div>"#,
            #"<svg><style></svg><img src="BASE/b/after-svg">"#,
            #"<select><style>div{}</style></select><img src="BASE/b/select">"#,
            // Text or attributes that could turn into a tag once something is removed or written back.
            #"<<body>img src="BASE/b/joined-body">"#,
            #"<<template></template>img src="BASE/b/joined-template">"#,
            #"<<!---->img src="BASE/b/joined-comment">"#,
            "<div title=\"a&#34;&#769;><img src=BASE/b/combining-quote>\">x</div>",
            #"<!--><img src="BASE/b/empty-comment">-->"#,
            #"<!-- a --!><img src="BASE/b/bang-comment">-->"#,
            #"<title></title a=">"><img src="BASE/b/end-tag-attribute">"#,
            #"<textarea></textarea/><img src="BASE/b/textarea">"#,
            #"<noscript><img src="BASE/b/noscript"></noscript>"#,
            #"<iframe/><img src="BASE/b/iframe"></iframe><xmp><img src="BASE/b/xmp"></xmp>"#,
            #"<noembed><img src="BASE/b/noembed"></noembed><noframes><img src="BASE/b/noframes"></noframes>"#,
            #"<img src="data:image/png;base64,AA==" src="BASE/b/duplicate">"#,
            #"<img/src="BASE/b/slash"/>"#,
            "<img\nsrc\n=\n\"BASE/b/newlines\">",
            "<img s\u{0}rc=\"BASE/b/null\"><im\u{0}g src=\"BASE/b/null-name\">",
            #"<plaintext></plaintext><img src="BASE/b/plaintext">"#,
        ]
        .joined()
        .replacingOccurrences(of: "BASE", with: base)
    }
}

/// A loopback HTTP server that records the paths asked of it and answers 404.
private final class RequestRecorder: Sendable {
    private let listener: NWListener
    private let recorded = Mutex<[String]>([])

    var paths: [String] { recorded.withLock { $0 } }
    var baseURL: String { "http://127.0.0.1:\(listener.port?.rawValue ?? 0)" }

    init() async throws {
        listener = try NWListener(using: .tcp, on: .any)
        listener.newConnectionHandler = { [weak self] connection in
            connection.start(queue: .global())
            connection.receive(minimumIncompleteLength: 1, maximumLength: 8192) { data, _, _, _ in
                if let data, let line = String(data: data, encoding: .utf8)?.split(separator: " "), line.count > 1 {
                    self?.recorded.withLock { $0.append(String(line[1])) }
                }
                let reply = Data("HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8)
                connection.send(content: reply, completion: .contentProcessed { _ in connection.cancel() })
            }
        }
        listener.start(queue: .global())
        for _ in 0..<200 where (listener.port?.rawValue ?? 0) == 0 {
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    func reset() { recorded.withLock { $0 = [] } }
    func stop() { listener.cancel() }
}
