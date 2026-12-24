import Foundation
import GRDB
import Synchronization

/// The files a user attached to drafts, in a directory next to the database, until the server has them.
///
/// A file stays as long as a stored draft names it (`EmailAttachmentValue.localFile`) or a ``Hold`` keeps
/// it; ``AppGroupDatabase/removeUnusedDraftAttachments()`` removes the rest. Whoever has one that no
/// stored draft names yet, or is about to read which ones a draft names, needs a hold until it is stored.
public final class DraftAttachmentStore: Sendable {
    /// Keeps files until it is let go, or released file by file.
    public final class Hold: Sendable {
        private struct Kept {
            var files: Set<String> = []
            var isEverything: Bool
        }

        private let store: DraftAttachmentStore
        private let kept: Mutex<Kept>

        fileprivate init(store: DraftAttachmentStore, isEverything: Bool) {
            self.store = store
            kept = Mutex(Kept(isEverything: isEverything))
            if isEverything {
                store.state.withLock { $0.holdsOnEverything += 1 }
            }
        }

        deinit { releaseAll() }

        public func add(_ file: String) {
            guard kept.withLock({ $0.files.insert(file).inserted }) else { return }
            store.state.withLock { $0.holds[file, default: 0] += 1 }
        }

        public func release(_ file: String) {
            guard kept.withLock({ $0.files.remove(file) }) != nil else { return }
            store.release([file], isEverything: false)
        }

        public func releaseAll() {
            let released = kept.withLock { kept in
                defer { kept = Kept(isEverything: false) }
                return kept
            }
            guard released.isEverything || !released.files.isEmpty else { return }
            store.release(released.files, isEverything: released.isEverything)
        }
    }

    /// Folders and packages can't be attached.
    public struct NotAFileError: Error {}

    fileprivate struct State {
        var holds: [String: Int] = [:]
        var holdsOnEverything = 0
        /// Being brought in: files under their temporary names.
        var incoming: Set<String> = []
        /// Decided to go, and no longer there for anyone, though they may still be on disk.
        var removing: Set<String> = []
        /// Signed out.
        var isClosed = false
        var closings = 0
        var onRelease: (@Sendable () -> Void)?

        func isHeld(_ file: String) -> Bool {
            holdsOnEverything > 0 || holds[file] != nil || incoming.contains(file)
        }
    }

    public let directory: URL
    /// Guards decisions only. The main thread takes it, so nothing touches the disk while holding it.
    fileprivate let state = Mutex(State())

    init(directory: URL) {
        self.directory = directory
    }

    /// - Parameter keepingEverything: For the time it takes to read a draft and hold what it names.
    public func makeHold(keepingEverything: Bool = false) -> Hold {
        Hold(store: self, isEverything: keepingEverything)
    }

    /// Whether something open in the app keeps this very file.
    public func isHeld(_ file: String) -> Bool {
        state.withLock { $0.holds[file] != nil }
    }

    /// Sets what is called when files are let go, which may leave some to remove.
    public func onRelease(_ action: @escaping @Sendable () -> Void) {
        state.withLock { $0.onRelease = action }
    }

    private func release(_ files: Set<String>, isEverything: Bool) {
        let onRelease = state.withLock { state in
            for file in files {
                guard let count = state.holds[file] else { continue }
                state.holds[file] = count > 1 ? count - 1 : nil
            }
            if isEverything {
                state.holdsOnEverything -= 1
            }
            return state.onRelease
        }
        onRelease?()
    }

    /// Where the file is, if it is here. Names are UUIDs; anything else is none of ours.
    public func url(for file: String) -> URL? {
        guard let url = destination(for: file), !state.withLock({ $0.removing.contains(file) }),
              (try? url.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true
        else { return nil }
        return url
    }

    public func contains(_ file: String) -> Bool {
        url(for: file) != nil
    }

    private func destination(for file: String) -> URL? {
        guard UUID(uuidString: file) != nil else { return nil }
        return directory.appendingPathComponent(file, isDirectory: false)
    }

    /// Copies `source`, or moves it if it is a temporary file of the app's own. It is there whole or not
    /// at all. Slow for a large file, but never reads it into memory.
    /// - Returns: its size.
    @discardableResult
    public func add(_ source: URL, as file: String, moving: Bool = false) throws -> Int64 {
        let fm = FileManager.default
        guard let destination = destination(for: file),
              try source.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true
        else { throw NotAFileError() }
        let partial = destination.appendingPathExtension("part")
        let name = partial.lastPathComponent
        let closings = try state.withLock { state in
            guard !state.isClosed else { throw CancellationError() }
            guard !state.removing.contains(file), state.incoming.insert(name).inserted else {
                throw CocoaError(.fileWriteFileExists)
            }
            return state.closings
        }
        defer { state.withLock { _ = $0.incoming.remove(name) } }

        let result = Result {
            try fm.createDirectory(at: directory, withIntermediateDirectories: true)
            try? fm.removeItem(at: partial)
            if moving {
                try fm.moveItem(at: source, to: partial)
            } else {
                try fm.copyItem(at: source, to: partial)
            }
            #if os(iOS)
            // It keeps the protection of the original, which may be unreadable while locked.
            try fm.setAttributes(
                [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
                ofItemAtPath: partial.path
            )
            #endif
            let size = (try fm.attributesOfItem(atPath: partial.path)[.size] as? NSNumber)?.int64Value ?? 0
            try fm.moveItem(at: partial, to: destination)
            return size
        }
        // Signed out meanwhile, which may have been before the directory was made here.
        guard state.withLock({ $0.closings == closings }) else {
            try? fm.removeItem(at: partial)
            try? fm.removeItem(at: destination)
            // Only if empty.
            rmdir(directory.path)
            throw CancellationError()
        }
        if case .failure = result {
            try? fm.removeItem(at: partial)
        }
        return try result.get()
    }

    fileprivate func files() -> [String] {
        (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
    }

    fileprivate func areAllHeld(_ files: [String]) -> Bool {
        state.withLock { state in files.allSatisfy(state.isHeld) }
    }

    /// Of `files`, takes away those that nothing open in the app needs. They must then be unlinked.
    func startRemoving(_ files: [String]) -> [String] {
        state.withLock { state in
            let unheld = files.filter { !state.isHeld($0) && !state.removing.contains($0) }
            state.removing.formUnion(unheld)
            return unheld
        }
    }

    func unlink(_ files: [String]) {
        for file in files {
            try? FileManager.default.removeItem(at: directory.appendingPathComponent(file))
        }
        state.withLock { $0.removing.subtract(files) }
    }

    /// Removes every file, and takes no more until ``open()``.
    func close() {
        state.withLock {
            $0.isClosed = true
            $0.closings += 1
        }
        let fm = FileManager.default
        let (parent, prefix) = (directory.deletingLastPathComponent(), directory.lastPathComponent + ".removed-")
        // Gone from its place in one step, whatever is still being copied into it.
        try? fm.moveItem(at: directory, to: parent.appendingPathComponent(prefix + UUID().uuidString))
        // Also those of a sign-out that was cut off.
        for name in (try? fm.contentsOfDirectory(atPath: parent.path)) ?? [] where name.hasPrefix(prefix) {
            try? fm.removeItem(at: parent.appendingPathComponent(name))
        }
    }

    func open() {
        state.withLock { $0.isClosed = false }
    }
}

extension AppGroupDatabase {
    /// Removes the attached files that no draft names and nothing holds: uploaded, sent, removed,
    /// discarded, or left by a crash.
    public func removeUnusedDraftAttachments() async throws {
        let store = draftAttachments
        let files = store.files()
        guard !store.areAllHeld(files) else { return }
        let removed = Mutex<[String]>([])
        // Also if the write is reported as cancelled: what was decided in it stands.
        defer { store.unlink(removed.withLock { $0 }) }
        // As a write, though it changes nothing: no draft is stored meanwhile, so a file is either held or
        // named by what is read here. The disk is left for before and after, as other writes wait.
        try await writer.write { db in
            let used = try Set(LocalDraftRecord.withLocalFiles(in: db).flatMap(\.parsedAttachments).compactMap(\.localFile))
            removed.withLock { $0 = store.startRemoving(files.filter { !used.contains($0) }) }
        }
    }
}

extension LocalDraftRecord {
    public var parsedAttachments: [EmailAttachmentValue] {
        StorageJSON.decode([EmailAttachmentValue].self, from: attachmentsJson) ?? []
    }

    /// Whether something attached to it is not on the server.
    public var hasUnfinishedAttachments: Bool {
        parsedAttachments.contains { !$0.isUploaded }
    }

    /// The stored draft.
    public static func fetchOne(accountId: String, clientId: String, in db: Database) throws -> LocalDraftRecord? {
        try fetchOne(
            db, sql: "SELECT * FROM local_drafts WHERE accountId = ? AND clientId = ?", arguments: [accountId, clientId]
        )
    }

    public static func isStored(accountId: String, clientId: String, in db: Database) throws -> Bool {
        try Bool.fetchOne(
            db, sql: "SELECT 1 FROM local_drafts WHERE accountId = ? AND clientId = ?", arguments: [accountId, clientId]
        ) != nil
    }

    /// The ID of the stored draft's copy on the server.
    public static func serverEmailId(accountId: String, clientId: String, in db: Database) throws -> String? {
        try String.fetchOne(
            db,
            sql: "SELECT serverEmailId FROM local_drafts WHERE accountId = ? AND clientId = ?",
            arguments: [accountId, clientId]
        )
    }

    public static func delete(accountId: String, clientId: String, in db: Database) throws {
        try db.execute(
            sql: "DELETE FROM local_drafts WHERE accountId = ? AND clientId = ?", arguments: [accountId, clientId]
        )
    }

    /// The drafts with attached files on this device; of every account, if `accountId` is `nil`.
    public static func withLocalFiles(accountId: String? = nil, in db: Database) throws -> [LocalDraftRecord] {
        try fetchAll(
            db,
            sql: """
                SELECT * FROM local_drafts
                WHERE (? IS NULL OR accountId = ?) AND attachmentsJson LIKE '%"localFile"%'
            """,
            arguments: [accountId, accountId]
        )
    }

    /// Changes the attachments of a stored draft, and nothing else of it.
    public static func setAttachments(
        _ attachments: [EmailAttachmentValue], accountId: String, clientId: String, in db: Database
    ) throws {
        try db.execute(
            sql: "UPDATE local_drafts SET attachmentsJson = ? WHERE accountId = ? AND clientId = ?",
            arguments: [StorageJSON.encode(attachments), accountId, clientId]
        )
    }
}
