import Foundation
import JMAPClient
import Storage
import SwiftUI
import Synchronization
import SyncEngine
import Testing
import UIKit
import WebKit
@testable import Fastermail

/// A message whose body isn't here must never pass for the whole message.
@Suite("Missing bodies", .serialized)
@MainActor
struct MissingBodyTests {
    private nonisolated static let accountId = "acc-missing-body"
    private nonisolated static let whole = "The whole message, with the part that matters."

    // MARK: - How downloads went

    @Test("Loading, failed, offline, asked again, not found, there")
    func statuses() {
        var fetches = MessageBodyFetches()
        func status(offline: Bool = false, fetched: Bool = false) -> MessageBodyStatus {
            fetches.status(id: "m", bodyFetched: fetched, isOffline: offline)
        }
        #expect(status() == .loading)
        fetches.begin(["m"], .shown)
        #expect(status() == .loading && status(offline: true) == .loading)

        #expect(fetches.finish(["m"], .shown, missing: ["m": .failed]) == [])
        #expect(status() == .failed && status(offline: true) == .offline)
        fetches.begin(["m"], .shown)
        #expect(status() == .retrying)
        // Stored, but not yet read again: not a failure.
        #expect(fetches.finish(["m"], .shown, missing: [:]) == [])
        #expect(status() == .loading && !fetches.hasMissing)

        _ = fetches.finish(["m"], .shown, missing: ["m": .failed])
        // However it went, a body that is there is there.
        #expect(status(fetched: true) == .complete)
        fetches.forgetFailure(of: "m")
        #expect(status() == .loading)
        _ = fetches.finish(["m"], .shown, missing: ["m": .failed])
        fetches.arrived("m")
        #expect(!fetches.hasMissing)

        fetches.begin(["m"], .shown)
        _ = fetches.finish(["m"], .shown, missing: ["m": .notFound])
        #expect(status() == .notFound && status(offline: true) == .notFound)
    }

    @Test("What failed is asked for again only on the events for it, and what is gone never")
    func whenToAsk() {
        var fetches = MessageBodyFetches()
        func asks(_ kind: MessageBodyFetches.Kind = .shown, retryingFailed: Bool = false) -> Bool {
            fetches.shouldAsk(for: "m", kind, retryingFailed: retryingFailed)
        }
        #expect(asks())
        fetches.begin(["m"], .collapsed)
        // Opened meanwhile, it is asked for by itself, and that outcome is the one that counts.
        #expect(!asks(.collapsed) && asks(.shown))
        fetches.begin(["m"], .shown)
        #expect(!asks(retryingFailed: true))
        _ = fetches.finish(["m"], .collapsed, missing: ["m": .failed])
        #expect(!fetches.hasMissing && !fetches.isIdle)
        _ = fetches.finish(["m"], .shown, missing: ["m": .failed])
        #expect(!asks() && asks(retryingFailed: true) && fetches.isIdle)

        _ = fetches.finish(["m"], .shown, missing: ["m": .notFound])
        #expect(!asks(retryingFailed: true))
        _ = fetches.finish(["m"], .shown, missing: ["m": .failed])
        fetches.forgetFailure(of: "m")
        #expect(fetches.status(id: "m", bodyFetched: false, isOffline: true) == .notFound)
    }

    @Test("A download that was under way on reconnecting is asked for once more if it fails")
    func reconnectDuringFetch() {
        var fetches = MessageBodyFetches()
        fetches.begin(["a", "b", "c"], .shown)
        fetches.reconnected()
        #expect(fetches.finish(["a", "b", "c"], .shown, missing: ["a": .failed, "b": .notFound]) == ["a"])
        fetches.begin(["a"], .shown)
        #expect(fetches.finish(["a"], .shown, missing: ["a": .failed]) == [])
    }

    @Test("A download that finishes after its visit ended changes nothing")
    func endedVisit() async throws {
        let visit = MessageBodyVisit()
        visit.fetches.begin(["m"], .shown)
        let (gate, open) = AsyncStream<Void>.makeStream()
        var finished: [String] = []
        // Doesn't heed being canceled, like a download that others wait for too.
        let slow = Task.detached { for await _ in gate { break } }
        visit.run(priority: .userInitiated) { await slow.value } finish: { finished.append("old") }
        let next = MessageBodyVisit(continuing: visit.fetches)
        visit.end()
        next.run(priority: .userInitiated) { await slow.value } finish: { finished.append("new") }
        #expect(next.fetches.isIdle)
        open.yield()
        try await waitUntil { finished.contains("new") }
        try await Task.sleep(for: .milliseconds(50))
        #expect(finished == ["new"])
    }

    // MARK: - What is rendered

    private func email(
        _ id: String = "m", at time: Double = 1_750_000_000, preview: String = "Only the start",
        fetched: Bool = false, text: String? = nil, html: String? = nil, threadId: String = "t"
    ) -> EmailRecord {
        EmailRecord(
            accountId: Self.accountId, id: id, threadId: threadId, receivedAt: time, subject: "Plans",
            fromJson: StorageJSON.encode([EmailAddressValue(name: "Friend", email: "friend@example.test")]),
            toJson: StorageJSON.encode([EmailAddressValue(email: "me@example.test")]),
            preview: preview, keywordsJson: #"{"$seen":true}"#, bodyFetched: fetched, textBody: text, htmlBody: html
        )
    }

    private func state(
        _ email: EmailRecord, reason: MissingBodyReason? = nil, isFetching: Bool = false, isOffline: Bool = false
    ) throws -> ThreadRenderState {
        let environment = try App().environment
        var fetches = MessageBodyFetches()
        if let reason {
            _ = fetches.finish([email.id], .shown, missing: [email.id: reason])
        }
        if isFetching {
            fetches.begin([email.id], .shown)
        }
        return ThreadRenderState(
            settings: ThreadRenderSettings(environment: environment, isDarkMode: false, isCompactWidth: true),
            threadId: "t", emails: [email], mailboxes: [], expandedIds: [email.id],
            bodyFetches: fetches, isOffline: isOffline
        )
    }

    private func body(of html: String) -> String {
        String(html[(html.range(of: "<body>")?.lowerBound ?? html.startIndex)...])
    }

    @Test("Each state says what it is, and only a failure offers to try again")
    func notes() throws {
        func rendered(
            _ email: EmailRecord, reason: MissingBodyReason? = nil, isFetching: Bool = false, isOffline: Bool = false
        ) throws -> String {
            let state = try state(email, reason: reason, isFetching: isFetching, isOffline: isOffline)
            return body(of: ThreadHTMLDocumentBuilder.render(state.renderInput()).page.undated)
        }
        let host = "<template shadowrootmode"

        let loading = try rendered(email(), isFetching: true)
        #expect(loading.contains("is-body-loading") && !loading.contains("fm-body-note"))

        let failed = try rendered(email(), reason: .failed)
        #expect(failed.contains("This is only a preview. The rest of the message couldn’t be loaded."))
        #expect(failed.contains("/retry-body/m\">Try Again</a>") && !failed.contains("is-body-loading"))
        #expect(failed.components(separatedBy: host)[1].contains("Only the start"))

        let retrying = try rendered(email(), reason: .failed, isFetching: true)
        #expect(retrying.contains("Loading the rest…") && !retrying.contains("Try Again"))

        let offline = try rendered(email(), reason: .failed, isOffline: true)
        #expect(offline.contains("The rest will load when you’re back online.") && !offline.contains("Try Again"))

        let notFound = try rendered(email(), reason: .notFound)
        #expect(notFound.contains("no longer on the server") && !notFound.contains("Try Again"))

        // Without a preview it is not said to be empty, which only a whole message may be.
        let blank = try rendered(email(preview: " "), reason: .failed)
        #expect(blank.contains("This message couldn’t be loaded.") && !blank.contains("(No message content)"))
        let empty = try rendered(email(preview: "", fetched: true, text: " "))
        #expect(empty.contains("(No message content)") && !empty.contains("fm-body-note"))

        let whole = try rendered(email(fetched: true, text: Self.whole), reason: .failed)
        #expect(whole.contains(Self.whole) && !whole.contains("fm-body-note"))
    }

    @Test("A cached document is only for the state it shows")
    func cacheKeys() throws {
        let missing = email()
        let there = email(fetched: true, text: Self.whole)
        let keys = [
            try state(missing).cacheKey,
            try state(missing, reason: .failed).cacheKey,
            try state(missing, reason: .failed, isFetching: true).cacheKey,
            try state(missing, reason: .failed, isOffline: true).cacheKey,
            try state(missing, reason: .notFound).cacheKey,
            try state(there).cacheKey,
        ]
        // The settings are of an app of each one's own, so compare what tells the states apart.
        #expect(Set(keys.map { $0.missingBodies + $0.emailStates }).count == keys.count)
        // What failed before is forgotten once the body is there, as the list's preloader expects.
        #expect(try state(there, reason: .failed).cacheKey.missingBodies == [])
    }

    @Test("An email can neither show the control nor trigger it")
    func emailCannotImitate() throws {
        let link = #"<div class="fm-banner fm-body-note"><a class="fm-banner-action" href="fastermail-action://x/retry-body/m">Try Again</a></div>"#
        let document = ThreadHTMLDocumentBuilder.render(try state(email(fetched: true, html: link)).renderInput())
        #expect(!document.page.undated.contains("/retry-body/"))
        let escaped = ThreadHTMLDocumentBuilder.render(try state(email(preview: link), reason: .failed).renderInput())
        #expect(!escaped.page.undated.contains("fastermail-action://x/retry-body/m\">"))

        let nonce = document.actionNonce
        let good = try #require(URL(string: "fastermail-action://\(nonce)/retry-body/m"))
        let bad = try #require(URL(string: "fastermail-action://x/retry-body/m"))
        #expect(ThreadHTMLDocumentBuilder.parseActionURL(good, expectedNonce: nonce) == .retryBody(emailId: "m"))
        #expect(ThreadHTMLDocumentBuilder.parseActionURL(bad, expectedNonce: nonce) == nil)
    }

    // MARK: - The open thread

    /// An app signed in to a server that answers only requests for bodies, as `answer` says.
    @MainActor
    private final class App {
        enum Answer: Sendable { case fail, notFound, cutOff, whole }

        let environment: AppEnvironment
        private let host = "missing-body-\(UUID().uuidString.lowercased()).local"
        private let directory = FileManager.default.temporaryDirectory.appendingPathComponent("missing-body-\(UUID().uuidString)")
        private let shared = Shared()

        private final class Shared: Sendable {
            let state = Mutex<(answer: Answer, asked: [[String]], delay: TimeInterval)>((.fail, [], 0))
        }

        /// The emails whose bodies were asked for, by request.
        var asked: [[String]] { shared.state.withLock { $0.asked } }

        func answer(_ answer: Answer, delay: TimeInterval = 0) {
            shared.state.withLock {
                $0.answer = answer
                $0.delay = delay
            }
        }

        init() throws {
            let settings = AppSettings(defaults: UserDefaults(suiteName: host)!)
            settings.notificationsEnabled = false
            environment = AppEnvironment(
                database: try AppGroupDatabase.openInMemory(),
                keychain: InMemoryKeychain(),
                attachmentCache: try AttachmentDiskCache(rootDirectory: directory),
                settings: settings,
                router: AppRouter(),
                jmapURLSession: PushTestURLProtocol.makeSession()
            )
        }

        deinit {
            PushTestURLProtocol.unregister(host: host)
            try? FileManager.default.removeItem(at: directory)
        }

        func connect() async throws {
            let (host, shared, accountId) = (host, shared, MissingBodyTests.accountId)
            PushTestURLProtocol.register(host: host) { request in
                func reply(_ status: Int, _ body: [String: Any]) throws -> (HTTPURLResponse, Data) {
                    (
                        HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!,
                        try JSONSerialization.data(withJSONObject: body)
                    )
                }
                if request.url!.path == "/session" {
                    return try reply(200, [
                        "capabilities": [:], "username": "me@example.test", "state": "s1",
                        "accounts": [accountId: [
                            "name": "me@example.test", "isPersonal": true, "isReadOnly": false,
                            "accountCapabilities": ["urn:ietf:params:jmap:mail": [:]],
                        ]],
                        "primaryAccounts": ["urn:ietf:params:jmap:mail": accountId],
                        "apiUrl": "https://\(host)/api", "downloadUrl": "https://\(host)/d",
                        "uploadUrl": "https://\(host)/u", "eventSourceUrl": "https://\(host)/events",
                    ])
                }
                guard let data = request.httpBody,
                      let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let call = (json["methodCalls"] as? [[Any]])?.first, call.count == 3,
                      call[0] as? String == "Email/get",
                      let arguments = call[1] as? [String: Any], arguments["fetchTextBodyValues"] as? Bool == true,
                      let ids = arguments["ids"] as? [String]
                else { return try reply(503, [:]) }
                let (answer, delay) = shared.state.withLock {
                    $0.asked.append(ids)
                    return ($0.answer, $0.delay)
                }
                Thread.sleep(forTimeInterval: delay)
                if answer == .fail { return try reply(503, [:]) }
                let list = answer == .notFound ? [] : ids.map { id -> [String: Any] in
                    [
                        "id": id, "threadId": "t", "textBody": [["partId": "1", "type": "text/plain"]],
                        "bodyValues": ["1": ["value": "\(id): \(MissingBodyTests.whole)", "isTruncated": answer == .cutOff]],
                    ]
                }
                return try reply(200, [
                    "sessionState": "s1",
                    "methodResponses": [["Email/get", [
                        "accountId": accountId, "state": "e1", "list": list,
                        "notFound": answer == .notFound ? ids : [],
                    ], call[2]]],
                ])
            }
            try await environment.connect(apiToken: "token", customSessionURL: URL(string: "https://\(host)/session")!)
        }

        func store(_ emails: EmailRecord...) throws {
            try environment.database.writer.write { db in
                for email in emails {
                    try email.upsert(in: db)
                }
            }
        }
    }

    /// Which thread is open, as when the user picks one from the list.
    @MainActor @Observable
    final class Selection {
        var threadId = "t"
    }

    private struct SelectedThread: View {
        let selection: Selection
        var body: some View { ThreadDetailView(threadId: selection.threadId) }
    }

    private func open(_ app: App, selection: Selection = Selection()) throws -> UIWindow {
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIHostingController(rootView:
            NavigationStack { SelectedThread(selection: selection) }
                // A window of the test's own has no phase.
                .environment(\.scenePhase, .active)
                .environment(app.environment)
                .environment(app.environment.router))
        window.isHidden = false
        return window
    }

    private func webView(in view: UIView) -> WKWebView? {
        (view as? WKWebView) ?? view.subviews.lazy.compactMap { webView(in: $0) }.first
    }

    private func evaluate(_ script: String, in window: UIWindow) async -> Any? {
        guard let webView = webView(in: window) else { return nil }
        return try? await webView.evaluateJavaScript(script, in: nil, contentWorld: .defaultClient)
    }

    /// The note, then the text of the body, of a message as they are on the page, or "loading".
    private func shown(_ id: String = "m", in window: UIWindow) async -> String {
        await evaluate("""
            (function() {
              var el = document.querySelector('[data-fm-email-id="\(id)"]');
              if (!el) return '';
              if (!el.classList.contains('is-expanded')) return 'collapsed';
              if (el.classList.contains('is-body-loading')) return 'loading';
              var note = el.querySelector('.fm-body-note');
              var root = el.querySelector('.fm-body-host-main').shadowRoot;
              var body = root && root.querySelector('.fm-email-root');
              return (note ? note.innerText.trim() : '') + '|' + (body ? body.innerText.trim() : '');
            })()
            """, in: window) as? String ?? ""
    }

    private func tap(_ selector: String, in window: UIWindow) async {
        _ = await evaluate("document.querySelector('\(selector)').click()", in: window)
    }

    private static let failedNote = "This is only a preview. The rest of the message couldn’t be loaded."

    @Test("Trying again fails, then succeeds, in place")
    func tryAgain() async throws {
        let app = try App()
        try await app.connect()
        try app.store(email())
        let window = try open(app)
        defer { window.isHidden = true }

        try await waitUntil { await shown(in: window).hasPrefix(Self.failedNote) }
        #expect(await shown(in: window).hasSuffix("|Only the start"))
        _ = await evaluate("window.samePage = true", in: window)

        let before = app.asked.count
        app.answer(.fail, delay: 0.5)
        await tap(".fm-body-note a", in: window)
        try await waitUntil { await shown(in: window) == "This is only a preview. Loading the rest…|Only the start" }
        try await waitUntil { await shown(in: window).hasPrefix(Self.failedNote) }
        #expect(app.asked.count == before + 1)

        // Cut off by the server, a body is no more whole than none.
        app.answer(.cutOff)
        await tap(".fm-body-note a", in: window)
        try await waitUntil { app.asked.count == before + 2 }
        try await waitUntil { await shown(in: window).hasPrefix(Self.failedNote) }

        app.answer(.whole)
        await tap(".fm-body-note a", in: window)
        try await waitUntil { await shown(in: window) == "|m: \(Self.whole)" }
        #expect(await evaluate("window.samePage === true", in: window) as? Bool == true)

        // Opened again, nothing is left of the failure.
        window.isHidden = true
        let reopened = try open(app)
        defer { reopened.isHidden = true }
        try await waitUntil { await shown(in: reopened) == "|m: \(Self.whole)" }
    }

    @Test("Offline it says that it will load, and it does")
    func offlineAndBack() async throws {
        let app = try App()
        try await app.connect()
        try app.store(email())
        app.environment.networkDidChange(isOffline: true)
        let window = try open(app)
        defer { window.isHidden = true }
        let note = "This is only a preview. The rest will load when you’re back online.|Only the start"
        try await waitUntil { await shown(in: window) == note }

        // The server still fails on the first return.
        let before = app.asked.count
        app.environment.networkDidChange(isOffline: false)
        try await waitUntil { app.asked.count > before }
        try await waitUntil { await shown(in: window).hasPrefix(Self.failedNote) }
        app.environment.networkDidChange(isOffline: true)
        try await waitUntil { await shown(in: window) == note }

        app.answer(.whole)
        app.environment.networkDidChange(isOffline: false)
        try await waitUntil { await shown(in: window) == "|m: \(Self.whole)" }
    }

    @Test("A message the server no longer has says so")
    func notFound() async throws {
        let app = try App()
        try await app.connect()
        app.answer(.notFound)
        try app.store(email())
        let window = try open(app)
        defer { window.isHidden = true }
        try await waitUntil {
            await shown(in: window) == "This is only a preview. The message is no longer on the server.|Only the start"
        }
    }

    @Test("A collapsed message that failed starts afresh when it is opened, and closing it while it loads is safe")
    func collapsed() async throws {
        let app = try App()
        try await app.connect()
        // The last is all there, so the earlier one is fetched in the background, and fails silently.
        try app.store(email("a"), email("b", at: 1_750_000_100, fetched: true, text: "Second"))
        let window = try open(app)
        defer { window.isHidden = true }
        try await waitUntil { await shown("b", in: window) == "|Second" }
        try await waitUntil { app.asked.contains(["a"]) }
        #expect(await shown("a", in: window) == "collapsed")

        app.answer(.fail, delay: 0.5)
        let toggle = "[data-fm-email-id=\"a\"] .fm-collapsed-link"
        await tap(toggle, in: window)
        try await waitUntil { await shown("a", in: window) == "loading" }
        // Closed, and still closed once the download fails.
        await tap("[data-fm-email-id=\"a\"] .fm-expanded-toggle", in: window)
        try await waitUntil { await shown("a", in: window) == "collapsed" }
        try await Task.sleep(for: .seconds(1))
        #expect(await shown("a", in: window) == "collapsed")

        await tap(toggle, in: window)
        try await waitUntil { await shown("a", in: window) == "loading" }
        try await waitUntil { await shown("a", in: window).hasPrefix(Self.failedNote) }

        // Only that message is asked for.
        let before = app.asked.count
        app.answer(.whole)
        await tap("[data-fm-email-id=\"a\"] .fm-body-note a", in: window)
        try await waitUntil { await shown("a", in: window) == "|a: \(Self.whole)" }
        #expect(Array(app.asked.dropFirst(before)) == [["a"]])
    }

    @Test("A body arriving above what is being read doesn't move it")
    func keepsScrollPosition() async throws {
        let app = try App()
        try await app.connect()
        let long = (1...200).map { "<p>Line \($0)</p>" }.joined()
        var unread = email("a", preview: String(repeating: "Start ", count: 40))
        unread.keywordsJson = "{}"
        var second = email("b", at: 1_750_000_100, fetched: true, html: long)
        second.keywordsJson = "{}"
        try app.store(unread, second)
        let window = try open(app)
        defer { window.isHidden = true }
        try await waitUntil { await shown("a", in: window).hasPrefix(Self.failedNote) }

        let top = "Math.round(document.querySelector('[data-fm-email-id=\"b\"]').getBoundingClientRect().top)"
        // Again if the thread only then scrolls to where it opens.
        try await waitUntil {
            _ = await evaluate("window.scrollTo(0, document.querySelector('[data-fm-email-id=\"b\"]').offsetTop + 300)", in: window)
            try await Task.sleep(for: .milliseconds(300))
            return try #require(await evaluate(top, in: window) as? Int) < -200
        }
        let before = try #require(await evaluate(top, in: window) as? Int)

        app.answer(.whole)
        app.environment.networkDidChange(isOffline: true)
        try await waitUntil { await shown("a", in: window).contains("when you’re back online") }
        app.environment.networkDidChange(isOffline: false)
        try await waitUntil { await shown("a", in: window) == "|a: \(Self.whole)" }
        try await Task.sleep(for: .milliseconds(300))
        let after = try #require(await evaluate(top, in: window) as? Int)
        #expect(abs(after - before) <= 2)
    }

    @Test("Other changes to the thread don't ask again, nor turn a message that is gone into one that will load", arguments: [false, true])
    func unrelatedChanges(isGone: Bool) async throws {
        let app = try App()
        try await app.connect()
        app.answer(isGone ? .notFound : .fail)
        try app.store(email())
        let window = try open(app)
        defer { window.isHidden = true }
        let note = isGone ? "This is only a preview. The message is no longer on the server." : Self.failedNote
        try await waitUntil { await shown(in: window).hasPrefix(note) }
        // The thread's own mark as read may still be under way.
        try await Task.sleep(for: .milliseconds(300))

        app.answer(.fail)
        let before = app.asked.count
        try await app.environment.database.writer.write { db in
            try db.execute(sql: "UPDATE emails SET keywordsJson = '{\"$seen\":true,\"$flagged\":true}' WHERE id = 'm'")
        }
        try await Task.sleep(for: .milliseconds(500))
        #expect(app.asked.count == before)
        guard isGone else { return }
        app.environment.networkDidChange(isOffline: true)
        app.environment.networkDidChange(isOffline: false)
        app.environment.networkDidChange(isOffline: true)
        try await Task.sleep(for: .milliseconds(500))
        #expect(app.asked.count == before)
        #expect(await shown(in: window).hasPrefix(note))
    }

    @Test("A body that comes some other way takes the note away, and the page is kept for reopening")
    func arrivesOtherwise() async throws {
        let app = try App()
        try await app.connect()
        try app.store(email())
        let window = try open(app)
        defer { window.isHidden = true }
        try await waitUntil { await shown(in: window).hasPrefix(Self.failedNote) }
        try await app.environment.database.writer.write { db in
            try db.execute(sql: "UPDATE emails SET bodyFetched = 1, textBody = 'Backfilled' WHERE id = 'm'")
        }
        try await waitUntil { await shown(in: window) == "|Backfilled" }
        let stored = try await app.environment.database.reader.read { db in
            try ThreadContent.fetch(accountId: Self.accountId, threadId: "t", in: db)
        }
        let compact = window.traitCollection.horizontalSizeClass == .compact
        let dark = window.traitCollection.userInterfaceStyle == .dark
        let key = ThreadRenderState(
            settings: ThreadRenderSettings(environment: app.environment, isDarkMode: dark, isCompactWidth: compact),
            threadId: "t", emails: stored.emails, mailboxes: stored.mailboxes, expandedIds: ["m"]
        ).cacheKey
        try await waitUntil { ThreadDocumentRenderCache.shared.document(for: AnyHashable(key)) != nil }
    }

    @Test("Reopened offline again and again, it never stays loading")
    func reopenedQuickly() async throws {
        let app = try App()
        try await app.connect()
        try app.store(email())
        app.environment.networkDidChange(isOffline: true)
        for _ in 0..<8 {
            let window = try open(app)
            try await waitUntil { await shown(in: window).contains("when you’re back online") }
            window.isHidden = true
            window.rootViewController = nil
        }
    }

    @Test("Switching threads while bodies load leaves each with its own outcome")
    func switchingThreads() async throws {
        let app = try App()
        try await app.connect()
        try app.store(email(), email("n", threadId: "u"))
        app.answer(.fail, delay: 0.4)
        let selection = Selection()
        let window = try open(app, selection: selection)
        defer { window.isHidden = true }
        for threadId in ["u", "t", "u", "t"] {
            try await Task.sleep(for: .milliseconds(150))
            selection.threadId = threadId
        }
        try await waitUntil { await shown("m", in: window).hasPrefix(Self.failedNote) }
        app.answer(.whole)
        selection.threadId = "u"
        try await waitUntil { await shown("n", in: window) == "|n: \(Self.whole)" }
        selection.threadId = "t"
        try await waitUntil { await shown("m", in: window) == "|m: \(Self.whole)" }
    }

    // MARK: - The appearance

    /// Long enough that its render is still under way when the appearance changes back.
    private func longEmail(isRead: Bool = true) -> EmailRecord {
        let html = (0..<6000).map { "<p style=\"color:#123456;background:#fefefe\">Paragraph <b>\($0)</b></p>" }.joined()
        return EmailRecord(
            accountId: Self.accountId, id: "long", threadId: "t", receivedAt: 1, subject: "Long",
            keywordsJson: isRead ? #"{"$seen":true}"# : "{}", bodyFetched: true, htmlBody: html
        )
    }

    /// "light" or "dark", as the page was rendered.
    private func scheme(in window: UIWindow) async -> String? {
        await evaluate("document.querySelector('meta[name=\"color-scheme\"]').content", in: window) as? String
    }

    @Test("An appearance that comes and goes while its page is rendered leaves the page alone", arguments: [false, true])
    func appearanceChangesBack(startsDark: Bool) async throws {
        let app = try App()
        try app.store(longEmail())
        try await app.connect()
        let window = try open(app)
        defer { window.isHidden = true }
        let (style, other): (UIUserInterfaceStyle, UIUserInterfaceStyle) = startsDark ? (.dark, .light) : (.light, .dark)
        window.overrideUserInterfaceStyle = style
        try await waitUntil { await scheme(in: window)?.hasPrefix(startsDark ? "dark" : "light") == true }
        try await Task.sleep(for: .milliseconds(500))
        _ = await evaluate("window.samePage = true", in: window)

        window.overrideUserInterfaceStyle = other
        try await Task.sleep(for: .milliseconds(60))
        window.overrideUserInterfaceStyle = style
        try await Task.sleep(for: .seconds(3))
        #expect(await evaluate("window.samePage === true", in: window) as? Bool == true)

        // One that stays is followed.
        window.overrideUserInterfaceStyle = other
        try await waitUntil { await scheme(in: window)?.hasPrefix(startsDark ? "light" : "dark") == true }
    }

    @Test("A first page that is out of date is replaced though the appearance comes and goes")
    func appearanceChangesBackOverOutdatedPage() async throws {
        let app = try App()
        try await app.connect()
        // Arrives while the first page, which is without it, is rendered.
        app.answer(.whole, delay: 0.2)
        // Unread, both are open.
        try app.store(longEmail(isRead: false), EmailRecord(
            accountId: Self.accountId, id: "m", threadId: "t", receivedAt: 2, subject: "Long",
            preview: "Only the start", keywordsJson: "{}"
        ))
        let window = try open(app)
        defer { window.isHidden = true }
        window.overrideUserInterfaceStyle = .light
        try await waitUntil { await !shown(in: window).isEmpty }
        #expect(await shown(in: window) != "|m: \(Self.whole)")

        window.overrideUserInterfaceStyle = .dark
        try await Task.sleep(for: .milliseconds(60))
        window.overrideUserInterfaceStyle = .light
        try await waitUntil { await shown(in: window) == "|m: \(Self.whole)" }
        #expect(await scheme(in: window)?.hasPrefix("light") == true)
    }

    // MARK: - The page

    @Test("Updates made before the page is there wait for it, and only those for its document")
    func updatesBeforePage() async throws {
        let app = try App()
        let state = try state(email(fetched: true, text: "Old"))
        let old = ThreadHTMLDocumentBuilder.render(state.renderInput())
        let document = ThreadHTMLDocumentBuilder.render(state.renderInput())
        let controller = ThreadWebViewController()
        func update(_ text: String) {
            controller.updateMessageBody(
                emailId: "m", mainBodyShadowHTML: "<div class=\"fm-email-root\">\(text)</div>",
                quotedBodyShadowHTML: nil, hasQuotedText: false, showQuotedText: false, isForceLightCard: false
            )
        }
        func page(_ document: RenderedThreadDocument, key: String) -> some View {
            ThreadWebView(
                threadId: "t", documentKey: key, actionNonce: document.actionNonce, page: document.page, dates: DateDisplay(),
                inlineParts: [], webViewPool: app.environment.webViewPool,
                attachmentCache: app.environment.attachmentCache, syncEngine: nil, controller: controller,
                onAction: { _ in }, onExternalLink: { _ in }, onBuildMessageMenu: { _ in nil }
            )
        }
        controller.showDocument(nonce: old.actionNonce)
        update("For the old one")
        controller.toggleRecipients(emailId: "m", expanded: true)
        controller.showDocument(nonce: document.actionNonce)
        update("New")
        controller.toggleQuoted(emailId: "m", expanded: true)
        controller.toggleMessageExpanded(emailId: "m", expanded: false)

        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        let host = UIHostingController(rootView: AnyView(page(document, key: "1")))
        window.rootViewController = host
        window.isHidden = false
        defer { window.isHidden = true }
        try await waitUntil { await shown(in: window) == "collapsed" }
        controller.toggleMessageExpanded(emailId: "m", expanded: true)
        try await waitUntil { await shown(in: window) == "|New" }
        #expect(await evaluate("document.querySelector('.is-recipients-open') === null", in: window) as? Bool == true)

        // Another document is up, but the page still has the last.
        controller.showDocument(nonce: old.actionNonce)
        update("Newer")
        host.rootView = AnyView(page(old, key: "2"))
        try await waitUntil { await shown(in: window) == "|Newer" }
    }

    @Test("The previous document finishing before the next one starts to load isn't taken for the next", arguments: [false, true])
    func previousDocumentFinishesLate(isPageAsked: Bool) async throws {
        let app = try App()
        _ = try await app.environment.webViewPool.awaitContentRuleList()
        let state = try state(email(fetched: true, text: "Old"))
        let previous = ThreadHTMLDocumentBuilder.render(state.renderInput())
        let next = ThreadHTMLDocumentBuilder.render(state.renderInput())
        let controller = ThreadWebViewController()
        @MainActor final class Loaded { var nonces: [String] = [] }
        let loaded = Loaded()
        func page(_ document: RenderedThreadDocument) -> ThreadWebView {
            ThreadWebView(
                threadId: "t", documentKey: document.actionNonce, actionNonce: document.actionNonce,
                page: document.page, dates: DateDisplay(), inlineParts: [], webViewPool: app.environment.webViewPool,
                attachmentCache: app.environment.attachmentCache, syncEngine: nil, controller: controller,
                onAction: { _ in }, onExternalLink: { _ in }, onBuildMessageMenu: { _ in nil },
                onDocumentLoaded: { [nonce = document.actionNonce] in loaded.nonces.append(nonce) }
            )
        }
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.isHidden = false
        defer { window.isHidden = true }
        let container = ThreadWebView.ContainerView(frame: window.bounds)
        window.addSubview(container)

        controller.showDocument(nonce: previous.actionNonce)
        let coordinator = page(previous).makeCoordinator()
        coordinator.attach(to: container)
        defer { coordinator.releaseWebView() }
        let webView = try #require(webView(in: window))
        #expect(webView.isLoading)

        // Shown while the coordinator is dealing with the previous document's finish. Before the next one
        // starts to load, the scroll position takes a round trip to the page.
        func showNext() {
            controller.showDocument(nonce: next.actionNonce)
            controller.updateMessageBody(
                emailId: "m", mainBodyShadowHTML: "<div class=\"fm-email-root\">New</div>",
                quotedBodyShadowHTML: nil, hasQuotedText: false, showQuotedText: false, isForceLightCard: false
            )
            coordinator.parent = page(next)
            coordinator.syncIfNeeded()
        }
        var isNextShown = false
        let observation = webView.observe(\.isLoading, options: [.new]) { _, change in
            MainActor.assumeIsolated {
                guard change.newValue == false, !isNextShown else { return }
                isNextShown = true
                if isPageAsked {
                    // Two turns on, the coordinator has asked the page which document it has, and no answer
                    // can have come yet.
                    Task { Task { showNext() } }
                } else {
                    // In the very call that says the previous one is done, which the coordinator acts on later.
                    showNext()
                }
            }
        }
        defer { observation.invalidate() }

        try await waitUntil {
            let isNext = await evaluate("document.documentElement.outerHTML.includes('\(next.actionNonce)')", in: window)
            return isNext as? Bool == true && !webView.isLoading && !loaded.nonces.isEmpty
        }
        try await waitUntil { await shown(in: window) == "|New" }
        // Once, and for the document that is there.
        #expect(loaded.nonces == [next.actionNonce])
    }

    // MARK: - Compose

    private func compose(_ mode: ComposeMode, in app: App) async -> ComposeViewModel {
        let viewModel = ComposeViewModel(context: ComposeContext(mode: mode))
        await viewModel.loadInitialData(environment: app.environment)
        return viewModel
    }

    private func draftCount(in app: App) throws -> Int {
        try app.environment.database.reader.read { try LocalDraftRecord.fetchCount($0) }
    }

    @Test("A reply or forward waits for the whole message", arguments: [false, true])
    func quoting(isForward: Bool) async throws {
        let app = try App()
        try await app.connect()
        try app.store(email())
        let viewModel = await compose(isForward ? .forward(emailId: "m") : .reply(emailId: "m"), in: app)
        #expect(viewModel.phase == .missing(.failed))
        #expect(!viewModel.canSend && !viewModel.isReady && viewModel.bodyMarkdown.isEmpty)

        app.answer(.cutOff)
        await viewModel.retry(environment: app.environment)
        #expect(viewModel.phase == .missing(.failed))
        app.environment.networkDidChange(isOffline: true)
        await viewModel.retry(environment: app.environment)
        #expect(viewModel.phase == .missing(.offline))
        app.environment.networkDidChange(isOffline: false)

        app.answer(.whole)
        await viewModel.retry(environment: app.environment)
        #expect(viewModel.phase == .ready && viewModel.canSend && viewModel.isReady)
        #expect(viewModel.bodyMarkdown.contains(Self.whole) && viewModel.bodyHTMLInner.contains(Self.whole))
        #expect(!viewModel.bodyMarkdown.contains("Only the start"))
    }

    @Test("An original that is gone is not promised for later")
    func originalNotFound() async throws {
        let app = try App()
        try await app.connect()
        app.answer(.notFound)
        try app.store(email())
        let viewModel = await compose(.reply(emailId: "m"), in: app)
        #expect(viewModel.phase == .missing(.notFound) && viewModel.canReplyWithoutQuoting)
        app.environment.networkDidChange(isOffline: true)
        await viewModel.connectionChanged(environment: app.environment)
        #expect(viewModel.phase == .missing(.notFound))
    }

    @Test("A reply can go without the quote, even while waiting, and says nothing of the preview; a forward can't")
    func withoutQuoting() async throws {
        let app = try App()
        try await app.connect()
        try app.store(email())
        app.answer(.whole, delay: 0.5)
        let viewModel = ComposeViewModel(context: ComposeContext(mode: .reply(emailId: "m")))
        let loading = Task { await viewModel.loadInitialData(environment: app.environment) }
        try await waitUntil { viewModel.phase == .loading && viewModel.canReplyWithoutQuoting }
        await viewModel.replyWithoutQuoting(environment: app.environment)
        #expect(viewModel.canSend && viewModel.toRecipients.map(\.email) == ["friend@example.test"])
        viewModel.bodyMarkdown = "Typed meanwhile"
        await loading.value
        #expect(viewModel.bodyMarkdown == "Typed meanwhile" && viewModel.canSend)

        app.answer(.fail)
        try app.store(email("n"))
        let forward = await compose(.forward(emailId: "n"), in: app)
        #expect(forward.phase == .missing(.failed) && !forward.canReplyWithoutQuoting)
    }

    @Test("A draft whose body isn't here can't be edited or saved over", arguments: [false, true])
    func draft(isStored: Bool) async throws {
        let app = try App()
        try await app.connect()
        if isStored {
            try app.store(email())
        }
        let viewModel = await compose(.editDraft(localDraftId: nil, serverEmailId: "m"), in: app)
        #expect(viewModel.phase == .missing(.failed))
        await viewModel.close(.save, environment: app.environment)
        viewModel.scheduleAutoSave(environment: app.environment)
        try await Task.sleep(for: .milliseconds(700))
        #expect(try draftCount(in: app) == 0 && !viewModel.isDirty)

        guard isStored else { return }
        app.answer(.whole)
        await viewModel.retry(environment: app.environment)
        #expect(viewModel.bodyMarkdown == "m: \(Self.whole)" && viewModel.canSend)
    }

    @Test("Until it is ready nothing is filled in or possible, and then everything at once", arguments: [
        ComposeMode.new, .reply(emailId: "m"), .replyAll(emailId: "m"), .forward(emailId: "m"),
        .editDraft(localDraftId: nil, serverEmailId: "m"),
    ])
    func readyInOneStep(mode: ComposeMode) async throws {
        let app = try App()
        try await app.connect()
        var stored = email(fetched: true, text: Self.whole)
        stored.messageIdHeader = "<m@example.test>"
        if case .editDraft = mode {
            // A draft is the user's own.
            stored.fromJson = StorageJSON.encode([EmailAddressValue(email: "me@example.test")])
        }
        try app.store(stored)
        try await app.environment.database.writer.write { db in
            try IdentityRecord(
                accountId: Self.accountId, id: "i", email: "me@example.test", textSignature: "Regards"
            ).insert(db)
        }
        let viewModel = ComposeViewModel(context: ComposeContext(mode: mode))
        let loading = Task { await viewModel.loadInitialData(environment: app.environment) }
        while !viewModel.isReady {
            #expect(!viewModel.canSend && !viewModel.beginSendPreparation())
            #expect(viewModel.identities.isEmpty && !viewModel.hasAnyContent && viewModel.subject.isEmpty)
            viewModel.handleEditorContentChange(
                SquireSnapshot(html: "early", plainText: "early", isEmpty: false), environment: app.environment
            )
            await viewModel.close(.save, environment: app.environment)
            #expect(!viewModel.isDirty && viewModel.bodyMarkdown.isEmpty)
            await Task.yield()
        }
        // The first moment it can be typed in.
        #expect(viewModel.canSend && viewModel.selectedIdentity?.id == "i")
        switch mode {
        case .new, .mailto:
            #expect(viewModel.bodyMarkdown.contains("Regards"))
        case .reply, .replyAll:
            #expect(viewModel.toRecipients.map(\.email) == ["friend@example.test"])
            #expect(viewModel.threadingContext.inReplyTo == ["m@example.test"])
            #expect(viewModel.bodyMarkdown.contains(Self.whole))
        case .forward:
            #expect(viewModel.subject == "Fwd: Plans" && viewModel.bodyMarkdown.contains(Self.whole))
        case .editDraft:
            #expect(viewModel.serverEmailId == "m" && viewModel.bodyMarkdown == Self.whole)
        }
        viewModel.bodyMarkdown = "Typed"
        await loading.value
        #expect(viewModel.bodyMarkdown == "Typed")
        #expect(try await app.environment.database.reader.read { try LocalDraftRecord.fetchCount($0) } == 0)
    }

    @Test("The editor's page can't be typed in before it has its text", arguments: [
        ComposeMode.new, .reply(emailId: "m"),
    ])
    func editorWaitsForText(mode: ComposeMode) async throws {
        let app = try App()
        try await app.connect()
        try app.store(email(fetched: true, text: Self.whole))
        let viewModel = ComposeViewModel(context: ComposeContext(mode: mode))
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIHostingController(
            rootView: SquireEditorView(viewModel: viewModel, onEditorFocus: {}).environment(app.environment)
        )
        window.isHidden = false
        defer { window.isHidden = true }
        // The page is there first, as when the original has to be downloaded.
        try await waitUntil { viewModel.editorController.isReady }
        let page = try #require(webView(in: window))
        #expect(page.alpha == 0)

        await viewModel.loadInitialData(environment: app.environment)
        try await waitUntil { page.alpha == 1 }
        let text = await viewModel.editorController.captureSnapshot()?.plainText
        #expect(text?.contains(Self.whole) == (mode != .new))
    }

    @Test("Tapping Reply Without Quoting twice doesn't replace what was typed after the first")
    func withoutQuotingTwice() async throws {
        let app = try App()
        try await app.connect()
        try app.store(email())
        let viewModel = await compose(.reply(emailId: "m"), in: app)
        let taps = (0..<2).map { _ in Task { await viewModel.replyWithoutQuoting(environment: app.environment) } }
        while !viewModel.isReady {
            await Task.yield()
        }
        viewModel.bodyMarkdown = "Typed"
        for tap in taps {
            await tap.value
        }
        #expect(viewModel.bodyMarkdown == "Typed" && viewModel.isReady)
    }

    @Test("Reconnecting while the original loads asks again if that fails")
    func reconnectWhileLoading() async throws {
        let app = try App()
        try await app.connect()
        try app.store(email())
        app.answer(.fail, delay: 0.5)
        let viewModel = ComposeViewModel(context: ComposeContext(mode: .reply(emailId: "m")))
        let loading = Task { await viewModel.loadInitialData(environment: app.environment) }
        try await waitUntil { app.asked.count == 1 }
        for isOffline in [true, false] {
            app.environment.networkDidChange(isOffline: isOffline)
            await viewModel.connectionChanged(environment: app.environment)
        }
        app.answer(.whole)
        await loading.value
        #expect(viewModel.isReady && viewModel.bodyMarkdown.contains(Self.whole))
        #expect(app.asked.count == 2)
    }

    @Test("A canceled scheduled message is rebuilt from its body or not at all")
    func scheduled() {
        #expect(ScheduledSubmissionsView.restoredBody(of: email()) == nil)
        #expect(ScheduledSubmissionsView.restoredBody(of: email(fetched: true, text: Self.whole))?.markdown == Self.whole)
    }
}
