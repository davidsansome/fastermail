import Foundation
import JMAPClient
import Storage
import Synchronization
@testable import SyncEngine

/// Isolated per-host `URLProtocol` router so parallel Swift Testing suites never interfere.
final class MockURLProtocol: URLProtocol, @unchecked Sendable {
    typealias Handler = @Sendable (URLRequest) async throws -> (HTTPURLResponse, Data)

    private static let handlers = Mutex<[String: Handler]>([:])

    static func register(host: String, handler: @escaping Handler) {
        handlers.withLock { $0[host] = handler }
    }

    static func unregister(host: String) {
        handlers.withLock { _ = $0.removeValue(forKey: host) }
    }

    static func makeSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockURLProtocol.self]
        return URLSession(configuration: config)
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url, let host = url.host else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        if MockServerControl.intercept(self, host: host, path: url.path) { return }
        guard let handler = Self.handlers.withLock({ $0[host] }) else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotFindHost))
            return
        }

        // Capture HTTP body from either httpBody or httpBodyStream before async dispatch.
        var reqCopy = request
        if reqCopy.httpBody == nil, let stream = reqCopy.httpBodyStream {
            stream.open()
            defer { stream.close() }
            var data = Data()
            var buffer = [UInt8](repeating: 0, count: 4096)
            while stream.hasBytesAvailable {
                let read = stream.read(&buffer, maxLength: buffer.count)
                if read > 0 { data.append(buffer, count: read) } else { break }
            }
            reqCopy.httpBody = data
        }

        // `URLProtocol` isn't Sendable; the loading system lets its client be called from any thread.
        nonisolated(unsafe) let (loader, capturedClient) = (self, client)
        Task { [reqCopy] in
            do {
                let (response, data) = try await handler(reqCopy)
                capturedClient?.urlProtocol(loader, didReceive: response, cacheStoragePolicy: .notAllowed)
                capturedClient?.urlProtocol(loader, didLoad: data)
                capturedClient?.urlProtocolDidFinishLoading(loader)
            } catch {
                capturedClient?.urlProtocol(loader, didFailWithError: error)
            }
        }
    }

    override func stopLoading() {
        MockServerControl.stopped(self)
    }
}

/// Configurable mock JMAP server actor for deterministic unit tests.
actor MockJMAPBackend {
    let host: String
    let accountId: String
    var contactsSupported: Bool = true
    var maxObjectsInGet: Int = 50
    var maxCallsInRequest: Int = 16
    var maxDelayedSend: Int = 86_400

    var mailboxes: [String: Mailbox] = [:]
    var emails: [String: Email] = [:]
    var submissions: [String: EmailSubmission] = [:]
    var identities: [String: Identity] = [:]
    var contacts: [String: ContactCard] = [:]
    var blobs: [String: Data] = [:]
    /// Runs before an upload is accepted, and may refuse it or return a status.
    var uploadGate: (@Sendable () async throws -> Int?)?
    var uploadAttempts = 0
    var uploadedContents: [Data] = []
    /// Refuses emails with blobs that aren't there, and their submissions, as real servers do.
    var checksBlobs = false
    private var identityRefusal: JSONValue?
    /// Accepts uploads, and drops them at once.
    var losesUploads = false

    var mailboxState: String = "m1"
    var threadState: String = "t1"
    var emailState: String = "e1"
    var submissionState: String = "s1"
    var identityState: String = "i1"
    var contactState: String = "c1"

    /// Custom per-method override hooks for injecting multi-page `hasMoreChanges`, `cannotCalculateChanges`,
    /// `commitThenDrop`, `cannotUnsend`, etc.
    var recordedRequests: [JMAPRequest] = []
    var customMethodHandler: (@Sendable (MethodInvocation, MockJMAPBackend) async throws -> InvocationResponse?)?
    var commitThenDropNextRequest: Bool = false
    /// Runs once a request has been applied, before it is answered.
    var responseGate: (@Sendable (JMAPRequest) async throws -> Void)?
    var dropNextRequestBeforeCommit: Bool = false
    var cannotCalculateChangesFor: Set<String> = []
    var cannotUnsendIds: Set<String> = []

    /// Scripted `/changes` pages: `methodName -> [sinceState: ChangesResponse]`
    var scriptedChanges: [String: [String: ChangesResponse]] = [:]

    /// When set, `Mailbox/get` counts the emails held here, and `Email/changes` lists what changed.
    private var history: [(version: Int, id: String, isNew: Bool)]?
    private var version = 0
    /// Has `Email/changes` keep to `maxChanges`, as far as whole changes allow, and `Mailbox/changes` list only
    /// the mailboxes that changed.
    func listChangesExactly() {
        pagesChanges = true
        mailboxLog = [(mailboxState, mailboxes.mapValues(MailboxFacts.init(counted:)))]
        noteMailboxes()
    }
    private var pagesChanges = false
    /// Has `/changes` list no more than this many of anything at once, whatever `maxChanges` allows.
    func setMostChanges(_ value: Int) { mostChanges = value }
    private var mostChanges = Int.max
    private struct MailboxFacts: Equatable {
        let name: String?, parentId: String?, role: MailboxRole?, unread: Int?, total: Int?
        init(counted mailbox: Mailbox) {
            (name, parentId, role) = (mailbox.name, mailbox.parentId, mailbox.role)
            (unread, total) = (mailbox.unreadThreads, mailbox.totalThreads)
        }
    }
    /// All mailboxes at each state.
    private var mailboxLog: [(state: String, mailboxes: [String: MailboxFacts])]?
    private func noteMailboxes() {
        mailboxLog?.append((mailboxState, mailboxes.mapValues { MailboxFacts(counted: counted($0)) }))
    }

    /// The most a `/query` returns, however many are asked for.
    var maxQueryLimit: Int?
    /// Whether a `/query` says so when it returns fewer, and gives the `total` when asked, as RFC 8620 requires.
    var statesQueryLimit = true
    var statesQueryTotal = true

    private var nextIdCounter = 100

    init(accountId: String = "acc-test") {
        self.host = "mock-\(UUID().uuidString.lowercased()).local"
        self.accountId = accountId
    }

    func seedDefaultMailboxes() {
        let defaults: [Mailbox] = [
            Mailbox(id: "mb-inbox", name: "Inbox", role: .inbox, sortOrder: 1),
            Mailbox(id: "mb-archive", name: "Archive", role: .archive, sortOrder: 2),
            Mailbox(id: "mb-drafts", name: "Drafts", role: .drafts, sortOrder: 3),
            Mailbox(id: "mb-sent", name: "Sent", role: .sent, sortOrder: 4),
            Mailbox(id: "mb-scheduled", name: "Scheduled", role: .scheduled, sortOrder: 5),
            Mailbox(id: "mb-junk", name: "Spam", role: .junk, sortOrder: 6),
            Mailbox(id: "mb-trash", name: "Trash", role: .trash, sortOrder: 7),
            Mailbox(id: "mb-work", name: "Work", role: nil, sortOrder: 10),
        ]
        for mb in defaults {
            mailboxes[mb.id] = mb
        }
        identities["id-1"] = Identity(id: "id-1", name: "David", email: "david@example.com")
    }

    func makeClient() -> JMAPClient {
        let baseURL = URL(string: "https://\(host)")!
        MockURLProtocol.register(host: host) { [weak self] req in
            guard let self else { throw URLError(.cancelled) }
            return try await self.handleHTTP(req)
        }
        return JMAPClient(
            configuration: JMAPClientConfiguration(sessionURL: baseURL.appendingPathComponent(".well-known/jmap")),
            authProvider: BearerTokenAuthProvider(token: "test-token"),
            urlSession: MockURLProtocol.makeSession()
        )
    }

    func teardown() {
        MockURLProtocol.unregister(host: host)
    }

    func setContactsSupported(_ value: Bool) { contactsSupported = value }
    func setMaxDelayedSend(_ value: Int) { maxDelayedSend = value }
    func setMaxQueryLimit(_ value: Int) { maxQueryLimit = value }
    func setStatesQuery(limit: Bool, total: Bool) { (statesQueryLimit, statesQueryTotal) = (limit, total) }
    func setMaxObjectsInGet(_ value: Int) { maxObjectsInGet = value }
    func setMaxCallsInRequest(_ value: Int) { maxCallsInRequest = value }
    func setCommitThenDropNext(_ value: Bool) { commitThenDropNextRequest = value }
    func setResponseGate(_ gate: (@Sendable (JMAPRequest) async throws -> Void)?) { responseGate = gate }
    func setDropNextBeforeCommit(_ value: Bool) { dropNextRequestBeforeCommit = value }
    func setCannotCalculateChanges(_ methods: Set<String>) { cannotCalculateChangesFor = methods }
    func setCannotUnsend(_ ids: Set<String>) { cannotUnsendIds = ids }
    func setCustomMethodHandler(_ handler: (@Sendable (MethodInvocation, MockJMAPBackend) async throws -> InvocationResponse?)?) {
        customMethodHandler = handler
    }
    func scriptChanges(method: String, sinceState: String, response: ChangesResponse) {
        scriptedChanges[method, default: [:]][sinceState] = response
    }
    func putEmail(_ email: Email) { emails[email.id] = email }
    func setContacts(_ count: Int) {
        for i in 0..<count {
            contacts["ct-\(i)"] = ContactCard(
                id: "ct-\(i)",
                name: ContactName(full: "Contact \(i)"),
                emails: ["e": ContactEmail(address: "contact\(i)@example.com")]
            )
        }
    }
    func emails(_ ids: Set<String>) -> [Email] { ids.compactMap { emails[$0] } }
    func destroyEmail(_ id: String) { emails.removeValue(forKey: id) }
    func putMailbox(_ mb: Mailbox) { mailboxes[mb.id] = mb }
    func removeMailbox(_ id: String) { mailboxes.removeValue(forKey: id) }
    func putIdentity(_ identity: Identity) { identities[identity.id] = identity }
    func removeIdentity(_ id: String) { identities.removeValue(forKey: id) }
    /// Refuses, with this, what is sent with an identity that isn't there. Without it, anything goes.
    func setIdentityRefusal(_ refusal: JSONValue?) { identityRefusal = refusal }
    func putSubmission(_ sub: EmailSubmission) { submissions[sub.id] = sub }
    func removeContact(_ id: String) { contacts.removeValue(forKey: id) }
    func removeSubmission(_ id: String) { submissions.removeValue(forKey: id) }
    func checkBlobs() { checksBlobs = true }
    func setLosesUploads(_ loses: Bool) { losesUploads = loses }
    func setUploadGate(_ gate: (@Sendable () async throws -> Int?)?) { uploadGate = gate }
    func forgetBlobs() { blobs = [:] }
    /// Drops a blob that no email has, as servers do. Returns its content.
    func dropUnusedBlob() -> Data? {
        let used = Set(emails.values.flatMap { $0.attachments ?? [] }.compactMap(\.blobId))
        return blobs.keys.filter { !used.contains($0) }.max().flatMap { blobs.removeValue(forKey: $0) }
    }
    func putBlob(_ id: String, data: Data) { blobs[id] = data }
    func setEmailState(_ state: String) { emailState = state }
    /// New mailbox figures: `/changes` names every mailbox to a client behind this state.
    func setFigures(of mailboxId: String, unread: Int, total: Int) {
        guard let old = mailboxes[mailboxId] else { return }
        mailboxes[mailboxId] = Mailbox(
            id: old.id, name: old.name, parentId: old.parentId, role: old.role, sortOrder: old.sortOrder,
            totalEmails: total, unreadEmails: unread, totalThreads: total, unreadThreads: unread,
            isSubscribed: old.isSubscribed
        )
        nextIdCounter += 1
        mailboxState = "m\(nextIdCounter)"
    }
    /// Refuses every part of the next `Email/set` or `Mailbox/set`.
    func refuseNextChange() {
        customMethodHandler = { call, mock in
            guard call.name == "Email/set" || call.name == "Mailbox/set" else { return nil }
            await mock.setCustomMethodHandler(nil)
            var arguments: [String: JSONValue] = ["accountId": .string("acc-test")]
            let refusal = JSONValue.object(["type": .string("forbidden")])
            for (kind, key) in [("create", "notCreated"), ("update", "notUpdated")] {
                let ids = Array(call.arguments[kind]?.objectValue?.keys ?? [:].keys)
                arguments[key] = .object(Dictionary(uniqueKeysWithValues: ids.map { ($0, refusal) }))
            }
            let destroyed = call.arguments["destroy"]?.arrayValue?.compactMap(\.stringValue) ?? []
            arguments["notDestroyed"] = .object(Dictionary(uniqueKeysWithValues: destroyed.map { ($0, refusal) }))
            return InvocationResponse(name: call.name, arguments: arguments, callId: call.callId)
        }
    }
    /// A mailbox renamed or moved by another client.
    func changeMailboxElsewhere(_ id: String, name: String? = nil, parentId: String? = nil) {
        guard let old = mailboxes[id] else { return }
        mailboxes[id] = Mailbox(
            id: id, name: name ?? old.name, parentId: parentId ?? old.parentId, role: old.role, sortOrder: old.sortOrder
        )
        mailboxesChanged()
    }
    func createMailboxElsewhere(_ id: String, name: String) {
        mailboxes[id] = Mailbox(id: id, name: name)
        mailboxesChanged()
    }
    /// The mailbox with `role`, if any, loses it to `id`, which is created if need be. With no `id` nobody has it.
    func moveRoleElsewhere(_ role: MailboxRole, to id: String?) {
        for old in mailboxes.values where old.role == role {
            mailboxes[old.id] = Mailbox(id: old.id, name: old.name, parentId: old.parentId, sortOrder: old.sortOrder)
        }
        if let id {
            let old = mailboxes[id]
            mailboxes[id] = Mailbox(
                id: id, name: old?.name ?? id, parentId: old?.parentId, role: role, sortOrder: old?.sortOrder
            )
        }
        mailboxesChanged()
    }
    /// Mail that is nowhere else goes with it.
    func destroyMailboxElsewhere(_ id: String) {
        guard mailboxes.removeValue(forKey: id) != nil else { return }
        let inside = emails.values.filter { $0.mailboxIds?[id] == true }
        for email in inside {
            emails[email.id] = email.mailboxIds?.count == 1
                ? nil : applyPatch(to: email, patches: ["mailboxIds/\(id)": .null])
        }
        mailboxesChanged()
        changed(inside.map(\.id))
    }
    private func mailboxesChanged() {
        nextIdCounter += 1
        mailboxState = "m\(nextIdCounter)"
        noteMailboxes()
    }
    func countsMail() {
        history = []
        emailState = "h0"
    }

    private func changed(_ ids: [String], isNew: Bool = false) {
        guard history != nil, !ids.isEmpty else { return }
        version += 1
        history? += ids.map { (version, $0, isNew) }
        emailState = "h\(version)"
        mailboxState = "m-h\(version)"
        noteMailboxes()
    }

    /// Mail arriving, or changed by another client.
    func deliver(_ email: Email) {
        let isNew = emails[email.id] == nil
        emails[email.id] = email
        changed([email.id], isNew: isNew)
    }

    func patchElsewhere(_ id: String, _ patches: [String: JSONValue]) {
        guard let email = emails[id] else { return }
        emails[id] = applyPatch(to: email, patches: patches)
        changed([id])
    }

    func destroyElsewhere(_ id: String) {
        guard emails.removeValue(forKey: id) != nil else { return }
        changed([id])
    }

    /// RFC 8621 §2: the figures of `mailboxId`.
    func figures(of mailboxId: String) -> (unread: Int, total: Int) {
        let threads = Dictionary(grouping: emails.values, by: { $0.threadId ?? $0.id })
        var unread = 0
        var total = 0
        for thread in threads.values {
            guard thread.contains(where: { $0.mailboxIds?[mailboxId] == true }) else { continue }
            total += 1
            let inTrash = mailboxId == "mb-trash"
            if thread.contains(where: { email in
                guard email.keywords?["$seen"] != true, email.keywords?["$draft"] != true else { return false }
                let boxes = Set((email.mailboxIds ?? [:]).keys)
                return inTrash ? boxes.contains("mb-trash") : boxes != ["mb-trash"]
            }) {
                unread += 1
            }
        }
        return (unread, total)
    }

    private func counted(_ mailbox: Mailbox) -> Mailbox {
        guard history != nil else { return mailbox }
        let (unread, total) = figures(of: mailbox.id)
        return Mailbox(
            id: mailbox.id, name: mailbox.name, parentId: mailbox.parentId, role: mailbox.role,
            sortOrder: mailbox.sortOrder, totalEmails: total, unreadEmails: unread, totalThreads: total,
            unreadThreads: unread, isSubscribed: mailbox.isSubscribed
        )
    }

    /// A change by another client: the email moves to `mailboxIds` and the state moves on.
    func refile(_ id: String, to mailboxIds: [String]) {
        guard let email = emails[id] else { return }
        var patches: [String: JSONValue] = [:]
        for old in (email.mailboxIds ?? [:]).keys { patches["mailboxIds/\(old)"] = .null }
        for new in mailboxIds { patches["mailboxIds/\(new)"] = .bool(true) }
        emails[id] = applyPatch(to: email, patches: patches)
        nextIdCounter += 1
        emailState = "e\(nextIdCounter)"
    }
    func setSubmissionState(_ state: String) { submissionState = state }
    func clearRecordedRequests() { recordedRequests.removeAll() }

    private func makeSession() -> JMAPSession {
        var caps: [String: JSONValue] = [
            JMAPCapability.core: .object([
                "maxSizeUpload": .int(50_000_000),
                "maxConcurrentUpload": .int(4),
                "maxSizeRequest": .int(10_000_000),
                "maxConcurrentRequests": .int(4),
                "maxCallsInRequest": .int(Int64(maxCallsInRequest)),
                "maxObjectsInGet": .int(Int64(maxObjectsInGet)),
                "maxObjectsInSet": .int(500),
                "collationAlgorithms": .array([]),
            ]),
            JMAPCapability.mail: .object([:]),
            JMAPCapability.submission: .object([
                "maxDelayedSend": .int(Int64(maxDelayedSend)),
                "submissionExtensions": .object([
                    "FUTURERELEASE": .array([.string("for"), .string("until")]),
                ]),
            ]),
        ]
        var accountCaps: [String: JSONValue] = [
            JMAPCapability.mail: .object([:]),
            JMAPCapability.submission: .object([
                "maxDelayedSend": .int(Int64(maxDelayedSend)),
                "submissionExtensions": .object([
                    "FUTURERELEASE": .array([.string("for"), .string("until")]),
                ]),
            ]),
        ]
        var primaryAccounts: [String: String] = [
            JMAPCapability.mail: accountId,
            JMAPCapability.submission: accountId,
        ]
        if contactsSupported {
            caps[JMAPCapability.contacts] = .object([:])
            accountCaps[JMAPCapability.contacts] = .object([:])
            primaryAccounts[JMAPCapability.contacts] = accountId
        }
        return JMAPSession(
            capabilities: caps,
            accounts: [
                accountId: JMAPAccount(name: "david@example.com", isPersonal: true, isReadOnly: false, accountCapabilities: accountCaps),
            ],
            primaryAccounts: primaryAccounts,
            username: "david@example.com",
            apiUrl: "https://\(host)/jmap",
            downloadUrl: "https://\(host)/download/{accountId}/{blobId}/{name}?type={type}",
            uploadUrl: "https://\(host)/upload/{accountId}",
            eventSourceUrl: "https://\(host)/events?types={types}&closeafter={closeafter}&ping={ping}",
            state: "session-1"
        )
    }

    private func handleHTTP(_ request: URLRequest) async throws -> (HTTPURLResponse, Data) {
        let url = request.url!
        let path = url.path

        if path == "/.well-known/jmap" {
            let data = try JMAPCoding.makeEncoder().encode(makeSession())
            let resp = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
            return (resp, data)
        }

        if path.hasPrefix("/download/") {
            let parts = path.split(separator: "/").map(String.init)
            // /download/{accountId}/{blobId}/{name}
            if parts.count >= 3, let data = blobs[parts[2]] {
                let resp = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/octet-stream"])!
                return (resp, data)
            }
            let resp = HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil)!
            return (resp, Data())
        }

        if path.hasPrefix("/upload/") {
            uploadAttempts += 1
            if let status = try await uploadGate?() {
                return (HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!, Data())
            }
            let body = request.httpBody ?? Data()
            nextIdCounter += 1
            let blobId = "blob-\(nextIdCounter)"
            if !losesUploads { blobs[blobId] = body }
            uploadedContents.append(body)
            let uploadResp = BlobUploadResponse(
                accountId: accountId,
                blobId: blobId,
                type: request.value(forHTTPHeaderField: "Content-Type") ?? "application/octet-stream",
                size: Int64(body.count)
            )
            let data = try JMAPCoding.makeEncoder().encode(uploadResp)
            let resp = HTTPURLResponse(url: url, statusCode: 201, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
            return (resp, data)
        }

        if path == "/jmap" {
            if dropNextRequestBeforeCommit {
                dropNextRequestBeforeCommit = false
                throw URLError(.networkConnectionLost)
            }

            let body = request.httpBody ?? Data()
            let jmapReq = try JMAPCoding.makeDecoder().decode(JMAPRequest.self, from: body)
            recordedRequests.append(jmapReq)

            let jmapResp = try await executeJMAP(jmapReq)
            try await responseGate?(jmapReq)

            if commitThenDropNextRequest {
                commitThenDropNextRequest = false
                throw URLError(.networkConnectionLost)
            }

            let data = try JMAPCoding.makeEncoder().encode(jmapResp)
            let resp = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
            return (resp, data)
        }

        let resp = HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil)!
        return (resp, Data())
    }

    private func executeJMAP(_ request: JMAPRequest) async throws -> JMAPResponse {
        var responses: [InvocationResponse] = []
        var createdIds: [String: String] = request.createdIds ?? [:]
        var callOutputs: [String: InvocationResponse] = [:]

        for rawCall in request.methodCalls {
            guard let resolvedCall = resolveBackReferences(rawCall, callOutputs: callOutputs) else {
                let error = InvocationResponse(name: "error", arguments: ["type": .string("invalidResultReference")], callId: rawCall.callId)
                responses.append(error)
                callOutputs[rawCall.callId] = error
                continue
            }

            if let custom = customMethodHandler, let customResp = try await custom(resolvedCall, self) {
                responses.append(customResp)
                callOutputs[resolvedCall.callId] = customResp
                continue
            }

            let resp = try handleMethod(resolvedCall, createdIds: &createdIds)
            responses.append(resp)
            callOutputs[resolvedCall.callId] = resp
        }

        return JMAPResponse(
            methodResponses: responses,
            createdIds: createdIds.isEmpty ? nil : createdIds,
            sessionState: "session-1"
        )
    }

    /// `nil` if a reference can't be resolved. Paths are a single property, which is all the app uses.
    private func resolveBackReferences(
        _ call: MethodInvocation,
        callOutputs: [String: InvocationResponse]
    ) -> MethodInvocation? {
        var args = call.arguments
        for (key, value) in call.arguments where key.hasPrefix("#") {
            guard let resultOf = value["resultOf"]?.stringValue,
                  let path = value["path"]?.stringValue,
                  let previous = callOutputs[resultOf], previous.name == value["name"]?.stringValue,
                  let result = previous.arguments[String(path.dropFirst())]
            else { return nil }
            args.removeValue(forKey: key)
            args[String(key.dropFirst())] = result
        }
        return MethodInvocation(name: call.name, arguments: args, callId: call.callId)
    }

    private func handleMethod(
        _ call: MethodInvocation,
        createdIds: inout [String: String]
    ) throws -> InvocationResponse {
        if cannotCalculateChangesFor.contains(call.name) {
            return InvocationResponse(
                name: "error",
                arguments: ["type": .string("cannotCalculateChanges")],
                callId: call.callId
            )
        }

        if call.name.hasSuffix("/get"), let ids = call.arguments["ids"]?.arrayValue, ids.count > maxObjectsInGet {
            return InvocationResponse(name: "error", arguments: ["type": .string("requestTooLarge")], callId: call.callId)
        }

        if let scripted = scriptedChanges[call.name],
           let sinceState = call.arguments["sinceState"]?.stringValue,
           let resp = scripted[sinceState] {
            return InvocationResponse(
                name: call.name,
                arguments: try JSONValue.from(resp).objectValue ?? [:],
                callId: call.callId
            )
        }

        switch call.name {
        case "Mailbox/get":
            let ids = call.arguments["ids"]?.arrayValue?.compactMap(\.stringValue)
            let list: [Mailbox]
            if let ids {
                list = ids.compactMap { mailboxes[$0] }
            } else {
                list = Array(mailboxes.values).sorted { ($0.sortOrder ?? 0) < ($1.sortOrder ?? 0) }
            }
            return try makeResponse(call, payload: [
                "accountId": .string(accountId),
                "state": .string(mailboxState),
                "list": try JSONValue.from(list.map(counted)),
                "notFound": .array((ids ?? []).filter { mailboxes[$0] == nil }.map { .string($0) }),
            ])

        case "Mailbox/changes":
            let since = call.arguments["sinceState"]?.stringValue ?? mailboxState
            if let log = mailboxLog, let index = log.lastIndex(where: { $0.state == since }) {
                var (updated, destroyed) = (Set<String>(), Set<String>())
                var now = log[index]
                for new in log[(index + 1)...] {
                    let changed = Set(new.mailboxes.filter { now.mailboxes[$0.key] != $0.value }.keys)
                    let gone = Set(now.mailboxes.keys).subtracting(new.mailboxes.keys)
                    let isFirst = now.state == since
                    guard isFirst || updated.union(destroyed).union(changed).union(gone).count <= mostChanges else { break }
                    updated.formUnion(changed)
                    destroyed.formUnion(gone)
                    now = new
                }
                updated.formIntersection(now.mailboxes.keys)
                destroyed.subtract(now.mailboxes.keys)
                // One made and gone since is left out, as RFC 8620 (5.2) recommends.
                destroyed.formIntersection(log[index].mailboxes.keys)
                return try makeResponse(call, payload: [
                    "accountId": .string(accountId),
                    "oldState": .string(since),
                    "newState": .string(now.state),
                    "hasMoreChanges": .bool(now.state != log.last?.state),
                    "created": .array([]),
                    "updated": .array(updated.map { .string($0) }),
                    "destroyed": .array(destroyed.map { .string($0) }),
                ])
            }
            return try makeResponse(call, payload: [
                "accountId": .string(accountId),
                "oldState": .string(since),
                "newState": .string(mailboxState),
                "hasMoreChanges": .bool(false),
                "created": .array([]),
                "updated": .array(since == mailboxState ? [] : mailboxes.keys.map { .string($0) }),
                "destroyed": .array([]),
            ])

        case "Mailbox/set":
            let oldState = mailboxState
            var created: [String: JSONValue] = [:]
            var updated: [String: JSONValue] = [:]
            var destroyed: [JSONValue] = []
            var notDestroyed: [String: JSONValue] = [:]

            if let createMap = call.arguments["create"]?.objectValue {
                for (cid, val) in createMap {
                    nextIdCounter += 1
                    let sid = "mb-srv-\(nextIdCounter)"
                    createdIds[cid] = sid
                    let name = val["name"]?.stringValue ?? "Untitled"
                    let parentId = val["parentId"]?.stringValue
                    let mb = Mailbox(id: sid, name: name, parentId: parentId)
                    mailboxes[sid] = mb
                    created[cid] = try JSONValue.from(mb)
                }
            }
            if let updateMap = call.arguments["update"]?.objectValue {
                for (id, patchVal) in updateMap {
                    if let existing = mailboxes[id], let patch = patchVal.objectValue {
                        let newName = patch["name"]?.stringValue ?? existing.name
                        let newParent: String?
                        if let p = patch["parentId"] {
                            newParent = p.isNull ? nil : p.stringValue
                        } else {
                            newParent = existing.parentId
                        }
                        mailboxes[id] = Mailbox(
                            id: existing.id,
                            name: newName,
                            parentId: newParent,
                            role: existing.role,
                            sortOrder: existing.sortOrder
                        )
                    }
                    updated[id] = .null
                }
            }
            if let destroyArr = call.arguments["destroy"]?.arrayValue {
                for item in destroyArr {
                    guard let id = item.stringValue else { continue }
                    func refuse(_ type: String) { notDestroyed[id] = .object(["type": .string(type)]) }
                    if mailboxes[id] == nil {
                        refuse("notFound")
                    } else if mailboxes.values.contains(where: { $0.parentId == id }) {
                        refuse("mailboxHasChild")
                    } else if call.arguments["onDestroyRemoveEmails"] == .bool(true) {
                        destroyMailboxElsewhere(id)
                        destroyed.append(.string(id))
                    } else if emails.values.contains(where: { $0.mailboxIds?[id] == true }) {
                        refuse("mailboxHasEmail")
                    } else {
                        mailboxes.removeValue(forKey: id)
                        destroyed.append(.string(id))
                    }
                }
            }
            mailboxesChanged()
            return try makeResponse(call, payload: [
                "accountId": .string(accountId),
                "oldState": .string(oldState),
                "newState": .string(mailboxState),
                "created": .object(created),
                "updated": .object(updated),
                "destroyed": .array(destroyed),
                "notDestroyed": .object(notDestroyed),
            ])

        case "Thread/get":
            let requestedIds = call.arguments["ids"]?.arrayValue?.compactMap(\.stringValue) ?? []
            var list: [JSONValue] = []
            var notFound: [JSONValue] = []
            for tid in requestedIds {
                let matchingIds = emails.values
                    .filter { $0.threadId == tid }
                    .sorted { ($0.receivedAt ?? .distantPast) < ($1.receivedAt ?? .distantPast) }
                    .map(\.id)
                if matchingIds.isEmpty {
                    notFound.append(.string(tid))
                } else {
                    list.append(.object([
                        "id": .string(tid),
                        "emailIds": .array(matchingIds.map { .string($0) }),
                    ]))
                }
            }
            return try makeResponse(call, payload: [
                "accountId": .string(accountId),
                "state": .string(threadState),
                "list": .array(list),
                "notFound": .array(notFound),
            ])

        case "Thread/changes":
            let since = call.arguments["sinceState"]?.stringValue ?? threadState
            return try makeResponse(call, payload: [
                "accountId": .string(accountId),
                "oldState": .string(since),
                "newState": .string(threadState),
                "hasMoreChanges": .bool(false),
                "created": .array([]),
                "updated": .array([]),
                "destroyed": .array([]),
            ])

        case "Email/query":
            let filter = try call.arguments["filter"].map { try $0.decode(EmailFilter.self) }
            let matched = emails.values
                .filter { emailMatchesFilter($0, filter: filter) }
                .sorted {
                    let (a, b) = ($0.receivedAt ?? .distantPast, $1.receivedAt ?? .distantPast)
                    return a != b ? a > b : $0.id < $1.id
                }
            return try queryPage(call, of: matched.map(\.id), queryState: "q-\(emailState)")

        case "Email/get":
            let ids = call.arguments["ids"]?.arrayValue?.compactMap(\.stringValue) ?? []
            let list = ids.compactMap { emails[$0] }
            let notFound = ids.filter { emails[$0] == nil }
            return try makeResponse(call, payload: [
                "accountId": .string(accountId),
                "state": .string(emailState),
                "list": try JSONValue.from(list),
                "notFound": .array(notFound.map { .string($0) }),
            ])

        case "Email/changes":
            let since = call.arguments["sinceState"]?.stringValue ?? emailState
            if let history, let sinceVersion = Int(since.dropFirst()) {
                var later = history.filter { $0.version > sinceVersion }
                var newState = emailState
                if pagesChanges, let most = call.arguments["maxChanges"]?.intValue.map({ min($0, self.mostChanges) }), later.count > most {
                    let last = later[most - 1].version
                    later = later.filter { $0.version <= last }
                    newState = "h\(last)"
                }
                let created = Set(later.filter(\.isNew).map(\.id))
                let all = Set(later.map(\.id))
                return try makeResponse(call, payload: [
                    "accountId": .string(accountId),
                    "oldState": .string(since),
                    "newState": .string(newState),
                    "hasMoreChanges": .bool(newState != emailState),
                    "created": .array(created.filter { emails[$0] != nil }.sorted().map { .string($0) }),
                    "updated": .array(all.subtracting(created).filter { emails[$0] != nil }.sorted().map { .string($0) }),
                    "destroyed": .array(all.subtracting(created).filter { emails[$0] == nil }.sorted().map { .string($0) }),
                ])
            }
            return try makeResponse(call, payload: [
                "accountId": .string(accountId),
                "oldState": .string(since),
                "newState": .string(emailState),
                "hasMoreChanges": .bool(false),
                "created": .array([]),
                "updated": .array([]),
                "destroyed": .array([]),
            ])

        case "Email/set":
            let oldState = emailState
            if let expected = call.arguments["ifInState"]?.stringValue, expected != oldState {
                return InvocationResponse(name: "error", arguments: ["type": .string("stateMismatch")], callId: call.callId)
            }
            var created: [String: JSONValue] = [:]
            var updated: [String: JSONValue] = [:]
            var destroyed: [JSONValue] = []
            var notCreated: [String: JSONValue] = [:]
            var notUpdated: [String: JSONValue] = [:]

            if let createMap = call.arguments["create"]?.objectValue {
                for (cid, val) in createMap {
                    let createObj = try val.decode(EmailCreate.self)
                    let missing = (createObj.attachments ?? []).compactMap(\.blobId).filter { blobs[$0] == nil }
                    if checksBlobs, !missing.isEmpty {
                        notCreated[cid] = .object([
                            "type": .string("blobNotFound"), "notFound": .array(missing.map { .string($0) }),
                        ])
                        continue
                    }
                    nextIdCounter += 1
                    let sid = "em-srv-\(nextIdCounter)"
                    createdIds[cid] = sid
                    let topLevelMsgIds = val["messageId"]?.arrayValue?.compactMap(\.stringValue)
                        .map(SyncRecordMapper.normalizeMessageID)
                    let headerMsgIds = createObj.headers?
                        .filter { $0.name.caseInsensitiveCompare("Message-ID") == .orderedSame }
                        .map { SyncRecordMapper.normalizeMessageID($0.value) }
                    let msgIds = (topLevelMsgIds?.isEmpty == false) ? topLevelMsgIds : headerMsgIds
                    let email = Email(
                        id: sid,
                        blobId: "blob-\(sid)",
                        threadId: "th-\(sid)",
                        mailboxIds: createObj.mailboxIds,
                        keywords: createObj.keywords,
                        size: 256,
                        receivedAt: createObj.sentAt ?? Date(),
                        messageId: msgIds,
                        inReplyTo: createObj.inReplyTo,
                        references: createObj.references,
                        from: createObj.from,
                        to: createObj.to,
                        cc: createObj.cc,
                        bcc: createObj.bcc,
                        replyTo: createObj.replyTo,
                        subject: createObj.subject,
                        sentAt: createObj.sentAt,
                        hasAttachment: !(createObj.attachments ?? []).isEmpty,
                        preview: createObj.bodyValues?["text"]?.value,
                        bodyValues: createObj.bodyValues,
                        textBody: createObj.textBody,
                        htmlBody: createObj.htmlBody,
                        attachments: createObj.attachments
                    )
                    emails[sid] = email
                    created[cid] = try JSONValue.from(email)
                }
            }
            if let updateMap = call.arguments["update"]?.objectValue {
                for (id, patchVal) in updateMap {
                    if let existing = emails[id], let patches = patchVal.objectValue {
                        emails[id] = applyPatch(to: existing, patches: patches)
                    } else if history != nil {
                        notUpdated[id] = .object(["type": .string("notFound")])
                        continue
                    }
                    updated[id] = .null
                }
            }
            if let destroyArr = call.arguments["destroy"]?.arrayValue {
                for item in destroyArr {
                    if let id = item.stringValue {
                        emails.removeValue(forKey: id)
                        destroyed.append(.string(id))
                    }
                }
            }
            if history == nil {
                nextIdCounter += 1
                emailState = "e\(nextIdCounter)"
            }
            changed(Array(updated.keys) + destroyed.compactMap(\.stringValue))
            return try makeResponse(call, payload: [
                "accountId": .string(accountId),
                "oldState": .string(oldState),
                "newState": .string(emailState),
                "created": .object(created),
                "notCreated": .object(notCreated),
                "updated": .object(updated),
                "notUpdated": .object(notUpdated),
                "destroyed": .array(destroyed),
            ])

        case "EmailSubmission/get":
            let ids = call.arguments["ids"]?.arrayValue?.compactMap(\.stringValue)
            let list = ids.map { $0.compactMap { submissions[$0] } } ?? Array(submissions.values)
            let notFound = (ids ?? []).filter { submissions[$0] == nil }
            return try makeResponse(call, payload: [
                "accountId": .string(accountId),
                "state": .string(submissionState),
                "list": try JSONValue.from(list),
                "notFound": .array(notFound.map { .string($0) }),
            ])

        case "EmailSubmission/query":
            let filter = try call.arguments["filter"].map { try $0.decode(EmailSubmissionFilter.self) }
            let matched = submissions.values
                .filter { sub in
                    guard case .condition(let cond) = filter else { return true }
                    if let eids = cond.emailIds, let subEid = sub.emailId, !eids.contains(subEid) {
                        return false
                    }
                    return true
                }
                .sorted {
                    let (a, b) = ($0.sendAt ?? .distantPast, $1.sendAt ?? .distantPast)
                    return a != b ? a > b : $0.id < $1.id
                }
            return try queryPage(call, of: matched.map(\.id), queryState: "qs-\(submissionState)")

        case "EmailSubmission/changes":
            let since = call.arguments["sinceState"]?.stringValue ?? submissionState
            return try makeResponse(call, payload: [
                "accountId": .string(accountId),
                "oldState": .string(since),
                "newState": .string(submissionState),
                "hasMoreChanges": .bool(false),
                "created": .array([]),
                "updated": .array([]),
                "destroyed": .array([]),
            ])

        case "EmailSubmission/set":
            let oldState = submissionState
            var created: [String: JSONValue] = [:]
            var updated: [String: JSONValue] = [:]
            var notUpdated: [String: JSONValue] = [:]
            var destroyed: [JSONValue] = []
            var notCreated: [String: JSONValue] = [:]

            if let createMap = call.arguments["create"]?.objectValue {
                for (cid, val) in createMap {
                    let createObj = try val.decode(EmailSubmissionCreate.self)
                    if checksBlobs, createObj.emailId.hasPrefix("#"), createdIds[String(createObj.emailId.dropFirst())] == nil {
                        notCreated[cid] = .object(["type": .string("invalidProperties")])
                        continue
                    }
                    if let identityRefusal, identities[createObj.identityId] == nil {
                        notCreated[cid] = identityRefusal
                        continue
                    }
                    nextIdCounter += 1
                    let sid = "sub-srv-\(nextIdCounter)"
                    let resolvedEmailId: String
                    if createObj.emailId.hasPrefix("#") {
                        let ref = String(createObj.emailId.dropFirst())
                        resolvedEmailId = createdIds[ref] ?? createObj.emailId
                    } else {
                        resolvedEmailId = createObj.emailId
                    }
                    createdIds[cid] = sid
                    let hasHold = createObj.envelope?.mailFrom.parameters?["HOLDFOR"] != nil
                        || createObj.envelope?.mailFrom.parameters?["HOLDUNTIL"] != nil
                    let sub = EmailSubmission(
                        id: sid,
                        identityId: createObj.identityId,
                        emailId: resolvedEmailId,
                        threadId: emails[resolvedEmailId]?.threadId,
                        envelope: createObj.envelope,
                        sendAt: Date(),
                        undoStatus: hasHold ? .pending : .final
                    )
                    submissions[sid] = sub
                    created[cid] = try JSONValue.from(sub)

                    // Apply onSuccessUpdateEmail if present
                    if let onSuccess = call.arguments["onSuccessUpdateEmail"]?.objectValue,
                       let patchVal = onSuccess["#\(cid)"]?.objectValue ?? onSuccess[sid]?.objectValue,
                       let existingEmail = emails[resolvedEmailId] {
                        emails[resolvedEmailId] = applyPatch(to: existingEmail, patches: patchVal)
                    }
                }
            }
            if let updateMap = call.arguments["update"]?.objectValue {
                for (id, patchVal) in updateMap {
                    if cannotUnsendIds.contains(id) || submissions[id]?.undoStatus == .final {
                        notUpdated[id] = .object(["type": .string("cannotUnsend")])
                    } else if submissions[id] == nil {
                        notUpdated[id] = .object(["type": .string("notFound")])
                    } else {
                        if let existing = submissions[id],
                           let statusStr = patchVal["undoStatus"]?.stringValue {
                            submissions[id] = EmailSubmission(
                                id: existing.id,
                                identityId: existing.identityId,
                                emailId: existing.emailId,
                                threadId: existing.threadId,
                                envelope: existing.envelope,
                                sendAt: existing.sendAt,
                                undoStatus: UndoStatus(rawValue: statusStr)
                            )
                        }
                        updated[id] = .null
                    }
                }
            }
            if let destroyArr = call.arguments["destroy"]?.arrayValue {
                for item in destroyArr {
                    if let id = item.stringValue {
                        submissions.removeValue(forKey: id)
                        destroyed.append(.string(id))
                    }
                }
            }
            nextIdCounter += 1
            submissionState = "s\(nextIdCounter)"
            return try makeResponse(call, payload: [
                "accountId": .string(accountId),
                "oldState": .string(oldState),
                "newState": .string(submissionState),
                "created": .object(created),
                "notCreated": .object(notCreated),
                "updated": .object(updated),
                "notUpdated": notUpdated.isEmpty ? .null : .object(notUpdated),
                "destroyed": .array(destroyed),
            ])

        case "Identity/get":
            let ids = call.arguments["ids"]?.arrayValue?.compactMap(\.stringValue)
            return try makeResponse(call, payload: [
                "accountId": .string(accountId),
                "state": .string(identityState),
                "list": try JSONValue.from(ids.map { $0.compactMap { identities[$0] } } ?? Array(identities.values)),
                "notFound": .array((ids ?? []).filter { identities[$0] == nil }.map { .string($0) }),
            ])

        case "Identity/changes":
            let since = call.arguments["sinceState"]?.stringValue ?? identityState
            return try makeResponse(call, payload: [
                "accountId": .string(accountId),
                "oldState": .string(since),
                "newState": .string(identityState),
                "hasMoreChanges": .bool(false),
                "created": .array([]),
                "updated": .array([]),
                "destroyed": .array([]),
            ])

        case "ContactCard/get":
            let ids = call.arguments["ids"]?.arrayValue?.compactMap(\.stringValue)
            return try makeResponse(call, payload: [
                "accountId": .string(accountId),
                "state": .string(contactState),
                "list": try JSONValue.from(ids.map { $0.compactMap { contacts[$0] } } ?? Array(contacts.values)),
                "notFound": .array((ids ?? []).filter { contacts[$0] == nil }.map { .string($0) }),
            ])

        case "ContactCard/changes":
            let since = call.arguments["sinceState"]?.stringValue ?? contactState
            return try makeResponse(call, payload: [
                "accountId": .string(accountId),
                "oldState": .string(since),
                "newState": .string(contactState),
                "hasMoreChanges": .bool(false),
                "created": .array([]),
                "updated": .array([]),
                "destroyed": .array([]),
            ])

        case "SearchSnippet/get":
            let ids = call.arguments["emailIds"]?.arrayValue?.compactMap(\.stringValue) ?? []
            let snippets = ids.compactMap { id -> SearchSnippet? in
                guard let email = emails[id] else { return nil }
                return SearchSnippet(
                    emailId: id,
                    subject: "<mark>\(email.subject ?? "")</mark>",
                    preview: "<mark>\(email.preview ?? "")</mark>"
                )
            }
            return try makeResponse(call, payload: [
                "accountId": .string(accountId),
                "list": try JSONValue.from(snippets),
            ])

        default:
            return InvocationResponse(
                name: "error",
                arguments: ["type": .string("unknownMethod")],
                callId: call.callId
            )
        }
    }

    /// The part of `ids`, all that a `/query` found, that it asks for (RFC 8620 §5.5).
    private func queryPage(_ call: MethodInvocation, of ids: [String], queryState: String) throws -> InvocationResponse {
        let asked = call.arguments["limit"]?.intValue ?? 500
        let limit = min(asked, maxQueryLimit ?? asked)
        var start = call.arguments["position"]?.intValue ?? 0
        if start < 0 { start = max(0, ids.count + start) }
        if let anchor = call.arguments["anchor"]?.stringValue {
            guard let index = ids.firstIndex(of: anchor) else {
                return InvocationResponse(
                    name: "error", arguments: ["type": .string("anchorNotFound")], callId: call.callId
                )
            }
            start = max(0, index + (call.arguments["anchorOffset"]?.intValue ?? 0))
        }
        var payload: [String: JSONValue] = [
            "accountId": .string(accountId),
            "queryState": .string(queryState),
            "canCalculateChanges": .bool(true),
            "position": .int(Int64(start)),
            "ids": .array(ids.dropFirst(start).prefix(limit).map { .string($0) }),
        ]
        if statesQueryTotal, call.arguments["calculateTotal"] == .bool(true) { payload["total"] = .int(Int64(ids.count)) }
        if statesQueryLimit, limit < asked { payload["limit"] = .int(Int64(limit)) }
        return try makeResponse(call, payload: payload)
    }

    private func makeResponse(_ call: MethodInvocation, payload: [String: JSONValue]) throws -> InvocationResponse {
        InvocationResponse(name: call.name, arguments: payload, callId: call.callId)
    }

    private func applyPatch(to email: Email, patches: [String: JSONValue]) -> Email {
        var kws = email.keywords ?? [:]
        var mbs = email.mailboxIds ?? [:]
        for (path, val) in patches {
            let parts = path.split(separator: "/").map(String.init)
            guard parts.count == 2 else { continue }
            if parts[0] == "keywords" {
                if val == .bool(true) { kws[parts[1]] = true } else { kws.removeValue(forKey: parts[1]) }
            } else if parts[0] == "mailboxIds" {
                if val == .bool(true) { mbs[parts[1]] = true } else { mbs.removeValue(forKey: parts[1]) }
            }
        }
        return Email(
            id: email.id,
            blobId: email.blobId,
            threadId: email.threadId,
            mailboxIds: mbs,
            keywords: kws,
            size: email.size,
            receivedAt: email.receivedAt,
            messageId: email.messageId,
            inReplyTo: email.inReplyTo,
            references: email.references,
            from: email.from,
            to: email.to,
            cc: email.cc,
            bcc: email.bcc,
            replyTo: email.replyTo,
            subject: email.subject,
            sentAt: email.sentAt,
            hasAttachment: email.hasAttachment,
            preview: email.preview,
            bodyValues: email.bodyValues,
            textBody: email.textBody,
            htmlBody: email.htmlBody,
            attachments: email.attachments
        )
    }

    private func emailMatchesFilter(_ email: Email, filter: EmailFilter?) -> Bool {
        guard let filter else { return true }
        switch filter {
        case .and(let children):
            return children.allSatisfy { emailMatchesFilter(email, filter: $0) }
        case .or(let children):
            return children.contains { emailMatchesFilter(email, filter: $0) }
        case .not(let children):
            return !children.allSatisfy { emailMatchesFilter(email, filter: $0) }
        case .condition(let cond):
            if let mb = cond.inMailbox, email.mailboxIds?[mb] != true { return false }
            if let otherThan = cond.inMailboxOtherThan {
                let mbs = Set((email.mailboxIds ?? [:]).filter(\.value).keys)
                if !mbs.isDisjoint(with: otherThan) { return false }
            }
            if let after = cond.after, (email.receivedAt ?? .distantPast) < after { return false }
            if let before = cond.before, (email.receivedAt ?? .distantFuture) >= before { return false }
            if let hasAtt = cond.hasAttachment, (email.hasAttachment ?? false) != hasAtt { return false }
            if let kw = cond.hasKeyword, email.keywords?[kw] != true { return false }
            if let nkw = cond.notKeyword, email.keywords?[nkw] == true { return false }
            if let from = cond.from {
                let haystack = (email.from ?? []).map { "\($0.name ?? "") \($0.email)" }.joined(separator: " ")
                if !haystack.localizedCaseInsensitiveContains(from) { return false }
            }
            if let to = cond.to {
                let haystack = (email.to ?? []).map { "\($0.name ?? "") \($0.email)" }.joined(separator: " ")
                if !haystack.localizedCaseInsensitiveContains(to) { return false }
            }
            if let subj = cond.subject, !(email.subject ?? "").localizedCaseInsensitiveContains(subj) { return false }
            if let text = cond.text {
                let haystack = "\(email.subject ?? "") \(email.preview ?? "")"
                if !haystack.localizedCaseInsensitiveContains(text) { return false }
            }
            if let header = cond.header, header.count >= 2, header[0].caseInsensitiveCompare("Message-ID") == .orderedSame {
                let target = SyncRecordMapper.normalizeMessageID(header[1])
                let ids = (email.messageId ?? []).map(SyncRecordMapper.normalizeMessageID)
                if !ids.contains(where: { $0.caseInsensitiveCompare(target) == .orderedSame }) { return false }
            }
            return true
        }
    }
}
