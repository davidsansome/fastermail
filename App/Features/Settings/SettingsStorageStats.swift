import Foundation
import GRDB
import Storage

/// Snapshot of local offline storage usage displayed in `SettingsView`.
struct SettingsStorageStats: Equatable, Sendable {
    var cachedEmailCount: Int = 0
    var cachedThreadCount: Int = 0
    var databaseBytes: Int64 = 0
    var attachmentCacheBytes: Int64 = 0
    var attachmentEntryCount: Int = 0

    static let empty = SettingsStorageStats()

    /// Loads live SQLite email counts, SQLite file sizes (including WAL/SHM), and `AttachmentDiskCache` usage
    /// completely off the main actor.
    static func load(
        database: AppGroupDatabase,
        accountId: String?,
        attachmentCache: AttachmentDiskCache
    ) async -> SettingsStorageStats {
        let dbURL = database.databaseURL

        return await Task.detached(priority: .userInitiated) {
            let counts: (emails: Int, threads: Int)
            if let accountId {
                let result = try? database.reader.read { db -> (Int, Int) in
                    let emailCount = try Int.fetchOne(
                        db,
                        sql: "SELECT COUNT(*) FROM emails WHERE accountId = ?",
                        arguments: [accountId]
                    ) ?? 0
                    let threadCount = try Int.fetchOne(
                        db,
                        sql: "SELECT COUNT(DISTINCT threadId) FROM emails WHERE accountId = ?",
                        arguments: [accountId]
                    ) ?? 0
                    return (emailCount, threadCount)
                }
                counts = result ?? (0, 0)
            } else {
                counts = (0, 0)
            }

            let dbBytes = Self.measureDatabaseFileSize(at: dbURL)
            let cacheBytes = attachmentCache.totalCachedBytes
            let cacheEntries = attachmentCache.allEntries.count

            return SettingsStorageStats(
                cachedEmailCount: counts.emails,
                cachedThreadCount: counts.threads,
                databaseBytes: dbBytes,
                attachmentCacheBytes: cacheBytes,
                attachmentEntryCount: cacheEntries
            )
        }.value
    }

    /// Updates `AttachmentDiskCache`'s active byte limit and evicts unpinned LRU entries off the main actor,
    /// strictly preserving any pinned blobs.
    static func enforceAttachmentCacheLimit(
        _ attachmentCache: AttachmentDiskCache,
        maxBytes: Int64
    ) async {
        let targetBytes = max(0, maxBytes)
        await Task.detached(priority: .userInitiated) {
            try? attachmentCache.setMaxBytes(targetBytes)
        }.value
    }

    /// Removes all unpinned cached attachment blobs off the main actor.
    static func clearUnpinnedAttachments(_ attachmentCache: AttachmentDiskCache) async {
        await Task.detached(priority: .userInitiated) {
            attachmentCache.clearUnpinned()
        }.value
    }

    static func formattedByteCount(_ bytes: Int64) -> String {
        let formatter = ByteCountFormatter()
        formatter.allowedUnits = [.useKB, .useMB, .useGB]
        formatter.countStyle = .file
        formatter.zeroPadsFractionDigits = false
        return formatter.string(fromByteCount: max(0, bytes))
    }

    static func formattedCacheCap(megabytes: Int) -> String {
        if megabytes >= 1024 {
            let gb = Double(megabytes) / 1024.0
            if abs(gb - gb.rounded()) < 0.05 {
                return "\(Int(gb.rounded())) GB"
            }
            return String(format: "%.1f GB", gb)
        }
        return "\(megabytes) MB"
    }

    private static func measureDatabaseFileSize(at databaseURL: URL?) -> Int64 {
        guard let databaseURL else { return 0 }
        let fm = FileManager.default
        let candidatePaths = [
            databaseURL.path,
            databaseURL.path + "-wal",
            databaseURL.path + "-shm",
        ]

        var total: Int64 = 0
        for path in candidatePaths {
            if let attrs = try? fm.attributesOfItem(atPath: path),
               let size = (attrs[.size] as? NSNumber)?.int64Value
            {
                total += size
            }
        }
        return total
    }
}
