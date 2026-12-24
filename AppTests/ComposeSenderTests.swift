import Foundation
import Storage
import SyncEngine
import Testing
@testable import Fastermail

/// A mail goes out only from the address that Compose shows.
@Suite("Compose sender")
@MainActor
struct ComposeSenderTests {
    private let database: AppGroupDatabase
    private let environment: AppEnvironment

    /// The account's own is "a". "shop" has a name, a signature, a Reply-To and an automatic Bcc.
    init() throws {
        database = try AppGroupDatabase.openInMemory()
        let keychain = InMemoryKeychain()
        environment = AppEnvironment(
            database: database,
            keychain: keychain,
            attachmentCache: try AttachmentDiskCache(
                rootDirectory: FileManager.default.temporaryDirectory.appendingPathComponent("sender-\(UUID().uuidString)")
            ),
            settings: AppSettings(defaults: UserDefaults(suiteName: "sender-\(UUID().uuidString)")!),
            router: AppRouter()
        )
        try keychain.setString("tok", forKey: AppEnvironment.CredentialKey.apiToken)
        try keychain.setString("acc", forKey: AppEnvironment.CredentialKey.accountId)
        try keychain.setString("a@example.test", forKey: AppEnvironment.CredentialKey.accountEmail)
        // Nothing listens here.
        try keychain.setString("http://127.0.0.1:1/.well-known/jmap", forKey: AppEnvironment.CredentialKey.sessionURL)
        environment.start()
        try store([own, shop])
    }

    private let own = IdentityRecord(accountId: "acc", id: "a", name: "Me", email: "a@example.test")
    private let shop = IdentityRecord(
        accountId: "acc", id: "shop", name: "Shop", email: "shop@shop.test",
        replyToJson: StorageJSON.encode([EmailAddressValue(email: "shop-replies@shop.test")]),
        bccJson: StorageJSON.encode([EmailAddressValue(email: "shop-archive@shop.test")]),
        textSignature: "The Shop", mayDelete: true
    )

    private func store(_ identities: [IdentityRecord]) throws {
        try database.writer.write { db in
            try db.execute(sql: "DELETE FROM identities")
            for identity in identities { try identity.insert(db) }
        }
    }

    private func open(_ mode: ComposeMode = .new) async -> ComposeViewModel {
        let viewModel = ComposeViewModel(context: ComposeContext(mode: mode))
        await viewModel.loadInitialData(environment: environment)
        return viewModel
    }

    private func openShopMessage() async -> ComposeViewModel {
        let viewModel = await open()
        viewModel.selectIdentity(shop, environment: environment)
        viewModel.addRecipient(EmailAddressValue(email: "friend@example.test"), to: .to, environment: environment)
        return viewModel
    }

    private func openDraft(identityId: String?, from: String?) async throws -> ComposeViewModel {
        try await database.writer.write {
            try LocalDraftRecord(
                accountId: "acc", clientId: "d", identityId: identityId, subject: "Hello",
                toJson: StorageJSON.encode([EmailAddressValue(email: "friend@example.test")]),
                bodyMarkdown: "The text", fromEmail: from
            ).save($0)
        }
        return await open(.editDraft(localDraftId: "d", serverEmailId: nil))
    }

    @Test("Gone while writing: nothing is sent until the user chooses another, and the message stays")
    func goneWhileOpen() async throws {
        let viewModel = await openShopMessage()
        let body = viewModel.bodyMarkdown

        viewModel.identitiesChanged(to: [own], environment: environment)

        #expect(viewModel.selectedIdentity == nil)
        #expect(viewModel.effectiveFromEmail == "shop@shop.test")
        #expect(viewModel.isSenderGone)
        #expect(!viewModel.validateForSend(environment: environment))
        #expect(viewModel.validationError == "You can no longer send from shop@shop.test. Choose another address.")
        let record = viewModel.makeLocalDraftRecord(accountId: "acc")
        #expect(record.fromEmail == "shop@shop.test")
        #expect(record.identityId == "shop")
        #expect(viewModel.bodyMarkdown == body)
        #expect(viewModel.bccRecipients.map(\.email) == ["shop-archive@shop.test"])

        viewModel.selectIdentity(own, environment: environment)
        #expect(viewModel.validateForSend(environment: environment))
        #expect(viewModel.makeLocalDraftRecord(accountId: "acc").fromEmail == "a@example.test")
        #expect(viewModel.bccRecipients.isEmpty)
        #expect(!viewModel.bodyMarkdown.contains("The Shop"))
    }

    @Test("Made again, or covered by a wildcard: the message stays as it was shown", arguments: [
        "Shop@Shop.test", "*@shop.test",
    ], [true, false])
    func replacedWhileOpen(email: String, isGoneFirst: Bool) async throws {
        let viewModel = await openShopMessage()
        let body = viewModel.bodyMarkdown
        let other = IdentityRecord(
            accountId: "acc", id: "new", name: "My Real Name", email: email,
            bccJson: StorageJSON.encode([EmailAddressValue(email: "other@shop.test")]), textSignature: "Real"
        )

        if isGoneFirst { viewModel.identitiesChanged(to: [own], environment: environment) }
        viewModel.identitiesChanged(to: [own, other], environment: environment)
        viewModel.addRecipient(EmailAddressValue(email: "more@example.test"), to: .to, environment: environment)

        #expect(viewModel.effectiveFromEmail.lowercased() == "shop@shop.test")
        #expect(viewModel.selectedIdentity?.id == "new")
        #expect(viewModel.selectedIdentity?.name == "Shop")
        #expect(viewModel.selectedIdentity?.replyToJson == shop.replyToJson)
        #expect(viewModel.bccRecipients.map(\.email) == ["shop-archive@shop.test"])
        #expect(viewModel.bodyMarkdown == body)
        #expect(!viewModel.isSenderGone)
        #expect(viewModel.validateForSend(environment: environment))

        // Chosen by the user, it is as it is.
        viewModel.selectIdentity(other, environment: environment)
        #expect(viewModel.selectedIdentity == other)
        #expect(viewModel.bccRecipients.map(\.email) == ["other@shop.test"])
    }

    @Test("The open message follows the stored identities")
    func follows() async throws {
        let viewModel = await openShopMessage()
        let following = Task { await viewModel.followIdentities(environment: environment) }
        defer { following.cancel() }

        try store([own])

        for _ in 0..<200 where !viewModel.isSenderGone { try await Task.sleep(for: .milliseconds(10)) }
        #expect(viewModel.unavailableSender == "shop@shop.test")
    }

    @Test("A draft whose identity is gone isn't given another address", arguments: ["gone", nil])
    func reopenedDraft(identityId: String?) async throws {
        let viewModel = try await openDraft(identityId: identityId, from: "old@shop.test")

        #expect(viewModel.selectedIdentity == nil)
        #expect(viewModel.effectiveFromEmail == "old@shop.test")
        let record = viewModel.makeLocalDraftRecord(accountId: "acc")
        #expect(record.fromEmail == "old@shop.test")
        #expect(record.identityId == identityId)
        #expect(viewModel.bodyMarkdown == "The text")
        #expect(!viewModel.isDirty)
        // The stored identities may be behind, so sending finds out.
        #expect(!viewModel.isSenderGone)
        #expect(viewModel.validateForSend(environment: environment))
    }

    @Test("A draft whose identity was made again, or is a wildcard's address, opens with that one", arguments: [
        "SHOP@shop.test", "alias@wild.test",
    ])
    func reopenedWithEquivalent(address: String) async throws {
        try store([own, shop, IdentityRecord(accountId: "acc", id: "w", email: "*@wild.test")])

        let viewModel = try await openDraft(identityId: "gone", from: address)

        #expect(viewModel.selectedIdentity?.id == (address == "alias@wild.test" ? "w" : "shop"))
        #expect(viewModel.effectiveFromEmail.lowercased() == address.lowercased())
        #expect(viewModel.validateForSend(environment: environment))
    }

    @Test("A draft with no sender shows the default one", arguments: ["", nil])
    func noSender(identityId: String?) async throws {
        let viewModel = try await openDraft(identityId: identityId, from: nil)

        #expect(viewModel.selectedIdentity == own)
        #expect(viewModel.makeLocalDraftRecord(accountId: "acc").fromEmail == "a@example.test")
    }

    @Test("A draft from another client keeps its From, whoever it is; a Reply-To it came with goes with it")
    func serverDraft() async throws {
        try await database.writer.write { db in
            try EmailRecord(
                accountId: "acc", id: "e", threadId: "t", receivedAt: 1_750_000_000, subject: "Hello",
                fromJson: StorageJSON.encode([EmailAddressValue(email: "old@shop.test")]),
                toJson: StorageJSON.encode([EmailAddressValue(email: "friend@example.test")]),
                replyToJson: StorageJSON.encode([EmailAddressValue(email: "old-replies@shop.test")]),
                bodyFetched: true, textBody: "Body"
            ).upsert(in: db)
        }
        let viewModel = await open(.editDraft(localDraftId: nil, serverEmailId: "e"))

        #expect(viewModel.unavailableSender == "old@shop.test")
        #expect(viewModel.makeLocalDraftRecord(accountId: "acc").replyToJson != nil)
        viewModel.selectIdentity(own, environment: environment)
        #expect(viewModel.makeLocalDraftRecord(accountId: "acc").replyToJson == nil)
    }

    @Test("Opened before the identities were there, it gets the default once they are", arguments: [true, false])
    func identitiesArrive(isDraft: Bool) async throws {
        try store([])
        let viewModel = isDraft ? try await openDraft(identityId: nil, from: nil) : await open()
        viewModel.addRecipient(EmailAddressValue(email: "friend@example.test"), to: .to, environment: environment)
        #expect(!viewModel.validateForSend(environment: environment))
        #expect(viewModel.validationError == "Your addresses haven't been loaded yet.")

        var signed = own
        signed.textSignature = "Signed"
        viewModel.identitiesChanged(to: [signed, shop], environment: environment)

        #expect(viewModel.selectedIdentity == signed)
        // Nothing is added to a draft by opening it.
        #expect(viewModel.bodyMarkdown.contains("Signed") == !isDraft)
        #expect(viewModel.validateForSend(environment: environment))
    }

    @Test("A From with an internationalized domain is kept, in whichever spelling", arguments: [
        "user@münchen.de", "user@xn--mnchen-3ya.de",
    ], [true, false])
    func internationalDomain(address: String, isThere: Bool) async throws {
        // Listed in the other spelling.
        let other = address.contains("ü") ? "user@xn--mnchen-3ya.de" : "user@münchen.de"
        if isThere { try store([own, IdentityRecord(accountId: "acc", id: "idn", email: other)]) }

        let viewModel = try await openDraft(identityId: "gone", from: address)

        #expect(viewModel.selectedIdentity?.id == (isThere ? "idn" : nil))
        #expect(viewModel.makeLocalDraftRecord(accountId: "acc").fromEmail == (isThere ? other : address))
        #expect(viewModel.validateForSend(environment: environment))
    }

    @Test("One can write to an internationalized domain", arguments: [
        ("user@münchen.de", true), ("user@xn--mnchen-3ya.de", true), ("user@例え.jp", true),
        ("user@mün chen.de", false), ("user@-ü.de", false), ("user@ü", false), ("user@ü/x.de", false),
    ])
    func internationalRecipient(address: String, isValid: Bool) {
        #expect(ComposeHelpers.isValidEmail(address) == isValid)
    }

    @Test("That the identities couldn't be fetched doesn't say that the address is gone")
    func failedCheck() async throws {
        let viewModel = try await openDraft(identityId: "gone", from: "old@shop.test")

        await viewModel.checkSender(environment: environment)

        #expect(viewModel.unavailableSender == "old@shop.test")
        #expect(!viewModel.isSenderGone)
    }
}
