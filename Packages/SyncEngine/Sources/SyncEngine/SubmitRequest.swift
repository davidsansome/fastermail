import Foundation
import JMAPClient

/// The request that sends an email, and what the server's answer to it says. Every send is made with this,
/// directly by `ComposeSubmissionManager.send` or by the outbox. Both also record what came of it alike
/// (`MutationOutbox.recordAcceptedSend`). They differ on purpose in how long the server is to hold the email
/// (the outbox asks for what is left of the user's delay), and in what they do about a refusal: whoever made
/// the direct send tells the user at once, while the outbox puts a copy in Drafts and leaves it to the banner.
struct SubmitRequest: Sendable {
    /// How the server is to hold the email before it goes out.
    enum Hold: Sendable, Equatable {
        case none
        /// Undo Send.
        case seconds(Int)
        /// Scheduled Send. The email waits in Scheduled.
        case until(Date)
    }

    let request: JMAPRequest
    private let payload: SubmitEmailPayload
    private let hold: Hold
    private let envelope: Envelope
    private let submissionCreationId: String
    /// `nil` if the server already has the email.
    private let emailCallId: String?
    private let submissionCallId: String

    init(_ payload: SubmitEmailPayload, hold: Hold, accountId: String) throws {
        self.payload = payload
        self.hold = hold
        envelope = switch hold {
        case .none:
            try .validated(
                mailFrom: EnvelopeAddress(email: payload.identityEmail), rcptTo: payload.rcptTo.map { .rcptTo($0) }
            )
        case .seconds(let seconds):
            try .holdFor(seconds: seconds, mailFrom: payload.identityEmail, rcptTo: payload.rcptTo)
        case .until(let date):
            try .holdUntil(date: date, mailFrom: payload.identityEmail, rcptTo: payload.rcptTo)
        }

        var onSuccess = PatchObject()
        if case .until = hold {
            if let scheduledId = payload.scheduledMailboxId {
                onSuccess.setMailbox(payload.draftsMailboxId, included: false)
                onSuccess.setMailbox(scheduledId, included: true)
            }
        } else {
            onSuccess.setMailbox(payload.draftsMailboxId, included: false)
            onSuccess.setMailbox(payload.sentMailboxId, included: true)
            onSuccess.setKeyword(EmailKeyword.draft, present: false)
        }

        var builder = JMAPRequestBuilder(using: [JMAPCapability.core, JMAPCapability.mail, JMAPCapability.submission])
        let emailId: String
        if let existingId = payload.existingServerEmailId {
            emailId = existingId
            emailCallId = nil
        } else if let emailCreate = payload.emailCreate {
            emailId = JMAPCreationId.reference(payload.emailCreationId)
            emailCallId = builder.addRaw(method: "Email/set", arguments: [
                "accountId": .string(accountId),
                "create": .object([
                    payload.emailCreationId: try DraftSyncManager.encodeEmailCreateWithMessageId(
                        emailCreate, messageId: payload.messageIdHeader
                    ),
                ]),
            ])
        } else {
            throw SyncEngineError.invalidOperation("SubmitEmailPayload missing both existingServerEmailId and emailCreate")
        }
        submissionCreationId = "sub-\(UUID().uuidString.prefix(8).lowercased())"
        submissionCallId = try builder.add(method: "EmailSubmission/set", arguments: EmailSubmissionSetRequest(
            accountId: accountId,
            create: [
                submissionCreationId: EmailSubmissionCreate(
                    identityId: payload.identityId, emailId: emailId, envelope: envelope
                ),
            ],
            onSuccessUpdateEmail: onSuccess.isEmpty
                ? nil : [JMAPCreationId.reference(submissionCreationId): onSuccess]
        ))
        request = builder.build()
    }

    struct Answer: Sendable {
        /// The email, if it was created by this request.
        let createdEmail: Email?
        let emailState: String?
        /// A failure that isn't `setErrors` says neither way whether it was sent.
        let submission: Result<EmailSubmission, any Error>
        let submissionState: String?
    }

    /// Throws if the email was refused, or if that part of the answer can't be read and the other doesn't say that
    /// it was submitted. An email that was created but not submitted stays on the server, so `Answer` says both.
    func answer(in response: JMAPResponse, now: Date) throws -> Answer {
        let emails = emailCallId.map { id in
            Result<SetResponse<Email>, any Error> {
                try response.decodeResponse(forCallId: id, expectedMethod: "Email/set")
            }
        }
        let readable = try? emails?.get()
        try Self.throwIfRefused(readable?.notCreated)
        let createdEmail = readable?.created?[payload.emailCreationId]
        var submissionState: String?
        let submission = Result<EmailSubmission, any Error> {
            let submissions: SetResponse<EmailSubmission> = try response.decodeResponse(
                forCallId: submissionCallId, expectedMethod: "EmailSubmission/set"
            )
            try Self.throwIfRefused(submissions.notCreated)
            guard let created = submissions.created?[submissionCreationId] else {
                // An answer that says neither way, so not to be taken for a refusal.
                throw JMAPError.codingError("EmailSubmission/set create returned no created object")
            }
            submissionState = submissions.newState
            return complete(created, email: createdEmail, now: now)
        }
        if case .failure = submission { _ = try emails?.get() }
        return Answer(
            createdEmail: createdEmail, emailState: readable?.newState, submission: submission, submissionState: submissionState
        )
    }

    private static func throwIfRefused(_ notCreated: [String: JMAPSetError]?) throws {
        guard let notCreated, !notCreated.isEmpty else { return }
        throw JMAPError.setErrors(notCreated: notCreated, notUpdated: [:], notDestroyed: [:])
    }

    /// The server need only say what it set itself.
    private func complete(_ created: EmailSubmission, email: Email?, now: Date) -> EmailSubmission {
        let releaseAt = if case .until(let date) = hold { date } else { now }
        return EmailSubmission(
            id: created.id,
            identityId: created.identityId ?? payload.identityId,
            emailId: created.emailId ?? email?.id ?? payload.existingServerEmailId,
            threadId: created.threadId ?? email?.threadId,
            envelope: created.envelope ?? envelope,
            sendAt: created.sendAt ?? releaseAt,
            undoStatus: created.undoStatus ?? (hold == .none ? .final : .pending),
            deliveryStatus: created.deliveryStatus,
            dsnBlobIds: created.dsnBlobIds,
            mdnBlobIds: created.mdnBlobIds
        )
    }
}
