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
}
