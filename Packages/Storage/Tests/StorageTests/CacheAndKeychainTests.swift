import Foundation
#if canImport(Security)
import Security
#endif
import Testing
@testable import Storage

@Suite("AttachmentDiskCache & SharedKeychain")
struct CacheAndKeychainTests {
    private func makeTempDirectory() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("fastermail-cache-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    // MARK: - AttachmentDiskCache

    @Test("Stores blobs at blobs/<blobId>/<sanitizedFilename> and rejects traversal blob IDs")
    func blobPathLayoutAndSanitization() throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let cache = try AttachmentDiskCache(rootDirectory: dir, maxBytes: 1024 * 1024)

        let url = try cache.store(
            blobId: "blob-123",
            filename: "../../secret:report?.pdf",
            data: Data("PDF-BYTES".utf8)
        )

        #expect(url.path.hasSuffix("/blobs/blob-123/secret_report_.pdf"))
        #expect(FileManager.default.fileExists(atPath: url.path))
        #expect(try Data(contentsOf: url) == Data("PDF-BYTES".utf8))

        // Invalid blob IDs must throw.
        #expect(throws: StorageError.invalidAttachmentBlobID("../escape")) {
            _ = try cache.store(blobId: "../escape", filename: "a.txt", data: Data("x".utf8))
        }
        #expect(throws: StorageError.invalidAttachmentBlobID("nested/path")) {
            _ = try cache.store(blobId: "nested/path", filename: "a.txt", data: Data("x".utf8))
        }
        #expect(throws: StorageError.invalidAttachmentBlobID("")) {
            _ = try cache.store(blobId: "", filename: "a.txt", data: Data("x".utf8))
        }

        // Hidden dotfiles, empty names, and long multibyte CJK/emoji names sanitize within 200 UTF-8 bytes.
        #expect(AttachmentDiskCache.sanitizeFilename("...hidden.txt") == "hidden.txt")
        #expect(AttachmentDiskCache.sanitizeFilename("///") == "attachment")

        let longCJK = String(repeating: "東京", count: 80) + ".pdf"
        let sanitizedCJK = AttachmentDiskCache.sanitizeFilename(longCJK)
        #expect(sanitizedCJK.utf8.count <= 200)
        #expect(sanitizedCJK.hasSuffix(".pdf"))
    }

    @Test("LRU eviction respects lastAccessedAt and never evicts pinned open attachments")
    func lruEvictionWithOpenFilePinning() throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let clock = MutableClock(start: 1000)
        let cache = try AttachmentDiskCache(
            rootDirectory: dir,
            maxBytes: 100,
            now: { clock.current }
        )

        let bytes40 = Data(repeating: 0x41, count: 40)

        // Store A (40B @ t=1000) and B (40B @ t=1001). Total = 80B <= 100B.
        try cache.store(blobId: "A", filename: "a.pdf", data: bytes40)
        clock.advance(by: 1)
        try cache.store(blobId: "B", filename: "b.pdf", data: bytes40)

        // Touch A (@ t=1002) so B becomes the least-recently-used item.
        clock.advance(by: 1)
        #expect(cache.url(forBlobId: "A") != nil)

        // Store C (40B @ t=1003) -> total would be 120B > 100B, so B (LRU) must be evicted!
        clock.advance(by: 1)
        try cache.store(blobId: "C", filename: "c.pdf", data: bytes40)

        #expect(cache.contains(blobId: "A"))
        #expect(!cache.contains(blobId: "B"))
        #expect(cache.contains(blobId: "C"))
        #expect(cache.totalCachedBytes == 80)

        // Now pin A twice (simulating two open references) while A is the oldest item (t=1002 vs C at t=1003).
        cache.pin(blobId: "A")
        cache.pin(blobId: "A")
        #expect(cache.isPinned(blobId: "A"))

        // Store D (40B @ t=1004) -> total 120B > 100B. A is oldest, but PINNED, so C must be evicted instead!
        clock.advance(by: 1)
        try cache.store(blobId: "D", filename: "d.pdf", data: bytes40)

        #expect(cache.contains(blobId: "A"), "Pinned blob A must NEVER be evicted")
        #expect(!cache.contains(blobId: "C"), "Unpinned blob C should be evicted instead of pinned A")
        #expect(cache.contains(blobId: "D"))
        #expect(cache.totalCachedBytes == 80)

        // Pin D as well, then store E (40B @ t=1005) -> both A and D are pinned, so total temporarily reaches 120B
        // and neither pinned file is deleted.
        cache.pin(blobId: "D")
        clock.advance(by: 1)
        try cache.store(blobId: "E", filename: "e.pdf", data: bytes40)
        #expect(cache.contains(blobId: "A"))
        #expect(cache.contains(blobId: "D"))
        #expect(cache.contains(blobId: "E"))
        #expect(cache.totalCachedBytes == 120)

        // Unpin A once -> still pinned (ref count 1), must NOT be evicted yet.
        cache.unpin(blobId: "A")
        #expect(cache.isPinned(blobId: "A"))
        #expect(cache.contains(blobId: "A"))

        // Second unpin drops ref count to 0 -> triggers eviction of A (oldest unpinned), bringing cache back <= 100B!
        cache.unpin(blobId: "A")
        #expect(!cache.isPinned(blobId: "A"))
        #expect(!cache.contains(blobId: "A"))
        #expect(cache.contains(blobId: "D"))
        #expect(cache.contains(blobId: "E"))
        #expect(cache.totalCachedBytes == 80)
    }

    @Test("Metadata reloads across cache restarts and reconciles missing files")
    func cacheMetadataPersistence() throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let url1: URL
        do {
            let cache = try AttachmentDiskCache(rootDirectory: dir, maxBytes: 1024)
            url1 = try cache.store(blobId: "b1", filename: "hello.txt", data: Data("hello".utf8))
            _ = try cache.store(blobId: "b2", filename: "world.txt", data: Data("world".utf8))
        }

        // Externally remove b1 on disk to test reconciliation.
        try FileManager.default.removeItem(at: url1)

        let reloaded = try AttachmentDiskCache(rootDirectory: dir, maxBytes: 1024)
        #expect(!reloaded.contains(blobId: "b1"))
        #expect(reloaded.contains(blobId: "b2"))
        #expect(reloaded.totalCachedBytes == 5)
    }

    @Test("store(movingFileAt:) moves downloaded file and clearUnpinned preserves pinned blobs")
    func moveStoreAndClearUnpinned() throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let tempFile = dir.appendingPathComponent("download.tmp")
        try Data("streamed-attachment".utf8).write(to: tempFile)

        let cache = try AttachmentDiskCache(rootDirectory: dir, maxBytes: 1024)
        let movedURL = try cache.store(blobId: "moved-1", filename: "invoice.pdf", movingFileAt: tempFile)
        #expect(!FileManager.default.fileExists(atPath: tempFile.path))
        #expect(movedURL.path.hasSuffix("/blobs/moved-1/invoice.pdf"))
        #expect(try Data(contentsOf: movedURL) == Data("streamed-attachment".utf8))

        _ = try cache.store(blobId: "ephemeral-2", filename: "temp.txt", data: Data("12345".utf8))
        cache.pin(blobId: "moved-1")
        cache.clearUnpinned()

        #expect(cache.contains(blobId: "moved-1"))
        #expect(!cache.contains(blobId: "ephemeral-2"))

        // Overwriting a pinned blob with a different filename must NOT delete the open file until unpin.
        let newURL = try cache.store(blobId: "moved-1", filename: "renamed.pdf", data: Data("updated".utf8))
        #expect(FileManager.default.fileExists(atPath: movedURL.path), "Open pinned file must remain intact until unpin")
        #expect(FileManager.default.fileExists(atPath: newURL.path))

        cache.unpin(blobId: "moved-1")
        #expect(!FileManager.default.fileExists(atPath: movedURL.path), "Superseded file should be cleaned up on final unpin")

        // Atomic pinnedURL looks up and pins under one lock.
        let atomicURL = try #require(cache.pinnedURL(forBlobId: "moved-1"))
        #expect(atomicURL == newURL)
        #expect(cache.isPinned(blobId: "moved-1"))
        cache.unpin(blobId: "moved-1")

        // Orphan directory on disk not tracked in metadata is cleaned up on init.
        let orphanDir = dir.appendingPathComponent("blobs/orphan-blob", isDirectory: true)
        try FileManager.default.createDirectory(at: orphanDir, withIntermediateDirectories: true)
        try Data("orphan".utf8).write(to: orphanDir.appendingPathComponent("junk.bin"))
        _ = try AttachmentDiskCache(rootDirectory: dir, maxBytes: 1024)
        #expect(!FileManager.default.fileExists(atPath: orphanDir.path))
    }

    @Test("setMaxBytes dynamically updates cap, evicts unpinned entries, and strictly preserves pinned blobs")
    func dynamicSetMaxBytesAndPinnedRemoveProtection() throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let clock = MutableClock(start: 2000)
        let cache = try AttachmentDiskCache(rootDirectory: dir, maxBytes: 200, now: { clock.current })
        let chunk50 = Data(repeating: 0x55, count: 50)

        try cache.store(blobId: "b1", filename: "1.bin", data: chunk50)
        clock.advance(by: 1)
        try cache.store(blobId: "b2", filename: "2.bin", data: chunk50)
        clock.advance(by: 1)
        try cache.store(blobId: "b3", filename: "3.bin", data: chunk50)
        #expect(cache.totalCachedBytes == 150)

        // Pin oldest blob b1.
        cache.pin(blobId: "b1")

        // remove(blobId:) must strictly refuse while pinned (even with force: true).
        #expect(cache.remove(blobId: "b1") == false)
        #expect(cache.remove(blobId: "b1", force: true) == false)
        #expect(cache.contains(blobId: "b1"))

        // Negative maxBytes throws.
        #expect(throws: StorageError.self) {
            try cache.setMaxBytes(-1)
        }

        // Lower maxBytes to 60 -> b2 and b3 (unpinned) evicted, pinned b1 strictly preserved!
        try cache.setMaxBytes(60)
        #expect(cache.maxBytes == 60)
        #expect(cache.contains(blobId: "b1"))
        #expect(!cache.contains(blobId: "b2"))
        #expect(!cache.contains(blobId: "b3"))
        #expect(cache.totalCachedBytes == 50)

        // Raise maxBytes to 160 -> subsequent stores up to 160 must NOT evict at old 60B limit!
        try cache.setMaxBytes(160)
        #expect(cache.maxBytes == 160)
        clock.advance(by: 1)
        try cache.store(blobId: "b4", filename: "4.bin", data: chunk50)
        clock.advance(by: 1)
        try cache.store(blobId: "b5", filename: "5.bin", data: chunk50)
        #expect(cache.contains(blobId: "b1"))
        #expect(cache.contains(blobId: "b4"))
        #expect(cache.contains(blobId: "b5"))
        #expect(cache.totalCachedBytes == 150)

        cache.unpin(blobId: "b1")
        #expect(cache.remove(blobId: "b1") == true)
        #expect(!cache.contains(blobId: "b1"))
    }

    // MARK: - SharedKeychain & InMemoryKeychain

    @Test("SharedKeychain configures kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly and App Group access group")
    func sharedKeychainQueryConfiguration() {
        let keychain = SharedKeychain()
        #expect(keychain.service == StorageConstants.bundleIdentifier)
        #expect(keychain.accessGroup == StorageConstants.appGroupIdentifier)

        #if canImport(Security)
        let query = keychain.addQuery(data: Data("secret".utf8), forKey: "fastmail-token")
        #expect(query[kSecAttrService as String] as? String == StorageConstants.bundleIdentifier)
        #expect(query[kSecAttrAccessGroup as String] as? String == StorageConstants.appGroupIdentifier)
        #expect(query[kSecAttrAccount as String] as? String == "fastmail-token")
        #expect(
            (query[kSecAttrAccessible as String] as? String)
                == (kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as String)
        )
        #endif
    }

    @Test("InMemoryKeychain supports data, string, Codable, overwrite, delete, and deleteAll")
    func inMemoryKeychainOperations() throws {
        struct TokenPayload: Codable, Equatable {
            let token: String
            let accountId: String
        }

        let keychain: any KeychainStoring = InMemoryKeychain()

        #expect(try keychain.string(forKey: "k1") == nil)
        try keychain.setString("secret-token", forKey: "k1")
        #expect(try keychain.string(forKey: "k1") == "secret-token")

        try keychain.setString("rotated-token", forKey: "k1")
        #expect(try keychain.string(forKey: "k1") == "rotated-token")

        let payload = TokenPayload(token: "abc", accountId: "acc-1")
        try keychain.setCodable(payload, forKey: "k2")
        #expect(try keychain.codable(TokenPayload.self, forKey: "k2") == payload)

        try keychain.delete(forKey: "k1")
        #expect(try keychain.string(forKey: "k1") == nil)
        #expect(try keychain.codable(TokenPayload.self, forKey: "k2") == payload)

        try keychain.deleteAll()
        #expect(try keychain.codable(TokenPayload.self, forKey: "k2") == nil)
    }

    @Test("O(1) contains(blobId:) stays accurate across store, remove, eviction, and external file disappearance")
    func containsInMemorySetTracksLifecycle() throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let cache = try AttachmentDiskCache(rootDirectory: dir, maxBytes: 20)
        #expect(!cache.contains(blobId: "b1"))

        let url1 = try cache.store(blobId: "b1", filename: "a.bin", data: Data(repeating: 1, count: 10))
        _ = try cache.store(blobId: "b2", filename: "b.bin", data: Data(repeating: 2, count: 10))
        #expect(cache.contains(blobId: "b1"))
        #expect(cache.contains(blobId: "b2"))

        // Removing b2 immediately clears the in-memory set.
        #expect(cache.remove(blobId: "b2"))
        #expect(!cache.contains(blobId: "b2"))

        // If b1 disappears externally, url(forBlobId:) discovers it and reconciles the in-memory set.
        try FileManager.default.removeItem(at: url1)
        #expect(cache.url(forBlobId: "b1") == nil)
        #expect(!cache.contains(blobId: "b1"))
    }
}

private final class MutableClock: Sendable {
    private let lock = NSLock()
    private nonisolated(unsafe) var timestamp: TimeInterval

    init(start: TimeInterval) {
        self.timestamp = start
    }

    var current: Date {
        lock.withLock { Date(timeIntervalSince1970: timestamp) }
    }

    func advance(by seconds: TimeInterval) {
        lock.withLock { timestamp += seconds }
    }
}
