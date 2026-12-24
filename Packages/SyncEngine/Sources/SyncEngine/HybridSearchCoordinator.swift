import Foundation
import HTMLRendering
import JMAPClient
import Storage

/// Origin of a hybrid search result item.
public enum HybridSearchSource: String, Sendable, Equatable {
    case local
    case remote
    case both
}

/// A single merged search result combining local FTS5 matches with optional server `SearchSnippet` highlights.
public struct HybridSearchItem: Sendable, Equatable, Identifiable {
    public var id: String { email.id }
    public let email: SearchResultEmail
    public let highlightedSubject: String?
    public let highlightedPreview: String?
    public let source: HybridSearchSource
    public let rank: Double

    public init(
        email: SearchResultEmail,
        highlightedSubject: String? = nil,
        highlightedPreview: String? = nil,
        source: HybridSearchSource,
        rank: Double = 0
    ) {
        self.email = email
        self.highlightedSubject = highlightedSubject
        self.highlightedPreview = highlightedPreview
        self.source = source
        self.rank = rank
    }
}

/// Snapshot emitted by `HybridSearchCoordinator` (local instant pass first, followed by merged local+remote pass).
public struct HybridSearchSnapshot: Sendable, Equatable {
    public let query: String
    public let items: [HybridSearchItem]
    public let isRemotePending: Bool
    public let remoteError: String?
    /// What the server alone matched, to merge with later local passes.
    public let serverItems: [HybridSearchItem]

    public init(
        query: String,
        items: [HybridSearchItem],
        isRemotePending: Bool,
        remoteError: String? = nil,
        serverItems: [HybridSearchItem] = []
    ) {
        self.query = query
        self.items = items
        self.isRemotePending = isRemotePending
        self.remoteError = remoteError
        self.serverItems = serverItems
    }
}

/// Coordinates instant local SQLite FTS5 search (`FTS5Indexer`) merged with automatic background
/// JMAP `Email/query` + `Email/get` + `SearchSnippet/get` server search, supporting operators
/// `from:`, `to:`, `subject:`, `has:attachment`, `is:unread`, `is:read`, `is:pinned`, and `in:`.
public actor HybridSearchCoordinator {
    public let accountId: String
    public let client: JMAPClient
    public let database: AppGroupDatabase
    public let remoteDebounceDuration: Duration

    private let ftsIndexer = FTS5Indexer()
    private let dkimValidator = DKIMUnsubscribeValidator()

    public init(
        accountId: String,
        client: JMAPClient,
        database: AppGroupDatabase,
        remoteDebounceDuration: Duration = .milliseconds(300)
    ) {
        self.accountId = accountId
        self.client = client
        self.database = database
        self.remoteDebounceDuration = remoteDebounceDuration
    }

    // MARK: - Streaming Hybrid Search (Instant Local -> Merged Remote)

    /// Returns an `AsyncStream` that immediately yields local FTS5 results (`isRemotePending: true`)
    /// and then yields the merged, deduplicated local + remote JMAP results (`isRemotePending: false`).
    public nonisolated func searchStream(
        query rawQuery: String,
        limit: Int = 50,
        collapseByThread: Bool = false,
        includeTrashAndJunk: Bool = false
    ) -> AsyncStream<HybridSearchSnapshot> {
        AsyncStream { continuation in
            let task = Task {
                let parsed = SearchQueryParser.parse(rawQuery)
                guard !parsed.isEmpty else {
                    continuation.yield(HybridSearchSnapshot(query: rawQuery, items: [], isRemotePending: false))
                    continuation.finish()
                    return
                }

                // 1. Instant local FTS5 pass.
                let localItems: [HybridSearchItem]
                do {
                    localItems = try await self.runLocalSearch(
                        parsed: parsed,
                        limit: limit,
                        collapseByThread: collapseByThread,
                        includeTrashAndJunk: includeTrashAndJunk
                    )
                } catch {
                    localItems = []
                }

                guard !Task.isCancelled else {
                    continuation.finish()
                    return
                }

                continuation.yield(
                    HybridSearchSnapshot(
                        query: rawQuery,
                        items: localItems,
                        isRemotePending: true
                    )
                )

                // Debounce remote JMAP search pass (default 300ms) so fast typing never floods Fastmail.
                if self.remoteDebounceDuration > .zero {
                    try? await Task.sleep(for: self.remoteDebounceDuration)
                }
                guard !Task.isCancelled else {
                    continuation.finish()
                    return
                }

                // 2. Background remote JMAP Email/query + Email/get + SearchSnippet/get pass.
                do {
                    let remoteItems = try await self.runRemoteSearch(
                        parsed: parsed,
                        limit: limit,
                        includeTrashAndJunk: includeTrashAndJunk
                    )
                    guard !Task.isCancelled else {
                        continuation.finish()
                        return
                    }
                    let filteredRemote = await self.filterRemoteItemsAgainstPendingMutations(
                        remoteItems,
                        includeTrashAndJunk: includeTrashAndJunk
                    )
                    let merged = Self.mergeResults(
                        local: localItems,
                        remote: filteredRemote,
                        collapseByThread: collapseByThread,
                        limit: limit
                    )
                    continuation.yield(
                        HybridSearchSnapshot(
                            query: rawQuery,
                            items: merged,
                            isRemotePending: false,
                            serverItems: filteredRemote
                        )
                    )
                } catch {
                    guard !Task.isCancelled else {
                        continuation.finish()
                        return
                    }
                    continuation.yield(
                        HybridSearchSnapshot(
                            query: rawQuery,
                            items: localItems,
                            isRemotePending: false,
                            remoteError: error.localizedDescription
                        )
                    )
                }

                continuation.finish()
            }

            continuation.onTermination = { _ in
                task.cancel()
            }
        }
    }

    /// Searches the stored mail again and merges in what the server matched before. A server match since stored
    /// is shown only while it still passes the query's mailbox and flag filters, and one stored and then deleted
    /// is dropped. The words are left to the server, which may have matched what isn't stored.
    ///
    /// - Parameter storedIds: the server matches found stored by earlier passes; returned with those found now.
    public static func localPass(
        accountId: String,
        query rawQuery: String,
        serverItems: [HybridSearchItem],
        storedIds: Set<String>,
        limit: Int,
        in db: Database
    ) throws -> (items: [HybridSearchItem], storedIds: Set<String>) {
        let parsed = SearchQueryParser.parse(rawQuery)
        let indexer = FTS5Indexer()
        let local = try indexer.search(accountId: accountId, parsedQuery: parsed, limit: limit, in: db)
            .map { HybridSearchItem(email: $0.email, source: .local, rank: $0.rank) }
        guard !serverItems.isEmpty else { return (local, storedIds) }

        let ids = serverItems.map(\.email.id)
        let placeholders = Array(repeating: "?", count: ids.count).joined(separator: ", ")
        let stored = try Set(String.fetchAll(
            db,
            sql: "SELECT id FROM emails WHERE accountId = ? AND id IN (\(placeholders))",
            arguments: StatementArguments([accountId] + ids)
        ))
        var filters = parsed
        filters.freeTextTerms = []
        filters.fromTerms = []
        filters.toTerms = []
        filters.subjectTerms = []
        let passing = try indexer.search(
            accountId: accountId, parsedQuery: filters, limit: ids.count, among: Array(stored), in: db
        )
        let current = Dictionary(passing.map { ($0.email.id, $0.email) }, uniquingKeysWith: { first, _ in first })
        let remote = serverItems.compactMap { item -> HybridSearchItem? in
            if let email = current[item.email.id] {
                return HybridSearchItem(email: email, source: .remote, rank: item.rank)
            }
            return stored.contains(item.email.id) || storedIds.contains(item.email.id) ? nil : item
        }
        return (mergeResults(local: local, remote: remote, collapseByThread: true, limit: limit), storedIds.union(stored))
    }

    /// Runs both local FTS5 and remote JMAP search and returns the final merged, deduplicated list.
    ///
    /// - Parameter known: What the stored mail was just found to match. It isn't searched again then.
    public func searchHybrid(
        query rawQuery: String,
        local known: [HybridSearchItem]? = nil,
        limit: Int = 50,
        collapseByThread: Bool = false,
        includeTrashAndJunk: Bool = false
    ) async throws -> HybridSearchSnapshot {
        let parsed = SearchQueryParser.parse(rawQuery)
        guard !parsed.isEmpty else {
            return HybridSearchSnapshot(query: rawQuery, items: [], isRemotePending: false)
        }

        let local: [HybridSearchItem]
        if let known {
            local = known
        } else {
            local = try await runLocalSearch(
                parsed: parsed,
                limit: limit,
                collapseByThread: collapseByThread,
                includeTrashAndJunk: includeTrashAndJunk
            )
        }
        do {
            let remote = try await runRemoteSearch(
                parsed: parsed,
                limit: limit,
                includeTrashAndJunk: includeTrashAndJunk
            )
            let filteredRemote = await filterRemoteItemsAgainstPendingMutations(
                remote,
                includeTrashAndJunk: includeTrashAndJunk
            )
            let merged = Self.mergeResults(
                local: local,
                remote: filteredRemote,
                collapseByThread: collapseByThread,
                limit: limit
            )
            return HybridSearchSnapshot(query: rawQuery, items: merged, isRemotePending: false)
        } catch {
            return HybridSearchSnapshot(
                query: rawQuery,
                items: local,
                isRemotePending: false,
                remoteError: error.localizedDescription
            )
        }
    }

    // MARK: - JMAP Filter Translation

    /// Translates a `ParsedSearchQuery` into an RFC 8621 `EmailFilter`, resolving `in:` targets
    /// against local `mailboxes` and excluding Trash/Junk unless explicitly targeted.
    public func buildJMAPFilter(
        for parsed: ParsedSearchQuery,
        includeTrashAndJunk: Bool = false
    ) async throws -> EmailFilter? {
        try await database.reader.read { db in
            try Self.buildJMAPFilter(
                accountId: accountId,
                parsed: parsed,
                includeTrashAndJunk: includeTrashAndJunk,
                in: db
            )
        }
    }

    static func buildJMAPFilter(
        accountId: String,
        parsed: ParsedSearchQuery,
        includeTrashAndJunk: Bool,
        in db: Database
    ) throws -> EmailFilter? {
        var filters: [EmailFilter] = []

        for term in parsed.freeTextTerms {
            filters.append(.condition(EmailFilterCondition(text: term.value)))
        }
        for term in parsed.fromTerms {
            filters.append(.condition(EmailFilterCondition(from: term.value)))
        }
        for term in parsed.toTerms {
            filters.append(.condition(EmailFilterCondition(to: term.value)))
        }
        for term in parsed.subjectTerms {
            filters.append(.condition(EmailFilterCondition(subject: term.value)))
        }
        if parsed.hasAttachment {
            filters.append(.condition(EmailFilterCondition(hasAttachment: true)))
        }
        if let isUnread = parsed.isUnread {
            if isUnread {
                filters.append(.condition(EmailFilterCondition(notKeyword: EmailKeyword.seen)))
            } else {
                filters.append(.condition(EmailFilterCondition(hasKeyword: EmailKeyword.seen)))
            }
        }
        if let isPinned = parsed.isPinned {
            // Align with FTS5Indexer: pinned means `$flagged` OR `$pinned`; unpinned means neither.
            if isPinned {
                filters.append(.or([
                    .condition(EmailFilterCondition(hasKeyword: EmailKeyword.flagged)),
                    .condition(EmailFilterCondition(hasKeyword: "$pinned")),
                ]))
            } else {
                filters.append(.and([
                    .condition(EmailFilterCondition(notKeyword: EmailKeyword.flagged)),
                    .condition(EmailFilterCondition(notKeyword: "$pinned")),
                ]))
            }
        }

        var explicitlyTargetingTrashOrJunk = false
        for target in parsed.inMailboxes {
            let rows = try Row.fetchAll(
                db,
                sql: """
                    SELECT id, LOWER(COALESCE(role, '')) AS lowerRole
                    FROM mailboxes
                    WHERE accountId = ?
                      AND (id = ? OR LOWER(COALESCE(role, '')) = LOWER(?) OR LOWER(name) = LOWER(?))
                """,
                arguments: [accountId, target, target, target]
            )
            let ids: [String] = rows.map { $0["id"] }
            guard !ids.isEmpty else {
                // Unknown mailbox target cannot match anything.
                return nil
            }
            if rows.contains(where: {
                let role: String = $0["lowerRole"]
                return role == StorageConstants.MailboxRole.trash || role == StorageConstants.MailboxRole.junk
            }) {
                explicitlyTargetingTrashOrJunk = true
            }
            if ids.count == 1 {
                filters.append(.condition(EmailFilterCondition(inMailbox: ids[0])))
            } else {
                filters.append(.or(ids.map { .condition(EmailFilterCondition(inMailbox: $0)) }))
            }
        }

        if !includeTrashAndJunk && !explicitlyTargetingTrashOrJunk {
            let trashOrJunkIds = try String.fetchAll(
                db,
                sql: """
                    SELECT id FROM mailboxes
                    WHERE accountId = ?
                      AND LOWER(COALESCE(role, '')) IN (?, ?)
                """,
                arguments: [accountId, StorageConstants.MailboxRole.trash, StorageConstants.MailboxRole.junk]
            )
            if !trashOrJunkIds.isEmpty {
                filters.append(.condition(EmailFilterCondition(inMailboxOtherThan: trashOrJunkIds)))
            }
        }

        guard !filters.isEmpty else { return nil }
        return filters.count == 1 ? filters[0] : .and(filters)
    }

    // MARK: - Internal Local & Remote Execution

    private func runLocalSearch(
        parsed: ParsedSearchQuery,
        limit: Int,
        collapseByThread: Bool,
        includeTrashAndJunk: Bool
    ) async throws -> [HybridSearchItem] {
        let hits = try await database.reader.read { db in
            try ftsIndexer.search(
                accountId: accountId,
                parsedQuery: parsed,
                limit: collapseByThread ? max(limit * 3, 100) : limit,
                sort: .dateDescending,
                includeTrashAndJunk: includeTrashAndJunk,
                in: db
            )
        }

        let items = hits.map { hit in
            HybridSearchItem(
                email: hit.email,
                highlightedSubject: nil,
                highlightedPreview: nil,
                source: .local,
                rank: hit.rank
            )
        }
        return Self.deduplicate(items, collapseByThread: collapseByThread, limit: limit)
    }

    private func runRemoteSearch(
        parsed: ParsedSearchQuery,
        limit: Int,
        includeTrashAndJunk: Bool
    ) async throws -> [HybridSearchItem] {
        guard let filter = try await buildJMAPFilter(for: parsed, includeTrashAndJunk: includeTrashAndJunk) else {
            return []
        }

        // Batch Email/query -> back-referenced Email/get + back-referenced SearchSnippet/get in ONE request!
        var builder = JMAPRequestBuilder(using: [JMAPCapability.core, JMAPCapability.mail])

        let queryReq = EmailQueryRequest(
            accountId: accountId,
            filter: filter,
            sort: [Comparator(property: "receivedAt", isAscending: false)],
            position: 0,
            limit: max(1, limit)
        )
        let queryCallId = try builder.add(method: "Email/query", arguments: queryReq)

        let idsRef = ResultReference(resultOf: queryCallId, name: "Email/query", path: "/ids")
        let getArgs: [String: JSONValue] = [
            "accountId": .string(accountId),
            "properties": .array(SyncEmailProperties.metadata.map { .string($0) }),
        ]
        let getCallId = builder.addRaw(
            method: "Email/get",
            arguments: getArgs,
            references: ["ids": idsRef]
        )

        var snippetArgs: [String: JSONValue] = [
            "accountId": .string(accountId),
        ]
        snippetArgs["filter"] = try JSONValue.from(filter)
        let snippetCallId = builder.addRaw(
            method: "SearchSnippet/get",
            arguments: snippetArgs,
            references: ["emailIds": idsRef]
        )

        let response = try await client.execute(builder.build())

        let getResp: GetResponse<Email> = try response.decodeResponse(
            GetResponse<Email>.self,
            forCallId: getCallId,
            expectedMethod: "Email/get"
        )

        // SearchSnippet/get is optional on some servers; decode gracefully if unavailable.
        // Use uniquingKeysWith so duplicate emailIds from a server never trap!
        let snippetsByEmailId: [String: SearchSnippet]
        if let snippetResp = try? response.decodeResponse(
            SearchSnippetGetResponse.self,
            forCallId: snippetCallId,
            expectedMethod: "SearchSnippet/get"
        ) {
            snippetsByEmailId = Dictionary(
                snippetResp.list.map { ($0.emailId, $0) },
                uniquingKeysWith: { first, _ in first }
            )
        } else {
            snippetsByEmailId = [:]
        }

        // Deduplicate `getResp.list` by emailId (first wins) so server duplicates never produce duplicate items.
        var seenRemoteIds = Set<String>()
        var results: [HybridSearchItem] = []
        results.reserveCapacity(getResp.list.count)
        for email in getResp.list where seenRemoteIds.insert(email.id).inserted {
            let record = SyncRecordMapper.emailRecord(
                from: email,
                accountId: accountId,
                bodyFetched: false,
                validator: dkimValidator
            )
            let snippet = snippetsByEmailId[email.id]
            results.append(HybridSearchItem(
                email: SearchResultEmail(record),
                highlightedSubject: snippet?.subject,
                highlightedPreview: snippet?.preview,
                source: .remote,
                rank: 0
            ))
        }
        return results
    }

    /// Excludes remote-only items that have pending local permanent-delete mutations (or local moves
    /// into Trash/Junk when `includeTrashAndJunk == false`) so deleted/trashed mail doesn't reappear.
    private func filterRemoteItemsAgainstPendingMutations(
        _ remoteItems: [HybridSearchItem],
        includeTrashAndJunk: Bool
    ) async -> [HybridSearchItem] {
        guard !remoteItems.isEmpty else { return [] }
        let excludedIds: Set<String> = (try? await database.reader.read { db in
            var excluded = Set<String>()
            let activeStates = [
                PendingMutationState.queued.rawValue,
                PendingMutationState.inFlight.rawValue,
                PendingMutationState.needsReconcile.rawValue,
                PendingMutationState.acked.rawValue,
            ]
            let placeholders = Array(repeating: "?", count: activeStates.count).joined(separator: ", ")
            var args: [any DatabaseValueConvertible] = [accountId]
            args.append(contentsOf: activeStates)

            let rows = try PendingMutationRecord.fetchAll(
                db,
                sql: """
                    SELECT * FROM pending_mutations
                    WHERE accountId = ?
                      AND state IN (\(placeholders))
                      AND mutationType IN ('emailDestroy', 'emailPatch')
                """,
                arguments: StatementArguments(args)
            )
            let trashOrJunkIds: Set<String> = includeTrashAndJunk ? [] : Set(
                try String.fetchAll(
                    db,
                    sql: """
                        SELECT id FROM mailboxes
                        WHERE accountId = ? AND LOWER(COALESCE(role, '')) IN (?, ?)
                    """,
                    arguments: [accountId, StorageConstants.MailboxRole.trash, StorageConstants.MailboxRole.junk]
                )
            )

            for row in rows {
                if row.mutationType == MutationType.emailDestroy.rawValue,
                   let payload = StorageJSON.decode(EmailDestroyPayload.self, from: row.payloadJson) {
                    excluded.formUnion(payload.emailIds)
                } else if !trashOrJunkIds.isEmpty,
                          row.mutationType == MutationType.emailPatch.rawValue,
                          let payload = StorageJSON.decode(EmailPatchPayload.self, from: row.payloadJson) {
                    let movesToTrashOrJunk = trashOrJunkIds.contains { mbId in
                        let path = JSONPointer.patchPath("mailboxIds", mbId)
                        return payload.patches[path] == .bool(true)
                    }
                    if movesToTrashOrJunk {
                        excluded.formUnion(payload.emailIds)
                    }
                }
            }
            return excluded
        }) ?? []

        guard !excludedIds.isEmpty else { return remoteItems }
        return remoteItems.filter { !excludedIds.contains($0.email.id) }
    }

    // MARK: - Result Merge & Deduplication

    static func mergeResults(
        local: [HybridSearchItem],
        remote: [HybridSearchItem],
        collapseByThread: Bool,
        limit: Int
    ) -> [HybridSearchItem] {
        var merged = local
        var indexById = Dictionary(
            local.enumerated().map { ($1.email.id, $0) }, uniquingKeysWith: { first, _ in first }
        )

        for remoteItem in remote {
            if let index = indexById[remoteItem.email.id] {
                let existing = merged[index]
                // Always keep the local email (preserving optimistic local mutations)
                // and take ONLY the server SearchSnippet highlight strings!
                merged[index] = HybridSearchItem(
                    email: existing.email,
                    highlightedSubject: remoteItem.highlightedSubject ?? existing.highlightedSubject,
                    highlightedPreview: remoteItem.highlightedPreview ?? existing.highlightedPreview,
                    source: .both,
                    rank: existing.rank
                )
            } else {
                indexById[remoteItem.email.id] = merged.count
                merged.append(remoteItem)
            }
        }

        // Emails of the same second keep the order they came in: the local rows are on screen already, and
        // mustn't change places when the server answers.
        let sorted = merged.enumerated().sorted { lhs, rhs in
            if lhs.element.email.receivedAt != rhs.element.email.receivedAt {
                return lhs.element.email.receivedAt > rhs.element.email.receivedAt
            }
            return lhs.offset < rhs.offset
        }.map(\.element)

        return deduplicate(sorted, collapseByThread: collapseByThread, limit: limit)
    }

    private static func deduplicate(
        _ items: [HybridSearchItem],
        collapseByThread: Bool,
        limit: Int
    ) -> [HybridSearchItem] {
        guard collapseByThread else {
            return Array(items.prefix(max(1, limit)))
        }
        var seenThreads = Set<String>()
        var collapsed: [HybridSearchItem] = []
        collapsed.reserveCapacity(min(items.count, max(1, limit)))
        for item in items {
            if seenThreads.insert(item.email.threadId).inserted {
                collapsed.append(item)
                if collapsed.count >= limit {
                    break
                }
            }
        }
        return collapsed
    }
}
