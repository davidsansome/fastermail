import Foundation
import Storage
@testable import SyncEngine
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
        try keychain.setString("tok", forKey: CredentialKey.apiToken)
        try keychain.setString("acc", forKey: CredentialKey.accountId)
        try keychain.setString("a@example.test", forKey: CredentialKey.accountEmail)
        // Nothing listens here.
        try keychain.setString("http://127.0.0.1:1/.well-known/jmap", forKey: CredentialKey.sessionURL)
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

    @Test("Reply All writes to everybody once, however the address is spelled, and quotes who wrote")
    func replyAllOnce() async throws {
        try await database.writer.write {
            try EmailRecord(
                accountId: "acc", id: "m", threadId: "t", receivedAt: 1_750_000_000, subject: "Plans",
                fromJson: StorageJSON.encode([EmailAddressValue(name: " ", email: "friend@münchen.test")]),
                toJson: StorageJSON.encode([
                    EmailAddressValue(email: "A@example.test"), EmailAddressValue(email: "Friend@xn--mnchen-3ya.test"),
                    EmailAddressValue(email: "other@münchen.test"),
                ]),
                ccJson: StorageJSON.encode([EmailAddressValue(email: "other@xn--mnchen-3ya.test")]),
                bodyFetched: true, textBody: "The text"
            ).insert($0)
        }
        let viewModel = await open(.replyAll(emailId: "m"))
        #expect(viewModel.toRecipients.map(\.email) == ["friend@münchen.test"])
        #expect(viewModel.ccRecipients.map(\.email) == ["other@münchen.test"])
        #expect(viewModel.bodyMarkdown.contains(", friend@münchen.test wrote:"))

        viewModel.removeRecipient(
            EmailAddressValue(email: "other@xn--mnchen-3ya.test"), from: .cc, environment: environment
        )
        #expect(viewModel.ccRecipients.isEmpty)
    }

    /// A refused send of "d", left to its caller by the hold returned.
    private func refusedSend() async throws -> OutcomeHold {
        let hold = environment.makeOutcomeHold(on: try #require(environment.syncEngine))
        try await database.writer.write {
            hold.cover("send")
            try LocalDraftRecord(accountId: "acc", clientId: "d", serverEmailId: "e", identityId: "a").insert($0)
            try PendingMutationRecord(
                accountId: "acc", id: "send", mutationType: MutationType.submitEmail.rawValue, targetId: "d",
                payloadJson: "{}", state: .failed, attemptId: MutationOutbox.unreportedFailureMarker
            ).insert($0)
        }
        // The banner asks as soon as it is recorded.
        try await Task.sleep(for: .seconds(1))
        #expect(environment.router.activeUndoBanner == nil)
        return hold
    }

    private func bannerAppears() async throws -> Bool {
        for _ in 0..<50 where environment.router.activeUndoBanner == nil { try await Task.sleep(for: .milliseconds(100)) }
        return environment.router.activeUndoBanner != nil
    }

    @Test("A refused send is told by whoever asked for it if that can be seen, and else by the banner once it can")
    func refusedSendIsToldOnce() async throws {
        let untold = try await refusedSend()
        var shown = 0
        environment.router.presentCompose(.new())
        await environment.tellOutcome(of: untold) { shown += 1 }
        #expect(shown == 0)
        // Nothing is recorded of this one, so no banner would say it.
        let early = environment.makeOutcomeHold(on: try #require(environment.syncEngine))
        await environment.tellOutcome(of: early) { shown += 1 }
        #expect(shown == 1)

        environment.router.composeContext = nil
        await environment.tellOutcome(of: untold) { shown += 1 }
        #expect(shown == 2)
        #expect(try await !untold.isAnythingUntold())
    }

    @Test("An outcome that its caller drops is the banner's at once")
    func droppedOutcome() async throws {
        var hold: OutcomeHold? = try await refusedSend()
        await environment.tellOutcome(of: try #require(hold), isOnScreen: false) { Issue.record("Not on screen") }
        hold = nil
        #expect(try await bannerAppears())
    }

    @Test("An error while asking what is recorded doesn't count as nothing to tell")
    func errorIsNotTold() async throws {
        let hold = try await refusedSend()
        try await database.writer.write { try $0.execute(sql: "ALTER TABLE pending_mutations RENAME TO hidden") }
        await environment.tellOutcome(of: hold, isOnScreen: false) { Issue.record("Not on screen") }
    }

    @Test("Asked for a report while one is running, another follows")
    func reportWhileReporting() async throws {
        let engine = try #require(environment.syncEngine)
        // Without the environment being told of its end.
        var hold: OutcomeHold? = OutcomeHold(on: engine.outbox)
        hold?.cover("send")
        _ = try await refusedSend()
        // Once those asked for by now are done.
        try await Task.sleep(for: .seconds(1))
        environment.reportOutboxFailures()
        await Task.yield()
        // The report reads what there is, and can't come back to this thread before the next is asked for.
        usleep(500_000)
        hold = nil
        environment.reportOutboxFailures()
        #expect(try await bannerAppears())
    }

    @Test("A failure that can't be told yet is told once its draft is uploaded or its email arrives",
          arguments: [true, false])
    func toldOnceItCanBe(isUploading: Bool) async throws {
        var hold: OutcomeHold? = try await refusedSend()
        try await database.writer.write { db in
            if isUploading {
                try PendingMutationRecord(
                    accountId: "acc", id: "upload", mutationType: MutationType.draftSync.rawValue, targetId: "d",
                    payloadJson: "{}", state: .queued, nextAttemptAt: Date().timeIntervalSince1970 + 3600
                ).insert(db)
            } else {
                // As a send canceled to be scheduled again leaves it.
                try db.execute(sql: "DELETE FROM local_drafts")
                try db.execute(sql: """
                    UPDATE pending_mutations SET targetId = 'e', payloadJson = ? WHERE id = 'send'
                    """, arguments: [StorageJSON.encode(SubmitEmailPayload(
                        emailCreationId: "c", existingServerEmailId: "e", identityId: "a",
                        identityEmail: "a@example.test", rcptTo: ["friend@example.test"], messageIdHeader: "m",
                        sendMode: .immediate, draftsMailboxId: "dr", sentMailboxId: "se"
                    ))])
            }
        }
        hold = nil
        #expect(hold == nil)
        try await Task.sleep(for: .seconds(1))
        #expect(environment.router.activeUndoBanner == nil)

        try await database.writer.write { db in
            if isUploading {
                try db.execute(sql: "UPDATE pending_mutations SET state = 'acked' WHERE id = 'upload'")
            } else {
                try EmailRecord(
                    accountId: "acc", id: "e", threadId: "t", receivedAt: 1, keywordsJson: #"{"$draft":true}"#
                ).insert(db)
            }
        }
        #expect(try await bannerAppears())
    }

    @Test("What came while the app wasn't active is told when it is again, though it never was in the background")
    func toldWhenActiveAgain() async throws {
        var hold: OutcomeHold? = try await refusedSend()
        // Makes `isActive` false without the scene phase `.background`, which starts everything over.
        environment.lifecycle.sceneDidEnterBackground()
        await environment.tellOutcome(of: try #require(hold)) { Issue.record("Not active") }
        hold = nil
        try await Task.sleep(for: .seconds(1))
        #expect(environment.router.activeUndoBanner == nil)
        environment.handleScenePhaseChange(.active)
        #expect(try await bannerAppears())
    }

    @Test("A failure recorded while a report is running is told after it")
    func recordedWhileReporting() async throws {
        let engine = try #require(environment.syncEngine)
        let hold = try await refusedSend()
        let read = DispatchSemaphore(value: 0), end = DispatchSemaphore(value: 0)
        // The report waits for the database, and then, having read it, for the engine.
        let writing = Task.detached { [database] in try await database.writer.write { _ in read.wait() } }
        try await Task.sleep(for: .milliseconds(200))
        environment.reportOutboxFailures()
        try await Task.sleep(for: .milliseconds(200))
        let holding = Task.detached { await engine.stall(until: end) }
        try await Task.sleep(for: .milliseconds(200))
        read.signal()
        try await writing.value
        try await Task.sleep(for: .milliseconds(200))
        try await database.writer.write {
            try PendingMutationRecord(
                accountId: "acc", id: "change", mutationType: MutationType.emailPatch.rawValue, targetId: "x",
                payloadJson: "{}", state: .failed, attemptId: MutationOutbox.unreportedFailureMarker
            ).insert($0)
        }
        try await Task.sleep(for: .seconds(1))
        #expect(environment.router.activeUndoBanner == nil)
        end.signal()
        await holding.value
        #expect(try await bannerAppears())
        withExtendedLifetime(hold) {}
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

private extension SyncEngine {
    func stall(until end: DispatchSemaphore) { end.wait() }
}
