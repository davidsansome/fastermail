/// What a lookup learned about a send whose outcome is unknown, and what it amounts to. No I/O: gathering
/// is `MutationOutbox`'s job.
struct SendEvidence: Equatable, Sendable {
    /// Where the server has the send's email.
    enum Place: CaseIterable, Sendable {
        case notFound
        /// In Sent or Scheduled.
        case sentOrScheduled
        /// Out of Drafts with `$draft` cleared.
        case leftDrafts
        /// A draft in Drafts.
        case plainDraft
        /// Anything else, e.g. a draft moved to Trash.
        case elsewhere
    }

    /// A submission of this send that is gone from the server.
    enum Gone: CaseIterable, Sendable {
        case none
        /// Accepted, and possibly canceled before it was released.
        case held
        /// Released, or never held.
        case final
    }

    enum Verdict: Sendable {
        case sent
        /// Safe to send again.
        case notSent
        /// Accepted and then canceled, so neither delivered nor to be sent again unasked.
        case canceled
        /// The user decides. A guess would lose the message or send it twice.
        case unknown
    }

    var place: Place = .notFound
    var hasLiveSubmission = false
    var hasCanceledSubmission = false
    var gone = Gone.none
    /// A submission that is gone, or whose email is, may have been this send's.
    var mayHaveHadSubmission = false
    /// The server could say what became of submissions since the attempt.
    var historyIsComplete = true
    /// The server had the email before this attempt.
    var hadServerEmail = false
    /// Submitting also moves the email out of Drafts. Not so for a scheduled send without a Scheduled mailbox.
    var successMovesEmail = true
    var undoRequested = false

    var verdict: Verdict {
        if hasLiveSubmission || gone == .final { return .sent }
        let hasLeft = place == .sentOrScheduled || place == .leftDrafts
        if hasCanceledSubmission {
            // Submitting moves the email even while held: unless we asked for the cancel, one that has
            // left Drafts may have gone by another submission.
            return hasLeft && !undoRequested ? .unknown : .canceled
        }
        if hasLeft { return .sent }
        if gone == .held {
            return place == .plainDraft && successMovesEmail ? .canceled : .unknown
        }
        switch place {
        case .plainDraft:
            return successMovesEmail && historyIsComplete && !mayHaveHadSubmission ? .notSent : .unknown
        case .notFound:
            // The usual sign that the request never arrived.
            return hadServerEmail || mayHaveHadSubmission ? .unknown : .notSent
        case .elsewhere, .sentOrScheduled, .leftDrafts:
            return .unknown
        }
    }
}
