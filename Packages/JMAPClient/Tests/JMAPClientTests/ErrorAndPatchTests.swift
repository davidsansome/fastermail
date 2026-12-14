import Foundation
import Testing
@testable import JMAPClient

@Suite("Error Decoding & JSON Pointer Patch Paths")
struct ErrorAndPatchTests {
    @Test("Decodes typed JMAP method errors (cannotCalculateChanges, stateMismatch, requestTooLarge)")
    func decodesMethodErrors() async throws {
        for (rawType, expected) in [
            ("cannotCalculateChanges", JMAPMethodErrorType.cannotCalculateChanges),
            ("stateMismatch", JMAPMethodErrorType.stateMismatch),
            ("requestTooLarge", JMAPMethodErrorType.requestTooLarge),
        ] {
            let transport = MockTransport(responses: [
                .response(MockHTTPResponse(string: """
                {
                  "methodResponses": [
                    ["error", {"type": "\(rawType)", "description": "Server detail for \(rawType)"}, "c0"]
                  ],
                  "sessionState": "s1"
                }
                """)),
            ])
            let client = await TestFixtures.makeClient(transport: transport, session: TestFixtures.makeSession())

            do {
                _ = try await client.getEmailChanges(sinceState: "stale")
                Issue.record("Expected JMAPError.methodError(\(rawType))")
            } catch let error as JMAPError {
                guard case .methodError(let methodError) = error else {
                    Issue.record("Expected methodError, got \(error)")
                    return
                }
                #expect(methodError.type == expected)
                #expect(methodError.description == "Server detail for \(rawType)")
            }
        }
    }

    @Test("Decodes typed JMAP SetErrors (mailboxHasEmail, mailboxHasChild, forbiddenFrom, cannotUnsend)")
    func decodesSetErrors() async throws {
        let mailboxErrJSON = """
        {
          "methodResponses": [
            ["Mailbox/set", {
              "accountId": "acc-1",
              "oldState": "m1",
              "newState": "m1",
              "notDestroyed": {
                "mb-1": {"type": "mailboxHasEmail", "description": "Not empty"},
                "mb-2": {"type": "mailboxHasChild", "description": "Has submailboxes"}
              }
            }, "c0"]
          ],
          "sessionState": "s1"
        }
        """

        let submissionErrJSON = """
        {
          "methodResponses": [
            ["EmailSubmission/set", {
              "accountId": "acc-1",
              "oldState": "sub1",
              "newState": "sub1",
              "notCreated": {
                "s-new": {"type": "forbiddenFrom", "description": "Unverified sender"}
              },
              "notUpdated": {
                "sub-99": {"type": "cannotUnsend", "description": "Hold window elapsed"}
              }
            }, "c0"]
          ],
          "sessionState": "s1"
        }
        """

        let transport = MockTransport(responses: [
            .response(MockHTTPResponse(string: mailboxErrJSON)),
            .response(MockHTTPResponse(string: submissionErrJSON)),
        ])
        let client = await TestFixtures.makeClient(transport: transport, session: TestFixtures.makeSession())

        let mbSet = try await client.setMailboxes(destroy: ["mb-1", "mb-2"])
        #expect(mbSet.notDestroyed?["mb-1"]?.type == .mailboxHasEmail)
        #expect(mbSet.notDestroyed?["mb-2"]?.type == .mailboxHasChild)
        #expect(mbSet.hasErrors)

        let subSet = try await client.setEmailSubmissions(
            create: ["s-new": EmailSubmissionCreate(identityId: "id1", emailId: "e1")],
            update: ["sub-99": .cancelEmailSubmission()]
        )
        #expect(subSet.notCreated?["s-new"]?.type == .forbiddenFrom)
        #expect(subSet.notUpdated?["sub-99"]?.type == .cannotUnsend)

        do {
            try subSet.throwIfAnyErrors()
            Issue.record("Expected throwIfAnyErrors() to throw")
        } catch let error as JMAPError {
            guard case .setErrors(let notCreated, let notUpdated, _) = error else {
                Issue.record("Unexpected error: \(error)")
                return
            }
            #expect(notCreated["s-new"]?.type == .forbiddenFrom)
            #expect(notUpdated["sub-99"]?.type == .cannotUnsend)
        }
    }

    @Test("Handles HTTP 401 Unauthorized and HTTP 429 Too Many Requests with Retry-After")
    func handlesHTTP401And429WithRetryAfter() async throws {
        let futureDate = Date().addingTimeInterval(45)
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
        let httpDate = formatter.string(from: futureDate)

        let transport = MockTransport(responses: [
            .response(MockHTTPResponse(statusCode: 401, string: "Invalid token")),
            .response(MockHTTPResponse(statusCode: 429, headers: ["Retry-After": "12"], string: "Slow down")),
            .response(MockHTTPResponse(statusCode: 429, headers: ["Retry-After": httpDate], string: "Slow down")),
        ])
        let client = await TestFixtures.makeClient(transport: transport, session: TestFixtures.makeSession())

        // 401
        do {
            _ = try await client.getMailboxes()
            Issue.record("Expected unauthorized")
        } catch let error as JMAPError {
            #expect(error == .unauthorized(message: "Invalid token"))
        }

        // 429 with integer seconds
        do {
            _ = try await client.getMailboxes()
            Issue.record("Expected rateLimited")
        } catch let error as JMAPError {
            #expect(error == .rateLimited(retryAfter: 12))
        }

        // 429 with HTTP-date
        do {
            _ = try await client.getMailboxes()
            Issue.record("Expected rateLimited with HTTP-date")
        } catch let error as JMAPError {
            guard case .rateLimited(let retryAfter) = error, let seconds = retryAfter else {
                Issue.record("Expected rateLimited with non-nil retryAfter, got \(error)")
                return
            }
            #expect(seconds > 35 && seconds <= 50)
        }
    }

    @Test("Builds RFC 6901 JSON Pointer patch paths with proper ~ and / escaping")
    func buildsPatchPathsWithEscaping() throws {
        var patch = PatchObject()
        patch.setKeyword(EmailKeyword.seen, present: true)
        patch.setKeyword("$flagged", present: false)
        patch.setMailbox("mb-inbox", included: false)
        patch.setMailbox("mb-archive/2026~q1", included: true)

        #expect(patch["keywords/$seen"] == .bool(true))
        #expect(patch["keywords/$flagged"] == .null)
        #expect(patch["mailboxIds/mb-inbox"] == .null)
        #expect(patch["mailboxIds/mb-archive~12026~0q1"] == .bool(true))

        // Verify JSON encoding keeps explicit null for deletions
        let encoded = try JMAPCoding.makeEncoder().encode(patch)
        let decoded = try JMAPCoding.makeDecoder().decode([String: JSONValue].self, from: encoded)
        #expect(decoded["keywords/$seen"] == .bool(true))
        #expect(decoded["keywords/$flagged"] == .null)
        #expect(decoded["mailboxIds/mb-archive~12026~0q1"] == .bool(true))
    }
}
