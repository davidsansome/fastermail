import DesignSystem
import Foundation
import GRDB
import Observation
import Storage
import SwiftUI
import Synchronization
import Testing
import UIKit
import WebKit
@testable import Fastermail

private let utc = TimeZone(identifier: "UTC")!
private let evening = "2025-12-24T18:36:00Z"

private func at(_ text: String) -> Date {
    try! Date(text, strategy: .iso8601)
}

private func seen(_ now: String, _ zone: TimeZone = utc, _ locale: String = "en_US") -> DateDisplay {
    DateDisplay(now: at(now), calendar: Calendar(identifier: .gregorian), timeZone: zone, locale: Locale(identifier: locale))
}

/// Times have a narrow space before "PM".
private func plain(_ text: String?) -> String? {
    text?.replacingOccurrences(of: "\u{202F}", with: " ")
}

@Suite("Dates follow the day")
@MainActor
struct CurrentDatesTests {
    @Test("A date is written by the day it is seen from", arguments: [
        ("2025-12-24T23:59:59Z", "6:36 PM", "6:36 PM", "6:36 PM"),
        ("2025-12-25T00:00:00Z", "Yesterday", "Dec 24", "Dec 24"),
        ("2025-12-26T00:00:00Z", "Dec 24", "Dec 24", "Dec 24"),
        ("2025-12-31T23:59:59Z", "Dec 24", "Dec 24", "Dec 24"),
        ("2026-01-01T00:00:00Z", "Dec 24, 2025", "Dec 24, 2025", "12/24/25"),
        // The clock set back.
        ("2025-12-23T12:00:00Z", "Dec 24", "Dec 24", "Dec 24"),
    ])
    func midnight(now: String, list: String, conversation: String, search: String) {
        let dates = seen(now)
        #expect(plain(dates.compact(at(evening), .threadList)) == list)
        #expect(plain(dates.compact(at(evening), .conversation)) == conversation)
        #expect(plain(dates.compact(at(evening), .search)) == search)
        #expect(plain(dates.full(at(evening))) == "Dec 24, 2025 at 6:36 PM")
    }

    @Test("New Year's Eve is yesterday on New Year's Day")
    func yesterdayLastYear() {
        #expect(seen("2026-01-01T08:00:00Z").compact(at("2025-12-31T20:00:00Z"), .threadList) == "Yesterday")
    }

    @Test("Days of 23 and 25 hours, and one that starts at one o'clock")
    func daylightSaving() throws {
        let london = try #require(TimeZone(identifier: "Europe/London"))
        // The clocks go back on 26 October 2025: the day starts at 23:00Z and ends 25 hours later.
        #expect(plain(seen("2025-10-26T23:30:00Z", london).compact(at("2025-10-25T23:30:00Z"), .threadList)) == "12:30 AM")
        #expect(seen("2025-10-27T00:00:00Z", london).compact(at("2025-10-25T23:30:00Z"), .threadList) == "Yesterday")
        #expect(seen("2025-10-27T00:00:00Z", london).compact(at("2025-10-25T22:30:00Z"), .threadList) == "Oct 25")
        // They go forward on 30 March 2025, a day of 23 hours.
        #expect(seen("2025-03-30T23:00:00Z", london).compact(at("2025-03-30T00:00:00Z"), .threadList) == "Yesterday")
        #expect(seen("2025-03-30T23:00:00Z", london).compact(at("2025-03-29T23:59:00Z"), .threadList) == "Mar 29")
        // At midnight in São Paulo, so 4 November 2018 starts at 1:00.
        let saoPaulo = try #require(TimeZone(identifier: "America/Sao_Paulo"))
        #expect(seen("2018-11-04T03:00:00Z", saoPaulo).compact(at("2018-11-04T02:59:00Z"), .threadList) == "Yesterday")
        #expect(seen("2018-11-05T02:00:00Z", saoPaulo).compact(at("2018-11-04T03:00:00Z"), .threadList) == "Yesterday")
        #expect(seen("2018-11-05T02:00:00Z", saoPaulo).compact(at("2018-11-04T02:59:00Z"), .threadList) == "Nov 3")
    }

    @Test("The time zone and locale decide the day, the time and the format")
    func zoneAndLocale() throws {
        let now = "2025-12-24T20:00:00Z"
        let tokyo = try #require(TimeZone(identifier: "Asia/Tokyo"))
        #expect(plain(seen(now, tokyo).compact(at(evening), .conversation)) == "3:36 AM")
        #expect(seen(now, tokyo).compact(at("2025-12-24T14:59:00Z"), .threadList) == "Yesterday")
        #expect(seen(now, utc, "en_GB").compact(at(evening), .conversation) == "18:36")
        #expect(seen(now, utc, "en_GB").compact(at("2025-12-23T12:00:00Z"), .conversation) == "23 Dec")

        var clock24 = Locale.Components(identifier: "en_US")
        clock24.hourCycle = .zeroToTwentyThree
        let with24 = DateDisplay(
            now: at(now), calendar: Calendar(identifier: .gregorian), timeZone: utc, locale: Locale(components: clock24)
        )
        #expect(with24 != seen(now))
        #expect(with24.compact(at(evening), .conversation) == "18:36")
        #expect(with24.full(at(evening)) == "Dec 24, 2025 at 18:36")
    }

    @Test("Suggested times to send at follow the zone and the clock's format, and are what a tap chooses")
    func suggestions() throws {
        func presets(_ dates: DateDisplay, _ now: String) -> [String: ScheduledSendPreset] {
            Dictionary(uniqueKeysWithValues: ScheduledSendPreset.presets(
                now: at(now), maxDelayedSendSeconds: 0, dates: dates
            ).map { ($0.id, $0) })
        }
        let now = "2025-12-24T20:00:00Z"
        let tokyo = try #require(TimeZone(identifier: "Asia/Tokyo"))
        #expect(plain(presets(seen(now), now)["tomorrow-morning"]?.subtitle) == "Thu, Dec 25 at 8:00 AM")
        #expect(presets(seen(now, utc, "en_GB"), now)["tomorrow-afternoon"]?.subtitle == "Thu, Dec 25 at 13:00")
        // It is already the 25th there.
        let abroad = seen(now, tokyo)
        #expect(plain(presets(abroad, now)["tomorrow-morning"]?.subtitle) == "Fri, Dec 26 at 8:00 AM")
        #expect(ScheduledSendPreset.resolvedDate(
            forPresetId: "tomorrow-morning", now: at(now), maxDelayedSendSeconds: 0, dates: abroad
        ) == at("2025-12-25T23:00:00Z"))
    }

    // MARK: - The one place that knows

    /// A device whose clock and settings are the test's.
    @MainActor
    private final class Device {
        let center = NotificationCenter()
        var now = seen("2025-12-24T20:00:00Z")
        private(set) lazy var dates = CurrentDates(notificationCenter: center) { [unowned self] in now }

        func become(_ dates: DateDisplay, _ name: Notification.Name = .NSCalendarDayChanged) {
            now = dates
            center.post(name: name, object: nil)
        }
    }

    @Test("Every change of day, clock, zone and format is noticed, also on return from suspension", arguments: [
        Notification.Name.NSCalendarDayChanged, UIApplication.significantTimeChangeNotification,
        .NSSystemTimeZoneDidChange, NSLocale.currentLocaleDidChangeNotification,
        UIApplication.willEnterForegroundNotification,
    ])
    func notices(name: Notification.Name) {
        let device = Device()
        _ = device.dates.display
        let next = seen("2025-12-25T00:00:00Z")
        device.become(next, name)
        #expect(device.dates.display == next)
    }

    @Test("Nobody is told anything while dates read the same")
    func silentOnTheSameDay() {
        let device = Device()
        let told = Mutex(false)
        withObservationTracking { _ = device.dates.display } onChange: { told.withLock { $0 = true } }
        device.become(seen("2025-12-24T23:59:59Z"))
        device.become(seen("2025-12-24T00:00:00Z"), UIApplication.willEnterForegroundNotification)
        #expect(!told.withLock { $0 })
        device.become(seen("2025-12-25T00:00:00Z"))
        #expect(told.withLock { $0 })
    }

    // MARK: - The list

    @Test("At midnight the list's rows keep their cells, the scroll position and all but the date")
    func listAtMidnight() async throws {
        let controller = ThreadListCollectionViewController()
        let window = try window(controller)
        defer { window.isHidden = true }
        let allRows = (0..<60).map { index in
            ThreadRowModel(
                threadId: "t\(index)", latestEmailId: "t\(index)", senderText: "Sender", avatarInitials: "S",
                avatarColorToken: ThemePalette.labelColor(at: 0), subject: "Subject \(index)", preview: "Preview",
                latestReceivedAt: at(evening).timeIntervalSince1970, messageCount: 1, unreadCount: 0, isUnread: false,
                isPinned: false, hasAttachment: false, labels: [], allMailboxIds: []
            )
        }
        var reports = 0
        func apply(_ dates: DateDisplay, rows: [ThreadRowModel]? = nil) {
            controller.applyState(
                pinned: [], regular: rows ?? allRows, dates: dates, activeThreadId: nil, isMultiSelectMode: false,
                selectedThreadIds: [], isLoadingOlderRemote: false, hasMoreLocalPages: false, canLoadOlder: false,
                destinationKey: "inbox",
                swipeConfig: ThreadListSwipeConfig(
                    leading: .none, trailingPrimary: .none, trailingSecondary: .none, isTrashOrJunk: false, canArchive: false
                ),
                callbacks: ThreadListCollectionCallbacks(
                    onSelectThread: { _ in }, onToggleMultiSelect: { _ in }, onSwipeAction: { _, _ in false },
                    onPullToRefresh: { $0() }, onReachBottom: {}, onVisibleThreadsChanged: { _ in reports += 1 }
                )
            )
        }
        apply(seen("2025-12-24T20:00:00Z"))
        window.layoutIfNeeded()
        let list = try #require(find(UICollectionView.self, in: window))
        list.scrollToItem(at: IndexPath(item: 30, section: 0), at: .top, animated: false)
        window.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(300))
        func cells() -> [String: UICollectionViewCell] {
            Dictionary(uniqueKeysWithValues: list.visibleCells.map { ($0.accessibilityIdentifier ?? "", $0) })
        }
        let before = cells()
        let offset = list.contentOffset
        let reported = reports
        #expect(!before.isEmpty && before.values.allSatisfy { plain($0.accessibilityLabel)!.hasSuffix("6:36 PM") })

        apply(seen("2025-12-24T23:59:00Z"))
        #expect(controller.snapshotApplyCount == 1)

        apply(seen("2025-12-25T00:00:00Z"))
        window.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(300))
        #expect(controller.snapshotApplyCount == 2)
        #expect(cells() == before)
        #expect(before.values.allSatisfy { $0.accessibilityLabel!.hasSuffix("Yesterday") })
        #expect(list.contentOffset == offset)
        // The rows are the same, so there is nothing to prepare.
        #expect(reports == reported)
        // Nor do the cells made ready off screen keep the old day.
        list.scrollToItem(at: IndexPath(item: 59, section: 0), at: .bottom, animated: false)
        window.layoutIfNeeded()
        #expect(cells().values.allSatisfy { $0.accessibilityLabel!.hasSuffix("Yesterday") })

        // With other rows at the same time, it is still one change.
        apply(seen("2025-12-26T00:00:00Z"), rows: Array(allRows.dropLast()))
        window.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(300))
        #expect(controller.snapshotApplyCount == 3)
        #expect(cells().values.allSatisfy { $0.accessibilityLabel!.hasSuffix("Dec 24") })
    }

    @Test("The list on screen takes the new day without reading the database")
    func listOnScreen() async throws {
        let reads = Mutex(0)
        var configuration = Configuration()
        configuration.prepareDatabase { db in
            db.trace { if "\($0)".contains("thread_mailbox_summaries") { reads.withLock { $0 += 1 } } }
        }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("dates-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let database = try AppGroupDatabase.openMainApp(
            at: directory.appendingPathComponent("db.sqlite"), observesSuspensionNotifications: false,
            observesDarwinChanges: false, configuration: configuration
        )
        try await database.writer.write { db in
            try db.execute(sql: "INSERT INTO mailboxes (accountId, id, name, role) VALUES ('acc', 'in', 'Inbox', 'inbox')")
            try EmailRecord(
                accountId: "acc", id: "e", threadId: "t", receivedAt: at(evening).timeIntervalSince1970,
                subject: "Subject", mailboxIdsJson: #"{"in":true}"#
            ).upsert(in: db, syncMailboxIndex: true)
            try ThreadSummaryProjector().recompute(accountId: "acc", threadIds: ["t"], in: db)
        }
        let device = Device()
        let environment = try environment(database, directory, device)
        environment.start()
        let window = try window(UIHostingController(rootView:
            NavigationStack { ThreadListView(destination: .mailbox(id: "in")) }
                .environment(environment)
                .environment(environment.router)))
        defer { window.isHidden = true }
        func label() -> String {
            plain(find(ThreadListCell.self, in: window)?.accessibilityLabel) ?? ""
        }
        try await wait { label().hasSuffix("6:36 PM") }
        try await Task.sleep(for: .milliseconds(500))
        let readsBefore = reads.withLock { $0 }

        device.become(seen("2025-12-25T00:00:00Z"))
        try await wait { label().hasSuffix("Yesterday") }
        try await Task.sleep(for: .milliseconds(300))
        #expect(reads.withLock { $0 } == readsBefore)
    }

    // MARK: - A conversation

    private func environment(
        _ database: AppGroupDatabase, _ directory: URL, _ device: Device
    ) throws -> AppEnvironment {
        let keychain = InMemoryKeychain()
        try keychain.setString("tok", forKey: AppEnvironment.CredentialKey.apiToken)
        try keychain.setString("acc", forKey: AppEnvironment.CredentialKey.accountId)
        try keychain.setString("http://127.0.0.1:1/.well-known/jmap", forKey: AppEnvironment.CredentialKey.sessionURL)
        let environment = AppEnvironment(
            database: database, keychain: keychain,
            attachmentCache: try AttachmentDiskCache(rootDirectory: directory.appendingPathComponent("cache")),
            settings: AppSettings(defaults: UserDefaults(suiteName: "dates-\(UUID().uuidString)")!), router: AppRouter()
        )
        environment.dates = device.dates
        return environment
    }

    private func conversation(_ environment: AppEnvironment) throws -> ThreadRenderState {
        let emails = (0..<3).map { index in
            // Each its own text, or the later ones would be taken for quotes.
            let paragraphs = (0..<80).map { "<p>Paragraph \($0) of \(index), ünïcödé</p>" }.joined()
            return EmailRecord(
                accountId: "acc", id: "m\(index)", threadId: "t",
                receivedAt: at(evening).timeIntervalSince1970 - Double(2 - index) * 86400,
                subject: "Grüße", fromJson: #"[{"name":"Zoë","email":"zoe@example.com"}]"#,
                bodyFetched: true, htmlBody: paragraphs
            )
        }
        var state = try #require(ThreadRenderState.initial(
            threadId: "t", content: ThreadContent(emails: emails, mailboxes: []),
            settings: ThreadRenderSettings(environment: environment, isDarkMode: false, isCompactWidth: true)
        ))
        state = ThreadRenderState(
            settings: state.settings, threadId: "t", emails: emails, mailboxes: [], expandedIds: ["m1", "m2"],
            recipientsOpenIds: ["m2"]
        )
        return state
    }

    private func temporaryEnvironment(_ device: Device) throws -> AppEnvironment {
        try environment(
            .openInMemory(), FileManager.default.temporaryDirectory.appendingPathComponent("dates-\(UUID().uuidString)"), device
        )
    }

    @Test("A document rendered before midnight is found and shown with the right dates after it")
    func documentAcrossMidnight() throws {
        let device = Device()
        let state = try conversation(temporaryEnvironment(device))
        let cache = ThreadDocumentRenderCache(capacity: 4)
        cache.store(ThreadHTMLDocumentBuilder.render(state.renderInput()), for: AnyHashable(state.cacheKey))

        device.become(seen("2025-12-25T00:00:00Z"))
        let page = try #require(cache.document(for: AnyHashable(state.cacheKey))).page
        func times(_ dates: DateDisplay) -> [String] {
            let html = page.dated(dates)
            return html.components(separatedBy: "data-fm-date>").dropFirst().map {
                plain($0.components(separatedBy: "</span>")[0])!
            }
        }
        let newest = times(seen("2025-12-24T20:00:00Z")).suffix(3)
        #expect(newest == ["6:36 PM", "6:36 PM", "Dec 24, 2025 at 6:36 PM"])
        #expect(times(device.dates.display).suffix(3) == ["Dec 24", "Dec 24", "Dec 24, 2025 at 6:36 PM"])
        #expect(times(seen("2026-01-01T00:00:00Z")).suffix(3) == ["Dec 24, 2025", "Dec 24, 2025", "Dec 24, 2025 at 6:36 PM"])
        #expect(times(device.dates.display) == page.dateTexts(device.dates.display).map { plain($0)! })
        #expect(times(device.dates.display).count == 9)
        // The rest of the page is as rendered.
        #expect(page.dated(device.dates.display).components(separatedBy: ", ünïcödé").count == 161)
    }

    @Test("At midnight an open conversation changes its dates and nothing else")
    func conversationAtMidnight() async throws {
        let device = Device()
        let environment = try temporaryEnvironment(device)
        _ = try await environment.webViewPool.awaitContentRuleList()
        let document = ThreadHTMLDocumentBuilder.render(try conversation(environment).renderInput())
        let controller = ThreadWebViewController()
        controller.showDocument(nonce: document.actionNonce)
        var loads = 0
        func page(_ dates: DateDisplay) -> ThreadWebView {
            ThreadWebView(
                threadId: "t", documentKey: "1", actionNonce: document.actionNonce, page: document.page, dates: dates,
                inlineParts: [], webViewPool: environment.webViewPool, attachmentCache: environment.attachmentCache,
                syncEngine: nil, controller: controller, onAction: { _ in }, onExternalLink: { _ in },
                onBuildMessageMenu: { _ in nil }, onDocumentLoaded: { loads += 1 }
            )
        }
        let host = UIHostingController(rootView: page(seen("2025-12-23T20:00:00Z")))
        let window = try window(host)
        defer { window.isHidden = true }
        // Another day begins while the page loads.
        window.layoutIfNeeded()
        host.rootView = page(device.now)
        try await wait { loads == 1 }
        func times() async -> [String] {
            let texts = await evaluate(
                "Array.from(document.querySelectorAll('[data-fm-date]')).map(e => e.textContent)", in: window
            )
            return (texts as? [String] ?? []).map { plain($0)! }
        }
        try await wait { await times().suffix(3) == ["6:36 PM", "6:36 PM", "Dec 24, 2025 at 6:36 PM"] }

        _ = await evaluate("""
            document.body.dataset.same = 'yes';
            var p = document.querySelector('[data-fm-email-id="m1"] .fm-recipient-line');
            getSelection().selectAllChildren(p);
            """, in: window)
        let state = """
            [document.body.dataset.same, Math.round(window.scrollY), getSelection().toString(),
             document.querySelectorAll('.is-expanded').length, document.querySelectorAll('.is-recipients-open').length,
             document.documentElement.scrollHeight].join('|')
            """
        let scrollView = try #require(find(WKWebView.self, in: window)).scrollView
        try await wait { scrollView.contentSize.height > 3000 }
        scrollView.contentOffset.y = 900
        try await wait { (await evaluate("Math.round(window.scrollY)", in: window) as? Int) == 900 }
        let before = await evaluate(state, in: window) as? String
        #expect(before?.hasPrefix("yes|900|") == true && before?.contains("|2|1|") == true)
        #expect(before?.contains("|zoe@example.com|") == true)

        device.become(seen("2025-12-25T00:00:00Z"))
        host.rootView = page(device.dates.display)
        try await wait { await times().suffix(3) == ["Dec 24", "Dec 24", "Dec 24, 2025 at 6:36 PM"] }
        let after = await evaluate(state, in: window) as? String
        #expect(after == before)

        host.rootView = page(seen("2025-12-25T00:00:00Z", TimeZone(identifier: "Asia/Tokyo")!))
        try await wait { await times().suffix(3) == ["3:36 AM", "3:36 AM", "Dec 25, 2025 at 3:36 AM"] }
        let abroad = await evaluate(state, in: window) as? String
        #expect(abroad == before)
        #expect(scrollView.contentOffset.y == 900)
        #expect(loads == 1)
    }

    @Test("Dates that couldn't be written are written when the app becomes active, not before")
    func datesWrittenLater() async throws {
        let device = Device()
        let environment = try temporaryEnvironment(device)
        _ = try await environment.webViewPool.awaitContentRuleList()
        let document = ThreadHTMLDocumentBuilder.render(try conversation(environment).renderInput())
        var loads = 0
        func page(_ dates: DateDisplay) -> ThreadWebView {
            ThreadWebView(
                threadId: "t", documentKey: "1", actionNonce: document.actionNonce, page: document.page, dates: dates,
                inlineParts: [], webViewPool: environment.webViewPool, attachmentCache: environment.attachmentCache,
                syncEngine: nil, controller: ThreadWebViewController(), onAction: { _ in }, onExternalLink: { _ in },
                onBuildMessageMenu: { _ in nil }, onDocumentLoaded: { loads += 1 }
            )
        }
        let host = UIHostingController(rootView: page(device.now))
        let window = try window(host)
        defer { window.isHidden = true }
        try await wait { loads == 1 }
        // One date too many, so the script answers that it did nothing.
        _ = await evaluate("""
            var extra = document.createElement('i'); extra.id = 'extra'; extra.dataset.fmDate = '';
            document.body.append(extra); true
            """, in: window)
        host.rootView = page(seen("2025-12-25T00:00:00Z"))
        try await Task.sleep(for: .milliseconds(300))
        let newest = "Array.from(document.querySelectorAll('.fm-time')).at(-1).textContent"
        _ = await evaluate("document.getElementById('extra').remove(); true", in: window)
        try await Task.sleep(for: .milliseconds(300))
        #expect(plain(await evaluate(newest, in: window) as? String) == "6:36 PM")

        NotificationCenter.default.post(name: UIApplication.didBecomeActiveNotification, object: nil)
        try await wait { await evaluate(newest, in: window) as? String == "Dec 24" }
    }

    // MARK: - Helpers

    private func window(_ controller: UIViewController) throws -> UIWindow {
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = controller
        window.isHidden = false
        return window
    }

    private func find<View: UIView>(_ type: View.Type, in view: UIView) -> View? {
        (view as? View) ?? view.subviews.lazy.compactMap { find(type, in: $0) }.first
    }

    private func evaluate(_ script: String, in window: UIWindow) async -> Any? {
        try? await find(WKWebView.self, in: window)?.evaluateJavaScript(script, in: nil, contentWorld: .defaultClient)
    }

    private func wait(
        sourceLocation: SourceLocation = #_sourceLocation, _ condition: () async -> Bool
    ) async throws {
        for _ in 0..<250 {
            if await condition() { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        Issue.record("Timed out", sourceLocation: sourceLocation)
    }
}
