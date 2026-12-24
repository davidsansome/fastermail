import Foundation
import Storage
import SwiftUI
import Synchronization
import SyncEngine
import Testing
@testable import Fastermail

/// What the user attached to a draft must not disappear from it without a word.
@Suite("Attaching files", .serialized)
@MainActor
struct ComposeAttachmentTests {
    @MainActor
    private final class App {
        private final class Server: Sendable {
            struct State {
                /// `nil`: there is no connection.
                var uploadStatus: Int?
                var uploads: [Data] = []
                /// Uploads wait while set.
                var isHolding = false
            }
            let state = Mutex(State())
        }

        private(set) var environment: AppEnvironment
        /// The user's own.
        let original: URL
        private let host = "attach-\(UUID().uuidString.lowercased()).local"
        private let directory = FileManager.default.temporaryDirectory.appendingPathComponent("attach-\(UUID().uuidString)")
        private let keychain = InMemoryKeychain()
        private let server = Server()

        init() async throws {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            original = directory.appendingPathComponent("Plans.txt")
            try Data("the plans".utf8).write(to: original)
            environment = try Self.makeEnvironment(directory, host, keychain)
            serve()
            try await environment.connect(apiToken: "token", customSessionURL: URL(string: "https://\(host)/session")!)
            try await environment.database.writer.write { db in
                try IdentityRecord(accountId: "acc", id: "i", email: "me@example.test").insert(db)
                for role in ["drafts", "sent"] {
                    try MailboxRecord(accountId: "acc", id: role, name: role, role: role).insert(db)
                }
            }
        }

        deinit {
            PushTestURLProtocol.unregister(host: host)
            try? FileManager.default.removeItem(at: directory)
        }

        private static func makeEnvironment(
            _ directory: URL, _ host: String, _ keychain: InMemoryKeychain
        ) throws -> AppEnvironment {
            let settings = AppSettings(defaults: UserDefaults(suiteName: host)!)
            settings.notificationsEnabled = false
            return AppEnvironment(
                database: try .openMainApp(
                    at: directory.appendingPathComponent("Database/test.sqlite"),
                    observesSuspensionNotifications: false, observesDarwinChanges: false
                ),
                keychain: keychain,
                attachmentCache: try AttachmentDiskCache(rootDirectory: directory.appendingPathComponent("cache")),
                settings: settings,
                router: AppRouter(),
                jmapURLSession: PushTestURLProtocol.makeSession()
            )
        }

        private func serve() {
            let (host, server) = (host, server)
            PushTestURLProtocol.register(host: host) { request in
                func reply(_ status: Int, _ body: [String: Any]) throws -> (HTTPURLResponse, Data) {
                    (
                        HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!,
                        try JSONSerialization.data(withJSONObject: body)
                    )
                }
                switch request.url!.path {
                case "/session":
                    return try reply(200, [
                        "capabilities": ["urn:ietf:params:jmap:core": ["maxSizeUpload": 1000]],
                        "username": "me@example.test", "state": "s1",
                        "accounts": ["acc": [
                            "name": "me@example.test", "isPersonal": true, "isReadOnly": false,
                            "accountCapabilities": ["urn:ietf:params:jmap:mail": ["maxSizeAttachmentsPerEmail": 1000]],
                        ]],
                        "primaryAccounts": ["urn:ietf:params:jmap:mail": "acc"],
                        "apiUrl": "https://\(host)/api", "downloadUrl": "https://\(host)/d",
                        "uploadUrl": "https://\(host)/upload", "eventSourceUrl": "https://\(host)/events",
                    ])
                case "/upload":
                    while server.state.withLock({ $0.isHolding }) { Thread.sleep(forTimeInterval: 0.01) }
                    let count = try server.state.withLock { state in
                        guard let status = state.uploadStatus else { throw URLError(.notConnectedToInternet) }
                        guard status == 201 else { return -status }
                        state.uploads.append(request.httpBody ?? Data())
                        return state.uploads.count
                    }
                    guard count > 0 else { return try reply(-count, [:]) }
                    return try reply(201, ["accountId": "acc", "blobId": "blob-\(count)", "type": "text/plain", "size": 9])
                default:
                    return try reply(503, [:])
                }
            }
        }

        var uploads: [Data] { server.state.withLock { $0.uploads } }
        func takeUploads(_ status: Int? = 201) { server.state.withLock { $0.uploadStatus = status } }
        func holdUploads(_ isHolding: Bool) { server.state.withLock { $0.isHolding = isHolding } }

        /// - Parameter change: What happens while the app isn't running.
        func relaunch(after change: () throws -> Void = {}) async throws {
            await environment.syncEngine?.shutDown()
            try change()
            try environment.database.close()
            environment = try Self.makeEnvironment(directory, host, keychain)
            environment.start()
        }

        func finish() async {
            await environment.syncEngine?.shutDown()
        }

        func open(_ draftId: String? = nil) async -> ComposeViewModel {
            let mode: ComposeMode = draftId.map { .editDraft(localDraftId: $0, serverEmailId: nil) } ?? .new
            let viewModel = ComposeViewModel(context: ComposeContext(mode: mode))
            await viewModel.loadInitialData(environment: environment)
            return viewModel
        }

        func stored() throws -> [EmailAttachmentValue] {
            try environment.database.reader.read { try LocalDraftRecord.fetchAll($0).flatMap(\.parsedAttachments) }
        }

        var files: [String] {
            (try? FileManager.default.contentsOfDirectory(atPath: environment.database.draftAttachments.directory.path)) ?? []
        }
    }

    private func wait(
        _ what: Comment, sourceLocation: SourceLocation = #_sourceLocation, until condition: () throws -> Bool
    ) async throws {
        for _ in 0..<500 {
            if try condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        Issue.record(what, sourceLocation: sourceLocation)
    }

    /// A message with the file attached, its upload having failed.
    private func attachOffline(_ app: App) async throws -> ComposeViewModel {
        let viewModel = await app.open()
        viewModel.addRecipient(EmailAddressValue(email: "you@example.test"), to: .to, environment: app.environment)
        viewModel.attachFiles(urls: [app.original], environment: app.environment)
        try await wait("upload fails") { viewModel.attachments.first?.state.isFailed == true }
        return viewModel
    }

    @Test("Saved offline and opened again, also after a restart, the file is there and is uploaded", arguments: [false, true])
    func offline(isRelaunched: Bool) async throws {
        let app = try await App()
        let first = try await attachOffline(app)
        #expect(!first.validateForSend(environment: app.environment))
        #expect(first.validationError?.contains("failed attachments") == true)
        await first.close(.save, environment: app.environment)
        #expect(try app.stored().map(\.name) == ["Plans.txt"])

        if isRelaunched { try await app.relaunch() }
        let reopened = await app.open(first.localDraftId)
        #expect(reopened.attachments.map(\.filename) == ["Plans.txt"])
        #expect(reopened.attachments.map(\.byteCount) == [9])
        try await wait("still offline") { reopened.attachments.first?.state.isFailed == true }

        app.takeUploads()
        if isRelaunched {
            // On reconnecting, by itself.
            app.environment.networkDidChange(isOffline: true)
            await reopened.connectionChanged(environment: app.environment)
            #expect(reopened.attachments.first?.state.isFailed == true)
            app.environment.networkDidChange(isOffline: false)
            await reopened.connectionChanged(environment: app.environment)
        } else {
            let item = try #require(reopened.attachments.first)
            reopened.retryAttachment(item, environment: app.environment)
        }
        try await wait("uploaded") { reopened.attachments.first?.state.blobId != nil }
        await reopened.close(.save, environment: app.environment)
        #expect(try app.stored().first?.isUploaded == true)
        #expect(FileManager.default.contents(atPath: app.original.path) == Data("the plans".utf8))
        await app.finish()
    }

    @Test("Closed during the upload, the stored draft gets its result, and the closed message saves nothing over it")
    func closedDuringUpload() async throws {
        let app = try await App()
        app.takeUploads()
        app.holdUploads(true)
        let viewModel = await app.open()
        viewModel.attachFiles(urls: [app.original], environment: app.environment)
        try await wait("copied") { viewModel.attachments.first?.byteCount == 9 }
        await viewModel.close(.save, environment: app.environment)
        #expect(try app.stored().map(\.isUploaded) == [false])
        // Opened again and changed.
        try await app.environment.database.writer.write { db in
            try db.execute(sql: "UPDATE local_drafts SET subject = 'Newer'")
        }

        app.holdUploads(false)
        try await wait("stored") { try app.stored().map(\.isUploaded) == [true] }
        // As long as an auto-save of the closed message would take.
        try await Task.sleep(for: .milliseconds(2300))
        let subject = try await app.environment.database.reader.read { db in
            try LocalDraftRecord.fetchOne(db)?.subject
        }
        #expect(subject == "Newer")
        await app.finish()
    }

    @Test("Auto-save alone keeps it, for when the app is ended with the message open")
    func endedWhileOpen() async throws {
        let app = try await App()
        let viewModel = try await attachOffline(app)
        try await wait("auto-saved") { try app.stored().map(\.name) == ["Plans.txt"] }
        #expect(!viewModel.validateForSend(environment: app.environment))
        try await app.relaunch()
        #expect(app.files == [try #require(try app.stored().first?.localFile)])
        await app.finish()
    }

    @Test("A file that is gone is still listed, and its loss is said")
    func missingFile() async throws {
        let app = try await App()
        let first = try await attachOffline(app)
        await first.close(.save, environment: app.environment)
        try await app.relaunch {
            try FileManager.default.removeItem(at: app.environment.database.draftAttachments.directory)
        }
        app.takeUploads()

        let reopened = await app.open(first.localDraftId)
        let item = try #require(reopened.attachments.first)
        try await wait("told") { reopened.validationError != nil }
        #expect(item.filename == "Plans.txt" && reopened.attachments.first?.state.isFailed == true)
        #expect(reopened.validationError?.contains("no longer on this device") == true)
        reopened.validationError = nil
        reopened.retryAttachment(item, environment: app.environment)
        try await wait("told again") { reopened.validationError != nil }
        #expect(reopened.validationError?.contains("no longer on this device") == true)
        #expect(!reopened.validateForSend(environment: app.environment))

        reopened.removeAttachment(item, environment: app.environment)
        #expect(reopened.validateForSend(environment: app.environment))
        await app.finish()
    }

    @Test("Removed, or discarded with the draft, our copy goes and the user's file stays", arguments: [false, true])
    func cleanup(isDiscarded: Bool) async throws {
        let app = try await App()
        let viewModel = try await attachOffline(app)
        try await wait("auto-saved") { try !app.stored().isEmpty }
        #expect(app.files.count == 1)
        if isDiscarded {
            await viewModel.close(.discard, environment: app.environment)
        } else {
            viewModel.removeAttachment(viewModel.attachments[0], environment: app.environment)
            // Still named by the stored draft, should the app end now.
            #expect(app.files.count == 1)
            // As Cancel does with a message that is now empty.
            await viewModel.close(.leave, environment: app.environment)
        }
        try await wait("removed") { app.files.isEmpty }
        #expect(try app.stored().isEmpty)
        #expect(FileManager.default.fileExists(atPath: app.original.path))
        await app.finish()
    }

    @Test("A file over the limit is refused before it is copied")
    func tooLarge() async throws {
        let app = try await App()
        app.takeUploads()
        let viewModel = await app.open()
        let large = app.original.deletingLastPathComponent().appendingPathComponent("Large.bin")
        try Data(count: 1001).write(to: large)
        viewModel.attachFiles(urls: [large], environment: app.environment)
        try await wait("refused") { viewModel.attachments.first?.state.isFailed == true }
        #expect(viewModel.validationError?.contains("upload limit") == true)
        #expect(app.files.isEmpty)
        await app.finish()
    }

    @Test("Several files at once count together, by the size that was copied, and only what fits is stored")
    func tooLargeTogether() async throws {
        let app = try await App()
        app.takeUploads()
        let viewModel = await app.open()
        let urls = try (0..<4).map { index in
            let url = app.original.deletingLastPathComponent().appendingPathComponent("Part\(index).bin")
            try Data(count: 400).write(to: url)
            return url
        }
        viewModel.attachFiles(urls: urls, environment: app.environment)
        try await wait("copied") { viewModel.attachments.count { $0.localFile != nil || $0.state.isFailed } == 4 }
        #expect(viewModel.attachments.count { $0.localFile != nil } == 2)
        #expect(viewModel.validationError?.contains("Total attachments exceed") == true)

        await viewModel.close(.save, environment: app.environment)
        #expect(try app.stored().map(\.size) == [400, 400])
        let reopened = await app.open(viewModel.localDraftId)
        #expect(reopened.attachments.count == 2 && reopened.validationError == nil)
        await app.finish()
    }

    @Test("Saving waits for the copy of what was just attached")
    func savedDuringCopy() async throws {
        let app = try await App()
        let viewModel = await app.open()
        viewModel.attachFiles(urls: [app.original], environment: app.environment)
        await viewModel.close(.save, environment: app.environment)
        #expect(try app.stored().map(\.name) == ["Plans.txt"])
        #expect(app.files.count == 1)
        await app.finish()
    }

    @Test("A draft whose upload ends while it is being opened shows it as uploaded, and uploads it once")
    func openedAsTheUploadEnds() async throws {
        let app = try await App()
        app.takeUploads()
        app.holdUploads(true)
        let first = await app.open()
        first.attachFiles(urls: [app.original], environment: app.environment)
        await first.close(.save, environment: app.environment)
        let file = try #require(try app.stored().first?.localFile)

        // What Compose read before the server had it all.
        let hold = app.environment.database.draftAttachments.makeHold(keepingEverything: true)
        let read = try app.stored()
        app.holdUploads(false)
        try await wait("uploaded") { try app.stored().map(\.isUploaded) == [true] }
        try await app.environment.database.writer.write { db in
            var sent = try #require(try LocalDraftRecord.fetchOne(db))
            var attachments = sent.parsedAttachments
            attachments[0].localFile = nil
            sent.attachmentsJson = StorageJSON.encode(attachments)
            try sent.update(db)
        }
        #expect(app.files == [file])
        hold.releaseAll()
        try await wait("removed") { app.files.isEmpty }
        let uploaded = try await app.environment.syncEngine?.draftSync.uploadAttachment(read[0])
        #expect(uploaded?.blobId == "blob-1")
        #expect(app.uploads.count == 1)
        await app.finish()
    }

    @Test("What a draft being opened names stays, though the stored draft is gone before it is shown")
    func removedWhileOpening() async throws {
        let app = try await App()
        let database = app.environment.database
        for round in 0..<60 {
            let file = UUID().uuidString
            try database.draftAttachments.add(app.original, as: file)
            // The email it answers is looked up after the draft was read.
            try await database.writer.write { db in
                try LocalDraftRecord(
                    accountId: "acc", clientId: file, serverEmailId: "gone", identityId: "i", inReplyToEmailId: "gone",
                    attachmentsJson: StorageJSON.encode([
                        EmailAttachmentValue(blobId: "", name: "Plans.txt", type: "text/plain", size: 9, localFile: file),
                    ])
                ).insert(db)
            }
            let removal = Task.detached {
                try await Task.sleep(for: .microseconds(round * 50))
                try await database.writer.write { _ = try LocalDraftRecord.deleteAll($0) }
                try await database.removeUnusedDraftAttachments()
            }
            let viewModel = await app.open(file)
            _ = await removal.result
            for item in viewModel.attachments {
                #expect(item.localFile.map(database.draftAttachments.contains) == true, "round \(round)")
            }
            await viewModel.close(.discard, environment: app.environment)
        }
        await app.finish()
    }

    @Test("Undone right after sending, a message that was never saved comes back with its file")
    func undoneAtOnce() async throws {
        let app = try await App()
        app.takeUploads()
        // Cleans up all the time, to find the moment at which nobody keeps the file.
        let database = app.environment.database
        let cleaning = Task.detached {
            while !Task.isCancelled { try? await database.removeUnusedDraftAttachments() }
        }
        defer { cleaning.cancel() }
        for _ in 0..<30 {
            let viewModel = await app.open()
            viewModel.addRecipient(EmailAddressValue(email: "you@example.test"), to: .to, environment: app.environment)
            viewModel.attachFiles(urls: [app.original], environment: app.environment)
            try await wait("uploaded") { viewModel.attachments.first?.state.blobId != nil }
            let router = AppRouter()
            viewModel.sendWithUndo(environment: app.environment, router: router, dismiss: EnvironmentValues().dismiss)
            router.activeUndoBanner?.onUndo?()
            try await wait("back") { router.composeContext != nil }
            await app.environment.syncEngine?.draftSync.tendAttachments()
            let stored = try #require(try app.stored().first)
            #expect(stored.isUploaded)
            #expect(app.files == [stored.localFile])
            let reopened = await app.open(viewModel.localDraftId)
            #expect(reopened.attachments.map(\.state.blobId) == [stored.blobId])
            await reopened.close(.discard, environment: app.environment)
            router.dismissUndoBanner()
            try await wait("removed") { app.files.isEmpty }
        }
        #expect(app.uploads.count == 30)
        await app.finish()
    }

    @Test("Undo keeps the file itself, as the send may be over before the draft is back")
    func undoneWhileWaiting() async throws {
        let app = try await App()
        app.takeUploads()
        let database = app.environment.database
        let viewModel = await app.open()
        viewModel.addRecipient(EmailAddressValue(email: "you@example.test"), to: .to, environment: app.environment)
        viewModel.attachFiles(urls: [app.original], environment: app.environment)
        try await wait("uploaded") { viewModel.attachments.first?.state.blobId != nil }
        // Something for the clean-up to do.
        try database.draftAttachments.add(app.original, as: UUID().uuidString)

        // In this order: the send, which finds itself undone; time for it to end; the clean-up; the draft.
        func occupy(_ milliseconds: Int) -> Task<Void, any Error> {
            Task.detached {
                try await database.writer.write { _ in Thread.sleep(forTimeInterval: Double(milliseconds) / 1000) }
            }
        }
        let first = occupy(600)
        try await Task.sleep(for: .milliseconds(50))
        let router = AppRouter()
        viewModel.sendWithUndo(environment: app.environment, router: router, dismiss: EnvironmentValues().dismiss)
        try await Task.sleep(for: .milliseconds(100))
        let second = occupy(200)
        try await Task.sleep(for: .milliseconds(50))
        let cleaning = Task.detached { try await database.removeUnusedDraftAttachments() }
        try await Task.sleep(for: .milliseconds(50))
        let undo = router.activeUndoBanner?.onUndo
        router.dismissUndoBanner()
        undo?()
        _ = try await (first.value, second.value, cleaning.value)

        try await wait("back") { router.composeContext != nil }
        let stored = try #require(try app.stored().first)
        #expect(app.files == [stored.localFile])
        await app.finish()
    }

    @Test("Every change counts as one, a recipient still being typed included, and is kept by leaving", arguments: [
        "to", "cc", "bcc", "subject", "body", "attachment",
    ])
    func leftWithChange(_ change: String) async throws {
        let app = try await App()
        try await app.environment.database.writer.write { db in
            try LocalDraftRecord(accountId: "acc", clientId: "d", identityId: "i", bodyMarkdown: "Text").insert(db)
        }
        let viewModel = await app.open("d")
        #expect(!viewModel.isDirty)
        switch change {
        case "subject": viewModel.subject = "Changed"
        case "body": viewModel.bodyMarkdown = "Changed"
        case "attachment": viewModel.attachFiles(urls: [app.original], environment: app.environment)
        default:
            let field = try #require(ComposeRecipientFieldKind.allCases.first { "\($0)" == change })
            viewModel.setInputText("changed@example.test", for: field, environment: app.environment)
        }
        #expect(viewModel.isDirty)
        await viewModel.close(.leave, environment: app.environment)
        let stored = try await app.environment.database.reader.read { try LocalDraftRecord.fetchOne($0) }
        let draft = try #require(stored)
        let kept = [
            "to": draft.toJson, "cc": draft.ccJson, "bcc": draft.bccJson, "subject": draft.subject,
            "body": draft.bodyMarkdown, "attachment": draft.attachmentsJson,
        ]
        #expect(try #require(kept[change]).contains(change == "attachment" ? "Plans.txt" : "hanged"))
        await app.finish()
    }

    @Test("An auto-save that arrives after closing changes nothing, nor does it once the draft is open again")
    func overtakenAutoSave() async throws {
        let app = try await App()
        let engine = try #require(app.environment.syncEngine)
        let first = await app.open()
        first.subject = "First"
        let early = first.makeLocalDraftRecord(accountId: "acc")
        first.subject = "Second"
        await first.close(.save, environment: app.environment)
        await engine.draftSync.scheduleAutoSave(early)

        let second = await app.open(first.localDraftId)
        #expect(second.subject == "Second")
        try await Task.sleep(for: .milliseconds(1700))
        second.subject = "Third"
        await second.close(.leave, environment: app.environment)
        await engine.draftSync.scheduleAutoSave(early)
        try await Task.sleep(for: .milliseconds(1700))
        let subject = try await app.environment.database.reader.read { try LocalDraftRecord.fetchOne($0)?.subject }
        #expect(subject == "Third")
        await app.finish()
    }

    @Test("In whatever order things happen, no attachment is without its file or blob, and no file is left over", arguments: 1...12)
    func anyOrder(seed: UInt64) async throws {
        var random = SeededGenerator(seed: seed)
        let app = try await App()
        app.takeUploads()
        let engine = try #require(app.environment.syncEngine)
        let store = app.environment.database.draftAttachments
        var open: ComposeViewModel?
        var undos: [@MainActor () -> Void] = []
        /// The subject of each draft closed by saving, until it is opened again.
        var closed: [String: String] = [:]
        var late: [Task<Void, Never>] = []
        var steps: [String] = []

        func check(sourceLocation: SourceLocation = #_sourceLocation) throws {
            let hold = store.makeHold(keepingEverything: true)
            defer { hold.releaseAll() }
            let subjects = try app.environment.database.reader.read { db in
                try LocalDraftRecord.fetchAll(db).filter { closed[$0.clientId] != nil }
                    .reduce(into: [:]) { $0[$1.clientId] = $1.subject }
            }
            #expect(subjects == closed, "\(steps)", sourceLocation: sourceLocation)
            let shown = (open?.attachments ?? []).compactMap(\.asEmailAttachmentValue)
            for value in try app.stored() + shown {
                let hasFile = value.localFile.map(store.contains) ?? false
                let number = Int(value.blobId.dropFirst("blob-".count)) ?? 0
                #expect(
                    hasFile || (1...max(1, app.uploads.count)).contains(number),
                    "\(value) after \(steps)", sourceLocation: sourceLocation
                )
            }
        }

        for step in 0..<40 {
            guard let viewModel = open else {
                let stored = try await app.environment.database.reader.read { db in
                    // Not one being sent, which the app doesn't open.
                    try String.fetchAll(db, sql: """
                        SELECT clientId FROM local_drafts WHERE clientId NOT IN
                        (SELECT targetId FROM pending_mutations WHERE mutationType = 'submitEmail' AND state = 'queued')
                    """)
                }
                steps.append("open")
                let draftId = Bool.random(using: &random) ? stored.sorted().randomElement(using: &random) : nil
                open = await app.open(draftId)
                if let expected = draftId.flatMap({ closed.removeValue(forKey: $0) }) {
                    #expect(open?.subject == expected)
                }
                try check()
                continue
            }
            switch Int.random(in: 0..<15, using: &random) {
            case 0...3:
                steps.append("attach")
                let url = app.original.deletingLastPathComponent().appendingPathComponent("\(step).txt")
                try Data("\(seed)-\(step)".utf8).write(to: url)
                viewModel.attachFiles(urls: [url], environment: app.environment)
            case 11...13:
                steps.append("overtaken auto-save")
                let snapshot = viewModel.makeLocalDraftRecord(accountId: "acc")
                let delay = Int.random(in: 0...30, using: &random)
                late.append(Task {
                    try? await Task.sleep(for: .milliseconds(delay))
                    await engine.draftSync.scheduleAutoSave(snapshot)
                })
                viewModel.subject = "Edit \(step)"
            case 4:
                steps.append("remove")
                if let item = viewModel.attachments.randomElement(using: &random) {
                    viewModel.removeAttachment(item, environment: app.environment)
                }
            case 5:
                steps.append("save")
                await viewModel.close(.save, environment: app.environment)
                closed[viewModel.localDraftId] = viewModel.subject
                open = nil
            case 6:
                steps.append("leave")
                await viewModel.close(.leave, environment: app.environment)
                open = nil
            case 7:
                steps.append("discard")
                await viewModel.close(.discard, environment: app.environment)
                open = nil
            case 8:
                steps.append("send")
                viewModel.addRecipient(EmailAddressValue(email: "you@example.test"), to: .to, environment: app.environment)
                let router = AppRouter()
                viewModel.sendWithUndo(environment: app.environment, router: router, dismiss: EnvironmentValues().dismiss)
                guard viewModel.isClosed else { break }
                open = nil
                if let undo = router.activeUndoBanner?.onUndo { undos.append(undo) }
                router.dismissUndoBanner()
            case 9:
                steps.append("undo")
                undos.popLast()?()
            case 10:
                let isOffline = Bool.random(using: &random)
                steps.append(isOffline ? "offline" : "online")
                app.takeUploads(isOffline ? nil : 201)
            default:
                steps.append("clean up")
                Task { await engine.draftSync.tendAttachments() }
            }
            if Bool.random(using: &random) {
                try await Task.sleep(for: .milliseconds(Int.random(in: 1...30, using: &random)))
            }
            try check()
        }

        app.takeUploads()
        undos = []
        if let viewModel = open {
            await viewModel.close(.save, environment: app.environment)
            closed[viewModel.localDraftId] = viewModel.subject
        }
        open = nil
        for task in late { await task.value }
        // As long as the engine waits before storing an auto-save.
        try await Task.sleep(for: .milliseconds(1600))
        try await wait("all uploaded, and only what is needed kept: \(steps)") {
            Task { await engine.draftSync.tendAttachments() }
            let stored = try app.stored()
            return stored.allSatisfy(\.isUploaded) && Set(app.files).isSubset(of: stored.compactMap(\.localFile))
        }
        try check()
        #expect(Set(app.uploads).count == app.uploads.count, "Nothing is uploaded twice: \(steps)")

        await engine.shutDown()
        try await app.environment.database.eraseAccounts(keeping: nil)
        #expect(!FileManager.default.fileExists(atPath: store.directory.path))
    }

    private struct SeededGenerator: RandomNumberGenerator {
        var state: UInt64

        init(seed: UInt64) { state = seed &* 0x9E37_79B9_7F4A_7C15 }

        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var value = state
            value = (value ^ (value >> 30)) &* 0xBF58_476D_1CE4_E5B9
            value = (value ^ (value >> 27)) &* 0x94D0_49BB_1331_11EB
            return value ^ (value >> 31)
        }
    }

    @Test("A full disk is named as such")
    func diskFull() {
        #expect(ComposeAttachmentError.message(for: CocoaError(.fileWriteOutOfSpace)).contains("enough space"))
    }
}
