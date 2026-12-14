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

    /// Loads live SQLite email counts, SQLite file sizes (including WAL/SHM), and `AttachmentDiskCache` usage.
    static func load(
        database: AppGroupDatabase,
        accountId: String?,
        attachmentCache: AttachmentDiskCache
    ) async -> SettingsStorageStats {
        let dbURL = database.databaseURL

        let counts: (emails: Int, threads: Int) = await Task.detached(priority: .userInitiated) {
            guard let accountId else { return (0, 0) }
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
            return result ?? (0, 0)
        }.value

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
    }

    /// Trims unpinned cached attachments in LRU order so disk usage respects a newly lowered `maxBytes` cap.
    static func enforceAttachmentCacheLimit(
        _ attachmentCache: AttachmentDiskCache,
        maxBytes: Int64
    ) {
        let targetBytes = max(0, maxBytes)
        var currentBytes = attachmentCache.totalCachedBytes
        if currentBytes > targetBytes {
            let candidates = attachmentCache.allEntries.sorted { lhs, rhs in
                if lhs.lastAccessedAt != rhs.lastAccessedAt {
                    return lhs.lastAccessedAt < rhs.lastAccessedAt
                }
                return lhs.blobId < rhs.blobId
            }
            for entry in candidates {
                guard currentBytes > targetBytes else { break }
                if attachmentCache.remove(blobId: entry.blobId) {
                    currentBytes -= entry.byteSize
                }
            }
        }
        attachmentCache.evictIfNeeded()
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
