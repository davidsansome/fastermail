import Testing
@testable import SyncEngine

@Suite("What the evidence of a send amounts to")
struct SendEvidenceTests {
    /// Every combination of evidence.
    static let all: [SendEvidence] = {
        var all = SendEvidence.Place.allCases.flatMap { place in
            SendEvidence.Gone.allCases.map { SendEvidence(place: place, gone: $0) }
        }
        let flags: [WritableKeyPath<SendEvidence, Bool>] = [
            \.hasLiveSubmission, \.hasCanceledSubmission, \.mayHaveHadSubmission,
            \.historyIsComplete, \.hadServerEmail, \.successMovesEmail, \.undoRequested,
        ]
        for flag in flags {
            all = all.flatMap { evidence in
                [false, true].map { value in
                    var evidence = evidence
                    evidence[keyPath: flag] = value
                    return evidence
                }
            }
        }
        return all
    }()

    private func hasLeft(_ e: SendEvidence) -> Bool { e.place == .sentOrScheduled || e.place == .leftDrafts }

    @Test("Sent needs proof")
    func sentIsProven() {
        for e in Self.all where e.verdict == .sent {
            #expect(e.hasLiveSubmission || e.gone == .final || (hasLeft(e) && !e.hasCanceledSubmission), "\(e)")
        }
    }

    @Test("Sending again needs proof that it was never submitted")
    func notSentIsProven() {
        for e in Self.all where e.verdict == .notSent {
            #expect(!e.hasLiveSubmission && !e.hasCanceledSubmission && e.gone == .none, "\(e)")
            #expect(!e.mayHaveHadSubmission, "\(e)")
            switch e.place {
            case .notFound: #expect(!e.hadServerEmail, "\(e)")
            case .plainDraft: #expect(e.successMovesEmail && e.historyIsComplete, "\(e)")
            default: Issue.record("Sent again from \(e)")
            }
        }
    }

    @Test("Canceled needs a canceled submission, or a held one with the email back in Drafts")
    func canceledIsProven() {
        for e in Self.all where e.verdict == .canceled {
            #expect(!e.hasLiveSubmission && e.gone != .final, "\(e)")
            #expect(e.hasCanceledSubmission || (e.gone == .held && e.place == .plainDraft && e.successMovesEmail), "\(e)")
        }
    }

    struct Row: Sendable, CustomTestStringConvertible {
        let testDescription: String
        let evidence: SendEvidence
        let verdict: SendEvidence.Verdict
    }

    @Test("Verdicts", arguments: [
        Row(testDescription: "live submission", evidence: .init(hasLiveSubmission: true), verdict: .sent),
        Row(testDescription: "nothing anywhere", evidence: .init(), verdict: .notSent),
        Row(testDescription: "unmoved draft", evidence: .init(place: .plainDraft), verdict: .notSent),
        Row(testDescription: "moved", evidence: .init(place: .sentOrScheduled), verdict: .sent),
        Row(testDescription: "left Drafts", evidence: .init(place: .leftDrafts), verdict: .sent),
        Row(testDescription: "trashed draft", evidence: .init(place: .elsewhere), verdict: .unknown),
        Row(testDescription: "gone and final", evidence: .init(place: .plainDraft, gone: .final), verdict: .sent),
        Row(testDescription: "held, gone, back in Drafts",
            evidence: .init(place: .plainDraft, gone: .held), verdict: .canceled),
        Row(testDescription: "held, gone, moved", evidence: .init(place: .sentOrScheduled, gone: .held), verdict: .sent),
        Row(testDescription: "held, gone, no email", evidence: .init(gone: .held), verdict: .unknown),
        Row(testDescription: "draft that sending would not move",
            evidence: .init(place: .plainDraft, successMovesEmail: false), verdict: .unknown),
        Row(testDescription: "canceled", evidence: .init(place: .plainDraft, hasCanceledSubmission: true),
            verdict: .canceled),
        Row(testDescription: "canceled elsewhere, yet moved",
            evidence: .init(place: .sentOrScheduled, hasCanceledSubmission: true), verdict: .unknown),
        Row(testDescription: "our own cancel, not yet moved back",
            evidence: .init(place: .sentOrScheduled, hasCanceledSubmission: true, undoRequested: true),
            verdict: .canceled),
    ])
    func verdict(_ row: Row) {
        #expect(row.evidence.verdict == row.verdict)
    }
}
