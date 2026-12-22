import Foundation
import Testing
@testable import JMAPClient

@Suite("Session Discovery, Batching & Chunking")
struct SessionAndRequestTests {
    @Test("Discovers session via /.well-known/jmap and parses capabilities and limits")
    func discoverSessionParsesCapabilitiesAndLimits() async throws {
        let sessionJSON = """
        {
          "capabilities": {
            "urn:ietf:params:jmap:core": {
              "maxSizeUpload": 52428800,
              "maxConcurrentUpload": 4,
              "maxSizeRequest": 10000000,
              "maxConcurrentRequests": 4,
              "maxCallsInRequest": 16,
              "maxObjectsInGet": 50,
              "maxObjectsInSet": 500,
              "collationAlgorithms": ["i;ascii-casemap"]
            },
            "urn:ietf:params:jmap:mail": {},
            "urn:ietf:params:jmap:submission": {},
            "urn:ietf:params:jmap:contacts": {}
          },
          "accounts": {
            "u123": {
              "name": "david@example.com",
              "isPersonal": true,
              "isReadOnly": false,
              "accountCapabilities": {
                "urn:ietf:params:jmap:mail": {
                  "maxMailboxesPerEmail": 1000,
                  "maxMailboxDepth": 10,
                  "maxSizeMailboxName": 255,
                  "maxSizeAttachmentsPerEmail": 50000000,
                  "emailQuerySortOptions": ["receivedAt", "sentAt"],
                  "mayCreateTopLevelMailbox": true
                },
                "urn:ietf:params:jmap:submission": {
                  "maxDelayedSend": 2592000,
                  "submissionExtensions": {
                    "FUTURERELEASE": ["for", "until"]
                  }
                },
                "urn:ietf:params:jmap:contacts": {}
              }
            }
          },
          "primaryAccounts": {
            "urn:ietf:params:jmap:mail": "u123",
            "urn:ietf:params:jmap:submission": "u123",
            "urn:ietf:params:jmap:contacts": "u123"
          },
          "username": "david@example.com",
          "apiUrl": "https://api.fastmail.com/jmap/api/",
          "downloadUrl": "https://api.fastmail.com/jmap/download/{accountId}/{blobId}/{name}?type={type}",
          "uploadUrl": "https://api.fastmail.com/jmap/upload/{accountId}/",
          "eventSourceUrl": "https://api.fastmail.com/jmap/event/?types={types}&closeafter={closeafter}&ping={ping}",
          "state": "cyrus-99"
        }
        """

        let transport = MockTransport(responses: [.response(MockHTTPResponse(string: sessionJSON))])
        let customURL = URL(string: "https://custom.fastmail.test/session")!
        let client = await TestFixtures.makeClient(transport: transport, sessionURL: customURL, token: "secret-tok")

        let session = try await client.discoverSession()
        #expect(session.username == "david@example.com")
        #expect(session.primaryMailAccountId == "u123")
        #expect(session.primarySubmissionAccountId == "u123")
        #expect(session.primaryContactsAccountId == "u123")
        #expect(session.apiUrl == "https://api.fastmail.com/jmap/api/")
        #expect(session.maxObjectsInGet == 50)
        #expect(session.maxCallsInRequest == 16)
        #expect(session.maxSizeRequest == 10_000_000)
        #expect(session.maxDelayedSend() == 2_592_000)
        #expect(session.futureReleaseParameters() == ["for", "until"])
        #expect(session.supportsFutureRelease())
        #expect(session.supportsContacts())

        // Second call returns cached session without extra HTTP request
        let cached = try await client.discoverSession()
        #expect(cached == session)
        #expect(transport.requests.count == 1)
        #expect(transport.requests[0].url == customURL)
        #expect(transport.requests[0].header("Authorization") == "Bearer secret-tok")
    }

    @Test("Default Fastmail session URL avoids redirect and same-origin redirect preserves Authorization")
    func defaultFastmailURLAndSameOriginRedirectAuth() throws {
        #expect(JMAPClientConfiguration.defaultFastmailSessionURL.absoluteString == "https://api.fastmail.com/jmap/session")

        let delegate = SameOriginAuthRedirectDelegate(
            originURL: URL(string: "https://api.fastmail.com/.well-known/jmap"),
            authorizationHeader: "Bearer tok-123"
        )
        #expect(delegate.isSameOrigin(URL(string: "https://api.fastmail.com/jmap/session")!))
        #expect(delegate.isSameOrigin(URL(string: "https://api.fastmail.com:443/jmap/session")!))
        #expect(!delegate.isSameOrigin(URL(string: "http://api.fastmail.com/jmap/session")!))
        #expect(!delegate.isSameOrigin(URL(string: "https://evil.example/jmap/session")!))

        let err: Error = JMAPError.unauthorized(message: nil)
        #expect(err.localizedDescription.contains("401"))
    }

    @Test("Batched request encodes #resultReference back-references and #creationId client IDs")
    func batchedRequestWithResultReferenceAndCreationId() async throws {
        let transport = MockTransport()
        let responseJSON = """
        {
          "methodResponses": [
            ["Email/query", {
              "accountId": "acc-1",
              "queryState": "q1",
              "canCalculateChanges": true,
              "position": 0,
              "ids": ["e1", "e2"]
            }, "qCall"],
            ["Email/get", {
              "accountId": "acc-1",
              "state": "s1",
              "list": [
                {"id": "e1", "subject": "Hello"},
                {"id": "e2", "subject": "World"}
              ],
              "notFound": []
            }, "gCall"]
          ],
          "createdIds": {"draft1": "M999"},
          "sessionState": "session-s2"
        }
        """
        transport.enqueue(MockHTTPResponse(string: responseJSON))

        let client = await TestFixtures.makeClient(transport: transport, session: TestFixtures.makeSession())

        let response = try await client.executeBatch { builder in
            let qId = try builder.add(
                method: "Email/query",
                arguments: EmailQueryRequest(accountId: "acc-1", limit: 10),
                callId: "qCall"
            )
            builder.addRaw(
                method: "Email/get",
                arguments: [
                    "accountId": "acc-1",
                    "properties": ["id", "subject"],
                ],
                callId: "gCall",
                references: [
                    "ids": ResultReference(resultOf: qId, name: "Email/query", path: "/ids"),
                ]
            )
        }

        let queryResult: QueryResponse = try response.decodeResponse(forCallId: "qCall")
        let getResult: GetResponse<Email> = try response.decodeResponse(forCallId: "gCall")
        #expect(queryResult.ids == ["e1", "e2"])
        #expect(getResult.list.map(\.subject) == ["Hello", "World"])
        #expect(response.createdIds?["draft1"] == "M999")

        // Verify wire format of #ids ResultReference
        let sentBody = try transport.requests[0].jsonBody()
        let calls = sentBody["methodCalls"]?.arrayValue
        #expect(calls?.count == 2)
        let secondCallArgs = calls?[1][1]
        #expect(secondCallArgs?["ids"] == nil)
        #expect(secondCallArgs?["#ids"]?["resultOf"] == .string("qCall"))
        #expect(secondCallArgs?["#ids"]?["name"] == .string("Email/query"))
        #expect(secondCallArgs?["#ids"]?["path"] == .string("/ids"))

        // Verify #creationId helper
        #expect(JMAPCreationId.reference("draft1") == "#draft1")
        #expect(JMAPCreationId.reference("#draft1") == "#draft1")
    }

    @Test("Automatically chunks /get requests by maxObjectsInGet and maxCallsInRequest")
    func automaticChunkingRespectsGetAndCallLimits() async throws {
        // maxObjectsInGet = 2, maxCallsInRequest = 2 -> 5 IDs = 3 Email/get calls -> 2 HTTP POST requests!
        let session = TestFixtures.makeSession(maxObjectsInGet: 2, maxCallsInRequest: 2)

        let transport = MockTransport(handler: { request in
            let body = try request.decodeBody(JMAPRequest.self)
            var responses: [InvocationResponse] = []
            for call in body.methodCalls {
                let ids = call.arguments["ids"]?.arrayValue?.compactMap(\.stringValue) ?? []
                var list: [JSONValue] = []
                var notFound: [JSONValue] = []
                for id in ids {
                    if id == "missing" {
                        notFound.append(.string(id))
                    } else {
                        list.append(["id": .string(id), "subject": .string("Sub \(id)")])
                    }
                }
                responses.append(InvocationResponse(
                    name: "Email/get",
                    arguments: [
                        "accountId": "acc-1",
                        "state": "s-final",
                        "list": .array(list),
                        "notFound": .array(notFound),
                    ],
                    callId: call.callId
                ))
            }
            return .response(try MockHTTPResponse.json(JMAPResponse(methodResponses: responses, sessionState: "ss")))
        })

        let client = await TestFixtures.makeClient(transport: transport, session: session)
        let result = try await client.getEmails(ids: ["e1", "e2", "e3", "missing", "e5"])

        // 5 IDs with maxObjectsInGet=2 => 3 calls ([e1,e2], [e3,missing], [e5]).
        // With maxCallsInRequest=2 => 2 HTTP requests (2 calls, then 1 call).
        #expect(transport.requests.count == 2)
        let req1 = try transport.requests[0].decodeBody(JMAPRequest.self)
        let req2 = try transport.requests[1].decodeBody(JMAPRequest.self)
        #expect(req1.methodCalls.count == 2)
        #expect(req2.methodCalls.count == 1)
        #expect(req1.methodCalls[0].arguments["ids"] == ["e1", "e2"])
        #expect(req1.methodCalls[1].arguments["ids"] == ["e3", "missing"])
        #expect(req2.methodCalls[0].arguments["ids"] == ["e5"])

        #expect(result.list.map(\.id) == ["e1", "e2", "e3", "e5"])
        #expect(result.notFound == ["missing"])
        #expect(result.state == "s-final")
    }

    @Test("Request chunker keeps #resultReference dependency groups atomic and rejects oversized chains")
    func requestChunkerPreservesResultReferenceGroups() throws {
        var builder = JMAPRequestBuilder()
        builder.addRaw(method: "Mailbox/get", arguments: ["accountId": "acc-1"], callId: "m0")
        let q1 = builder.addRaw(method: "Email/query", arguments: ["accountId": "acc-1"], callId: "q1")
        builder.addRaw(
            method: "Email/get",
            arguments: ["accountId": "acc-1"],
            callId: "g1",
            references: ["ids": ResultReference(resultOf: q1, name: "Email/query", path: "/ids")]
        )
        let request = builder.build()

        // With maxCallsInRequest = 2, [m0] goes in request 1 and [q1, g1] stays together in request 2!
        let chunks = try JMAPRequestChunker.chunk(request: request, maxCallsInRequest: 2)
        #expect(chunks.count == 2)
        #expect(chunks[0].methodCalls.map(\.callId) == ["m0"])
        #expect(chunks[1].methodCalls.map(\.callId) == ["q1", "g1"])

        // With maxCallsInRequest = 1, [q1, g1] cannot be split without breaking #resultReference -> throws invalidRequest.
        #expect(throws: JMAPError.self) {
            _ = try JMAPRequestChunker.chunk(request: request, maxCallsInRequest: 1)
        }
    }

    @Test("Rejects requests exceeding session maxSizeRequest with requestTooLarge")
    func rejectsRequestExceedingMaxSizeRequest() async throws {
        let session = TestFixtures.makeSession(maxSizeRequest: 64)
        let transport = MockTransport()
        let client = await TestFixtures.makeClient(transport: transport, session: session)

        do {
            _ = try await client.getEmails(ids: ["email-with-a-very-long-identifier-1", "email-with-a-very-long-identifier-2"])
            Issue.record("Expected requestTooLarge error")
        } catch let error as JMAPError {
            guard case .methodError(let methodError) = error else {
                Issue.record("Unexpected error: \(error)")
                return
            }
            #expect(methodError.type == .requestTooLarge)
            #expect(transport.requests.isEmpty)
        }
    }

    @Test("Multi-chunk /get preserves earliest state when state drifts across chunks and flags inconsistency")
    func multiChunkGetPreservesEarliestStateOnDrift() async throws {
        let session = TestFixtures.makeSession(maxObjectsInGet: 1, maxCallsInRequest: 1)
        let transport = MockTransport(responses: [
            .response(MockHTTPResponse(string: """
            {
              "methodResponses": [
                ["Email/get", {"accountId": "acc-1", "state": "s10", "list": [{"id": "e1"}], "notFound": []}, "c0"]
              ],
              "sessionState": "s1"
            }
            """)),
            .response(MockHTTPResponse(string: """
            {
              "methodResponses": [
                ["Email/get", {"accountId": "acc-1", "state": "s11", "list": [{"id": "e2"}], "notFound": []}, "c1"]
              ],
              "sessionState": "s2"
            }
            """)),
        ])

        let client = await TestFixtures.makeClient(transport: transport, session: session)
        let result = try await client.getEmails(ids: ["e1", "e2"])

        #expect(result.state == "s10")
        #expect(result.isStateConsistent == false)
        // Session state changed from session-s1 -> session-s2 so cache must be invalidated
        #expect(await client.currentSession() == nil)
    }

    @Test("Chunker tracks creation IDs in nested keys/patch paths and groups non-adjacent dependencies via union-find")
    func chunkerNestedCreationIdsAndUnionFind() throws {
        var builder = JMAPRequestBuilder()
        // Call 0 creates #newMbx
        builder.addRaw(
            method: "Mailbox/set",
            arguments: [
                "accountId": "acc-1",
                "create": ["newMbx": ["name": "Projects"]],
            ],
            callId: "c0"
        )
        // 4 independent calls in between
        for i in 1...4 {
            builder.addRaw(method: "Thread/get", arguments: ["accountId": "acc-1", "ids": [.string("t\(i)")]], callId: "t\(i)")
        }
        // Call 5 references #newMbx as a nested patch-path segment and nested dictionary key
        builder.addRaw(
            method: "Email/set",
            arguments: [
                "accountId": "acc-1",
                "update": ["e1": ["mailboxIds/#newMbx": true]],
            ],
            callId: "c5"
        )

        let request = builder.build()
        #expect(request.methodCalls[5].referencedCreationIds.contains("newMbx"))

        // With limit 3, union-find groups {c0, c5} together (size 2) instead of merging all 6 calls and failing!
        let chunks = try JMAPRequestChunker.chunk(request: request, maxCallsInRequest: 3)
        #expect(chunks.count == 2)
        #expect(chunks[0].methodCalls.map(\.callId).contains("c0"))
        #expect(chunks[0].methodCalls.map(\.callId).contains("c5"))
    }

    @Test("A cancelled discoverSession caller stops waiting at once, without cancelling the others' request")
    func cancelledDiscoveryWaiter() async throws {
        let response = try MockHTTPResponse.json(TestFixtures.makeSession())
        let release = DispatchSemaphore(value: 0)
        let transport = MockTransport(handler: { _ in
            _ = release.wait(timeout: .now() + 5)
            return .response(response)
        })
        let client = await TestFixtures.makeClient(transport: transport)

        let cancelled = Task { try await client.discoverSession() }
        let other = Task { try await client.discoverSession() }
        try await Task.sleep(for: .milliseconds(100))

        let took = await ContinuousClock().measure {
            cancelled.cancel()
            await #expect(throws: CancellationError.self) { try await cancelled.value }
        }
        #expect(took < .seconds(1))

        release.signal()
        #expect(try await other.value.state == "s1")
        #expect(await client.currentSession() != nil)
        #expect(transport.requests.count == 1)
    }

    @Test("Concurrent discoverSession calls share a single in-flight HTTP request")
    func concurrentDiscoverSessionDeduplicates() async throws {
        let sessionData = try JMAPCoding.makeEncoder().encode(TestFixtures.makeSession())
        let transport = MockTransport(responses: [
            .response(MockHTTPResponse(body: sessionData)),
        ])
        let client = await TestFixtures.makeClient(transport: transport)

        async let s1 = client.discoverSession()
        async let s2 = client.discoverSession()
        let (r1, r2) = try await (s1, s2)
        #expect(r1 == r2)
        #expect(transport.requests.count == 1)
    }

    @Test("Seeded session executes Email/get immediately without blocking on /jmap/session and refreshes lazily on state drift")
    func seededSessionSkipsInitialDiscoveryAndRefreshesLazily() async throws {
        let baseSession = TestFixtures.makeSession()
        let seeded = JMAPSession(
            capabilities: baseSession.capabilities,
            accounts: baseSession.accounts,
            primaryAccounts: baseSession.primaryAccounts,
            username: "user@example.com",
            apiUrl: "https://api.example.test/jmap/api/",
            downloadUrl: "https://api.example.test/dl/{accountId}/{blobId}/{name}",
            uploadUrl: "https://api.example.test/ul/{accountId}/",
            eventSourceUrl: "https://api.example.test/events",
            state: ""
        )
        let refreshedSession = JMAPSession(
            capabilities: baseSession.capabilities,
            accounts: baseSession.accounts,
            primaryAccounts: baseSession.primaryAccounts,
            username: "user@example.com",
            apiUrl: "https://api.example.test/jmap/api/",
            downloadUrl: "https://api.example.test/dl/{accountId}/{blobId}/{name}",
            uploadUrl: "https://api.example.test/ul/{accountId}/",
            eventSourceUrl: "https://api.example.test/events",
            state: "live-state-42"
        )
        let refreshedSessionData = try JMAPCoding.makeEncoder().encode(refreshedSession)

        let transport = MockTransport(handler: { request in
            if request.url?.path.contains("/session") == true {
                return .response(MockHTTPResponse(body: refreshedSessionData))
            }
            return .response(MockHTTPResponse(string: """
            {
              "methodResponses": [
                ["Email/get", {"accountId": "acc-1", "state": "s1", "list": [{"id": "e1", "subject": "Instant"}], "notFound": []}, "c0"]
              ],
              "sessionState": "live-state-42"
            }
            """))
        })

        let client = JMAPClient(
            sessionURL: URL(string: "https://api.example.test/jmap/session")!,
            bearerToken: "tok-seed",
            urlSession: transport.urlSession,
            initialSession: seeded
        )
        #expect(await client.isUsingSeededSession() == true)

        let emails = try await client.getEmails(ids: ["e1"])
        #expect(emails.list.map(\.subject) == ["Instant"])
        // First request MUST go straight to /jmap/api/ (NOT /jmap/session).
        #expect(transport.requests.first?.url?.absoluteString == "https://api.example.test/jmap/api/")
        // Seeded session stays hot immediately (not cleared to nil) while background refresh runs.
        #expect(await client.currentSession() != nil)

        // Wait briefly for the background /jmap/session refresh triggered by state drift.
        for _ in 0..<50 {
            if await client.isUsingSeededSession() == false {
                break
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(await client.isUsingSeededSession() == false)
        #expect(await client.currentSession()?.state == "live-state-42")
    }

    @Test("Seeded session automatically refreshes /jmap/session and retries once on 401 or 404")
    func seededSessionRecoversFromStaleEndpoint() async throws {
        let baseSession = TestFixtures.makeSession()
        let staleSeed = JMAPSession(
            capabilities: baseSession.capabilities,
            accounts: baseSession.accounts,
            primaryAccounts: baseSession.primaryAccounts,
            username: "user@example.com",
            apiUrl: "https://stale.example.test/jmap/api/",
            downloadUrl: "https://stale.example.test/dl/{accountId}/{blobId}/{name}",
            uploadUrl: "https://stale.example.test/ul/{accountId}/",
            eventSourceUrl: "https://stale.example.test/events",
            state: ""
        )
        let freshSession = JMAPSession(
            capabilities: baseSession.capabilities,
            accounts: baseSession.accounts,
            primaryAccounts: baseSession.primaryAccounts,
            username: "user@example.com",
            apiUrl: "https://fresh.example.test/jmap/api/",
            downloadUrl: "https://fresh.example.test/dl/{accountId}/{blobId}/{name}",
            uploadUrl: "https://fresh.example.test/ul/{accountId}/",
            eventSourceUrl: "https://fresh.example.test/events",
            state: "fresh-state-1"
        )
        let freshSessionData = try JMAPCoding.makeEncoder().encode(freshSession)

        let transport = MockTransport(handler: { request in
            let host = request.url?.host ?? ""
            if host == "stale.example.test" {
                return .response(MockHTTPResponse(statusCode: 404, string: "Not Found"))
            }
            if request.url?.path.contains("/session") == true {
                return .response(MockHTTPResponse(body: freshSessionData))
            }
            if host == "fresh.example.test" {
                return .response(MockHTTPResponse(string: """
                {
                  "methodResponses": [
                    ["Email/get", {"accountId": "acc-1", "state": "s2", "list": [{"id": "e9", "subject": "Recovered"}], "notFound": []}, "c0"]
                  ],
                  "sessionState": "fresh-state-1"
                }
                """))
            }
            return .response(MockHTTPResponse(statusCode: 500, string: "Unexpected"))
        })

        let client = JMAPClient(
            sessionURL: URL(string: "https://api.example.test/jmap/session")!,
            bearerToken: "tok-recover",
            urlSession: transport.urlSession
        )
        await client.seedSession(staleSeed)

        let result = try await client.getEmails(ids: ["e9"])
        #expect(result.list.map(\.subject) == ["Recovered"])
        #expect(transport.requests.map { $0.url?.absoluteString } == [
            "https://stale.example.test/jmap/api/",
            "https://api.example.test/jmap/session",
            "https://fresh.example.test/jmap/api/",
        ])
        #expect(await client.isUsingSeededSession() == false)
        #expect(await client.currentSession()?.apiUrl == "https://fresh.example.test/jmap/api/")
    }

    @Test("Concurrent forced session refreshes coalesce into a single /jmap/session request and invoke refresh callback")
    func concurrentForcedRefreshesCoalesceAndInvokeCallback() async throws {
        let baseSession = TestFixtures.makeSession()
        let refreshedSession = JMAPSession(
            capabilities: baseSession.capabilities,
            accounts: baseSession.accounts,
            primaryAccounts: baseSession.primaryAccounts,
            username: "user@example.com",
            apiUrl: "https://fresh.example.test/jmap/api/",
            downloadUrl: "https://fresh.example.test/dl/{accountId}/{blobId}/{name}",
            uploadUrl: "https://fresh.example.test/ul/{accountId}/",
            eventSourceUrl: "https://fresh.example.test/events",
            state: "coalesced-state"
        )
        let refreshedData = try JMAPCoding.makeEncoder().encode(refreshedSession)

        let transport = MockTransport(handler: { request in
            if request.url?.path.contains("/session") == true {
                return .response(MockHTTPResponse(body: refreshedData))
            }
            return .response(MockHTTPResponse(statusCode: 404, string: "Not Found"))
        })

        let callbackActor = CallbackRecorder()
        let client = JMAPClient(
            sessionURL: URL(string: "https://api.example.test/jmap/session")!,
            bearerToken: "tok-coalesce",
            urlSession: transport.urlSession,
            initialSession: baseSession,
            onSessionRefreshed: { session in
                Task { await callbackActor.record(session.state) }
            }
        )

        async let r1 = client.discoverSession(forceRefresh: true)
        async let r2 = client.discoverSession(forceRefresh: true)
        async let r3 = client.discoverSession(forceRefresh: true)
        let (s1, s2, s3) = try await (r1, r2, r3)

        #expect(s1.state == "coalesced-state")
        #expect(s2.state == "coalesced-state")
        #expect(s3.state == "coalesced-state")
        #expect(transport.requests.count == 1)

        for _ in 0..<30 {
            if await callbackActor.states.contains("coalesced-state") { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(await callbackActor.states.contains("coalesced-state"))
    }
}

private actor CallbackRecorder {
    var states: [String] = []
    func record(_ state: String) {
        states.append(state)
    }
}
