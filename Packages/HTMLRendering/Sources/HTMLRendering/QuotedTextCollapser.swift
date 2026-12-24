import Foundation

// MARK: - Public Types

/// Minimal context from an earlier message in the same thread used for Stage 1 thread-aware quote matching.
public struct PriorThreadMessage: Sendable, Equatable {
    public let id: String
    public let textBody: String?
    public let htmlBody: String?
    public let senderEmail: String?

    public init(
        id: String,
        textBody: String? = nil,
        htmlBody: String? = nil,
        senderEmail: String? = nil
    ) {
        self.id = id
        self.textBody = textBody
        self.htmlBody = htmlBody
        self.senderEmail = senderEmail
    }
}

/// Which stage of the collapsing pipeline matched.
public enum QuoteDetectionStrategy: String, Sendable, Equatable {
    case none
    case threadMatch
    case clientContainer
    case headerBlock
    case attributionLine
    case trailingBlockquote
    case plainTextPrefix
}

/// Result of trailing-only quoted reply detection and collapse.
public struct QuotedTextCollapseResult: Sendable, Equatable {
    public let hasQuotedText: Bool
    public let collapsedHTML: String?
    public let quotedHTML: String?
    public let collapsedPlainText: String?
    public let quotedPlainText: String?
    public let strategy: QuoteDetectionStrategy
    /// Short diagnostic snippet around the detected cut point (for testing/auditing).
    public let matchedSnippet: String?

    public init(
        hasQuotedText: Bool,
        collapsedHTML: String?,
        quotedHTML: String? = nil,
        collapsedPlainText: String?,
        quotedPlainText: String? = nil,
        strategy: QuoteDetectionStrategy,
        matchedSnippet: String? = nil
    ) {
        self.hasQuotedText = hasQuotedText
        self.collapsedHTML = collapsedHTML
        self.quotedHTML = quotedHTML
        self.collapsedPlainText = collapsedPlainText
        self.quotedPlainText = quotedPlainText
        self.strategy = strategy
        self.matchedSnippet = matchedSnippet
    }
}

// MARK: - QuotedTextCollapser

/// Trailing-only (Option A) quoted reply detector and collapser.
///
/// Combines:
/// 1. **Thread-aware content matching** against earlier messages in the same thread.
/// 2. **Balanced DOM client-container detection** (Gmail, Outlook, Apple Mail, Fastmail, Yahoo, Thunderbird, Proton, etc.).
/// 3. **Header-block & tag-stripped attribution detection** (`From:/Sent:/To:/Subject:`, `On ... wrote:`, `-----Original Message-----`).
/// 4. **Reply-only trailing `<blockquote>` fallback**.
///
/// Invariants:
/// - **Trailing-only (Option A):** Never collapses quotes that have meaningful reply text after them (preserves inline/interleaved replies).
/// - **Standalone forward guard:** Never collapses standalone forwarded messages (`Fwd:` / `FW:` / `Forwarded message` when not duplicating a prior thread message).
/// - **Safety valve:** Never produces a collapsed body with no remaining meaningful visible text or image.
public enum QuotedTextCollapser {

    // MARK: Public Entry Points

    public static func collapseHTML(
        _ rawHTML: String,
        subject: String? = nil,
        senderEmail: String? = nil,
        hasReplyHeader: Bool = false,
        priorMessages: [PriorThreadMessage] = []
    ) -> QuotedTextCollapseResult {
        guard !rawHTML.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return QuotedTextCollapseResult(
                hasQuotedText: false,
                collapsedHTML: rawHTML,
                collapsedPlainText: nil,
                strategy: .none
            )
        }

        let context = CollapseContext(
            subject: subject,
            senderEmail: senderEmail,
            hasReplyHeader: hasReplyHeader,
            priorMessages: priorMessages
        )

        let tokens = HTMLTokenizer.tokenize(rawHTML)
        guard let root = DOMBuilder.build(from: tokens) else {
            // Pathologically nested HTML (> maxNestingDepth): fail closed safely without crashing.
            return QuotedTextCollapseResult(
                hasQuotedText: false,
                collapsedHTML: rawHTML,
                collapsedPlainText: nil,
                strategy: .none
            )
        }
        let bodyRoot = findBodyNode(in: root) ?? root

        // Compute normalized text, visibility, and document-order indices once for O(N) queries.
        var nextOrder = 0
        bodyRoot.computeMetrics(nextOrder: &nextOrder, budget: context.budget)
        context.budget.allow(size: nextOrder)

        // Run the 4-stage trailing-only detection pipeline (includes forward guard and safety valve).
        let cut: CutDecision? = findHTMLCut(bodyRoot: bodyRoot, context: context)

        guard let cut else {
            return QuotedTextCollapseResult(
                hasQuotedText: false,
                collapsedHTML: rawHTML,
                collapsedPlainText: nil,
                strategy: .none
            )
        }

        // Apply exclusion cleanly on the DOM tree.
        applyCut(cut, within: bodyRoot)
        let collapsed = root.serializeExcludingCut()
        let quotedOnly = bodyRoot.serializeCutOnly()

        return QuotedTextCollapseResult(
            hasQuotedText: true,
            collapsedHTML: collapsed,
            quotedHTML: quotedOnly.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : quotedOnly,
            collapsedPlainText: nil,
            strategy: cut.strategy,
            matchedSnippet: cut.snippet
        )
    }

    public static func collapsePlainText(
        _ rawText: String,
        subject: String? = nil,
        senderEmail: String? = nil,
        hasReplyHeader: Bool = false,
        priorMessages: [PriorThreadMessage] = []
    ) -> QuotedTextCollapseResult {
        let normalized = rawText
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let lines = normalized.components(separatedBy: "\n")
        guard lines.count >= 2 else {
            return QuotedTextCollapseResult(
                hasQuotedText: false,
                collapsedHTML: nil,
                collapsedPlainText: normalized,
                strategy: .none
            )
        }

        let context = CollapseContext(
            subject: subject,
            senderEmail: senderEmail,
            hasReplyHeader: hasReplyHeader,
            priorMessages: priorMessages
        )

        context.budget.allow(size: lines.count)
        if let decision = findPlainTextCut(lines: lines, context: context) {
            var splitIdx = decision.lineIndex
            while splitIdx > 0 && lines[splitIdx - 1].trimmingCharacters(in: .whitespaces).isEmpty {
                splitIdx -= 1
            }
            let visiblePart = lines[..<splitIdx]
                .joined(separator: "\n")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !visiblePart.isEmpty {
                let quotedPart = lines[splitIdx...]
                    .joined(separator: "\n")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                return QuotedTextCollapseResult(
                    hasQuotedText: true,
                    collapsedHTML: nil,
                    collapsedPlainText: visiblePart,
                    quotedPlainText: quotedPart.isEmpty ? nil : quotedPart,
                    strategy: decision.strategy,
                    matchedSnippet: decision.snippet
                )
            }
        }

        return QuotedTextCollapseResult(
            hasQuotedText: false,
            collapsedHTML: nil,
            collapsedPlainText: normalized,
            strategy: .none
        )
    }
}

// MARK: - Work Budget

/// Several searches look back or ahead over siblings or lines, and run once for every line that
/// could start a quote. A sender can make all of them such lines, which is quadratic, so the
/// searches share this allowance, which grows with the message. Real mail uses a small part of it.
/// Past it, searching stops, and `search` gives up a cut not yet found.
final class WorkBudget {
    private var remaining = 100_000
    private(set) var isExhausted = false

    /// Allows for a message of `size` elements or lines.
    func allow(size: Int) {
        remaining += 4 * size
    }

    /// Charges for looking at `text`, by its length: one long line can be read as often as many short ones.
    /// Returns `false` when the search should stop. Its answer no longer matters then.
    func spend(on text: String) -> Bool {
        remaining -= 1 + text.utf8.count / 64
        if remaining < 0 { isExhausted = true }
        return !isExhausted
    }
}

/// Runs `stages` in turn, each given the cut so far and returning the one to go on with. The one place
/// that heeds the budget, for HTML and plain text alike: a search that ran out answers anything, and its
/// cut could hide what was written, so the stage it ran out in counts for nothing and none follows.
func search<Cut>(_ budget: WorkBudget, _ stages: (Cut?) -> Cut?...) -> Cut? {
    var cut: Cut?
    for stage in stages {
        let next = stage(cut)
        if budget.isExhausted { return cut }
        cut = next
    }
    return cut
}

// MARK: - Context & Prior Message Indexing

struct PriorAnchor {
    let normalized: String
    let isSignatureOrFooter: Bool
    let isWeakAnchor: Bool
    let isSameSender: Bool
    let messageIndex: Int
}

struct CollapseContext {
    let subjectIsReply: Bool
    let subjectIsForward: Bool
    let hasReplyHeader: Bool
    let priorMessages: [PriorThreadMessage]
    let isStandaloneForward: Bool
    let isLikelyReply: Bool
    let priorAnchors: [PriorAnchor]
    let priorAnchorSet: Set<String>
    let budget = WorkBudget()

    init(subject: String?, senderEmail: String?, hasReplyHeader: Bool, priorMessages: [PriorThreadMessage]) {
        let subj = (subject ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedSender = senderEmail.flatMap(Self.extractCanonicalEmail)
        let prefix = Self.detectSubjectPrefix(subj)
        self.subjectIsReply = (prefix == .reply)
        self.subjectIsForward = (prefix == .forward)
        self.hasReplyHeader = hasReplyHeader
        self.priorMessages = priorMessages
        self.isStandaloneForward = self.subjectIsForward && priorMessages.isEmpty
        self.isLikelyReply = !priorMessages.isEmpty || hasReplyHeader || self.subjectIsReply

        var anchors: [PriorAnchor] = []
        var anchorSet: Set<String> = []

        for (msgIdx, msg) in priorMessages.enumerated() {
            if anchors.count >= 600 { break }
            let priorEmail = msg.senderEmail.flatMap(Self.extractCanonicalEmail)
            let sameSender = (normalizedSender != nil && priorEmail != nil && normalizedSender == priorEmail)

            let rawLines = Self.extractLines(from: msg)
            var nonEmptyLines: [String] = []
            for (rawIdx, line) in rawLines.enumerated() {
                if nonEmptyLines.count >= 200 { break }
                let trimmedRaw = line.trimmingCharacters(in: .whitespaces)
                // Stop indexing a prior message once its own quoted reply block starts —
                // earlier messages in the thread are indexed separately, and stopping here keeps
                // `total` / `isNearEnd` accurate for this sender's own signature!
                if !nonEmptyLines.isEmpty {
                    if Patterns.isAttributionLine(trimmedRaw, strict: false)
                        || Patterns.isOriginalMessageDivider(trimmedRaw) {
                        break
                    }
                    if Patterns.startsWithFromHeader(trimmedRaw) {
                        let lookahead = rawLines[rawIdx..<min(rawLines.count, rawIdx + 6)].joined(separator: "\n")
                        if Patterns.containsMailHeaderBlock(lookahead) {
                            break
                        }
                    }
                }
                let norm = TextNormalizer.normalizeLine(line)
                if !norm.isEmpty {
                    nonEmptyLines.append(norm)
                }
            }

            // Detect where the signature/footer/disclaimer starts inside this prior message.
            // Stop indexing signature/footer lines as primary body anchors so a sender's repeated
            // corporate signature or unsubscribe footer NEVER triggers an early cut!
            var enteredSignature = false
            let total = nonEmptyLines.count

            for (i, norm) in nonEmptyLines.enumerated() {
                if !enteredSignature && i > 0 && Patterns.isSignatureOrFooterStart(norm) {
                    enteredSignature = true
                }
                guard norm.count >= 12 else { continue }
                guard !Patterns.isBoilerplateLine(norm) else { continue }

                let isNearEnd = (total >= 4 && i >= total - 2) || (sameSender && total >= 8 && i >= total - 6)
                let isSigOrFooter = enteredSignature || isNearEnd || Patterns.isDisclaimerOrFooterLine(norm) || Patterns.isContactSignatureLine(norm)
                let isWeak = Patterns.isWeakAnchorLine(norm)

                if anchorSet.insert(norm).inserted {
                    anchors.append(PriorAnchor(
                        normalized: norm,
                        isSignatureOrFooter: isSigOrFooter,
                        isWeakAnchor: isWeak,
                        isSameSender: sameSender,
                        messageIndex: msgIdx
                    ))
                }
            }
        }

        self.priorAnchors = anchors
        self.priorAnchorSet = anchorSet
    }

    private static func extractCanonicalEmail(_ raw: String) -> String? {
        let lower = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if let lt = lower.lastIndex(of: "<"), let gt = lower.lastIndex(of: ">"), lt < gt {
            let inner = String(lower[lower.index(after: lt)..<gt]).trimmingCharacters(in: .whitespaces)
            return inner.isEmpty ? nil : inner
        }
        return lower.isEmpty ? nil : lower
    }

    private enum SubjectPrefix {
        case none, reply, forward
    }

    private static func detectSubjectPrefix(_ subject: String) -> SubjectPrefix {
        var s = subject.trimmingCharacters(in: .whitespacesAndNewlines)
        // Strip leading bracketed list tags like [team] only if followed by space
        while s.hasPrefix("["), let close = s.firstIndex(of: "]") {
            let after = s.index(after: close)
            s = String(s[after...]).trimmingCharacters(in: .whitespaces)
        }
        let lower = s.lowercased()
        let replyPrefixes = ["re:", "aw:", "sv:", "antw:", "rif:", "r:", "odp:", "回复:", "回覆:"]
        for p in replyPrefixes where lower.hasPrefix(p) {
            return .reply
        }
        let forwardPrefixes = ["fwd:", "fw:", "wg:", "tr:", "rv:", "weiterl:"]
        for p in forwardPrefixes where lower.hasPrefix(p) {
            return .forward
        }
        return .none
    }

    private static func extractLines(from msg: PriorThreadMessage) -> [String] {
        if let html = msg.htmlBody, !html.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let tokens = HTMLTokenizer.tokenize(html)
            if let root = DOMBuilder.build(from: tokens) {
                let body = findBodyNode(in: root) ?? root
                var lines: [String] = []
                body.collectLogicalLines(into: &lines)
                if !lines.isEmpty {
                    return lines
                }
            }
        }
        if let text = msg.textBody, !text.isEmpty {
            return text
                .replacingOccurrences(of: "\r\n", with: "\n")
                .replacingOccurrences(of: "\r", with: "\n")
                .components(separatedBy: "\n")
        }
        return []
    }
}

// MARK: - Core HTML 4-Stage Pipeline

private struct CutDecision {
    let parent: DOMNode
    let startChildIndex: Int
    let strategy: QuoteDetectionStrategy
    let snippet: String?
    /// True when Stage 1 matched strong non-signature body content (eligible to beat a nested inner container).
    let isStrongBodyMatch: Bool

    init(
        parent: DOMNode,
        startChildIndex: Int,
        strategy: QuoteDetectionStrategy,
        snippet: String?,
        isStrongBodyMatch: Bool = false
    ) {
        self.parent = parent
        self.startChildIndex = startChildIndex
        self.strategy = strategy
        self.snippet = snippet
        self.isStrongBodyMatch = isStrongBodyMatch
    }

    var cutDocOrder: Int {
        if startChildIndex < parent.children.count {
            return parent.children[startChildIndex].docOrder
        }
        return parent.docOrder
    }
}

/// Distinguishes wrapper containers (which enclose the entire quote; following siblings are OUTSIDE the quote)
/// from divider/header-prefix markers (where the quoted body follows as subsequent siblings).
enum ContainerKind {
    case wrapper
    case dividerPrefix
}

private func findHTMLCut(bodyRoot: DOMNode, context: CollapseContext) -> CutDecision? {
    // Never collapse a standalone forward (subject starts with Fwd:/FW: and no prior messages in thread).
    if context.isStandaloneForward {
        return nil
    }

    // A forward inside a thread only collapses what an earlier message already holds.
    if context.subjectIsForward {
        return search(context.budget, { _ in refinedHTMLCut(nil, bodyRoot: bodyRoot, context: context) })
    }

    // Pass A: Structural cuts — Stage 2 (client containers) & Stage 3 (header blocks / attributions).
    // Pick the EARLIEST valid document-order cut across Stage 2 and Stage 3 so mixed-client threads
    // (e.g. Samsung Mail `-------- Original message --------` replying to an email containing a nested
    // `.gmail_quote`) always collapse at the outermost boundary rather than an inner nested quote!
    // Should Stage 3 run out, Stage 2's cut stands: it only hides less than an earlier one would.
    return search(
        context.budget,
        { _ in stage2ClientContainers(bodyRoot: bodyRoot, context: context) },
        { stage2Cut in
            // Only an earlier cut than Stage 2's is of use, so nothing from there on is searched.
            let limit = stage2Cut?.cutDocOrder ?? .max
            let cut = stage3HeadersAndAttributions(bodyRoot: bodyRoot, before: limit, context: context)
            return cut.map { $0.cutDocOrder < limit } == true ? cut : stage2Cut
        },
        { structuralCut in refinedHTMLCut(structuralCut, bodyRoot: bodyRoot, context: context) }
    )
}

private func refinedHTMLCut(_ structuralCut: CutDecision?, bodyRoot: DOMNode, context: CollapseContext) -> CutDecision? {
    // If the outermost subject prefix is a forward (`Fwd:` / `FW:`) *inside* an existing thread,
    // only allow collapsing via Stage 1 when the forwarded content genuinely duplicates a prior
    // message in this thread (never collapse a freshly forwarded external email!).
    if context.subjectIsForward {
        return stage1ThreadMatch(bodyRoot: bodyRoot, context: context)
    }

    // Pass B: Stage 1 (Thread-aware content matching against earlier messages in the same thread).
    // - When no structural container/header was found, Stage 1 catches custom/unusual clients.
    // - When a structural cut WAS found, Stage 1 only overrides it if it finds a *strong non-signature*
    //   body match strictly EARLIER in document order (e.g. an un-cued outer quote above a nested
    //   older `.gmail_quote`), so a sender's repeated signature/footer above the real quote boundary
    //   NEVER cuts too early!
    if !context.priorMessages.isEmpty {
        if let threadCut = stage1ThreadMatch(bodyRoot: bodyRoot, context: context) {
            if let structuralCut {
                if threadCut.isStrongBodyMatch && threadCut.cutDocOrder < structuralCut.cutDocOrder {
                    return threadCut
                }
                return structuralCut
            } else {
                return threadCut
            }
        }
    }

    if let structuralCut {
        return structuralCut
    }

    // Stage 4: Trailing `<blockquote>` fallback (ONLY for replies).
    if context.isLikelyReply {
        return stage4TrailingBlockquote(bodyRoot: bodyRoot, context: context)
    }

    return nil
}

// MARK: Stage 1 — Thread-Aware Content Matching

private func stage1ThreadMatch(bodyRoot: DOMNode, context: CollapseContext) -> CutDecision? {
    guard !context.priorAnchors.isEmpty else { return nil }

    // Collect candidate leaf-ish block/line runs in document order along with their owning DOM node.
    var blocks: [(node: DOMNode, childIndex: Int, parent: DOMNode, rawText: String, normalized: String)] = []
    collectCandidateBlocks(in: bodyRoot, into: &blocks)
    guard !blocks.isEmpty else { return nil }

    // Precompute anchor matches, O(N) suffix counts, and O(N) trailing-reply DP mask once
    // to guarantee linear time even on large multi-thousand-block emails.
    let matchedAnchors: [PriorAnchor?] = blocks.map {
        matchPriorAnchor($0.normalized, anchors: context.priorAnchors, exactSet: context.priorAnchorSet)
    }
    var suffixBodyBlocks = Array(repeating: 0, count: blocks.count + 1)
    var suffixBodyChars = Array(repeating: 0, count: blocks.count + 1)
    for i in stride(from: blocks.count - 1, through: 0, by: -1) {
        suffixBodyBlocks[i] = suffixBodyBlocks[i + 1]
        suffixBodyChars[i] = suffixBodyChars[i + 1]
        if let anchor = matchedAnchors[i],
           !anchor.isSignatureOrFooter && !anchor.isWeakAnchor {
            suffixBodyBlocks[i] += 1
            suffixBodyChars[i] += blocks[i].normalized.count
        }
    }
    let trailingReplyDP = computeHTMLTrailingReplyDP(blocks: blocks, matchedAnchors: matchedAnchors)

    // Search for the earliest block whose text matches a prior message's *body* anchor and passes trailing validation.
    for (blockPos, block) in blocks.enumerated() {
        if context.budget.isExhausted { break }
        guard let anchor = matchedAnchors[blockPos] else {
            continue
        }

        // NEVER initiate a cut from a prior message's signature, footer, disclaimer, or weak line
        // (bare name / bare email address / bare URL / phone number)!
        if anchor.isSignatureOrFooter || anchor.isWeakAnchor {
            continue
        }

        let isInsideKnownContainer = enclosingQuoteContainer(of: block.node, stopAt: bodyRoot) != nil
        let precededByCue = hasPrecedingQuoteCue(parent: block.parent, startIndex: block.childIndex, bodyRoot: bodyRoot)

        let matchedBodyBlocks = suffixBodyBlocks[blockPos]
        let matchedBodyChars = suffixBodyChars[blockPos]

        // For short anchors (< 28 chars), require either a quote cue or multiple matched body blocks.
        if anchor.normalized.count < 28 && !isInsideKnownContainer && !precededByCue && matchedBodyBlocks < 2 {
            continue
        }

        // If matching an earlier email by the SAME sender without an explicit quote cue/container,
        // require strong body overlap (>= 36 chars or >= 2 body blocks) to avoid matching shared greetings/templates.
        if anchor.isSameSender && !isInsideKnownContainer && !precededByCue {
            if anchor.normalized.count < 36 && matchedBodyBlocks < 2 {
                continue
            }
        }

        let isStrongBodyMatch = (anchor.normalized.count >= 36 && !anchor.isSignatureOrFooter && !anchor.isWeakAnchor)
            || matchedBodyBlocks >= 2
            || matchedBodyChars >= 80

        // Determine the natural cut root:
        // If inside a quote wrapper container (e.g. blockquote, .gmail_quote, #qt), climb to the
        // outermost quote wrapper container that starts at or near this match.
        var candidateParent = block.parent
        var candidateIndex = block.childIndex

        if let container = enclosingQuoteContainer(of: block.node, stopAt: bodyRoot),
           let cParent = container.parent,
           let cIdx = cParent.childIndex(of: container) {
            // Only climb to `container` if this container is strictly trailing (no reply text after it!).
            if !hasMeaningfulFollowingContent(parent: cParent, afterIndex: cIdx, stopAt: bodyRoot) {
                candidateParent = cParent
                candidateIndex = cIdx
            } else {
                // Content follows this quote container -> interleaved inline reply!
                continue
            }
        } else {
            // Flat / uncontained match: strictly enforce Option A trailing-only in O(1) via precomputed
            // suffix DP so any inline or bottom-posted reply paragraph after flat pasted prior text is NEVER collapsed!
            if (trailingReplyDP[blockPos + 1] & 1) != 0 {
                continue
            }
        }

        // Expand backward to absorb attribution line, header block, <hr>, #divRplyFwdMsg, etc.
        let expanded = expandBackwardToQuoteStart(
            parent: candidateParent,
            startIndex: candidateIndex,
            bodyRoot: bodyRoot,
            allowForwardHeader: true
        )

        // Verify strict trailing-only (if we expanded out of a nested element, ensure nothing meaningful follows).
        if hasMeaningfulFollowingContentAfterCut(parent: expanded.parent, startIndex: expanded.index, stopAt: bodyRoot) {
            continue
        }

        // Safety valve: verify meaningful visible content remains before the cut point.
        if passesSafetyValve(parent: expanded.parent, startIndex: expanded.index, bodyRoot: bodyRoot) {
            return CutDecision(
                parent: expanded.parent,
                startChildIndex: expanded.index,
                strategy: .threadMatch,
                snippet: String(block.rawText.prefix(120)),
                isStrongBodyMatch: isStrongBodyMatch
            )
        }
    }

    return nil
}

/// Classification of a block/line for the `O(n)` trailing-reply finite-state backward DP.
enum TrailingReplyTokenKind {
    case explicitQuote
    case matchedFooter
    case matchedBody
    case punctuationDash
    case punctuationOther
    case nestedQuoteHeader
    case singleHeaderOrAttribution
    case footerOrSignoff
    case weakOrBareURL
    case freshProse
}

/// Computes an `O(n)` backward DP table of 5-bit masks (1 byte per element) where bit `s` of `dp[i]`
/// is `1` iff scanning `i ..< kinds.count` starting from state `s` encounters an unmatched, unquoted
/// inline/trailing reply:
/// - state 0: normal (`inNested = false, inSignoff = false`)
/// - state 1: sign-off (`inNested = false, inSignoff = true`)
/// - state 2: nested unquoted flat quote (`inNested = true, sawExplicitQuote = false`)
/// - state 3: nested after explicit quote (`inNested = true, sawExplicitQuote = true, inSignoff = false`)
/// - state 4: nested after explicit quote + sign-off (`inNested = true, sawExplicitQuote = true, inSignoff = true`)
func computeTrailingReplyDP(kinds: [TrailingReplyTokenKind]) -> [UInt8] {
    var dp = Array<UInt8>(repeating: 0, count: kinds.count + 1)
    for i in stride(from: kinds.count - 1, through: 0, by: -1) {
        let next = dp[i + 1]
        let b0 = (next >> 0) & 1
        let b1 = (next >> 1) & 1
        let b2 = (next >> 2) & 1
        let b3 = (next >> 3) & 1
        let b4 = (next >> 4) & 1

        let mask: UInt8
        switch kinds[i] {
        case .explicitQuote:
            // 0,1 -> 0; 2,3,4 -> 3
            mask = (b0 << 0) | (b0 << 1) | (b3 << 2) | (b3 << 3) | (b3 << 4)
        case .matchedFooter, .punctuationDash, .footerOrSignoff:
            // 0,1 -> 1; 2 -> 2; 3,4 -> 4
            mask = (b1 << 0) | (b1 << 1) | (b2 << 2) | (b4 << 3) | (b4 << 4)
        case .matchedBody, .singleHeaderOrAttribution:
            // 0,1 -> 0; 2 -> 2; 3,4 -> 3
            mask = (b0 << 0) | (b0 << 1) | (b2 << 2) | (b3 << 3) | (b3 << 4)
        case .punctuationOther:
            // identity
            mask = next
        case .nestedQuoteHeader:
            // all -> 2
            mask = (b2 << 0) | (b2 << 1) | (b2 << 2) | (b2 << 3) | (b2 << 4)
        case .weakOrBareURL:
            // 0,3 -> true; 1 -> 1; 2 -> 2; 4 -> 4
            mask = (1 << 0) | (b1 << 1) | (b2 << 2) | (1 << 3) | (b4 << 4)
        case .freshProse:
            // 2 -> 2; 0,1,3,4 -> true
            mask = (1 << 0) | (1 << 1) | (b2 << 2) | (1 << 3) | (1 << 4)
        }
        dp[i] = mask
    }
    return dp
}

private func computeHTMLTrailingReplyDP(
    blocks: [(node: DOMNode, childIndex: Int, parent: DOMNode, rawText: String, normalized: String)],
    matchedAnchors: [PriorAnchor?]
) -> [UInt8] {
    var kinds: [TrailingReplyTokenKind] = []
    kinds.reserveCapacity(blocks.count)
    for (i, b) in blocks.enumerated() {
        if isInsideAnyQuoteElement(b.node) || isQuotePrefixedBlock(b.rawText, isPreformatted: b.node.tagName == "pre") {
            kinds.append(.explicitQuote)
        } else if let anchor = matchedAnchors[i] {
            kinds.append(anchor.isSignatureOrFooter ? .matchedFooter : .matchedBody)
        } else if !b.normalized.contains(where: { $0.isLetter || $0.isNumber }) {
            let isDash = (b.normalized == "-" || b.normalized == "--" || b.normalized == "---")
            kinds.append(isDash ? .punctuationDash : .punctuationOther)
        } else if Patterns.containsMailHeaderBlock(b.rawText) || Patterns.isOriginalMessageDivider(b.rawText) {
            kinds.append(.nestedQuoteHeader)
        } else if Patterns.isSingleMailHeaderLine(b.rawText) || Patterns.isAttributionLine(b.rawText) {
            kinds.append(.singleHeaderOrAttribution)
        } else if Patterns.isBoilerplateLine(b.normalized)
            || Patterns.isDisclaimerOrFooterLine(b.normalized)
            || Patterns.isContactSignatureLine(b.normalized)
            || Patterns.isSignatureOrFooterStart(b.normalized) {
            kinds.append(.footerOrSignoff)
        } else if Patterns.isWeakAnchorLine(b.normalized) || isBareURLOrLinkText(b.normalized) {
            kinds.append(.weakOrBareURL)
        } else {
            kinds.append(.freshProse)
        }
    }
    return computeTrailingReplyDP(kinds: kinds)
}

private func isQuotePrefixedBlock(_ rawText: String, isPreformatted: Bool = false) -> Bool {
    guard isPreformatted else {
        return rawText.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix(">")
    }
    let lines = rawText
        .replacingOccurrences(of: "\r\n", with: "\n")
        .replacingOccurrences(of: "\r", with: "\n")
        .components(separatedBy: "\n")
    var sawQuoteLine = false
    for line in lines {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        if trimmed.isEmpty { continue }
        if trimmed.hasPrefix(">") {
            sawQuoteLine = true
            continue
        }
        // If a multi-line `<pre>` block mixes `>` lines with non-`>` prose lines, it is NOT purely quote-prefixed.
        return false
    }
    return sawQuoteLine
}

func isBareURLOrLinkText(_ normalized: String) -> Bool {
    let s = normalized.trimmingCharacters(in: .whitespaces)
    guard !s.contains(" ") else { return false }
    return s.hasPrefix("http://") || s.hasPrefix("https://")
        || s.hasPrefix("<http://") || s.hasPrefix("<https://")
        || s.hasPrefix("www.")
}

private func isInsideAnyQuoteElement(_ node: DOMNode) -> Bool {
    var cur: DOMNode? = node
    while let n = cur {
        if n.tagName == "blockquote" || classifyClientContainer(n) != nil {
            return true
        }
        cur = n.parent
    }
    return false
}

func matchPriorAnchor(
    _ normalizedBlock: String,
    anchors: [PriorAnchor],
    exactSet: Set<String>
) -> PriorAnchor? {
    guard normalizedBlock.count >= 12 else { return nil }
    guard !Patterns.isBoilerplateLine(normalizedBlock) else { return nil }

    // Fast O(1) exact-match path before linear substring scan.
    if exactSet.contains(normalizedBlock) {
        if let exact = anchors.first(where: { $0.normalized == normalizedBlock }) {
            return exact
        }
    }

    for anchor in anchors {
        // Allow substring match when anchor is substantial (>= 32 chars) and represents a significant portion,
        // e.g. when a client wraps/merges adjacent lines inside one <p> or adds a '>' prefix.
        if anchor.normalized.count >= 32 && normalizedBlock.contains(anchor.normalized) {
            return anchor
        }
        if normalizedBlock.count >= 32 && anchor.normalized.contains(normalizedBlock) {
            return anchor
        }
    }
    return nil
}

/// Collects leaf-level meaningful blocks (and `<br>`-separated runs) for Stage 1 matching.
private func collectCandidateBlocks(
    in node: DOMNode,
    into out: inout [(node: DOMNode, childIndex: Int, parent: DOMNode, rawText: String, normalized: String)]
) {
    if node.isHiddenByStyle { return }

    // Walk children; group consecutive inline/text children separated by <br> into logical runs.
    var runStartIndex: Int?
    var runText = ""

    func flushRun(parent: DOMNode) {
        if let start = runStartIndex {
            let trimmed = runText.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                let norm = TextNormalizer.normalizeLine(trimmed)
                if !norm.isEmpty {
                    out.append((node: parent.children[start], childIndex: start, parent: parent, rawText: trimmed, normalized: norm))
                }
            }
        }
        runStartIndex = nil
        runText = ""
    }

    for (idx, child) in node.children.enumerated() {
        if child.isHiddenByStyle { continue }

        if let tag = child.tagName {
            if tag == "br" || tag == "hr" {
                flushRun(parent: node)
                continue
            }
            if DOMBuilder.blockTags.contains(tag) {
                flushRun(parent: node)
                // If this block element has no nested block children, treat it as a leaf block directly.
                if !hasBlockDescendant(child) {
                    let trimmed = child.decodedText.trimmingCharacters(in: .whitespacesAndNewlines)
                    // Check if it has internal <br> splits — if so, recurse so each <br>-separated line is its own candidate!
                    if hasDirectOrNestedBR(child) {
                        collectCandidateBlocks(in: child, into: &out)
                    } else if !trimmed.isEmpty {
                        let norm = TextNormalizer.normalizeLine(trimmed)
                        if !norm.isEmpty {
                            out.append((node: child, childIndex: idx, parent: node, rawText: trimmed, normalized: norm))
                        }
                    }
                } else {
                    collectCandidateBlocks(in: child, into: &out)
                }
                continue
            }
            // Inline element (span, a, b, font, etc.): if it contains a block tag (malformed HTML), recurse.
            if hasBlockDescendant(child) {
                flushRun(parent: node)
                collectCandidateBlocks(in: child, into: &out)
                continue
            }
            if runStartIndex == nil && child.hasVisibleText {
                runStartIndex = idx
            }
            runText.append(child.decodedText)
        } else if case .text = child.kind {
            if runStartIndex == nil && child.hasVisibleText {
                runStartIndex = idx
            }
            runText.append(child.decodedText)
        }
    }
    flushRun(parent: node)
}

private func hasBlockDescendant(_ node: DOMNode) -> Bool {
    node.hasBlockDescendant
}

private func hasDirectOrNestedBR(_ node: DOMNode) -> Bool {
    node.hasBRDescendant
}

// MARK: Stage 2 — Balanced Client Quote Containers

private func stage2ClientContainers(bodyRoot: DOMNode, context: CollapseContext) -> CutDecision? {
    // Walk DOM in document order collecting all recognized client quote containers.
    var matches: [(node: DOMNode, kind: ContainerKind)] = []
    collectClientContainers(in: bodyRoot, context: context, into: &matches)

    for match in matches {
        if context.budget.isExhausted { break }
        guard let parent = match.node.parent, let idx = parent.childIndex(of: match.node) else {
            continue
        }

        // Fastmail `#qt` / `.qt` forward guard:
        // Fastmail wraps standalone forwards in `id="qt"` with `----- Original message -----`.
        // If we have no prior messages and no reply header/Re: subject, check whether the container looks like a forward!
        if isFastmailQT(match.node) && isForwardInsideContainer(match.node, context: context) {
            continue
        }

        // Gmail `.gmail_quote` can also wrap a `---------- Forwarded message ---------`!
        if isForwardInsideContainer(match.node, context: context) {
            continue
        }

        switch match.kind {
        case .wrapper:
            // Strict Option A: NOTHING meaningful may follow a wrapper container!
            if hasMeaningfulFollowingContent(parent: parent, afterIndex: idx, stopAt: bodyRoot) {
                continue
            }

            let expanded = expandBackwardToQuoteStart(
                parent: parent,
                startIndex: idx,
                bodyRoot: bodyRoot,
                allowForwardHeader: false
            )

            if passesSafetyValve(parent: expanded.parent, startIndex: expanded.index, bodyRoot: bodyRoot) {
                let preview = match.node.decodedText.trimmingCharacters(in: .whitespacesAndNewlines)
                return CutDecision(
                    parent: expanded.parent,
                    startChildIndex: expanded.index,
                    strategy: .clientContainer,
                    snippet: String(preview.prefix(120))
                )
            }

        case .dividerPrefix:
            // A divider/prefix marker (e.g. Outlook `#divRplyFwdMsg`, `#appendonsend`, `.moz-cite-prefix`,
            // Outlook `border-top` header-only div): the quoted body follows as subsequent siblings.
            // Verify there actually IS quoted content in or after this node.
            let hasFollowing = hasMeaningfulFollowingContent(parent: parent, afterIndex: idx, stopAt: bodyRoot)
            if !hasFollowing && !match.node.hasVisibleText {
                continue
            }

            // Special case: if `.moz-cite-prefix` or `#divRplyFwdMsg` is directly followed by a `<blockquote>`
            // that itself has meaningful content AFTER it, that's an inline reply!
            if isFollowedByNonTrailingBlockquote(parent: parent, afterIndex: idx, stopAt: bodyRoot) {
                continue
            }

            let expanded = expandBackwardToQuoteStart(
                parent: parent,
                startIndex: idx,
                bodyRoot: bodyRoot,
                allowForwardHeader: false
            )

            // Do not cut across unrelated sibling table cells inside a multi-column layout table.
            if isInsideTableCellWithFollowingContent(expanded.parent, stopAt: bodyRoot) {
                continue
            }

            if passesSafetyValve(parent: expanded.parent, startIndex: expanded.index, bodyRoot: bodyRoot) {
                let preview = match.node.decodedText.trimmingCharacters(in: .whitespacesAndNewlines)
                return CutDecision(
                    parent: expanded.parent,
                    startChildIndex: expanded.index,
                    strategy: .clientContainer,
                    snippet: String(preview.prefix(120))
                )
            }
        }
    }

    return nil
}

private func collectClientContainers(
    in node: DOMNode,
    context: CollapseContext,
    into out: inout [(node: DOMNode, kind: ContainerKind)]
) {
    if node.isHiddenByStyle { return }
    for child in node.children {
        if let kind = classifyClientContainer(child) {
            out.append((node: child, kind: kind))
            // Still recurse only if this is a wrapper that might contain a *trailing* nested container
            // when the outer one has inline reply text after it.
            if kind == .wrapper {
                collectClientContainers(in: child, context: context, into: &out)
            }
        } else {
            collectClientContainers(in: child, context: context, into: &out)
        }
    }
}

private func classifyClientContainer(_ node: DOMNode) -> ContainerKind? {
    node.cachedContainerKind
}

func computeClientContainerKind(_ node: DOMNode) -> ContainerKind? {
    guard let tag = node.tagName else { return nil }
    let id = node.idValue.lowercased()
    let classes = Set(node.classList.map { $0.lowercased() })

    // 1. Outlook / Exchange / OWA divider-prefix & wrapper markers
    // Note: Do NOT treat `id="appendonsend"` as a quote divider — Exchange inserts the sender's
    // signature *after* `#appendonsend` and *before* `#divRplyFwdMsg`!
    if id == "divrplyfwdmsg" || id == "olk_src_body_section" {
        return .dividerPrefix
    }
    if id == "mail-editor-reference-message-container" {
        return .wrapper
    }

    // 2. Gmail wrapper containers
    if classes.contains("gmail_quote") || classes.contains("gmail_extra") || classes.contains("gmail_quote_container") {
        return .wrapper
    }

    // 3. Apple Mail
    if tag == "blockquote" && (node.attributeValue("type")?.lowercased() == "cite") {
        return .wrapper
    }
    if classes.contains("appleoriginalcontents") {
        return .wrapper
    }

    // 4. Fastmail
    if id == "qt" || classes.contains("qt") {
        return .wrapper
    }

    // 5. Yahoo / ProtonMail / Spark / Zoho / Front / generic mail clients
    if classes.contains(where: {
        $0 == "yahoo_quoted" || $0.hasPrefix("yahoo_quoted_")
            || $0 == "protonmail_quote"
            || $0 == "spark-quote"
            || $0 == "zmail_extra"
            || $0 == "elided-text"
            || $0 == "front-blockquote"
    }) {
        return .wrapper
    }

    // 6. Thunderbird / Mozilla cite prefix
    if classes.contains("moz-cite-prefix") {
        return .dividerPrefix
    }

    // 7. Outlook desktop `border-top` header divider (`style="border:none;border-top:solid #E1E1E1 1.0pt;..."`)
    // Require that the element contains a mail header block (`From:` + `Sent:`/`Date:`/`To:`/`Subject:`)
    // so we NEVER trigger on decorative borders in newsletters!
    if (tag == "div" || tag == "p") && hasOutlookBorderTopStyle(node.styleValue) {
        let text = node.decodedText
        if Patterns.containsMailHeaderBlock(text) {
            // In Outlook Word HTML, the border-top div wraps ONLY the From:/Sent:/To:/Subject: header,
            // and the quoted body follows as siblings (or inside a sibling div).
            return .dividerPrefix
        }
    }

    return nil
}

private func isFastmailQT(_ node: DOMNode) -> Bool {
    let id = node.idValue.lowercased()
    if id == "qt" { return true }
    return node.classList.contains(where: { $0.lowercased() == "qt" })
}

private func isForwardInsideContainer(_ node: DOMNode, context: CollapseContext) -> Bool {
    // If the user is replying in an existing thread (`!priorMessages.isEmpty` or `subjectIsReply`),
    // a reply to a previously forwarded message SHOULD collapse!
    if !context.priorMessages.isEmpty || context.subjectIsReply {
        return false
    }
    let head = String(node.decodedText.trimmingCharacters(in: .whitespacesAndNewlines).prefix(320))
    if Patterns.isForwardedMarker(head) {
        return true
    }
    // Fastmail standalone forwards use `----- Original message -----` inside `id="qt"` without `Re:`.
    if isFastmailQT(node) && !context.hasReplyHeader && Patterns.isOriginalMessageDivider(head) {
        return true
    }
    return false
}

private func hasOutlookBorderTopStyle(_ style: String) -> Bool {
    guard style.contains("border-top") else { return false }
    let compact = style.replacingOccurrences(of: " ", with: "")
    return compact.contains("border-top:solid") || compact.contains("border-top:1") || compact.contains("border-top:1.0pt")
}

private func enclosingQuoteContainer(of node: DOMNode, stopAt: DOMNode) -> DOMNode? {
    var outermost: DOMNode?
    var cur: DOMNode? = node
    while let n = cur, n !== stopAt {
        if n.tagName == "blockquote" || classifyClientContainer(n) == .wrapper {
            outermost = n
        }
        cur = n.parent
    }
    return outermost
}

// MARK: Stage 3 — Header Blocks & Stripped-Text Attribution Lines

private func stage3HeadersAndAttributions(bodyRoot: DOMNode, before limit: Int, context: CollapseContext) -> CutDecision? {
    // Walk block containers looking for:
    // (a) Mail header block (`From:` + `Sent:`/`Date:`/`To:`/`Subject:`)
    // (b) `-----Original Message-----` (replies only)
    // (c) Attribution line (`On ... wrote:` on stripped text)
    return scanForStage3Cut(in: bodyRoot, bodyRoot: bodyRoot, before: limit, context: context)
}

private func scanForStage3Cut(
    in container: DOMNode,
    bodyRoot: DOMNode,
    before limit: Int,
    context: CollapseContext
) -> CutDecision? {
    if container.isHiddenByStyle { return nil }

    let children = container.children
    var idx = 0
    /// Where the line after the last `<br>` looked at starts.
    var lineStart = 0
    while idx < children.count {
        let child = children[idx]
        if child.docOrder >= limit || context.budget.isExhausted { break }
        if child.isHiddenByStyle {
            idx += 1
            continue
        }

        // First check if a single child or a sequence of consecutive sibling children forms a header block,
        // `-----Original Message-----` divider, or attribution line.
        let childText = child.decodedText.trimmingCharacters(in: .whitespacesAndNewlines)

        // (a) Single block or multi-sibling mail header block (`From:` + `Sent:`/`Date:` + ...)
        if !childText.isEmpty && !hasDeepNestedBlockStructure(child) {
            if Patterns.startsWithFromHeader(childText) {
                let combinedHeader = collectConsecutiveHeaderText(in: children, startingAt: idx)
                if Patterns.containsMailHeaderBlock(combinedHeader) {
                    // Check if it's a forwarded message in a non-reply email
                    if !context.isLikelyReply && Patterns.isForwardedMarker(combinedHeader) {
                        idx += 1
                        continue
                    }
                    // Verify there is content after the header block (or inside the child after the header).
                    let hasContent = hasMeaningfulFollowingContent(parent: container, afterIndex: idx, stopAt: bodyRoot)
                        || Patterns.hasBodyAfterHeader(childText)
                    if hasContent,
                       !isFollowedByNonTrailingBlockquote(parent: container, afterIndex: idx, stopAt: bodyRoot),
                       !isInsideTableCellWithFollowingContent(container, stopAt: bodyRoot) {
                        let expanded = expandBackwardToQuoteStart(
                            parent: container,
                            startIndex: idx,
                            bodyRoot: bodyRoot,
                            allowForwardHeader: false
                        )
                        if passesSafetyValve(parent: expanded.parent, startIndex: expanded.index, bodyRoot: bodyRoot) {
                            return CutDecision(
                                parent: expanded.parent,
                                startChildIndex: expanded.index,
                                strategy: .headerBlock,
                                snippet: String(combinedHeader.prefix(120))
                            )
                        }
                    }
                }
            }

            // (b) `-----Original Message-----` (only when likely a reply, never standalone forward)
            if context.isLikelyReply && Patterns.isOriginalMessageDivider(childText) {
                if hasMeaningfulFollowingContent(parent: container, afterIndex: idx, stopAt: bodyRoot),
                   !isFollowedByNonTrailingBlockquote(parent: container, afterIndex: idx, stopAt: bodyRoot),
                   !isInsideTableCellWithFollowingContent(container, stopAt: bodyRoot) {
                    let expanded = expandBackwardToQuoteStart(
                        parent: container,
                        startIndex: idx,
                        bodyRoot: bodyRoot,
                        allowForwardHeader: false
                    )
                    if passesSafetyValve(parent: expanded.parent, startIndex: expanded.index, bodyRoot: bodyRoot) {
                        return CutDecision(
                            parent: expanded.parent,
                            startChildIndex: expanded.index,
                            strategy: .headerBlock,
                            snippet: String(childText.prefix(120))
                        )
                    }
                }
            }

            // (c) Stripped-text attribution line (`On ... wrote:` etc.)
            if Patterns.isAttributionLine(childText, strict: !context.isLikelyReply) {
                // Verify there is quoted content after this attribution line (inside container or after wrapper div)
                // and enforce wrapper trailing-only if followed by a `<blockquote>`!
                if hasMeaningfulFollowingContent(parent: container, afterIndex: idx, stopAt: bodyRoot) {
                    if isFollowedByNonTrailingBlockquote(parent: container, afterIndex: idx, stopAt: bodyRoot) {
                        // Interleaved reply after `On ... wrote: <blockquote>...</blockquote>`!
                        idx += 1
                        continue
                    }
                    if !isInsideTableCellWithFollowingContent(container, stopAt: bodyRoot) {
                        let expanded = expandBackwardToQuoteStart(
                            parent: container,
                            startIndex: idx,
                            bodyRoot: bodyRoot,
                            allowForwardHeader: false
                        )
                        if passesSafetyValve(parent: expanded.parent, startIndex: expanded.index, bodyRoot: bodyRoot) {
                            return CutDecision(
                                parent: expanded.parent,
                                startChildIndex: expanded.index,
                                strategy: .attributionLine,
                                snippet: String(childText.prefix(120))
                            )
                        }
                    }
                }
            }
        }

        // Also check `<br>`-separated inline lines inside `container` (e.g. `<div>Thanks!<br><br>On Mon, Alice wrote:<br>...</div>`)
        // The breaks of a run all lead to the same line, which is looked at once.
        if let tag = child.tagName, tag == "br", idx >= lineStart {
            lineStart = startOfLine(after: idx, in: children)
            if let inlineHit = checkInlineLineAfterBR(in: container, startIndex: lineStart, bodyRoot: bodyRoot, context: context) {
                return inlineHit
            }
        }

        // Recurse into child elements
        if !child.children.isEmpty {
            if let nested = scanForStage3Cut(in: child, bodyRoot: bodyRoot, before: limit, context: context) {
                return nested
            }
        }

        idx += 1
    }

    return nil
}

/// The first child after the `<br>` at `brIndex` that isn't another one or blank text.
private func startOfLine(after brIndex: Int, in children: [DOMNode]) -> Int {
    var start = brIndex + 1
    while start < children.count {
        let c = children[start]
        guard c.spend() else { break }
        if c.tagName == "br" {
            start += 1
            continue
        }
        if case .text(let t) = c.kind, TextNormalizer.stripInvisibleAndWhitespace(HTMLTokenizer.decodeHTMLEntities(t)).isEmpty {
            start += 1
            continue
        }
        break
    }
    return start
}

/// Checks if the inline run immediately following a `<br>` (up to the next `<br>` or block child)
/// is an attribution line, `-----Original Message-----`, or `From:/Sent:` header block.
private func checkInlineLineAfterBR(
    in container: DOMNode,
    startIndex startIdx: Int,
    bodyRoot: DOMNode,
    context: CollapseContext
) -> CutDecision? {
    let children = container.children
    guard startIdx < children.count else { return nil }

    // Collect the single logical line (stopping at `<br>` or block tag)
    var endIdx = startIdx
    var lineText = ""
    while endIdx < children.count {
        let c = children[endIdx]
        guard c.spend() else { return nil }
        if let tag = c.tagName, (tag == "br" || DOMBuilder.blockTags.contains(tag)) {
            break
        }
        lineText.append(c.decodedText)
        endIdx += 1
    }

    let trimmed = lineText.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return nil }

    // Check attribution line
    if Patterns.isAttributionLine(trimmed, strict: !context.isLikelyReply) {
        if hasMeaningfulFollowingContent(parent: container, afterIndex: endIdx - 1, stopAt: bodyRoot),
           !isFollowedByNonTrailingBlockquote(parent: container, afterIndex: endIdx - 1, stopAt: bodyRoot),
           !isInsideTableCellWithFollowingContent(container, stopAt: bodyRoot) {
            let expanded = expandBackwardToQuoteStart(parent: container, startIndex: startIdx, bodyRoot: bodyRoot, allowForwardHeader: false)
            if passesSafetyValve(parent: expanded.parent, startIndex: expanded.index, bodyRoot: bodyRoot) {
                return CutDecision(
                    parent: expanded.parent,
                    startChildIndex: expanded.index,
                    strategy: .attributionLine,
                    snippet: String(trimmed.prefix(120))
                )
            }
        }
    }

    // Check `-----Original Message-----`
    if context.isLikelyReply && Patterns.isOriginalMessageDivider(trimmed) {
        if hasMeaningfulFollowingContent(parent: container, afterIndex: endIdx - 1, stopAt: bodyRoot),
           !isFollowedByNonTrailingBlockquote(parent: container, afterIndex: endIdx - 1, stopAt: bodyRoot),
           !isInsideTableCellWithFollowingContent(container, stopAt: bodyRoot) {
            let expanded = expandBackwardToQuoteStart(parent: container, startIndex: startIdx, bodyRoot: bodyRoot, allowForwardHeader: false)
            if passesSafetyValve(parent: expanded.parent, startIndex: expanded.index, bodyRoot: bodyRoot) {
                return CutDecision(
                    parent: expanded.parent,
                    startChildIndex: expanded.index,
                    strategy: .headerBlock,
                    snippet: String(trimmed.prefix(120))
                )
            }
        }
    }

    // Check `From:` followed by subsequent `<br>`-separated header lines
    if Patterns.startsWithFromHeader(trimmed) {
        var multiLine = trimmed
        var probe = endIdx
        var extraLines = 0
        while probe < children.count && extraLines < 6 {
            let c = children[probe]
            guard c.spend() else { return nil }
            if c.tagName == "br" {
                multiLine.append("\n")
                extraLines += 1
            } else if let tag = c.tagName, DOMBuilder.blockTags.contains(tag) {
                break
            } else {
                multiLine.append(c.decodedText)
            }
            probe += 1
        }
        if Patterns.containsMailHeaderBlock(multiLine) {
            if !context.isLikelyReply && Patterns.isForwardedMarker(multiLine) {
                return nil
            }
            if hasMeaningfulFollowingContent(parent: container, afterIndex: endIdx - 1, stopAt: bodyRoot),
               !isFollowedByNonTrailingBlockquote(parent: container, afterIndex: endIdx - 1, stopAt: bodyRoot),
               !isInsideTableCellWithFollowingContent(container, stopAt: bodyRoot) {
                let expanded = expandBackwardToQuoteStart(parent: container, startIndex: startIdx, bodyRoot: bodyRoot, allowForwardHeader: false)
                if passesSafetyValve(parent: expanded.parent, startIndex: expanded.index, bodyRoot: bodyRoot) {
                    return CutDecision(
                        parent: expanded.parent,
                        startChildIndex: expanded.index,
                        strategy: .headerBlock,
                        snippet: String(trimmed.prefix(120))
                    )
                }
            }
        }
    }

    return nil
}

private func collectConsecutiveHeaderText(in children: [DOMNode], startingAt start: Int) -> String {
    var parts: [String] = []
    var i = start
    var count = 0
    while i < children.count && count < 6 {
        let c = children[i]
        guard c.spend() else { break }
        if c.isHiddenByStyle {
            i += 1
            continue
        }
        let t = c.decodedText.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.isEmpty {
            i += 1
            continue
        }
        parts.append(t)
        count += 1
        i += 1
    }
    return parts.joined(separator: "\n")
}

private func hasDeepNestedBlockStructure(_ node: DOMNode) -> Bool {
    // Allow simple wrappers (e.g. <div><b>From:</b>...</div> or <div><p>From:...</p><p>Sent:...</p></div>),
    // but skip huge outer wrapper divs that contain the whole email body (> 800 chars or > 8 block descendants).
    if node.decodedText.utf8.count > 800 { return true }
    return node.blockDescendantCount > 8
}

// MARK: Stage 4 — Reply-Only Trailing Blockquote Fallback

private func stage4TrailingBlockquote(bodyRoot: DOMNode, context: CollapseContext) -> CutDecision? {
    var blockquotes: [DOMNode] = []
    collectBlockquotes(in: bodyRoot, into: &blockquotes)

    for bq in blockquotes {
        if context.budget.isExhausted { break }
        guard let parent = bq.parent, let idx = parent.childIndex(of: bq) else { continue }
        // Strict trailing-only: nothing meaningful after this blockquote up to bodyRoot.
        if hasMeaningfulFollowingContent(parent: parent, afterIndex: idx, stopAt: bodyRoot) {
            continue
        }
        let expanded = expandBackwardToQuoteStart(parent: parent, startIndex: idx, bodyRoot: bodyRoot, allowForwardHeader: false)
        if passesSafetyValve(parent: expanded.parent, startIndex: expanded.index, bodyRoot: bodyRoot) {
            let preview = bq.decodedText.trimmingCharacters(in: .whitespacesAndNewlines)
            return CutDecision(
                parent: expanded.parent,
                startChildIndex: expanded.index,
                strategy: .trailingBlockquote,
                snippet: String(preview.prefix(120))
            )
        }
    }
    return nil
}

private func collectBlockquotes(in node: DOMNode, into out: inout [DOMNode]) {
    if node.isHiddenByStyle { return }
    for child in node.children {
        if child.tagName == "blockquote" {
            out.append(child)
        }
        collectBlockquotes(in: child, into: &out)
    }
}

// MARK: - DOM Navigation, Backward Expansion, Trailing-Only & Safety Valve Helpers

private func nextMeaningfulSibling(in parent: DOMNode, after index: Int) -> DOMNode? {
    guard index + 1 < parent.children.count else { return nil }
    for i in (index + 1)..<parent.children.count {
        let sib = parent.children[i]
        guard sib.spend() else { break }
        if sib.isMeaningfulVisible {
            return sib
        }
    }
    return nil
}

/// Checks if the quoted region immediately following `(parent, afterIndex)` starts with an explicit
/// quote block (`<blockquote>` — direct or wrapped in a `<div>`/`<p>` — or `>`-prefixed lines/blocks)
/// that is later followed by meaningful non-quote, non-footer reply text — i.e., an interleaved inline
/// reply (`On ... wrote: <blockquote>...</blockquote> Reply!` or `On ... wrote: <p>&gt; ...</p><p>Reply!</p>`).
private func isFollowedByNonTrailingBlockquote(parent: DOMNode, afterIndex: Int, stopAt: DOMNode) -> Bool {
    guard let (firstSib, firstParent, firstIdx) = findNextMeaningfulNode(parent: parent, afterIndex: afterIndex, stopAt: stopAt) else {
        return false
    }

    // Pattern A: Direct `<blockquote>` followed by meaningful non-quote, non-footer content.
    if firstSib.tagName == "blockquote" {
        return hasNonQuoteNonFooterFollowingContent(parent: firstParent, afterIndex: firstIdx, stopAt: stopAt)
    }

    // Pattern A2: Wrapper container (e.g. `<div><blockquote>...</blockquote><p>Reply</p></div>` or
    // `<div><blockquote>...</blockquote></div><p>Reply</p>`) starting with a `<blockquote>`.
    if let wrappedBQ = firstLeadingBlockquoteInsideWrapper(firstSib, maxDepth: 4),
       let bqParent = wrappedBQ.parent,
       let bqIdx = bqParent.childIndex(of: wrappedBQ) {
        return hasNonQuoteNonFooterFollowingContent(parent: bqParent, afterIndex: bqIdx, stopAt: stopAt)
    }

    // Pattern B: `>`-prefixed quoted block or inline `<br>`-separated `>` run followed by non-quoted prose.
    if startsWithQuotePrefixedContent(firstSib) {
        return hasUnquotedProseAfterQuoteBlock(parent: firstParent, startIndex: firstIdx, stopAt: stopAt)
    }

    return false
}

private func findNextMeaningfulNode(
    parent: DOMNode,
    afterIndex: Int,
    stopAt: DOMNode
) -> (node: DOMNode, parent: DOMNode, index: Int)? {
    if let nextSib = nextMeaningfulSibling(in: parent, after: afterIndex),
       let idx = parent.childIndex(of: nextSib) {
        return (nextSib, parent, idx)
    }
    var cur = parent
    while cur !== stopAt, let p = cur.parent {
        if let idx = p.childIndex(of: cur),
           let nextSib = nextMeaningfulSibling(in: p, after: idx),
           let nextIdx = p.childIndex(of: nextSib) {
            return (nextSib, p, nextIdx)
        }
        cur = p
    }
    return nil
}

private func firstLeadingBlockquoteInsideWrapper(_ node: DOMNode, maxDepth: Int) -> DOMNode? {
    guard maxDepth > 0 else { return nil }
    guard let tag = node.tagName, (tag == "div" || tag == "section" || tag == "article") else {
        return nil
    }
    for child in node.children {
        guard child.spend() else { break }
        if !child.isMeaningfulVisible { continue }
        if child.tagName == "blockquote" {
            return child
        }
        return firstLeadingBlockquoteInsideWrapper(child, maxDepth: maxDepth - 1)
    }
    return nil
}

private func startsWithQuotePrefixedContent(_ node: DOMNode) -> Bool {
    let trimmed = node.decodedText.trimmingCharacters(in: .whitespacesAndNewlines)
    return trimmed.hasPrefix(">")
}

private func isFooterOrSignatureOnlyNode(_ node: DOMNode) -> Bool {
    if let cached = node.cachedIsFooterOrSignatureOnly {
        return cached
    }
    if node.hasVisibleImage {
        node.cachedIsFooterOrSignatureOnly = false
        return false
    }
    var sawAny = false
    var inSignoff = false

    func checkLine(_ line: String) -> Bool {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return true }
        let norm = TextNormalizer.normalizeLine(trimmed)
        if norm.isEmpty { return true }
        sawAny = true
        if !norm.contains(where: { $0.isLetter || $0.isNumber }) {
            if norm == "-" || norm == "--" || norm == "---" { inSignoff = true }
            return true
        }
        if Patterns.isBoilerplateLine(norm)
            || Patterns.isDisclaimerOrFooterLine(norm)
            || Patterns.isContactSignatureLine(norm)
            || Patterns.isSignatureOrFooterStart(norm) {
            inSignoff = true
            return true
        }
        if inSignoff && (Patterns.isWeakAnchorLine(norm) || isBareURLOrLinkText(norm)) {
            return true
        }
        return false
    }

    let result: Bool
    if !node.hasBlockDescendant && !node.hasBRDescendant {
        result = checkLine(node.decodedText) && sawAny
    } else {
        let allFooter = node.forEachLogicalLine(checkLine)
        result = allFooter && sawAny
    }
    node.cachedIsFooterOrSignatureOnly = result
    return result
}

/// Returns `true` if any meaningful non-quote, non-footer content follows `(parent, afterIndex)` up to `stopAt`.
private func hasNonQuoteNonFooterFollowingContent(parent: DOMNode, afterIndex: Int, stopAt: DOMNode) -> Bool {
    func scanSiblings(in container: DOMNode, after idx: Int) -> Bool {
        guard idx + 1 < container.children.count else { return false }
        var inSignoff = false
        for i in (idx + 1)..<container.children.count {
            let sib = container.children[i]
            guard sib.spend() else { break }
            if !sib.isMeaningfulVisible { continue }
            if sib.tagName == "blockquote" || classifyClientContainer(sib) != nil { continue }
            if isQuotePrefixedBlock(sib.decodedText, isPreformatted: sib.tagName == "pre") { continue }
            if isFooterOrSignatureOnlyNode(sib) {
                inSignoff = true
                continue
            }
            let norm = TextNormalizer.normalizeLine(sib.decodedText)
            if !norm.contains(where: { $0.isLetter || $0.isNumber }) {
                if norm == "-" || norm == "--" || norm == "---" { inSignoff = true }
                continue
            }
            if inSignoff && (Patterns.isWeakAnchorLine(norm) || isBareURLOrLinkText(norm)) {
                continue
            }
            return true
        }
        return false
    }

    if scanSiblings(in: parent, after: afterIndex) {
        return true
    }
    var cur = parent
    while cur !== stopAt, let p = cur.parent {
        if let idx = p.childIndex(of: cur), scanSiblings(in: p, after: idx) {
            return true
        }
        cur = p
    }
    return false
}

/// Checks if a `>`-prefixed run starting at `(parent, startIndex)` is followed (either inside the same
/// node after a `<br>` or in following siblings up to `stopAt`) by non-quoted, non-footer prose.
/// Streams sibling-by-sibling with early exit instead of collecting every logical line in the tail.
private func hasUnquotedProseAfterQuoteBlock(parent: DOMNode, startIndex: Int, stopAt: DOMNode) -> Bool {
    var sawQuote = false
    var inFooterOrSignoff = false
    var stoppedAtAttachments = false

    func inspectLine(_ rawLine: String) -> Bool {
        guard parent.budget?.spend(on: rawLine) != false else { return false }
        let trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return false }
        if trimmed.hasPrefix(">") {
            sawQuote = true
            inFooterOrSignoff = false
            return false
        }
        let norm = TextNormalizer.normalizeLine(trimmed)
        if !trimmed.contains(where: { $0.isLetter || $0.isNumber }) {
            if norm == "-" || norm == "--" || norm == "---" {
                inFooterOrSignoff = true
            }
            return false
        }
        let lower = trimmed.lowercased()
        if lower == "attachments:" {
            stoppedAtAttachments = true
            return false
        }
        if lower.hasPrefix("<http://") || lower.hasPrefix("<https://") || lower.hasPrefix("http://") || lower.hasPrefix("https://") {
            return false
        }
        if sawQuote {
            if Patterns.isDisclaimerOrFooterLine(norm)
                || Patterns.isContactSignatureLine(norm)
                || Patterns.isSignatureOrFooterStart(norm) {
                inFooterOrSignoff = true
                return false
            }
            if inFooterOrSignoff && (Patterns.isWeakAnchorLine(norm) || Patterns.isBoilerplateLine(norm)) {
                return false
            }
            return true
        }
        return false
    }

    func inspectNode(_ sib: DOMNode) -> Bool {
        guard sib.spend() else { return false }
        if sib.isHiddenByStyle { return false }
        if sib.tagName == "blockquote" || classifyClientContainer(sib) != nil {
            sawQuote = true
            inFooterOrSignoff = false
            return false
        }
        if sawQuote && isFooterOrSignatureOnlyNode(sib) {
            inFooterOrSignoff = true
            return false
        }
        if !sib.hasBlockDescendant && !sib.hasBRDescendant {
            return inspectLine(sib.decodedText)
        }
        var foundProse = false
        _ = sib.forEachLogicalLine { line in
            foundProse = inspectLine(line)
            return !foundProse && !stoppedAtAttachments && sib.hasBudget
        }
        return foundProse
    }

    for i in startIndex..<parent.children.count {
        guard parent.hasBudget else { return false }
        if inspectNode(parent.children[i]) { return true }
        if stoppedAtAttachments { return false }
    }
    var cur = parent
    while cur !== stopAt, let p = cur.parent {
        if let idx = p.childIndex(of: cur), idx + 1 < p.children.count {
            for i in (idx + 1)..<p.children.count {
                guard parent.hasBudget else { return false }
                if inspectNode(p.children[i]) { return true }
                if stoppedAtAttachments { return false }
            }
        }
        cur = p
    }
    return false
}

/// Prevents cutting across unrelated sibling cells inside a multi-cell layout table (e.g., newsletter sidebars).
private func isInsideTableCellWithFollowingContent(_ node: DOMNode, stopAt: DOMNode) -> Bool {
    var cur: DOMNode? = node
    while let n = cur, n !== stopAt {
        if let tag = n.tagName, (tag == "td" || tag == "th") {
            if let tr = n.parent, let idx = tr.childIndex(of: n),
               nextMeaningfulSibling(in: tr, after: idx) != nil {
                return true
            }
        }
        cur = n.parent
    }
    return false
}

/// Returns true if any sibling after `afterIndex` in `parent`, OR any following sibling of an ancestor up to `stopAt`,
/// has meaningful visible content.
private func hasMeaningfulFollowingContent(parent: DOMNode, afterIndex: Int, stopAt: DOMNode) -> Bool {
    if afterIndex + 1 < parent.children.count {
        for i in (afterIndex + 1)..<parent.children.count {
            guard parent.children[i].spend() else { break }
            if parent.children[i].isMeaningfulVisible {
                return true
            }
        }
    }
    return hasMeaningfulAncestorFollowingContent(of: parent, stopAt: stopAt)
}

private func hasMeaningfulAncestorFollowingContent(of node: DOMNode, stopAt: DOMNode) -> Bool {
    var cur = node
    while cur !== stopAt, let p = cur.parent {
        if let idx = p.childIndex(of: cur), idx + 1 < p.children.count {
            for i in (idx + 1)..<p.children.count {
                guard p.children[i].spend() else { break }
                if p.children[i].isMeaningfulVisible {
                    return true
                }
            }
        }
        cur = p
    }
    return false
}

private func hasNonQuoteAncestorFollowingContent(of node: DOMNode, stopAt: DOMNode) -> Bool {
    guard hasMeaningfulAncestorFollowingContent(of: node, stopAt: stopAt) else { return false }
    return !ancestorFollowingContentIsOnlyQuote(of: node, stopAt: stopAt)
}

private func ancestorFollowingContentIsOnlyQuote(of node: DOMNode, stopAt: DOMNode) -> Bool {
    var cur = node
    while cur !== stopAt, let p = cur.parent {
        if let idx = p.childIndex(of: cur), idx + 1 < p.children.count {
            for i in (idx + 1)..<p.children.count {
                let sib = p.children[i]
                guard sib.spend() else { break }
                if !sib.isMeaningfulVisible { continue }
                if sib.tagName == "blockquote" || classifyClientContainer(sib) != nil {
                    continue
                }
                return false
            }
        }
        cur = p
    }
    return true
}

/// Checks whether anything meaningful remains AFTER the entire cut region (used after backward expansion).
private func hasMeaningfulFollowingContentAfterCut(parent: DOMNode, startIndex: Int, stopAt: DOMNode) -> Bool {
    // Everything in `parent.children[startIndex...]` will be cut.
    // We only need to check ancestor following siblings above `parent`!
    return hasNonQuoteAncestorFollowingContent(of: parent, stopAt: stopAt)
}

/// Checks if a quote cue directly precedes `(parent, startIndex)`.
private func hasPrecedingQuoteCue(parent: DOMNode, startIndex: Int, bodyRoot: DOMNode) -> Bool {
    let expanded = expandBackwardToQuoteStart(parent: parent, startIndex: startIndex, bodyRoot: bodyRoot, allowForwardHeader: true)
    return expanded.parent !== parent || expanded.index < startIndex
}

/// Walks backward across preceding siblings (and climbs out of wrapper divs if at index 0)
/// to absorb attribution lines (`On ... wrote:`), header blocks (`From:/Sent:`), `<hr>`,
/// Outlook `#divRplyFwdMsg`/`#appendonsend`, `-----Original Message-----`, and horizontal divider lines.
private func expandBackwardToQuoteStart(
    parent: DOMNode,
    startIndex: Int,
    bodyRoot: DOMNode,
    allowForwardHeader: Bool
) -> (parent: DOMNode, index: Int) {
    var curParent = parent
    var curIndex = startIndex

    while true {
        // First absorb matching preceding siblings in `curParent`.
        var absorbed = false
        var probe = curIndex - 1
        var skippedIgnorable = 0

        while probe >= 0 {
            let sib = curParent.children[probe]
            guard sib.spend() else { break }

            // Skip ignorable whitespace / <br> / comments / hidden nodes while looking for an attribution/header.
            if isIgnorableSeparatorNode(sib) {
                if sib.tagName == "hr" || sib.idValue.lowercased() == "appendonsend" || isVisualDividerDiv(sib) {
                    // Actively absorb <hr> and #appendonsend!
                    curIndex = probe
                    absorbed = true
                }
                skippedIgnorable += 1
                probe -= 1
                continue
            }

            // Check if this preceding sibling is a quote header/attribution/divider that belongs to the quote!
            if shouldAbsorbPrecedingSibling(sib, allowForwardHeader: allowForwardHeader) {
                curIndex = probe
                absorbed = true
                probe -= 1
                continue
            }

            // Check if `sib` is an inline run (text/span/a before `<br>`) forming an attribution line or header line
            // e.g. `<div>Thanks!<br><br>On Mon, <a href="mailto:a@b">Alice</a> wrote:<br><blockquote>...</blockquote></div>`
            if let inlineRunStart = findAbsorbableInlineRunEndingAt(probe, in: curParent, allowForwardHeader: allowForwardHeader) {
                curIndex = inlineRunStart
                absorbed = true
                probe = inlineRunStart - 1
                continue
            }

            // Stop scanning backward as soon as we hit genuine pre-quote body content.
            break
        }

        // If nothing meaningful remains BEFORE `curIndex` inside `curParent`, and `curParent` is NOT `bodyRoot`,
        // climb up to `curParent.parent` so we can absorb preceding siblings outside a wrapper `<div>`!
        if curParent !== bodyRoot,
           let grandParent = curParent.parent,
           let parentIdx = grandParent.childIndex(of: curParent),
           !hasMeaningfulContent(in: curParent.children[0..<curIndex]) {
            curParent = grandParent
            curIndex = parentIdx
            continue
        }

        if !absorbed {
            break
        }
    }

    return (curParent, curIndex)
}

private func isIgnorableSeparatorNode(_ node: DOMNode) -> Bool {
    if node.isHiddenByStyle { return true }
    if let tag = node.tagName {
        if tag == "br" || tag == "hr" { return true }
        if node.idValue.lowercased() == "appendonsend" { return true }
        if isVisualDividerDiv(node) { return true }
        return !node.isMeaningfulVisible
    }
    if case .text = node.kind {
        return !node.hasVisibleText
    }
    return true
}

private func isVisualDividerDiv(_ node: DOMNode) -> Bool {
    guard let tag = node.tagName, (tag == "div" || tag == "p") else { return false }
    if node.hasVisibleImage { return false }
    let text = node.decodedText.trimmingCharacters(in: .whitespacesAndNewlines)
    if text.isEmpty && (node.styleValue.contains("border-top") || node.styleValue.contains("border-bottom")) {
        return true
    }
    // Underscore / dash horizontal rule text like `________________________________`
    if text.count >= 10 && text.allSatisfy({ $0 == "_" || $0 == "-" || $0 == "─" || $0 == "—" || $0.isWhitespace }) {
        return true
    }
    return false
}

private func shouldAbsorbPrecedingSibling(_ node: DOMNode, allowForwardHeader: Bool) -> Bool {
    // Don't accidentally swallow a huge container holding the user's reply.
    let text = node.decodedText.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !text.isEmpty, text.count <= 600 else { return false }

    if let kind = classifyClientContainer(node), kind == .dividerPrefix {
        return true
    }
    if node.classList.contains(where: { $0.lowercased() == "gmail_attr" }) {
        return true
    }
    if Patterns.isAttributionLine(text, strict: false) {
        return true
    }
    if Patterns.isOriginalMessageDivider(text) {
        return true
    }
    if allowForwardHeader && Patterns.isForwardedMarker(text) {
        return true
    }
    if Patterns.containsMailHeaderBlock(text) || Patterns.isSingleMailHeaderLine(text) {
        return true
    }
    if isVisualDividerDiv(node) {
        return true
    }
    return false
}

/// Walks backward across an inline run (text / `<a>` / `<span>` / `<b>` / `<font>`) ending at `endIndex`
/// up to the previous `<br>` or block sibling. If the run's stripped text is an attribution/header/divider,
/// returns the start index of the run.
private func findAbsorbableInlineRunEndingAt(
    _ endIndex: Int,
    in parent: DOMNode,
    allowForwardHeader: Bool
) -> Int? {
    let endNode = parent.children[endIndex]
    if let tag = endNode.tagName, DOMBuilder.blockTags.contains(tag) {
        return nil
    }

    var start = endIndex
    while start > 0 {
        let prev = parent.children[start - 1]
        guard prev.spend() else { return nil }
        if let tag = prev.tagName, (tag == "br" || tag == "hr" || DOMBuilder.blockTags.contains(tag)) {
            break
        }
        start -= 1
    }

    var combined = ""
    for i in start...endIndex {
        combined.append(parent.children[i].decodedText)
    }
    let trimmed = combined.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty, trimmed.count <= 400 else { return nil }

    if Patterns.isAttributionLine(trimmed, strict: false)
        || Patterns.isOriginalMessageDivider(trimmed)
        || Patterns.isSingleMailHeaderLine(trimmed)
        || (allowForwardHeader && Patterns.isForwardedMarker(trimmed)) {
        return start
    }
    return nil
}

private func hasMeaningfulContent(in slice: ArraySlice<DOMNode>) -> Bool {
    for node in slice {
        guard node.spend() else { break }
        if node.isMeaningfulVisible { return true }
    }
    return false
}

/// Checks without mutating the DOM whether meaningful visible content exists BEFORE `(parent, startIndex)`.
private func passesSafetyValve(parent: DOMNode, startIndex: Int, bodyRoot: DOMNode) -> Bool {
    // Any meaningful sibling before `startIndex` in `parent`?
    for i in 0..<startIndex {
        guard parent.children[i].spend() else { break }
        if parent.children[i].isMeaningfulVisible {
            return true
        }
    }
    // Walk up ancestors to `bodyRoot` checking preceding siblings at every level.
    var cur = parent
    while cur !== bodyRoot, let p = cur.parent {
        if let idx = p.childIndex(of: cur) {
            for i in 0..<idx {
                guard p.children[i].spend() else { break }
                if p.children[i].isMeaningfulVisible {
                    return true
                }
            }
        }
        cur = p
    }
    return false
}

/// Marks the cut region and any trailing ancestor quote siblings as excluded, and cleans trailing blank breaks.
private func applyCut(_ cut: CutDecision, within bodyRoot: DOMNode) {
    // 1. Exclude `cut.parent.children[cut.startChildIndex...]`
    for i in cut.startChildIndex..<cut.parent.children.count {
        cut.parent.children[i].excluded = true
    }

    // 2. Also exclude any following siblings of ancestors up to `bodyRoot` (they are either empty or quote siblings).
    var cur = cut.parent
    while cur !== bodyRoot, let p = cur.parent {
        if let idx = p.childIndex(of: cur), idx + 1 < p.children.count {
            for i in (idx + 1)..<p.children.count {
                p.children[i].excluded = true
            }
        }
        cur = p
    }

    // 3. Trim trailing empty whitespace / `<br>` / `<hr>` / empty wrapper elements immediately before the cut
    // so there isn't a huge empty gap above the `•••` pill.
    trimTrailingBlankNodes(in: bodyRoot)
}

private func trimTrailingBlankNodes(in node: DOMNode) {
    var idx = node.children.count - 1
    while idx >= 0 {
        let child = node.children[idx]
        if child.excluded {
            idx -= 1
            continue
        }
        if child.isHiddenByStyle {
            idx -= 1
            continue
        }
        if !child.hasRemainingMeaningfulContent() {
            // Preserve `<style>` / `<head>` / comments; only hide blank visible spacers (`<br>`, `<hr>`, empty `<div>`/`<p>`, whitespace).
            if let tag = child.tagName {
                if tag == "head" || tag == "style" || tag == "meta" || tag == "link" {
                    idx -= 1
                    continue
                }
                child.excluded = true
                idx -= 1
                continue
            } else if case .text = child.kind {
                child.excluded = true
                idx -= 1
                continue
            }
            idx -= 1
            continue
        }

        // Recurse into the last remaining meaningful container to trim trailing `<br>`s inside it.
        if let tag = child.tagName, DOMBuilder.blockTags.contains(tag) {
            trimTrailingBlankNodes(in: child)
        }
        break
    }
}
