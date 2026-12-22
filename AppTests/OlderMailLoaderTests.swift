import Storage
import SyncEngine
import Testing
@testable import Fastermail

@Suite("Loading older mail into the list")
@MainActor
struct OlderMailLoaderTests {
    /// What a load asked of the list, and the state it was in at the time.
    @MainActor
    private final class List {
        let loader = OlderMailLoader()
        var pages = 0
        var statesWhenShowing: [OlderMailLoader.State] = []

        init() {
            loader.open("inbox")
        }

        func load(fetched: Int = 1, hasMore: Bool = true, addsRowOnPage: Int = 1) -> Task<Void, Never>? {
            loader.load(
                page: {
                    self.pages += 1
                    return PaginationResult(fetchedCount: fetched, hasMore: hasMore, oldestReceivedAt: nil)
                },
                addedRow: { self.pages >= addsRowOnPage },
                show: {
                    await Task.yield()
                    self.statesWhenShowing.append(self.loader.state)
                }
            )
        }
    }

    @Test("A load is over only once its mail has been shown, and no other starts before")
    func endsAfterShowing() async {
        let list = List()
        let load = list.load(addsRowOnPage: 3)
        #expect(list.load() == nil)

        await load?.value

        #expect(list.pages == 3)
        #expect(list.statesWhenShowing == [.loading])
        #expect(list.loader.state == .idle)
    }

    @Test("A reload overtaken by one that hasn't finished still shows its rows")
    func overlappingReloads() {
        var reloads = ReloadOrder()
        let first = reloads.begin()
        let second = reloads.begin()
        #expect(!reloads.isSuperseded(first))

        reloads.show(second)
        #expect(reloads.isSuperseded(first))

        let third = reloads.begin()
        reloads.invalidate()
        #expect(reloads.isSuperseded(third))
    }

    @Test("A load cut short by leaving the list can start again on return, and its result is ignored")
    func resumesAfterLeaving() async {
        let list = List()
        let canceled = list.load()

        list.loader.leave()
        list.loader.open("inbox")
        #expect(list.loader.state == .idle)
        let resumed = list.load(hasMore: false)
        #expect(resumed != nil)
        await canceled?.value
        await resumed?.value

        #expect(list.statesWhenShowing == [.loading])
        #expect(list.loader.state == .complete)
    }

    @Test("A complete mailbox asks for nothing, also after leaving and coming back")
    func completeMailbox() {
        let list = List()
        list.loader.historyIs(.everything)

        list.loader.leave()
        list.loader.open("inbox")

        #expect(list.loader.state == .complete)
        #expect(list.load() == nil)
        // Until a resync takes the end back, or another list is opened.
        list.loader.historyIs(.since(100))
        #expect(list.loader.state == .idle)
        list.loader.historyIs(.everything)
        list.loader.open("archive")
        #expect(list.loader.state == .idle)
    }

    @Test("A page that brings nothing ends the load until it is retried")
    func noProgress() async {
        let list = List()

        await list.load(fetched: 0, addsRowOnPage: 100)?.value

        #expect(list.pages == 1)
        #expect(list.loader.state == .failed)
        #expect(list.load() == nil)
        list.loader.leave()
        #expect(list.loader.state == .failed)
        list.loader.retryAfterFailure()
        #expect(list.loader.state == .idle)
    }
}
