import Foundation
import JMAPClient
import Storage
import SyncEngine
import Testing
@testable import Fastermail

@Suite("Compose identity defaults")
@MainActor
struct ComposeIdentityDefaultsTests {
    private let database: AppGroupDatabase
    private let environment: AppEnvironment

    /// "a" (the account's own) and "b" each have an automatic Bcc and a Reply-To; "c" has neither.
    init() throws {
        database = try AppGroupDatabase.openInMemory()
        let keychain = InMemoryKeychain()
        environment = AppEnvironment(
            database: database,
            keychain: keychain,
            attachmentCache: try AttachmentDiskCache(
                rootDirectory: FileManager.default.temporaryDirectory.appendingPathComponent("compose-\(UUID().uuidString)")
            ),
            settings: AppSettings(defaults: UserDefaults(suiteName: "compose-\(UUID().uuidString)")!),
            router: AppRouter()
        )
        try keychain.setString("tok", forKey: AppEnvironment.CredentialKey.apiToken)
        try keychain.setString("acc", forKey: AppEnvironment.CredentialKey.accountId)
        try keychain.setString("a@example.test", forKey: AppEnvironment.CredentialKey.accountEmail)
        // Nothing listens here.
        try keychain.setString("http://127.0.0.1:1/.well-known/jmap", forKey: AppEnvironment.CredentialKey.sessionURL)
        environment.start()

        try database.writer.write { db in
            for name in ["a", "b", "c"] {
                let defaults = name != "c"
                try IdentityRecord(
                    accountId: "acc", id: name, email: "\(name)@example.test",
                    replyToJson: StorageJSON.encode(defaults ? [EmailAddressValue(email: "\(name)-replies@example.test")] : []),
                    bccJson: StorageJSON.encode(defaults ? [EmailAddressValue(email: "\(name)-archive@example.test")] : []),
                    mayDelete: name != "a"
                ).insert(db)
            }
        }
    }

    private func open(_ context: ComposeContext) async -> ComposeViewModel {
        let viewModel = ComposeViewModel(context: context)
        await viewModel.loadInitialData(environment: environment)
        return viewModel
    }

    private func bcc(_ viewModel: ComposeViewModel) -> [String] {
        viewModel.bccRecipients.map(\.email)
    }

    private func select(_ id: String, in viewModel: ComposeViewModel) throws {
        let identity = try #require(viewModel.identities.first { $0.id == id })
        viewModel.selectIdentity(identity, environment: environment)
    }

    private func insertEmail(id: String, from: String, replyTo: String? = nil, subject: String = "Hello") throws {
        try database.writer.write { db in
            try EmailRecord(
                accountId: "acc", id: id, threadId: "t-\(id)", receivedAt: 1_750_000_000, subject: subject,
                fromJson: StorageJSON.encode([EmailAddressValue(email: from)]),
                toJson: StorageJSON.encode([EmailAddressValue(email: "a@example.test")]),
                replyToJson: StorageJSON.encode(replyTo.map { [EmailAddressValue(email: $0)] } ?? []),
                bodyFetched: true,
                textBody: "Body"
            ).upsert(in: db)
        }
    }

    @Test("A new message shows the Bcc, but is untouched and has no recipient")
    func untouchedNewMessage() async {
        let viewModel = await open(ComposeContext(mode: .new))

        #expect(bcc(viewModel) == ["a-archive@example.test"])
        #expect(viewModel.showCcBcc)
        #expect(!viewModel.isDirty && !viewModel.hasAnyContent)
        #expect(!viewModel.validateForSend(environment: environment))
        #expect(viewModel.validationError == "Add at least one recipient before sending.")
    }

    @Test("Replies and forwards are given the Bcc", arguments: [false, true])
    func replyAndForward(isForward: Bool) async throws {
        try insertEmail(id: "e", from: "friend@example.test")

        let viewModel = await open(ComposeContext(mode: isForward ? .forward(emailId: "e") : .reply(emailId: "e")))

        #expect(bcc(viewModel) == ["a-archive@example.test"])
        #expect(viewModel.showCcBcc)
    }

    @Test("Switching From swaps the Bcc and keeps what was typed")
    func switchingIdentity() async throws {
        let viewModel = await open(ComposeContext(mode: .new))
        viewModel.addRecipient(EmailAddressValue(email: "typed@example.test"), to: .bcc, environment: environment)

        try select("b", in: viewModel)
        #expect(bcc(viewModel) == ["typed@example.test", "b-archive@example.test"])

        try select("c", in: viewModel)
        #expect(bcc(viewModel) == ["typed@example.test"])
        #expect(viewModel.hasAnyContent)
    }

    @Test("A removed Bcc doesn't come back")
    func removedBcc() async throws {
        let viewModel = await open(ComposeContext(mode: .new))
        viewModel.removeRecipient(EmailAddressValue(email: "a-archive@example.test"), from: .bcc, environment: environment)

        try select("b", in: viewModel)
        try select("a", in: viewModel)

        #expect(bcc(viewModel).isEmpty)
    }

    @Test("The Bcc doesn't duplicate To or Cc", arguments: [ComposeRecipientFieldKind.to, .cc])
    func noDuplicates(field: ComposeRecipientFieldKind) async {
        let viewModel = await open(ComposeContext(mode: .new))
        let address = EmailAddressValue(email: "A-Archive@example.test")

        viewModel.addRecipient(address, to: field, environment: environment)
        #expect(bcc(viewModel).isEmpty)

        viewModel.removeRecipient(address, from: field, environment: environment)
        #expect(bcc(viewModel) == ["a-archive@example.test"])
    }

    @Test("A mailto link's own Bcc isn't doubled")
    func mailtoBcc() async {
        let viewModel = await open(ComposeContext(mode: .mailto, bcc: ["A-ARCHIVE@example.test"]))

        #expect(bcc(viewModel) == ["A-ARCHIVE@example.test"])
    }

    @Test("A reopened draft keeps its recipients, and switching From still swaps the Bcc", arguments: [false, true])
    func reopenedDraft(removed: Bool) async throws {
        let first = await open(ComposeContext(mode: .new))
        first.addRecipient(EmailAddressValue(email: "friend@example.test"), to: .to, environment: environment)
        if removed {
            first.removeRecipient(EmailAddressValue(email: "a-archive@example.test"), from: .bcc, environment: environment)
        }
        let record = first.makeLocalDraftRecord(accountId: "acc")
        try await database.writer.write { try record.save($0) }

        let viewModel = await open(ComposeContext(mode: .editDraft(localDraftId: record.clientId, serverEmailId: nil)))
        #expect(bcc(viewModel) == (removed ? [] : ["a-archive@example.test"]))

        try select("b", in: viewModel)
        #expect(bcc(viewModel) == ["b-archive@example.test"])
    }

    @Test("A Reply-To is a draft's own only if it differs from the identity's")
    func chosenReplyTo() {
        let identity = IdentityRecord(
            accountId: "acc", id: "a", email: "a@example.test",
            replyToJson: StorageJSON.encode([EmailAddressValue(email: "a-replies@example.test")])
        )
        func chosen(_ email: String?) -> String? {
            ComposeHelpers.chosenReplyTo(
                StorageJSON.encode(email.map { [EmailAddressValue(email: $0)] } ?? []), identity: identity
            )
        }

        #expect(chosen("A-Replies@example.test") == nil)
        #expect(chosen(nil) == nil)
        #expect(chosen("elsewhere@example.test") != nil)
    }

    @Test("Tapping the current From identity doesn't bring back a removed Bcc")
    func reselectingIdentity() async throws {
        let first = await open(ComposeContext(mode: .new))
        first.addRecipient(EmailAddressValue(email: "friend@example.test"), to: .to, environment: environment)
        first.removeRecipient(EmailAddressValue(email: "a-archive@example.test"), from: .bcc, environment: environment)
        let record = first.makeLocalDraftRecord(accountId: "acc")
        try await database.writer.write { try record.save($0) }
        let viewModel = await open(ComposeContext(mode: .editDraft(localDraftId: record.clientId, serverEmailId: nil)))

        try select("a", in: viewModel)

        #expect(bcc(viewModel).isEmpty)
        #expect(!viewModel.isDirty)
    }

    @Test("Another address of the same wildcard identity can still be chosen")
    func wildcardAddress() async throws {
        try await database.writer.write {
            try IdentityRecord(accountId: "acc", id: "w", email: "*@example.test", mayDelete: true).insert($0)
        }
        let viewModel = await open(ComposeContext(mode: .new))
        try select("w", in: viewModel)

        viewModel.wildcardLocalPart = "shop"
        try select("w", in: viewModel)

        #expect(viewModel.makeLocalDraftRecord(accountId: "acc").fromEmail == "shop@example.test")
    }

    @Test("Changing only the automatic Bcc of an empty message saves no draft")
    func emptyMessageIsNotSaved() async throws {
        let viewModel = await open(ComposeContext(mode: .new))

        viewModel.removeRecipient(EmailAddressValue(email: "a-archive@example.test"), from: .bcc, environment: environment)
        try select("b", in: viewModel)

        #expect(viewModel.draftSaveStatus == .idle)
    }

    @Test("Emptying a saved draft still saves it")
    func emptiedDraftIsSaved() async throws {
        let record = LocalDraftRecord(accountId: "acc", clientId: "saved", identityId: "c", subject: "Old subject")
        try await database.writer.write { try record.save($0) }
        let viewModel = await open(ComposeContext(mode: .editDraft(localDraftId: "saved", serverEmailId: nil)))

        viewModel.subject = ""
        viewModel.markDirtyAndScheduleAutoSave(environment: environment)

        var subject = "Old subject"
        for _ in 0..<100 where !subject.isEmpty {
            try await Task.sleep(for: .milliseconds(50))
            subject = try await database.reader.read {
                try String.fetchOne($0, sql: "SELECT subject FROM local_drafts WHERE clientId = 'saved'") ?? "gone"
            }
        }
        #expect(subject.isEmpty)
    }

    @Test("A draft from elsewhere keeps its own Reply-To; the identity's is left to the identity", arguments: [
        ("elsewhere@example.test", true), ("a-replies@example.test", false),
    ])
    func serverDraftReplyTo(replyTo: String, kept: Bool) async throws {
        try insertEmail(id: "d", from: "a@example.test", replyTo: replyTo)

        let viewModel = await open(ComposeContext(mode: .editDraft(localDraftId: nil, serverEmailId: "d")))
        let record = viewModel.makeLocalDraftRecord(accountId: "acc")

        #expect(StorageJSON.parseAddresses(from: record.replyToJson ?? "[]").map(\.email) == (kept ? [replyTo] : []))
        // Nothing is added to a draft by opening it.
        #expect(bcc(viewModel).isEmpty)
    }
}
