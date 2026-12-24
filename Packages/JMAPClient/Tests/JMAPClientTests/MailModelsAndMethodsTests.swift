import Foundation
import Testing
@testable import JMAPClient

@Suite("RFC 8621 & RFC 9610 Models and Methods")
struct MailModelsAndMethodsTests {
    @Test("Mailbox get, query, changes, and set with patch paths")
    func mailboxLifecycle() async throws {
        let transport = MockTransport(responses: [
            .response(MockHTTPResponse(string: """
            {
              "methodResponses": [
                ["Mailbox/get", {
                  "accountId": "acc-1",
                  "state": "m1",
                  "list": [
                    {
                      "id": "mb-inbox",
                      "name": "Inbox",
                      "role": "inbox",
                      "sortOrder": 10,
                      "totalEmails": 42,
                      "unreadEmails": 3,
                      "totalThreads": 30,
                      "unreadThreads": 2,
                      "isSubscribed": true
                    }
                  ],
                  "notFound": []
                }, "c0"]
              ],
              "sessionState": "s1"
            }
            """)),
            .response(MockHTTPResponse(string: """
            {
              "methodResponses": [
                ["Mailbox/set", {
                  "accountId": "acc-1",
                  "oldState": "m1",
                  "newState": "m2",
                  "updated": {"mb-inbox": null}
                }, "c0"]
              ],
              "sessionState": "s1"
            }
            """)),
        ])

        let client = await TestFixtures.makeClient(transport: transport, session: TestFixtures.makeSession())
        let got = try await client.getMailboxes()
        #expect(got.list.count == 1)
        #expect(got.list[0].role == .inbox)
        #expect(got.list[0].unreadThreads == 2)

        let updated = try await client.setMailboxes(
            ifInState: "m1",
            update: ["mb-inbox": .mailboxUpdate(name: "Primary Inbox", sortOrder: 1)]
        )
        #expect(updated.newState == "m2")

        let setBody = try transport.requests[1].jsonBody()
        let args = setBody["methodCalls"]?[0]?[1]
        #expect(args?["update"]?["mb-inbox"]?["name"] == .string("Primary Inbox"))
        #expect(args?["update"]?["mb-inbox"]?["sortOrder"] == .int(1))
    }

    @Test("Thread get and changes")
    func threadMethods() async throws {
        let transport = MockTransport(responses: [
            .response(MockHTTPResponse(string: """
            {
              "methodResponses": [
                ["Thread/get", {
                  "accountId": "acc-1",
                  "state": "t1",
                  "list": [{"id": "th-1", "emailIds": ["e1", "e2"]}],
                  "notFound": []
                }, "c0"]
              ],
              "sessionState": "s1"
            }
            """)),
            .response(MockHTTPResponse(string: """
            {
              "methodResponses": [
                ["Thread/changes", {
                  "accountId": "acc-1",
                  "oldState": "t1",
                  "newState": "t2",
                  "hasMoreChanges": false,
                  "created": ["th-2"],
                  "updated": ["th-1"],
                  "destroyed": []
                }, "c0"]
              ],
              "sessionState": "s1"
            }
            """)),
        ])

        let client = await TestFixtures.makeClient(transport: transport, session: TestFixtures.makeSession())
        let threads = try await client.getThreads(ids: ["th-1"])
        #expect(threads.list == [JMAPThread(id: "th-1", emailIds: ["e1", "e2"])])

        let changes = try await client.getThreadChanges(sinceState: "t1")
        #expect(changes.created == ["th-2"])
        #expect(changes.updated == ["th-1"])
    }

    @Test("Email get parses security/unsubscribe headers, body options, queryChanges, set patches, and Email/parse")
    func emailMethodsAndParsedHeaders() async throws {
        let emailGetJSON = """
        {
          "methodResponses": [
            ["Email/get", {
              "accountId": "acc-1",
              "state": "e10",
              "list": [
                {
                  "id": "e1",
                  "blobId": "b1",
                  "threadId": "th-1",
                  "mailboxIds": {"mb-inbox": true},
                  "keywords": {"$seen": true},
                  "subject": "Newsletter",
                  "receivedAt": "2026-12-14T10:00:00Z",
                  "bodyValues": {
                    "p1": {"value": "<p>Hello</p>", "isEncodingProblem": false, "isTruncated": false}
                  },
                  "header:List-Unsubscribe:asURLs": ["https://news.example.com/unsub?id=42", "mailto:unsub@news.example.com"],
                  "header:List-Unsubscribe-Post": " List-Unsubscribe=One-Click",
                  "header:Authentication-Results:all": [
                    " mx.messagingengine.com; dkim=pass header.d=news.example.com",
                    " forged.attacker.example; dkim=pass header.d=spoofed.com"
                  ],
                  "header:Authentication-Results": " forged.attacker.example; dkim=pass header.d=spoofed.com",
                  "header:DKIM-Signature:all": [
                    " v=1; a=rsa-sha256; d=news.example.com; h=from:subject:list-unsubscribe:list-unsubscribe-post; b=abc",
                    " v=1; a=rsa-sha256; d=second.example.com; h=from; b=def"
                  ]
                }
              ],
              "notFound": []
            }, "c0"]
          ],
          "sessionState": "s1"
        }
        """

        let queryChangesJSON = """
        {
          "methodResponses": [
            ["Email/queryChanges", {
              "accountId": "acc-1",
              "oldQueryState": "q1",
              "newQueryState": "q2",
              "total": 10,
              "removed": ["e0"],
              "added": [{"id": "e1", "index": 0}]
            }, "c0"]
          ],
          "sessionState": "s1"
        }
        """

        let parseJSON = """
        {
          "methodResponses": [
            ["Email/parse", {
              "accountId": "acc-1",
              "parsed": {
                "blob-eml": {
                  "blobId": "blob-eml",
                  "subject": "Attached EML",
                  "from": [{"name": "Bob", "email": "bob@example.com"}]
                }
              },
              "notParsable": [],
              "notFound": []
            }, "c0"]
          ],
          "sessionState": "s1"
        }
        """

        let transport = MockTransport(responses: [
            .response(MockHTTPResponse(string: emailGetJSON)),
            .response(MockHTTPResponse(string: queryChangesJSON)),
            .response(MockHTTPResponse(string: parseJSON)),
        ])

        let client = await TestFixtures.makeClient(transport: transport, session: TestFixtures.makeSession())

        let getResp = try await client.getEmails(
            ids: ["e1"],
            properties: [
                EmailProperty.id,
                EmailProperty.subject,
                EmailProperty.bodyValues,
                EmailProperty.headerListUnsubscribeAsURLs,
                EmailProperty.headerListUnsubscribePost,
                EmailProperty.headerAuthenticationResultsAll,
                EmailProperty.headerDKIMSignatureAll,
            ],
            fetchAllBodyValues: true,
            maxBodyValueBytes: 131_072
        )

        let sentGetArgs = try transport.requests[0].jsonBody()["methodCalls"]?[0]?[1]
        #expect(sentGetArgs?["fetchAllBodyValues"] == .bool(true))
        #expect(sentGetArgs?["maxBodyValueBytes"] == .int(131_072))

        let email = try #require(getResp.list.first)
        #expect(email.isSeen)
        #expect(email.listUnsubscribeURLs == ["https://news.example.com/unsub?id=42", "mailto:unsub@news.example.com"])
        #expect(email.listUnsubscribePost?.trimmingCharacters(in: .whitespaces) == "List-Unsubscribe=One-Click")
        // Must select the FIRST (top-most trusted MX) header from :all, NOT the forged bottom-most single header!
        #expect(email.authenticationResults?.contains("mx.messagingengine.com") == true)
        #expect(email.authenticationResultsAll?.count == 2)
        #expect(email.dkimSignature?.contains("list-unsubscribe-post") == true)
        #expect(email.dkimSignatures?.count == 2)
        #expect(email.bodyValues?["p1"]?.value == "<p>Hello</p>")

        // Verify Codable round-trip preserves :all arrays
        let roundTripped = try JMAPCoding.makeDecoder().decode(Email.self, from: try JMAPCoding.makeEncoder().encode(email))
        #expect(roundTripped.authenticationResultsAll == email.authenticationResultsAll)
        #expect(roundTripped.dkimSignatures == email.dkimSignatures)

        let qChanges = try await client.queryEmailChanges(
            filter: .condition(EmailFilterCondition(inMailbox: "mb-inbox")),
            sort: [Comparator(property: "receivedAt", isAscending: false)],
            sinceQueryState: "q1",
            collapseThreads: true
        )
        #expect(qChanges.removed == ["e0"])
        #expect(qChanges.added == [AddedItem(id: "e1", index: 0)])

        let parsed = try await client.parseEmails(blobIds: ["blob-eml"], fetchAllBodyValues: true)
        #expect(parsed.parsed?["blob-eml"]?.subject == "Attached EML")
        #expect(parsed.parsed?["blob-eml"]?.from?.first?.email == "bob@example.com")
    }

    @Test("EmailSubmission encodes FUTURERELEASE HOLDFOR/HOLDUNTIL Envelope with both mailFrom and rcptTo, and cancels via undoStatus")
    func emailSubmissionFutureReleaseAndCancel() async throws {
        let createResp = """
        {
          "methodResponses": [
            ["EmailSubmission/set", {
              "accountId": "acc-1",
              "oldState": "sub1",
              "newState": "sub2",
              "created": {
                "sub-holdfor": {"id": "ES-1", "undoStatus": "pending"},
                "sub-holduntil": {"id": "ES-2", "undoStatus": "pending"}
              }
            }, "c0"]
          ],
          "sessionState": "s1"
        }
        """
        let cancelResp = """
        {
          "methodResponses": [
            ["EmailSubmission/set", {
              "accountId": "acc-1",
              "oldState": "sub2",
              "newState": "sub3",
              "updated": {"ES-1": null}
            }, "c0"]
          ],
          "sessionState": "s1"
        }
        """

        let transport = MockTransport(responses: [
            .response(MockHTTPResponse(string: createResp)),
            .response(MockHTTPResponse(string: cancelResp)),
        ])
        let client = await TestFixtures.makeClient(transport: transport, session: TestFixtures.makeSession())

        let holdForEnv = try Envelope.holdFor(
            seconds: 15,
            mailFrom: "alice@fastermail.test",
            rcptTo: ["bob@example.com", "carol@example.com"]
        )
        let scheduledDate = try #require(JMAPCoding.parseRFC3339Date("2026-12-20T09:00:00Z"))
        let holdUntilEnv = try Envelope.holdUntil(
            date: scheduledDate,
            mailFrom: "alice@fastermail.test",
            rcptTo: ["bob@example.com"]
        )

        var sentPatch = PatchObject()
        sentPatch.setKeyword(EmailKeyword.draft, present: false)
        sentPatch.replaceMailboxes(["mb-sent"])

        let setResult = try await client.setEmailSubmissions(
            create: [
                "sub-holdfor": EmailSubmissionCreate(identityId: "id-1", emailId: "e-draft-1", envelope: holdForEnv),
                "sub-holduntil": EmailSubmissionCreate(identityId: "id-1", emailId: "e-draft-2", envelope: holdUntilEnv),
            ],
            onSuccessUpdateEmail: [
                "#sub-holdfor": sentPatch,
            ],
            onSuccessDestroyEmail: ["#sub-holduntil"]
        )

        #expect(setResult.created?["sub-holdfor"]?.undoStatus == .pending)

        // Inspect wire JSON: verify BOTH mailFrom (with HOLDFOR / HOLDUNTIL) AND rcptTo are present!
        let wire = try transport.requests[0].jsonBody()
        let args = wire["methodCalls"]?[0]?[1]
        let createdHoldFor = args?["create"]?["sub-holdfor"]
        #expect(createdHoldFor?["envelope"]?["mailFrom"]?["email"] == .string("alice@fastermail.test"))
        #expect(createdHoldFor?["envelope"]?["mailFrom"]?["parameters"]?["HOLDFOR"] == .string("15"))
        #expect(createdHoldFor?["envelope"]?["rcptTo"]?.arrayValue?.count == 2)
        #expect(createdHoldFor?["envelope"]?["rcptTo"]?[0]?["email"] == .string("bob@example.com"))

        let createdHoldUntil = args?["create"]?["sub-holduntil"]
        #expect(createdHoldUntil?["envelope"]?["mailFrom"]?["parameters"]?["HOLDUNTIL"] == .string("2026-12-20T09:00:00Z"))
        #expect(createdHoldUntil?["envelope"]?["rcptTo"]?[0]?["email"] == .string("bob@example.com"))
        #expect(args?["onSuccessUpdateEmail"]?["#sub-holdfor"]?["keywords/$draft"] == .null)
        #expect(args?["onSuccessDestroyEmail"] == ["#sub-holduntil"])

        // Cancel pending submission -> undoStatus: "canceled"
        _ = try await client.cancelEmailSubmission(id: "ES-1")
        let cancelWire = try transport.requests[1].jsonBody()
        #expect(cancelWire["methodCalls"]?[0]?[1]?["update"]?["ES-1"]?["undoStatus"] == .string("canceled"))

        // Validation: explicit Envelope with empty rcptTo must be rejected client-side
        await #expect(throws: JMAPError.self) {
            _ = try await client.setEmailSubmissions(
                create: [
                    "bad": EmailSubmissionCreate(
                        identityId: "id-1",
                        emailId: "e-1",
                        envelope: Envelope(mailFrom: .mailFrom("alice@fastermail.test", holdForSeconds: 10), rcptTo: [])
                    ),
                ]
            )
        }
    }

    @Test("Identity wildcard *@domain matching prefers exact match over wildcard")
    func identityWildcardMatching() {
        let exact = Identity(id: "id-exact", name: "Alice", email: "alice@custom.dev")
        let wildcard = Identity(id: "id-wild", name: "Catch-All", email: "*@custom.dev")
        let other = Identity(id: "id-other", name: "Other", email: "alice@other.org")
        let identities = [wildcard, exact, other]

        #expect(wildcard.isWildcard)
        #expect(wildcard.wildcardDomain == "custom.dev")
        #expect(!exact.isWildcard)

        // Exact match takes precedence over wildcard
        #expect(identities.bestMatch(for: "ALICE@Custom.DEV")?.id == "id-exact")
        // Arbitrary local part matches wildcard
        #expect(identities.bestMatch(for: "shopping+2026@custom.dev")?.id == "id-wild")
        // Subdomain does NOT match parent wildcard
        #expect(identities.bestMatch(for: "alice@sub.custom.dev") == nil)
        // Invalid addresses do not match
        #expect(!wildcard.matches(emailAddress: "@custom.dev"))
        #expect(!wildcard.matches(emailAddress: "not-an-email"))
    }

    @Test("SearchSnippet/get decodes highlighted subject and preview")
    func searchSnippetGet() async throws {
        let transport = MockTransport(responses: [
            .response(MockHTTPResponse(string: """
            {
              "methodResponses": [
                ["SearchSnippet/get", {
                  "accountId": "acc-1",
                  "list": [
                    {"emailId": "e1", "subject": "Quarterly <mark>Invoice</mark>", "preview": "Attached is the <mark>invoice</mark>"}
                  ],
                  "notFound": []
                }, "c0"]
              ],
              "sessionState": "s1"
            }
            """)),
        ])
        let client = await TestFixtures.makeClient(transport: transport, session: TestFixtures.makeSession())
        let resp = try await client.getSearchSnippets(
            filter: .condition(EmailFilterCondition(text: "invoice")),
            emailIds: ["e1"]
        )
        #expect(resp.list.count == 1)
        #expect(resp.list[0].subject == "Quarterly <mark>Invoice</mark>")
    }

    @Test("ContactCard get/changes work when supported and gracefully fall back when contacts capability is absent")
    func contactCardSupportedAndGracefulFallback() async throws {
        // Case 1: Contacts capability absent -> graceful .unsupported without hitting network
        let noContactsSession = TestFixtures.makeSession(includeContacts: false)
        let transport1 = MockTransport()
        let client1 = await TestFixtures.makeClient(transport: transport1, session: noContactsSession)

        #expect(try await client1.supportsContacts() == false)
        let cards1 = try await client1.getContactCards()
        #expect(cards1 == .unsupported)
        let changes1 = try await client1.getContactCardChanges(sinceState: "c0")
        #expect(changes1 == .unsupported)
        #expect(transport1.requests.isEmpty)

        // Case 2: Contacts capability advertised -> fetches RFC 9610 ContactCard
        let transport2 = MockTransport(responses: [
            .response(MockHTTPResponse(string: """
            {
              "methodResponses": [
                ["ContactCard/get", {
                  "accountId": "acc-1",
                  "state": "cc-1",
                  "list": [
                    {
                      "id": "card-1",
                      "uid": "uid-1",
                      "kind": "individual",
                      "name": {
                        "full": "Jane Doe",
                        "components": [
                          {"kind": "given", "value": "Jane"},
                          {"kind": "surname", "value": "Doe"}
                        ]
                      },
                      "emails": {
                        "e1": {"address": "jane@work.test", "pref": 1},
                        "e2": {"address": "jane@home.test", "pref": 2}
                      }
                    }
                  ],
                  "notFound": []
                }, "c0"]
              ],
              "sessionState": "s1"
            }
            """)),
        ])
        let client2 = await TestFixtures.makeClient(transport: transport2, session: TestFixtures.makeSession(includeContacts: true))
        let cards2 = try await client2.getContactCards()
        guard case .available(let resp) = cards2 else {
            Issue.record("Expected .available ContactCard response")
            return
        }
        #expect(resp.list.count == 1)
        #expect(resp.list[0].displayName == "Jane Doe")
        #expect(resp.list[0].sortedEmails.map(\.address) == ["jane@work.test", "jane@home.test"])
    }

    @Test("PushSubscription get and set omit accountId and encode RFC 8291 keys, types, expires, verificationCode")
    func pushSubscriptionMethods() async throws {
        let transport = MockTransport(responses: [
            .response(MockHTTPResponse(string: """
            {
              "methodResponses": [
                ["PushSubscription/set", {
                  "created": {
                    "ps-1": {
                      "id": "sub-abc",
                      "expires": "2027-01-14T00:00:00Z"
                    }
                  }
                }, "c0"]
              ],
              "sessionState": "s1"
            }
            """)),
            .response(MockHTTPResponse(string: """
            {
              "methodResponses": [
                ["PushSubscription/set", {
                  "updated": {"sub-abc": {"expires": "2027-02-01T00:00:00Z"}}
                }, "c0"]
              ],
              "sessionState": "s1"
            }
            """)),
        ])

        let client = await TestFixtures.makeClient(transport: transport, session: TestFixtures.makeSession())
        let expires = try #require(JMAPCoding.parseRFC3339Date("2027-01-14T00:00:00Z"))

        let createResp = try await client.setPushSubscriptions(
            create: [
                "ps-1": PushSubscriptionCreate(
                    deviceClientId: "ios-device-1",
                    url: "https://push.fastermail.test/push/alert/ch123",
                    keys: PushKeys(p256dh: "BNcRdreALRFXTkOOUHK1EtK2wtaz5Ry4YfYCA_0QTpQ", auth: "tBHItJI5svbpez7KI4CCXg"),
                    expires: expires,
                    types: ["EmailDelivery"]
                ),
            ]
        )
        #expect(createResp.created?["ps-1"]?.id == "sub-abc")

        let createWire = try transport.requests[0].jsonBody()
        let createArgs = createWire["methodCalls"]?[0]?[1]
        #expect(createArgs?["accountId"] == nil)
        #expect(createArgs?["create"]?["ps-1"]?["keys"]?["p256dh"] == .string("BNcRdreALRFXTkOOUHK1EtK2wtaz5Ry4YfYCA_0QTpQ"))
        #expect(createArgs?["create"]?["ps-1"]?["keys"]?["auth"] == .string("tBHItJI5svbpez7KI4CCXg"))
        #expect(createArgs?["create"]?["ps-1"]?["types"] == ["EmailDelivery"])

        let updateResp = try await client.setPushSubscriptions(
            update: ["sub-abc": .pushSubscriptionUpdate(verificationCode: "verify-xyz")]
        )
        #expect(updateResp.updatedProperties(for: "sub-abc")?["expires"] == .string("2027-02-01T00:00:00Z"))
        let verifyWire = try transport.requests[1].jsonBody()
        #expect(verifyWire["methodCalls"]?[0]?[1]?["update"]?["sub-abc"]?["verificationCode"] == .string("verify-xyz"))
    }

    @Test("Parses RFC 3339 timestamps with UTC Z, fractional seconds, and numeric timezone offsets")
    func rfc3339TimezoneOffsetsAndForwardCompatEnums() throws {
        #expect(JMAPCoding.parseRFC3339Date("2026-12-14T10:00:00Z") != nil)
        #expect(JMAPCoding.parseRFC3339Date("2026-12-14T10:00:00.123Z") != nil)
        #expect(JMAPCoding.parseRFC3339Date("2026-12-14T12:00:00+02:00") != nil)
        #expect(JMAPCoding.parseRFC3339Date("2026-12-14T05:00:00-05:00") != nil)
        #expect(JMAPCoding.parseRFC3339Date("2026-12-14T05:00:00-0500") != nil)
        #expect(JMAPCoding.parseRFC3339Date("2026-12-14T12:00:00+02:00") == JMAPCoding.parseRFC3339Date("2026-12-14T10:00:00Z"))

        let futureUndo = try JMAPCoding.makeDecoder().decode(UndoStatus.self, from: Data("\"deferred\"".utf8))
        #expect(futureUndo == .unknown("deferred"))
    }

    @Test("EmailCreate encodes sentAt with local timezone offset while receivedAt remains UTC")
    func emailCreateEncodesLocalSentAtAndUTCReceivedAt() throws {
        let fixedDate = try #require(JMAPCoding.parseRFC3339Date("2026-12-17T06:33:40Z"))
        let sydneyTZ = try #require(TimeZone(secondsFromGMT: 11 * 3600))
        let nycTZ = try #require(TimeZone(secondsFromGMT: -5 * 3600))

        #expect(JMAPCoding.formatLocalDate(fixedDate, timeZone: sydneyTZ) == "2026-12-17T17:33:40+11:00")
        #expect(JMAPCoding.formatLocalDate(fixedDate, timeZone: nycTZ) == "2026-12-17T01:33:40-05:00")

        let emailCreate = EmailCreate(
            mailboxIds: ["mb-drafts": true],
            receivedAt: fixedDate,
            subject: "Local timezone test",
            sentAt: fixedDate
        )
        let data = try JMAPCoding.makeEncoder().encode(emailCreate)
        let json = try JMAPCoding.makeDecoder().decode(JSONValue.self, from: data)

        #expect(json["receivedAt"] == .string("2026-12-17T06:33:40Z"))
        #expect(json["sentAt"] == .string(JMAPCoding.formatLocalDate(fixedDate, timeZone: .current)))
        let decoded = try JMAPCoding.makeDecoder().decode(EmailCreate.self, from: data)
        #expect(decoded.sentAt == fixedDate)
        #expect(decoded.receivedAt == fixedDate)

        // Also verify default JSONEncoder/JSONDecoder (used by StorageJSON for outbox payloads) round-trips cleanly.
        let defaultData = try JSONEncoder().encode(emailCreate)
        let defaultDecoded = try JSONDecoder().decode(EmailCreate.self, from: defaultData)
        #expect(defaultDecoded.sentAt == fixedDate)
        #expect(defaultDecoded.receivedAt == fixedDate)
    }

    @Test("Addresses go out with an ASCII domain", arguments: [
        ("me@münchen.de", "me@xn--mnchen-3ya.de"), ("me@MU\u{308}NCHEN.de", "me@xn--mnchen-3ya.de"),
        ("Me@Example.org", "Me@Example.org"), ("mü@example.org", "mü@example.org"),
        ("me@ü b.de", "me@ü b.de"), ("ü", "ü"), ("", ""),
    ])
    func asciiAddress(raw: String, sent: String) {
        #expect(EnvelopeAddress(email: raw).email == sent)
        #expect(MailAddress.key(" \(raw) ") == sent.lowercased())
    }
}
