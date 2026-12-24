import Foundation
import JMAPClient

/// Everything a `/query` finds, asked for a page at a time (RFC 8620 §5.5).
///
/// Each page is asked for by the last ID of the one before it (`anchor`), never by position: when something
/// ahead goes between two pages, positions shift and as many IDs would be skipped. The date received, by which
/// mail is sorted, never changes, so whatever stays in the list from the first page to the last is always
/// listed. What comes or goes meanwhile may or may not be.
struct QueryListing: Sendable {
    /// In the order they were found.
    let ids: [String]
    /// Whether the server's list was the same all along. If not, `ids` may have some that came after the first page.
    let isUnchanged: Bool

    /// Pages in a row that may bring nothing new, before giving up on a list that keeps changing.
    private static let maxFruitlessPages = 30

    /// Lists all there is, or the first `maxCount`, or throws. `page` asks for what follows `anchor`, or for the
    /// start of the list if that is `nil`; it should ask for the `total`, without which the end takes one more
    /// request to find. `first` is the start of the list if the caller already has it.
    static func complete(
        startingWith first: QueryResponse? = nil,
        maxCount: Int = .max,
        isolation: isolated (any Actor)? = #isolation,
        page: (_ anchor: String?) async throws -> QueryResponse
    ) async throws -> QueryListing {
        var ids: [String] = []
        var seen = Set<String>()
        var queryStates = Set<String>()
        var anchor: String?
        var stepBack = 1
        var fruitlessPages = 0
        var given = first

        while ids.count < maxCount {
            guard fruitlessPages < maxFruitlessPages else {
                throw SyncEngineError.invalidOperation("Mail kept changing while loading. Try again.")
            }
            let response: QueryResponse
            if let first = given {
                response = first
                given = nil
            } else {
                try Task.checkCancellation()
                do {
                    response = try await page(anchor)
                } catch JMAPError.methodError(let error) where error.type == .anchorNotFound && anchor != nil {
                    // It has left the list. Continuing after an earlier one repeats a few but skips none.
                    anchor = ids.count > stepBack ? ids[ids.count - 1 - stepBack] : nil
                    stepBack *= 2
                    fruitlessPages += 1
                    continue
                }
            }

            let knownCount = ids.count
            for id in response.ids where seen.insert(id).inserted {
                ids.append(id)
            }
            queryStates.insert(response.queryState)
            if response.reachesEnd { break }
            anchor = response.ids.last
            stepBack = 1
            fruitlessPages = ids.count > knownCount ? 0 : fruitlessPages + 1
        }
        return QueryListing(ids: Array(ids.prefix(maxCount)), isUnchanged: queryStates.count <= 1)
    }
}

extension QueryResponse {
    /// Whether nothing follows this page. A short page doesn't show it: a server may return fewer than were
    /// asked for, and not all say so.
    var reachesEnd: Bool {
        ids.isEmpty || total.map { position + ids.count >= $0 } ?? false
    }
}

extension JMAPClient {
    /// The IDs of all submissions that match `filter`, in the server's own order, which RFC 8620 has it keep.
    func listSubmissionIds(accountId: String, filter: EmailSubmissionFilter? = nil) async throws -> [String] {
        try await QueryListing.complete { anchor in
            try await queryEmailSubmissions(
                accountId: accountId,
                filter: filter,
                position: anchor == nil ? 0 : nil,
                anchor: anchor,
                anchorOffset: anchor == nil ? nil : 1,
                limit: 200,
                calculateTotal: true
            )
        }.ids
    }
}
