import Foundation
import Synchronization
import Testing
@testable import Storage

/// Names of files, which must be UUIDs.
private func name(_ label: String) -> String {
    let digits = label.utf8.map { String(format: "%02X", $0) }.joined()
    let padded = digits + String(repeating: "0", count: 32 - digits.count)
    return UUID(uuidString: [8, 4, 4, 4, 12].reduce(into: (text: "", rest: Substring(padded))) { result, count in
        result.text += (result.text.isEmpty ? "" : "-") + result.rest.prefix(count)
        result.rest = result.rest.dropFirst(count)
    }.text)!.uuidString
}

@Suite("Files attached to drafts")
struct DraftAttachmentStoreTests {
    private final class Fixture {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("attached-\(UUID().uuidString)")
        let original: URL
        var database: AppGroupDatabase

        init() throws {
            original = directory.appendingPathComponent("mine.txt")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try Data("mine".utf8).write(to: original)
            database = try Self.open(directory)
        }

        deinit { try? FileManager.default.removeItem(at: directory) }

        private static func open(_ directory: URL) throws -> AppGroupDatabase {
            try .openMainApp(
                at: directory.appendingPathComponent("Database/test.sqlite"),
                observesSuspensionNotifications: false, observesDarwinChanges: false
            )
        }

        func relaunch() throws {
            try database.close()
            database = try Self.open(directory)
        }

        var store: DraftAttachmentStore { database.draftAttachments }

        var files: [String] {
            ((try? FileManager.default.contentsOfDirectory(atPath: store.directory.path)) ?? []).sorted()
        }

        func saveDraft(_ clientId: String = "d", accountId: String = "a", files: String...) async throws {
            let attachments = files.map { EmailAttachmentValue(blobId: "", type: "text/plain", size: 4, localFile: name($0)) }
            try await database.writer.write { db in
                try LocalDraftRecord(
                    accountId: accountId, clientId: clientId, attachmentsJson: StorageJSON.encode(attachments)
                ).save(db)
            }
        }
    }

    @Test("A copy is made next to the database, and the original stays")
    func copying() throws {
        let fixture = try Fixture()
        #expect(try fixture.store.add(fixture.original, as: name("f")) == 4)
        #expect(try Data(contentsOf: #require(fixture.store.url(for: name("f")))) == Data("mine".utf8))
        #expect(try Data(contentsOf: fixture.original) == Data("mine".utf8))
        #expect(fixture.store.directory.deletingLastPathComponent() == fixture.database.databaseURL?.deletingLastPathComponent())
    }

    @Test("Only a file with a name of ours counts", arguments: ["", ".", "..", "/", "a/..", "../../mine.txt", "notes"])
    func foreignNames(file: String) throws {
        let fixture = try Fixture()
        try fixture.store.add(fixture.original, as: name("f"))
        #expect(fixture.store.url(for: file) == nil && !fixture.store.contains(file))
        #expect(throws: DraftAttachmentStore.NotAFileError.self) { try fixture.store.add(fixture.original, as: file) }
        // Nor does a folder, of which a package is one.
        #expect(throws: DraftAttachmentStore.NotAFileError.self) {
            try fixture.store.add(fixture.directory, as: name("folder"))
        }
        try FileManager.default.createDirectory(
            at: fixture.store.directory.appendingPathComponent(name("dir")), withIntermediateDirectories: true
        )
        #expect(!fixture.store.contains(name("dir")))
    }

    @Test("A temporary file is moved")
    func moving() throws {
        let fixture = try Fixture()
        #expect(try fixture.store.add(fixture.original, as: name("f"), moving: true) == 4)
        #expect(!FileManager.default.fileExists(atPath: fixture.original.path))
        #expect(fixture.store.contains(name("f")))
    }

    @Test("While a draft is being read nothing is removed, and afterwards what it names can be held")
    func readingADraft() async throws {
        let fixture = try Fixture()
        try fixture.store.add(fixture.original, as: name("f"))
        let released = Mutex(0)
        fixture.store.onRelease { released.withLock { $0 += 1 } }
        let reading = fixture.store.makeHold(keepingEverything: true)
        try await fixture.database.removeUnusedDraftAttachments()
        #expect(fixture.store.contains(name("f")))
        let hold = fixture.store.makeHold()
        hold.add(name("f"))
        reading.releaseAll()
        try await fixture.database.removeUnusedDraftAttachments()
        #expect(fixture.store.contains(name("f")))
        #expect(released.withLock { $0 } == 1)
        hold.releaseAll()
        hold.releaseAll()
        #expect(released.withLock { $0 } == 2)
    }

    @Test("A file decided to go is no longer there, nor in the way, though it is still on disk")
    func goingFile() throws {
        let fixture = try Fixture()
        try fixture.store.add(fixture.original, as: name("f"))
        #expect(fixture.store.startRemoving([name("f")]) == [name("f")])
        #expect(!fixture.store.contains(name("f")) && fixture.files == [name("f")])
        #expect(throws: (any Error).self) { try fixture.store.add(fixture.original, as: name("f")) }
        fixture.store.unlink([name("f")])
        #expect(fixture.files.isEmpty)
        try fixture.store.add(fixture.original, as: name("f"))
        #expect(fixture.store.contains(name("f")))
    }

    @Test("A file being added as the user signs out is not left behind, nor is what an earlier sign-out left")
    func addedDuringSignOut() async throws {
        let fixture = try Fixture()
        let (store, original) = (fixture.store, fixture.original)
        let parent = store.directory.deletingLastPathComponent()
        let leftover = parent.appendingPathComponent(store.directory.lastPathComponent + ".removed-x")
        try FileManager.default.createDirectory(at: leftover, withIntermediateDirectories: true)
        for _ in 0..<1000 {
            async let adding: Void = Task.detached { _ = try? store.add(original, as: UUID().uuidString) }.value
            async let closing: Void = Task.detached {
                usleep(.random(in: 0...150))
                store.close()
            }.value
            _ = await (adding, closing)
            #expect(!FileManager.default.fileExists(atPath: store.directory.path))
            store.open()
        }
        #expect(try !FileManager.default.contentsOfDirectory(atPath: parent.path).contains { $0.contains(".removed-") })
    }

    @Test("Saving, letting go and cleaning up at once never loses a file that a draft names")
    func races() async throws {
        let fixture = try Fixture()
        let (database, original) = (fixture.database, fixture.original)
        await withTaskGroup(of: Void.self) { group in
            for index in 0..<200 {
                group.addTask {
                    let file = name("r\(index)")
                    let hold = database.draftAttachments.makeHold()
                    hold.add(file)
                    _ = try? database.draftAttachments.add(original, as: file)
                    let attachments = [EmailAttachmentValue(blobId: "", type: "text/plain", size: 4, localFile: file)]
                    try? await database.writer.write { db in
                        try LocalDraftRecord(
                            accountId: "a", clientId: file, attachmentsJson: StorageJSON.encode(attachments)
                        ).save(db)
                    }
                    hold.releaseAll()
                }
                group.addTask { try? await database.removeUnusedDraftAttachments() }
            }
        }
        #expect(fixture.files.count == 200)
    }

    @Test("A failed copy leaves nothing behind")
    func failedCopy() throws {
        let fixture = try Fixture()
        #expect(throws: (any Error).self) {
            try fixture.store.add(fixture.directory.appendingPathComponent("absent"), as: name("f"))
        }
        #expect(fixture.files.isEmpty && !fixture.store.contains(name("f")))
    }

    @Test("Only files that no draft names and no open message holds are removed")
    func unused() async throws {
        let fixture = try Fixture()
        for file in ["saved", "open", "orphan"] {
            try fixture.store.add(fixture.original, as: name(file))
        }
        try await fixture.saveDraft(files: "saved")
        let hold = fixture.store.makeHold()
        hold.add(name("open"))
        hold.add(name("saved"))

        try await fixture.database.removeUnusedDraftAttachments()
        #expect(fixture.files == [name("open"), name("saved")].sorted())
        hold.releaseAll()
        try await fixture.database.removeUnusedDraftAttachments()
        #expect(fixture.files == [name("saved")].sorted())
        try await fixture.saveDraft()
        try await fixture.database.removeUnusedDraftAttachments()
        #expect(fixture.files.isEmpty)
    }

    @Test("A file is held as long as any open message holds it")
    func sharedHold() async throws {
        let fixture = try Fixture()
        try fixture.store.add(fixture.original, as: name("f"))
        let hold = fixture.store.makeHold()
        hold.add(name("f"))
        do {
            let other = fixture.store.makeHold()
            other.add(name("f"))
            other.add(name("f"))
        }
        #expect(fixture.store.isHeld(name("f")))
        hold.release(name("f"))
        hold.release(name("f"))
        #expect(!fixture.store.isHeld(name("f")))
    }

    @Test("After a restart the saved ones are there, and what a crash left goes")
    func restart() async throws {
        let fixture = try Fixture()
        try fixture.store.add(fixture.original, as: name("saved"))
        try fixture.store.add(fixture.original, as: name("orphan"))
        try Data("mi".utf8).write(to: fixture.store.directory.appendingPathComponent(name("cut-off") + ".part"))
        try await fixture.saveDraft(files: "saved", "cut-off")

        try fixture.relaunch()
        try await fixture.database.removeUnusedDraftAttachments()

        #expect(fixture.files == [name("saved")].sorted())
        #expect(!fixture.store.contains(name("cut-off")))
    }

    @Test("Signing out removes all of them, held or not, and takes none until the next sign-in")
    func signOut() async throws {
        let fixture = try Fixture()
        try fixture.store.add(fixture.original, as: name("f"))
        try await fixture.saveDraft(files: "f")
        let hold = fixture.store.makeHold()
        hold.add(name("f"))

        try await fixture.database.eraseAccounts(keeping: nil)
        #expect(!FileManager.default.fileExists(atPath: fixture.store.directory.path))
        #expect(throws: CancellationError.self) { try fixture.store.add(fixture.original, as: name("late")) }
        #expect(fixture.files.isEmpty)

        try await fixture.database.allowAccountRows()
        try fixture.store.add(fixture.original, as: name("new"))
        #expect(fixture.files == [name("new")].sorted())
    }

    @Test("Removing another account removes its files only")
    func otherAccount() async throws {
        let fixture = try Fixture()
        try fixture.store.add(fixture.original, as: name("mine"))
        try fixture.store.add(fixture.original, as: name("theirs"))
        try await fixture.saveDraft(accountId: "a", files: "mine")
        try await fixture.saveDraft(accountId: "b", files: "theirs")

        try await fixture.database.eraseAccounts(keeping: "a")
        #expect(fixture.files == [name("mine")].sorted())
    }

    @Test("Attachments stored by earlier versions read as uploaded")
    func earlierVersions() throws {
        let draft = LocalDraftRecord(
            accountId: "a", attachmentsJson: #"[{"blobId":"b","name":"x.pdf","size":3,"type":"application/pdf"}]"#
        )
        #expect(draft.parsedAttachments.map(\.blobId) == ["b"] && !draft.hasUnfinishedAttachments)
        // And nothing is added to what is stored for received mail.
        #expect(!StorageJSON.encode(draft.parsedAttachments).contains("localFile"))
    }
}
