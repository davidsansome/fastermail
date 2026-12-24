import Foundation
import Storage
import SyncEngine
import Testing
@testable import Fastermail

@Suite("Searching as the user types")
@MainActor
struct SearchModelTests {
    private struct Failure: Error {}

    /// Mail whose searches end only when the test says so.
    @MainActor
    private final class Mail {
        let model: SearchModel
        var accountId: String? = "a"
        var canAskServer = true
        private(set) var localQueries: [String] = []
        private(set) var serverQueries: [String] = []
        /// The stored matches each server search was given.
        private(set) var given: [[String]] = []
        private var local: [String: CheckedContinuation<[HybridSearchItem], any Error>] = [:]
        private var server: [String: CheckedContinuation<HybridSearchSnapshot, any Error>] = [:]

        init(slowDelay: Duration = .seconds(600)) {
            model = SearchModel(serverDelay: .zero, slowDelay: slowDelay)
        }

        /// Returns once the stored mail is being searched, or there is nothing to wait for.
        @discardableResult
        func type(_ query: String) async -> Task<Void, Never> {
            var source = SearchSource(accountId: accountId) { query in
                self.localQueries.append(query)
                return try await withCheckedThrowingContinuation { self.local[query] = $0 }
            }
            if canAskServer {
                source.server = { query, local in
                    self.serverQueries.append(query)
                    self.given.append(local.map(\.id))
                    return try await withCheckedThrowingContinuation { self.server[query] = $0 }
                }
            }
            var hasEnded = false
            let task = Task {
                await model.search(for: query, in: source)
                hasEnded = true
            }
            while !hasEnded, local[query] == nil { await Task.yield() }
            return task
        }

        func answerLocally(_ query: String, _ ids: [String]) async {
            local.removeValue(forKey: query)?.resume(returning: ids.map { item($0, .local) })
            await settle()
        }

        func failLocally(_ query: String) async {
            local.removeValue(forKey: query)?.resume(throwing: Failure())
            await settle()
        }

        func answerFromServer(_ query: String, _ ids: [String], error: String? = nil) async {
            await waitUntilServerIsAsked(query)
            server.removeValue(forKey: query)?.resume(returning: HybridSearchSnapshot(
                query: query, items: ids.map { item($0, .both) }, isRemotePending: false, remoteError: error
            ))
            await settle()
        }

        func failServer(_ query: String) async {
            await waitUntilServerIsAsked(query)
            server.removeValue(forKey: query)?.resume(throwing: Failure())
            await settle()
        }

        private func waitUntilServerIsAsked(_ query: String) async {
            for _ in 0..<1000 where server[query] == nil { await Task.yield() }
            #expect(server[query] != nil, "The server wasn't asked for \(query)")
        }

        /// Lets everything that can go on do so.
        func settle() async {
            for _ in 0..<50 { await Task.yield() }
        }

        /// Ends what is left, as a continuation must be resumed.
        func finish() async {
            for _ in 0..<3 {
                local.values.forEach { $0.resume(throwing: Failure()) }
                local = [:]
                server.values.forEach { $0.resume(throwing: Failure()) }
                server = [:]
                await settle()
            }
        }

        private func item(_ id: String, _ source: HybridSearchSource) -> HybridSearchItem {
            HybridSearchItem(
                email: SearchResultEmail(EmailRecord(accountId: "a", id: id, threadId: "t-\(id)", receivedAt: 0)),
                source: source
            )
        }

        var ids: [String]? { model.results?.items.map(\.id) }
    }

    @Test("The last results stay, with their own highlights and count, until the next query's are there")
    func keepsResultsWhileTyping() async {
        let mail = Mail()
        await mail.type("roc")
        #expect(mail.model.results == nil)
        await mail.answerLocally("roc", ["1", "2"])
        let shown = mail.model.results

        await mail.type("rock")

        #expect(mail.model.results == shown)
        #expect(shown?.query == "roc")
        #expect(shown?.highlightTerms == ["roc"])
        #expect(shown?.countSummary == "2 matches")

        await mail.answerLocally("rock", ["2"])

        #expect(mail.ids == ["2"])
        #expect(mail.model.results?.query == "rock")
        #expect(mail.model.results?.highlightTerms == ["rock"])
        #expect(mail.model.results?.countSummary == "1 match")
        await mail.finish()
    }

    @Test("A message that nothing was found stays, of its own query, until the server has answered the next one")
    func noMatchesStays() async {
        let mail = Mail()
        await mail.type("xy")
        await mail.answerLocally("xy", [])
        #expect(mail.model.results?.content == .waiting)
        await mail.answerFromServer("xy", [])
        #expect(mail.model.results?.content == .noMatches)

        await mail.type("xyz")
        #expect(mail.model.results?.content == .noMatches)
        #expect(mail.model.results?.query == "xy")

        await mail.answerLocally("xyz", [])
        #expect(mail.model.results?.content == .noMatches)
        #expect(mail.model.results?.query == "xy")

        await mail.answerFromServer("xyz", [])
        #expect(mail.model.results?.content == .noMatches)
        #expect(mail.model.results?.query == "xyz")

        await mail.type("xyzzy")
        await mail.answerLocally("xyzzy", ["1"])
        #expect(mail.ids == ["1"])
        await mail.finish()
    }

    @Test("Letters typed quickly show only the last query's results, whichever search ends first")
    func outOfOrder() async {
        let mail = Mail()
        await mail.type("r")
        await mail.type("ro")
        await mail.type("roc")

        await mail.answerLocally("roc", ["3"])
        await mail.answerLocally("r", ["1"])
        await mail.answerLocally("ro", ["2"])

        #expect(mail.ids == ["3"])
        #expect(mail.model.results?.query == "roc")
        #expect(mail.serverQueries == ["roc"])
        await mail.finish()
    }

    @Test("A server's late answer to an earlier query is dropped")
    func lateServerAnswer() async {
        let mail = Mail()
        await mail.type("roc")
        await mail.answerLocally("roc", ["1"])
        await mail.type("rock")

        await mail.answerFromServer("roc", ["1", "old"])
        #expect(mail.ids == ["1"])
        await mail.answerLocally("rock", ["2"])
        #expect(mail.ids == ["2"])
        await mail.finish()
    }

    @Test("A canceled search shows nothing and doesn't ask the server")
    func canceled() async {
        let mail = Mail()
        let search = await mail.type("roc")
        search.cancel()
        await mail.answerLocally("roc", ["1"])

        #expect(mail.model.results == nil)
        #expect(mail.serverQueries.isEmpty)
    }

    @Test("A spinner replaces the message only if the server is slow, and then stays from letter to letter")
    func slowServer() async throws {
        let mail = Mail(slowDelay: .milliseconds(50))
        mail.canAskServer = false
        await mail.type("xy")
        await mail.answerLocally("xy", [])
        #expect(!mail.model.isSlow)

        mail.canAskServer = true
        await mail.type("xyz")
        await mail.answerLocally("xyz", [])
        while !mail.model.isSlow { try await Task.sleep(for: .milliseconds(5)) }
        #expect(mail.model.results?.content == .waiting)
        #expect(mail.model.results?.query == "xyz")

        await mail.type("xyzz")
        await mail.answerLocally("xyzz", [])
        #expect(mail.model.results?.content == .waiting)
        #expect(mail.model.isSlow)

        await mail.answerFromServer("xyzz", [])
        #expect(mail.model.results?.content == .noMatches)
        #expect(!mail.model.isSlow)
        await mail.finish()
    }

    @Test("A search canceled before it began doesn't stop the one that replaced it")
    func canceledBeforeBeginning() async {
        let mail = Mail()
        await mail.type("roc")
        let source = SearchSource(accountId: "a") { _ in
            Issue.record("Searched")
            return []
        }
        for query in ["ro", ""] {
            let late = Task { await mail.model.search(for: query, in: source) }
            late.cancel()
            await late.value
        }

        await mail.answerLocally("roc", ["1"])
        #expect(mail.ids == ["1"])
        await mail.finish()
    }

    @Test("What is shown is of the account and query there now, before any search has run for them")
    func shownFollowsAccountAndQuery() async throws {
        let mail = Mail()
        #expect(mail.model.shown(for: "roc", accountId: "a") == .waiting)
        await mail.type("roc")
        await mail.answerLocally("roc", ["1"])
        let results = try #require(mail.model.results)

        #expect(mail.model.shown(for: "roc", accountId: "a") == .results(results))
        #expect(mail.model.shown(for: "rock", accountId: "a") == .results(results))
        #expect(mail.model.shown(for: "roc", accountId: "b") == .waiting)
        #expect(mail.model.shown(for: "from:", accountId: "a") == .landing)
        // Nothing would ever come of waiting.
        #expect(mail.model.shown(for: "roc", accountId: nil) == .landing)
        await mail.finish()
    }

    @Test("Back online, the server is asked what it hasn't answered, and the rows stay meanwhile", arguments: [true, false])
    func backOnline(hadFailed: Bool) async {
        let mail = Mail()
        mail.canAskServer = hadFailed
        await mail.type("roc")
        await mail.answerLocally("roc", ["1"])
        if hadFailed {
            await mail.failServer("roc")
        }
        #expect(mail.model.results?.isLocalOnly == true)

        mail.canAskServer = true
        await mail.type("roc")
        #expect(mail.ids == ["1"])
        await mail.answerLocally("roc", ["1"])
        #expect(mail.ids == ["1"])
        await mail.answerFromServer("roc", ["1", "old"])
        #expect(mail.ids == ["1", "old"])
    }

    @Test("Going offline keeps what the server has answered")
    func goingOffline() async {
        let mail = Mail()
        await mail.type("roc")
        await mail.answerLocally("roc", ["1"])
        await mail.answerFromServer("roc", ["1", "old"])
        let shown = mail.model.results

        for canAskServer in [false, true] {
            mail.canAskServer = canAskServer
            await mail.type("roc")
            #expect(mail.model.results == shown)
        }
        #expect(mail.localQueries == ["roc"])
        await mail.finish()
    }

    @Test("Going offline keeps the server's rows even if the stored mail couldn't be read")
    func goingOfflineAfterLocalFailure() async {
        let mail = Mail()
        await mail.type("roc")
        await mail.failLocally("roc")
        await mail.answerFromServer("roc", ["old"])

        mail.canAskServer = false
        await mail.type("roc")
        #expect(mail.ids == ["old"])
        #expect(mail.localQueries == ["roc"])
        await mail.finish()
    }

    @Test("If the stored mail can't be read, the search has failed, rather than found nothing")
    func localFailure() async {
        let mail = Mail()
        mail.canAskServer = false
        await mail.type("roc")
        await mail.failLocally("roc")
        #expect(mail.model.results?.content == .failed)
        #expect(mail.model.results?.countSummary == "Search failed")

        // Tried again, with the server.
        mail.canAskServer = true
        await mail.type("roc")
        await mail.failLocally("roc")
        await mail.answerFromServer("roc", ["old"])
        #expect(mail.ids == ["old"])
        #expect(mail.model.results?.hasLocalFailed == true)

        // And again, though the server has answered.
        await mail.type("roc")
        await mail.answerLocally("roc", ["1"])
        #expect(mail.ids == ["1"])
        #expect(mail.model.results?.hasLocalFailed == false)
        await mail.finish()

        await mail.type("rock")
        await mail.failLocally("rock")
        await mail.answerFromServer("rock", [])
        #expect(mail.model.results?.content == .failed)
    }

    @Test("A query emptied, or with only an operator left, clears at once and for good", arguments: ["", "from:"])
    func clears(query: String) async {
        let mail = Mail()
        await mail.type("roc")
        await mail.answerLocally("roc", ["1"])
        await mail.type("rock")

        await mail.type(query)
        #expect(mail.model.results == nil)

        await mail.answerLocally("rock", ["2"])
        await mail.answerFromServer("roc", ["1"])
        #expect(mail.model.results == nil)
    }

    @Test("Another account's results are gone before its own are there")
    func accountChange() async {
        let mail = Mail()
        await mail.type("roc")
        await mail.answerLocally("roc", ["1"])

        mail.accountId = "b"
        await mail.type("roc")
        #expect(mail.model.results == nil)
        await mail.finish()

        mail.accountId = nil
        await mail.type("roc")
        #expect(mail.model.results == nil)
    }

    @Test("The server's answer adds to the stored matches, which are searched once")
    func mergesServer() async {
        let mail = Mail()
        await mail.type("roc")
        await mail.answerLocally("roc", ["1"])
        #expect(mail.model.results?.server == .pending)

        await mail.answerFromServer("roc", ["1", "old"])

        #expect(mail.ids == ["1", "old"])
        #expect(mail.model.results?.server == .answered)
        #expect(mail.model.results?.isLocalOnly == false)
        #expect(mail.localQueries == ["roc"])
        #expect(mail.given == [["1"]])
    }

    @Test("Offline, or with no engine yet, the stored matches are the result")
    func offline() async {
        let mail = Mail()
        mail.canAskServer = false
        let search = await mail.type("roc")
        await mail.answerLocally("roc", ["1"])
        await search.value

        #expect(mail.ids == ["1"])
        #expect(mail.model.results?.server == .notAsked)
        #expect(mail.model.results?.isLocalOnly == true)

        await mail.type("rockx")
        await mail.answerLocally("rockx", [])
        #expect(mail.model.results?.content == .noMatches)
        #expect(mail.serverQueries.isEmpty)
    }

    @Test("The stored matches stay when the server fails", arguments: [true, false])
    func serverError(isThrown: Bool) async {
        let mail = Mail()
        await mail.type("roc")
        await mail.answerLocally("roc", ["1"])

        if isThrown {
            await mail.failServer("roc")
        } else {
            await mail.answerFromServer("roc", ["1"], error: "No connection")
        }

        #expect(mail.ids == ["1"])
        #expect(mail.model.results?.server == .failed)
        #expect(mail.model.results?.isLocalOnly == true)
    }
}
