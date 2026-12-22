import SyncEngine
import Testing
@testable import Fastermail

@Suite("Thread List Loading Banner Tests")
struct ThreadListLoadingBannerTests {
    @Test("Indeterminate titles and accessibility identifiers distinguish Loading vs Loading older mail")
    func indeterminateTitlesAndIdentifiers() {
        let loading = ThreadListLoadingBannerState.loading(nil)
        #expect(loading.title == "Loading…")
        #expect(loading.formattedCount == nil)
        #expect(loading.progress == nil)
        #expect(loading.accessibilityIdentifier == "threadList.loadingNew")

        let older = ThreadListLoadingBannerState.loadingOlderMail(nil)
        #expect(older.title == "Loading older mail…")
        #expect(older.formattedCount == nil)
        #expect(older.progress == nil)
        #expect(older.accessibilityIdentifier == "threadList.loadingOlder")
    }

    @Test("Determinate counts format cleanly with optional plus suffix and clamped fractions")
    func determinateFormattingAndClamping() {
        let loading = ThreadListLoadingBannerState.loading(
            SyncProgress(completed: 42, total: 146, hasMore: false)
        )
        #expect(loading.title == "Loading · 42/146")
        #expect(loading.formattedCount == "42/146")
        #expect(loading.progress?.fraction == 42.0 / 146.0)

        let loadingMore = ThreadListLoadingBannerState.loading(
            SyncProgress(completed: 50, total: 120, hasMore: true)
        )
        #expect(loadingMore.title == "Loading · 50/120+")
        #expect(loadingMore.formattedCount == "50/120+")

        let older = ThreadListLoadingBannerState.loadingOlderMail(
            SyncProgress(completed: 150, total: 1_240, hasMore: false)
        )
        #expect(older.title == "Loading older mail · 150/1,240")
        #expect(older.progress?.fraction == 150.0 / 1_240.0)

        // Clamping when completed exceeds total or total == 0
        let overflow = ThreadListLoadingBannerState.loading(
            SyncProgress(completed: 200, total: 100)
        )
        #expect(overflow.formattedCount == "100/100")
        #expect(overflow.progress?.fraction == 1.0)

        let zeroTotal = ThreadListLoadingBannerState.loading(
            SyncProgress(completed: 0, total: 0)
        )
        #expect(zeroTotal.progress == nil)
        #expect(zeroTotal.title == "Loading…")
    }

    @Test("Bootstrapping maps completed/total into determinate Loading pill unless pull-to-refresh is active")
    func bootstrappingState() {
        let resolved = ThreadListLoadingBannerState.resolve(
            syncStatus: .bootstrapping(completed: 10, total: 100),
            isLoadingOlderRemote: false,
            isPullToRefreshing: false,
            hasCachedRows: true,
            syncingBannerVisible: false
        )
        #expect(resolved == .loading(SyncProgress(completed: 10, total: 100)))
        #expect(resolved?.title == "Loading · 10/100")

        let zeroResolved = ThreadListLoadingBannerState.resolve(
            syncStatus: .bootstrapping(completed: 0, total: 0),
            isLoadingOlderRemote: false,
            isPullToRefreshing: false,
            hasCachedRows: false,
            syncingBannerVisible: false
        )
        #expect(zeroResolved == .loading(nil))
        #expect(zeroResolved?.title == "Loading…")

        #expect(
            ThreadListLoadingBannerState.resolve(
                syncStatus: .bootstrapping(completed: 10, total: 100),
                isLoadingOlderRemote: false,
                isPullToRefreshing: true,
                hasCachedRows: true,
                syncingBannerVisible: true
            ) == nil
        )
    }

    @Test("Syncing debounces when cached rows exist, propagates SyncProgress, and suppresses during pull-to-refresh")
    func syncingState() {
        let progress = SyncProgress(completed: 50, total: 120, hasMore: true)

        // Brief background sync with cached rows -> hidden until debounce completes.
        #expect(
            ThreadListLoadingBannerState.resolve(
                syncStatus: .syncing(progress),
                isLoadingOlderRemote: false,
                isPullToRefreshing: false,
                hasCachedRows: true,
                syncingBannerVisible: false
            ) == nil
        )
        // Sustained sync after debounce -> shows determinate "Loading · 50/120+".
        let visible = ThreadListLoadingBannerState.resolve(
            syncStatus: .syncing(progress),
            isLoadingOlderRemote: false,
            isPullToRefreshing: false,
            hasCachedRows: true,
            syncingBannerVisible: true
        )
        #expect(visible == .loading(progress))
        #expect(visible?.title == "Loading · 50/120+")

        // Small sync (nil progress) -> indeterminate "Loading…".
        let indeterminate = ThreadListLoadingBannerState.resolve(
            syncStatus: .syncing(nil),
            isLoadingOlderRemote: false,
            isPullToRefreshing: false,
            hasCachedRows: false,
            syncingBannerVisible: false
        )
        #expect(indeterminate == .loading(nil))
        #expect(indeterminate?.title == "Loading…")

        // Pull-to-refresh suppresses duplicate bottom pill.
        #expect(
            ThreadListLoadingBannerState.resolve(
                syncStatus: .syncing(progress),
                isLoadingOlderRemote: false,
                isPullToRefreshing: true,
                hasCachedRows: true,
                syncingBannerVisible: true
            ) == nil
        )
    }

    @Test("Older remote pagination uses mailbox totalThreads when available and falls back to indeterminate")
    func olderRemotePagination() {
        for status in [SyncStatus.idle, .listening, .offline, .failed("err")] {
            #expect(
                ThreadListLoadingBannerState.resolve(
                    syncStatus: status,
                    isLoadingOlderRemote: false,
                    isPullToRefreshing: false,
                    hasCachedRows: true,
                    cachedRowCount: 50,
                    mailboxTotalThreads: 500
                ) == nil
            )

            let determinateOlder = ThreadListLoadingBannerState.resolve(
                syncStatus: status,
                isLoadingOlderRemote: true,
                isPullToRefreshing: false,
                hasCachedRows: true,
                cachedRowCount: 150,
                mailboxTotalThreads: 1_240
            )
            #expect(determinateOlder == .loadingOlderMail(SyncProgress(completed: 150, total: 1_240)))
            #expect(determinateOlder?.title == "Loading older mail · 150/1,240")

            let indeterminateOlder = ThreadListLoadingBannerState.resolve(
                syncStatus: status,
                isLoadingOlderRemote: true,
                isPullToRefreshing: false,
                hasCachedRows: true,
                cachedRowCount: 50,
                mailboxTotalThreads: nil
            )
            #expect(indeterminateOlder == .loadingOlderMail(nil))
            #expect(indeterminateOlder?.title == "Loading older mail…")

            // Stale totalThreads <= cachedRowCount falls back to indeterminate instead of showing N/N full.
            let staleTotalOlder = ThreadListLoadingBannerState.resolve(
                syncStatus: status,
                isLoadingOlderRemote: true,
                isPullToRefreshing: false,
                hasCachedRows: true,
                cachedRowCount: 50,
                mailboxTotalThreads: 50
            )
            #expect(staleTotalOlder == .loadingOlderMail(nil))
            #expect(staleTotalOlder?.title == "Loading older mail…")

            let emptyMailbox = ThreadListLoadingBannerState.resolve(
                syncStatus: status,
                isLoadingOlderRemote: true,
                isPullToRefreshing: false,
                hasCachedRows: false,
                cachedRowCount: 0,
                mailboxTotalThreads: 200
            )
            #expect(emptyMailbox == .loading(nil))
            #expect(emptyMailbox?.title == "Loading…")
        }
    }
}
