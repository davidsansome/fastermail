import Foundation
import GRDB
import Storage

extension SyncEngine {
    /// Downloads an attachment blob on demand via `JMAPBlobTransfer`, caching it in `AttachmentDiskCache`.
    /// Returns the cached file URL immediately on cache hit and deduplicates concurrent in-flight
    /// downloads by `blobId` so foreground taps join any active background prefetch cleanly.
    public func downloadAttachment(
        blobId: String,
        filename: String,
        contentType: String = "application/octet-stream"
    ) async throws -> URL {
        guard !isShutDown else { throw CancellationError() }
        let tStart = PerfLogger.now()
        if let cache = attachmentCache, let cachedURL = cache.url(forBlobId: blobId) {
            return cachedURL
        }

        if let existing = inFlightAttachmentDownloads[blobId] {
            let url = try await existing.task.value
            PerfLogger.log(
                "[ThreadPerf] SyncEngine.downloadAttachment outcome=joinedInFlight totalMs=\(PerfLogger.formatMs(PerfLogger.elapsedMs(since: tStart)))"
            )
            return url
        }

        let downloadToken = UUID()
        let task = Task<URL, Error> { [weak self, client, attachmentCache, accountId] in
            let tTask = PerfLogger.now()
            do {
                let tNet = PerfLogger.now()
                let transfer = try await client.blobTransfer()
                let (tempFileURL, _) = try await transfer.downloadToFile(
                    accountId: accountId,
                    blobId: blobId,
                    type: contentType,
                    name: filename
                )
                let netMs = PerfLogger.elapsedMs(since: tNet)

                let tStore = PerfLogger.now()
                let finalURL: URL
                if let cache = attachmentCache {
                    do {
                        finalURL = try cache.store(blobId: blobId, filename: filename, movingFileAt: tempFileURL)
                    } catch {
                        try? FileManager.default.removeItem(at: tempFileURL)
                        throw error
                    }
                } else {
                    finalURL = tempFileURL
                }
                let storeMs = PerfLogger.elapsedMs(since: tStore)
                let taskTotalMs = PerfLogger.elapsedMs(since: tTask)
                PerfLogger.log(
                    "[ThreadPerf] SyncEngine.downloadAttachment outcome=downloaded netMs=\(PerfLogger.formatMs(netMs)) storeMs=\(PerfLogger.formatMs(storeMs)) totalMs=\(PerfLogger.formatMs(taskTotalMs))"
                )
                await self?.clearInFlightAttachmentDownload(blobId: blobId, token: downloadToken)
                return finalURL
            } catch {
                PerfLogger.log(
                    "[ThreadPerf] SyncEngine.downloadAttachment outcome=error ms=\(PerfLogger.formatMs(PerfLogger.elapsedMs(since: tTask)))"
                )
                await self?.clearInFlightAttachmentDownload(blobId: blobId, token: downloadToken)
                throw error
            }
        }

        inFlightAttachmentDownloads[blobId] = InFlightAttachmentDownload(token: downloadToken, task: task)
        return try await task.value
    }

    private func clearInFlightAttachmentDownload(blobId: String, token: UUID) {
        if inFlightAttachmentDownloads[blobId]?.token == token {
            inFlightAttachmentDownloads.removeValue(forKey: blobId)
        }
    }

    /// Prefetches inline `cid:` parts and small attachments for `emailIds` into `AttachmentDiskCache`
    /// with bounded concurrency (max 3) at `.utility` priority.
    ///
    /// Respects Low Power Mode & Low Data Mode, skips already-cached blobs, and defaults
    /// `maxAttachmentBytes` to 5 MB on Wi-Fi / 1 MB on cellular when `nil`.
    public func prefetchAttachments(
        for emailIds: [String],
        includeInlineCIDs: Bool = true,
        maxAttachmentBytes: Int? = nil,
        maxInlineBytes: Int = 2_000_000
    ) async {
        let tStart = PerfLogger.now()
        guard !Task.isCancelled, !isShutDown else { return }
        guard let cache = attachmentCache else { return }
        let env = currentPrefetchEnvironment()
        guard !env.shouldSkipPrefetch else { return }

        var seenIds = Set<String>()
        var uniqueEmailIds: [String] = []
        uniqueEmailIds.reserveCapacity(emailIds.count)
        for id in emailIds where !id.isEmpty {
            if seenIds.insert(id).inserted {
                uniqueEmailIds.append(id)
            }
        }
        guard !uniqueEmailIds.isEmpty else { return }
        let immutableEmailIds = uniqueEmailIds

        let effectiveMaxAttachmentBytes = maxAttachmentBytes ?? env.defaultMaxAttachmentBytes

        struct AttachmentCandidate: Sendable {
            let blobId: String
            let filename: String
            let contentType: String
        }

        let tDbRead = PerfLogger.now()
        let attachmentRows: [(attachmentsJson: String, inlinePartsJson: String)] = (try? await database.reader.read { db in
            let placeholders = Array(repeating: "?", count: immutableEmailIds.count).joined(separator: ",")
            var arguments: [DatabaseValueConvertible] = [accountId]
            arguments.append(contentsOf: immutableEmailIds)
            let rows = try Row.fetchAll(
                db,
                sql: """
                    SELECT attachmentsJson, inlinePartsJson FROM emails
                    WHERE accountId = ? AND id IN (\(placeholders))
                """,
                arguments: StatementArguments(arguments)
            )
            return rows.map { ($0["attachmentsJson"] as? String ?? "[]", $0["inlinePartsJson"] as? String ?? "[]") }
        }) ?? []
        let dbReadMs = PerfLogger.elapsedMs(since: tDbRead)

        let tScan = PerfLogger.now()
        var seenBlobs = Set<String>()
        var candidates: [AttachmentCandidate] = []
        var totalParts = 0
        var cacheHits = 0
        var skippedSize = 0

        func consider(_ part: EmailAttachmentValue, maxBytes: Int) {
            totalParts += 1
            guard !part.blobId.isEmpty else { return }
            guard part.size <= Int64(maxBytes) else {
                skippedSize += 1
                return
            }
            guard !cache.contains(blobId: part.blobId) else {
                cacheHits += 1
                return
            }
            guard seenBlobs.insert(part.blobId).inserted else { return }
            candidates.append(
                AttachmentCandidate(
                    blobId: part.blobId,
                    filename: part.name ?? "attachment",
                    contentType: part.type.isEmpty ? "application/octet-stream" : part.type
                )
            )
        }

        for row in attachmentRows {
            if includeInlineCIDs {
                let inlineParts = StorageJSON.decode([EmailAttachmentValue].self, from: row.inlinePartsJson) ?? []
                for part in inlineParts {
                    consider(part, maxBytes: maxInlineBytes)
                }
            }
            let attachments = StorageJSON.decode([EmailAttachmentValue].self, from: row.attachmentsJson) ?? []
            for part in attachments {
                let isInline = (part.disposition?.lowercased() == "inline" && part.cid != nil)
                if isInline {
                    if includeInlineCIDs {
                        consider(part, maxBytes: maxInlineBytes)
                    }
                } else {
                    consider(part, maxBytes: effectiveMaxAttachmentBytes)
                }
            }
        }
        let scanMs = PerfLogger.elapsedMs(since: tScan)

        PerfLogger.log(
            "[ThreadPerf] SyncEngine.prefetchAttachments.plan emails=\(immutableEmailIds.count) parts=\(totalParts) cacheHits=\(cacheHits) skippedSize=\(skippedSize) toDownload=\(candidates.count) dbReadMs=\(PerfLogger.formatMs(dbReadMs)) scanMs=\(PerfLogger.formatMs(scanMs))"
        )

        guard !candidates.isEmpty, !Task.isCancelled else { return }

        let tDownload = PerfLogger.now()
        let maxConcurrency = 3
        await withTaskGroup(of: Void.self) { group in
            var nextIndex = 0
            while nextIndex < min(maxConcurrency, candidates.count) {
                let item = candidates[nextIndex]
                nextIndex += 1
                group.addTask(priority: .utility) { [weak self] in
                    guard !Task.isCancelled, let self else { return }
                    _ = try? await self.downloadAttachment(
                        blobId: item.blobId,
                        filename: item.filename,
                        contentType: item.contentType
                    )
                }
            }

            while await group.next() != nil {
                guard !Task.isCancelled else {
                    group.cancelAll()
                    return
                }
                guard !currentPrefetchEnvironment().shouldSkipPrefetch else {
                    group.cancelAll()
                    return
                }
                if nextIndex < candidates.count {
                    let item = candidates[nextIndex]
                    nextIndex += 1
                    group.addTask(priority: .utility) { [weak self] in
                        guard !Task.isCancelled, let self else { return }
                        _ = try? await self.downloadAttachment(
                            blobId: item.blobId,
                            filename: item.filename,
                            contentType: item.contentType
                        )
                    }
                }
            }
        }
        let downloadMs = PerfLogger.elapsedMs(since: tDownload)
        let totalMs = PerfLogger.elapsedMs(since: tStart)
        PerfLogger.log(
            "[ThreadPerf] SyncEngine.prefetchAttachments.done candidates=\(candidates.count) cancelled=\(Task.isCancelled) downloadMs=\(PerfLogger.formatMs(downloadMs)) totalMs=\(PerfLogger.formatMs(totalMs))"
        )
    }

    // MARK: - Cache Maintenance

    /// Runs LRU eviction on the attachment disk cache if configured.
    public func evictAttachmentCacheIfNeeded() {
        guard !isShutDown else { return }
        attachmentCache?.evictIfNeeded()
    }
}
