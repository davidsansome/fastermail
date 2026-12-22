import Foundation
import Synchronization

/// Metadata tracked for each cached attachment blob.
public struct CachedAttachmentEntry: Codable, Equatable, Sendable {
    public let blobId: String
    public let filename: String
    public let relativePath: String
    public let byteSize: Int64
    public var lastAccessedAt: Double
    public let createdAt: Double

    public init(
        blobId: String,
        filename: String,
        relativePath: String,
        byteSize: Int64,
        lastAccessedAt: Double,
        createdAt: Double
    ) {
        self.blobId = blobId
        self.filename = filename
        self.relativePath = relativePath
        self.byteSize = byteSize
        self.lastAccessedAt = lastAccessedAt
        self.createdAt = createdAt
    }
}

/// Thread-safe LRU attachment disk cache storing blobs at
/// `<rootDirectory>/blobs/<blobId>/<sanitizedFilename>`.
///
/// Supports configurable byte limits (default 500 MB) and reference-counted pinning
/// (`pin(blobId:)` / `unpin(blobId:)` / atomic `pinnedURL(forBlobId:)`) so LRU eviction
/// and concurrent updates never delete an attachment currently open in QuickLook or an
/// inline viewer.
public final class AttachmentDiskCache: Sendable {
    public let rootDirectory: URL
    public let blobsDirectory: URL

    /// Current maximum cache capacity in bytes. Mutable via ``setMaxBytes(_:)``.
    public var maxBytes: Int64 {
        state.withLock { $0.maxBytes }
    }

    private let metadataURL: URL
    private let stagingDirectory: URL
    private let now: @Sendable () -> Date

    private struct State {
        var maxBytes: Int64
        var entries: [String: CachedAttachmentEntry] = [:]
        /// In-memory index of cached blob IDs, seeded once from disk on init and maintained
        /// atomically on every mutation/eviction so `contains(blobId:)` is strictly O(1) with
        /// zero filesystem syscalls on hot UI paths.
        var cachedBlobIds: Set<String> = []
        var pinCounts: [String: Int] = [:]
        /// Old file paths superseded while a blob was pinned; removed once its last pin releases.
        var deferredDeletions: [String: [URL]] = [:]
    }

    private let state: Mutex<State>
    /// Held over taking a metadata snapshot and writing it, and over ``removeAll()``, so that filenames
    /// snapshotted before a removal can't be written after it. Taken before `state`, never inside it.
    private let persistence = Mutex(())
    /// Lets a test act between a metadata snapshot and its write.
    let beforeMetadataWrite = Mutex<(@Sendable () -> Void)?>(nil)

    public init(
        rootDirectory: URL,
        maxBytes: Int64 = StorageConstants.defaultAttachmentCacheMaxBytes,
        now: @escaping @Sendable () -> Date = Date.init
    ) throws {
        self.rootDirectory = rootDirectory
        self.blobsDirectory = rootDirectory.appendingPathComponent("blobs", isDirectory: true)
        self.stagingDirectory = rootDirectory.appendingPathComponent(".staging", isDirectory: true)
        self.metadataURL = rootDirectory.appendingPathComponent("cache_metadata.json", isDirectory: false)
        self.state = Mutex(State(maxBytes: max(0, maxBytes)))
        self.now = now

        let fm = FileManager.default
        try fm.createDirectory(at: blobsDirectory, withIntermediateDirectories: true, attributes: nil)
        try fm.createDirectory(at: stagingDirectory, withIntermediateDirectories: true, attributes: nil)
        createDirectories()

        loadAndReconcileMetadata()
    }

    // MARK: - Pinning (Protects Open Attachments From Eviction)

    /// Increments the pin reference count for `blobId`, preventing LRU eviction from deleting it.
    public func pin(blobId: String) {
        state.withLock { state in
            state.pinCounts[blobId, default: 0] += 1
        }
    }

    /// Decrements the pin reference count for `blobId`. Cleans up any deferred superseded files
    /// and triggers LRU eviction once the last pin is released.
    public func unpin(blobId: String) {
        let isReleased: Bool = state.withLock { state in
            guard let current = state.pinCounts[blobId] else { return false }
            if current <= 1 {
                state.pinCounts.removeValue(forKey: blobId)
                if let obsoleteURLs = state.deferredDeletions.removeValue(forKey: blobId) {
                    let fm = FileManager.default
                    for url in obsoleteURLs {
                        try? fm.removeItem(at: url)
                    }
                }
                evictLocked(&state, protectingBlobId: nil)
                return true
            } else {
                state.pinCounts[blobId] = current - 1
                return false
            }
        }
        if isReleased {
            persistMetadata()
        }
    }

    /// Returns `true` if `blobId` currently has at least one active pin.
    public func isPinned(blobId: String) -> Bool {
        state.withLock { state in
            (state.pinCounts[blobId] ?? 0) > 0
        }
    }

    /// Atomically looks up `blobId`, refreshes its LRU timestamp, and increments its pin count
    /// under a single lock so no concurrent `store` can evict the blob between lookup and pin.
    /// The caller must balance every non-nil return with a matching `unpin(blobId:)`.
    public func pinnedURL(forBlobId blobId: String) -> URL? {
        #if DEBUG
        let t0 = StoragePerfLogger.now()
        #endif
        let timestamp = now().timeIntervalSince1970
        let result: URL? = state.withLock { state in
            guard var entry = state.entries[blobId] else { return nil }
            let fileURL = rootDirectory.appendingPathComponent(entry.relativePath)
            guard FileManager.default.fileExists(atPath: fileURL.path) else {
                state.entries.removeValue(forKey: blobId)
                state.cachedBlobIds.remove(blobId)
                return nil
            }
            entry.lastAccessedAt = timestamp
            state.entries[blobId] = entry
            state.pinCounts[blobId, default: 0] += 1
            return fileURL
        }
        #if DEBUG
        let elapsed = StoragePerfLogger.elapsedMs(since: t0)
        if elapsed >= 1.0 {
            StoragePerfLogger.log(
                "[ThreadPerf] Storage.attachmentCache.pinnedURL hit=\(result != nil) ms=\(StoragePerfLogger.formatMs(elapsed))"
            )
        }
        #endif
        return result
    }

    // MARK: - Store & Lookup

    /// Stores `data` at `<rootDirectory>/blobs/<blobId>/<sanitizedFilename>`, updates LRU
    /// metadata, and evicts oldest unpinned entries as needed to stay within `maxBytes`.
    ///
    /// Disk writes happen outside the mutex lock via a staging file so concurrent readers
    /// and `isPinned` checks are never blocked on large blob I/O.
    @discardableResult
    public func store(
        blobId: String,
        filename: String,
        data: Data
    ) throws -> URL {
        try validateBlobID(blobId)
        let stagedURL = stagingDirectory.appendingPathComponent(UUID().uuidString, isDirectory: false)
        try data.write(to: stagedURL, options: [.atomic])
        do {
            return try store(blobId: blobId, filename: filename, movingFileAt: stagedURL)
        } catch {
            try? FileManager.default.removeItem(at: stagedURL)
            throw error
        }
    }

    /// Moves an already-downloaded temporary file into the cache at
    /// `<rootDirectory>/blobs/<blobId>/<sanitizedFilename>`.
    ///
    /// If `blobId` is currently pinned, never deletes an open file from under its viewer:
    /// same-path replacements use atomic rename (`replaceItemAt`) and different-path
    /// replacements defer deleting the old file until the last `unpin(blobId:)`.
    @discardableResult
    public func store(
        blobId: String,
        filename: String,
        movingFileAt sourceURL: URL
    ) throws -> URL {
        #if DEBUG
        let t0 = StoragePerfLogger.now()
        #endif
        try validateBlobID(blobId)
        let sanitizedName = Self.sanitizeFilename(filename)
        let blobDir = blobsDirectory.appendingPathComponent(blobId, isDirectory: true)
        let destinationURL = blobDir.appendingPathComponent(sanitizedName, isDirectory: false)
        let relativePath = "blobs/\(blobId)/\(sanitizedName)"
        let timestamp = now().timeIntervalSince1970

        let fm = FileManager.default
        let attributes = try fm.attributesOfItem(atPath: sourceURL.path)
        let byteSize = (attributes[.size] as? NSNumber)?.int64Value ?? 0

        let entryCount: Int = try state.withLock { state in
            let isCurrentlyPinned = (state.pinCounts[blobId] ?? 0) > 0
            try fm.createDirectory(at: blobDir, withIntermediateDirectories: true, attributes: nil)

            if let existing = state.entries[blobId], existing.relativePath != relativePath {
                let oldURL = rootDirectory.appendingPathComponent(existing.relativePath)
                if isCurrentlyPinned {
                    state.deferredDeletions[blobId, default: []].append(oldURL)
                } else {
                    try? fm.removeItem(at: oldURL)
                }
            }

            if fm.fileExists(atPath: destinationURL.path) {
                // Atomic replace preserves any open file descriptor reading the old inode.
                _ = try fm.replaceItemAt(destinationURL, withItemAt: sourceURL)
            } else {
                try fm.moveItem(at: sourceURL, to: destinationURL)
            }

            #if os(iOS)
            try? fm.setAttributes(
                [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
                ofItemAtPath: destinationURL.path
            )
            #endif

            let entry = CachedAttachmentEntry(
                blobId: blobId,
                filename: sanitizedName,
                relativePath: relativePath,
                byteSize: byteSize,
                lastAccessedAt: timestamp,
                createdAt: timestamp
            )
            state.entries[blobId] = entry
            state.cachedBlobIds.insert(blobId)

            evictLocked(&state, protectingBlobId: blobId)
            return state.entries.count
        }

        #if DEBUG
        let tPersist = StoragePerfLogger.now()
        #endif
        persistMetadata()
        #if DEBUG
        let persistMs = StoragePerfLogger.elapsedMs(since: tPersist)
        let totalMs = StoragePerfLogger.elapsedMs(since: t0)
        StoragePerfLogger.log(
            "[ThreadPerf] Storage.attachmentCache.store bytes=\(byteSize) entries=\(entryCount) persistMs=\(StoragePerfLogger.formatMs(persistMs)) totalMs=\(StoragePerfLogger.formatMs(totalMs))"
        )
        #endif
        return destinationURL
    }

    /// Returns the cached file URL for `blobId` if present on disk, and refreshes its
    /// `lastAccessedAt` timestamp in memory for LRU tracking.
    public func url(forBlobId blobId: String) -> URL? {
        let timestamp = now().timeIntervalSince1970
        return state.withLock { state in
            guard var entry = state.entries[blobId] else { return nil }
            let fileURL = rootDirectory.appendingPathComponent(entry.relativePath)
            guard FileManager.default.fileExists(atPath: fileURL.path) else {
                state.entries.removeValue(forKey: blobId)
                state.cachedBlobIds.remove(blobId)
                return nil
            }
            entry.lastAccessedAt = timestamp
            state.entries[blobId] = entry
            return fileURL
        }
    }

    /// Returns `true` if `blobId` is currently cached without modifying its LRU timestamp.
    /// Uses the in-memory `cachedBlobIds` set for strictly O(1) lookup with zero filesystem syscalls.
    public func contains(blobId: String) -> Bool {
        state.withLock { $0.cachedBlobIds.contains(blobId) }
    }

    /// Total bytes across all entries currently tracked in the cache.
    public var totalCachedBytes: Int64 {
        state.withLock { state in
            state.entries.values.reduce(0) { $0 + $1.byteSize }
        }
    }

    /// Snapshot of all tracked cache entries.
    public var allEntries: [CachedAttachmentEntry] {
        state.withLock { state in
            Array(state.entries.values)
        }
    }

    /// Updates the cache capacity limit and immediately evicts oldest unpinned entries
    /// as needed to fit within `newMaxBytes`. Pinned entries are strictly preserved.
    public func setMaxBytes(_ newMaxBytes: Int64) throws {
        guard newMaxBytes >= 0 else {
            throw StorageError.invalidRecord("Attachment cache maxBytes must be non-negative (got \(newMaxBytes)).")
        }
        state.withLock { state in
            state.maxBytes = newMaxBytes
            evictLocked(&state, protectingBlobId: nil)
        }
        persistMetadata()
    }

    /// Removes a specific cached blob. Strictly skips removal while the blob is pinned.
    @discardableResult
    public func remove(blobId: String, force: Bool = false) -> Bool {
        let removed: Bool = state.withLock { state in
            if (state.pinCounts[blobId] ?? 0) > 0 {
                return false
            }
            guard state.entries.removeValue(forKey: blobId) != nil else {
                return false
            }
            state.cachedBlobIds.remove(blobId)
            state.deferredDeletions.removeValue(forKey: blobId)
            let blobDir = blobsDirectory.appendingPathComponent(blobId, isDirectory: true)
            try? FileManager.default.removeItem(at: blobDir)
            return true
        }
        if removed {
            persistMetadata()
        }
        return removed
    }

    /// Evicts oldest unpinned entries until `totalCachedBytes <= maxBytes` (or no unpinned
    /// entries remain).
    public func evictIfNeeded() {
        state.withLock { state in
            evictLocked(&state, protectingBlobId: nil)
        }
        persistMetadata()
    }

    /// Removes all unpinned cached blobs while preserving any pinned blobs.
    public func clearUnpinned() {
        state.withLock { state in
            let unpinnedIds = state.entries.keys.filter { (state.pinCounts[$0] ?? 0) == 0 }
            let fm = FileManager.default
            for blobId in unpinnedIds {
                state.entries.removeValue(forKey: blobId)
                state.cachedBlobIds.remove(blobId)
                state.deferredDeletions.removeValue(forKey: blobId)
                let blobDir = blobsDirectory.appendingPathComponent(blobId, isDirectory: true)
                try? fm.removeItem(at: blobDir)
            }
        }
        persistMetadata()
    }

    /// Removes everything, pinned blobs and filenames in the metadata included (sign-out).
    public func removeAll() {
        persistence.withLock { _ in
            state.withLock { state in
                let fm = FileManager.default
                for directory in [blobsDirectory, stagingDirectory] {
                    try? fm.removeItem(at: directory)
                }
                createDirectories()
                try? fm.removeItem(at: metadataURL)
                state.entries = [:]
                state.cachedBlobIds = []
                state.pinCounts = [:]
                state.deferredDeletions = [:]
            }
        }
    }

    private func createDirectories() {
        let fm = FileManager.default
        for directory in [blobsDirectory, stagingDirectory] {
            try? fm.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        #if os(iOS)
        try? fm.setAttributes(
            [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
            ofItemAtPath: blobsDirectory.path
        )
        #endif
    }

    // MARK: - Filename & Blob ID Sanitization

    /// Sanitizes an untrusted attachment filename into a safe single path component
    /// bounded to <= 200 UTF-8 bytes (safely under APFS's 255-byte component limit).
    public static func sanitizeFilename(_ raw: String) -> String {
        let baseName = raw
            .replacingOccurrences(of: "\\", with: "/")
            .split(separator: "/")
            .last
            .map(String.init) ?? ""

        let forbidden = CharacterSet(charactersIn: "/\\:\0<>|?*\"")
            .union(.controlCharacters)

        var cleanedScalars = String.UnicodeScalarView()
        for scalar in baseName.unicodeScalars {
            if forbidden.contains(scalar) {
                cleanedScalars.append("_")
            } else {
                cleanedScalars.append(scalar)
            }
        }

        var sanitized = String(cleanedScalars)
            .trimmingCharacters(in: .whitespacesAndNewlines)

        // Prevent hidden dotfiles or "." / ".." traversal names.
        while sanitized.hasPrefix(".") {
            sanitized.removeFirst()
        }
        sanitized = sanitized.trimmingCharacters(in: .whitespacesAndNewlines)

        if sanitized.isEmpty {
            return "attachment"
        }

        // Enforce a safe maximum UTF-8 byte length (<= 200 bytes) while preserving any extension.
        let maxUTF8Bytes = 200
        if sanitized.utf8.count > maxUTF8Bytes {
            let ns = sanitized as NSString
            let ext = ns.pathExtension
            if !ext.isEmpty && ext.utf8.count <= 32 {
                let suffix = ".\(ext)"
                let stemBudget = max(1, maxUTF8Bytes - suffix.utf8.count)
                let truncatedStem = truncateUTF8(ns.deletingPathExtension, maxBytes: stemBudget)
                sanitized = truncatedStem.isEmpty ? "attachment\(suffix)" : "\(truncatedStem)\(suffix)"
            } else {
                let truncated = truncateUTF8(sanitized, maxBytes: maxUTF8Bytes)
                sanitized = truncated.isEmpty ? "attachment" : truncated
            }
        }

        return sanitized
    }

    private static func truncateUTF8(_ input: String, maxBytes: Int) -> String {
        var result = ""
        var byteCount = 0
        for char in input {
            let charBytes = char.utf8.count
            if byteCount + charBytes > maxBytes {
                break
            }
            result.append(char)
            byteCount += charBytes
        }
        return result
    }

    private func validateBlobID(_ blobId: String) throws {
        guard !blobId.isEmpty,
              !blobId.contains("/"),
              !blobId.contains("\\"),
              !blobId.contains("\0"),
              blobId != ".",
              blobId != "..",
              !blobId.contains("..")
        else {
            throw StorageError.invalidAttachmentBlobID(blobId)
        }
    }

    // MARK: - Private Locked Helpers

    private func evictLocked(_ state: inout State, protectingBlobId: String?) {
        var total = state.entries.values.reduce(Int64(0)) { $0 + $1.byteSize }
        guard total > state.maxBytes else { return }

        let candidates = state.entries.values
            .filter { entry in
                if let protectingBlobId, entry.blobId == protectingBlobId {
                    return false
                }
                return (state.pinCounts[entry.blobId] ?? 0) == 0
            }
            .sorted { lhs, rhs in
                if lhs.lastAccessedAt != rhs.lastAccessedAt {
                    return lhs.lastAccessedAt < rhs.lastAccessedAt
                }
                return lhs.blobId < rhs.blobId
            }

        let fm = FileManager.default
        for candidate in candidates {
            guard total > state.maxBytes else { break }
            state.entries.removeValue(forKey: candidate.blobId)
            state.cachedBlobIds.remove(candidate.blobId)
            state.deferredDeletions.removeValue(forKey: candidate.blobId)
            let blobDir = blobsDirectory.appendingPathComponent(candidate.blobId, isDirectory: true)
            try? fm.removeItem(at: blobDir)
            total -= candidate.byteSize
        }
    }

    private func loadAndReconcileMetadata() {
        let fm = FileManager.default

        // Clean any leftover staging files from a prior crash.
        if let staged = try? fm.contentsOfDirectory(at: stagingDirectory, includingPropertiesForKeys: nil) {
            for item in staged {
                try? fm.removeItem(at: item)
            }
        }

        state.withLock { state in
            if let data = try? Data(contentsOf: metadataURL),
               let decoded = try? JSONDecoder().decode([String: CachedAttachmentEntry].self, from: data)
            {
                for (blobId, entry) in decoded {
                    let fileURL = rootDirectory.appendingPathComponent(entry.relativePath)
                    if fm.fileExists(atPath: fileURL.path) {
                        state.entries[blobId] = entry
                        state.cachedBlobIds.insert(blobId)
                    }
                }
            }

            // Remove orphan blob directories not tracked in metadata (e.g. after a crash
            // between moving a file and persisting metadata) so disk space cannot leak unbounded.
            if let subdirs = try? fm.contentsOfDirectory(at: blobsDirectory, includingPropertiesForKeys: nil) {
                for dir in subdirs {
                    let blobId = dir.lastPathComponent
                    if state.entries[blobId] == nil {
                        try? fm.removeItem(at: dir)
                    }
                }
            }
        }

        persistMetadata()
    }

    private func persistMetadata() {
        persistence.withLock { _ in
            let entries = state.withLock { $0.entries }
            beforeMetadataWrite.withLock { $0 }?()
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            if let data = try? encoder.encode(entries) {
                try? data.write(to: metadataURL, options: [.atomic])
            }
        }
    }
}
