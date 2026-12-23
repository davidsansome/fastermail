import Foundation

// MARK: - Public Types

/// Minimal context from an earlier message in the same thread used for Stage 1 thread-aware quote matching.
public struct PriorThreadMessage: Sendable, Equatable {
    public let id: String
    public let textBody: String?
    public let htmlBody: String?
    public let senderEmail: String?
    public let subject: String?

    public init(
        id: String,
        textBody: String? = nil,
        htmlBody: String? = nil,
        senderEmail: String? = nil,
        subject: String? = nil
    ) {
        self.id = id
        self.textBody = textBody
        self.htmlBody = htmlBody
        self.senderEmail = senderEmail
        self.subject = subject
    }
}

/// Input to ``QuotedTextCollapser``.
public struct QuoteCollapseInput: Sendable, Equatable {
    public let htmlBody: String?
    public let textBody: String?
    public let subject: String?
    public let senderEmail: String?
    /// True when the email has reply metadata (`In-Reply-To`, `References`, or is not the first message in a thread).
    public let hasReplyHeader: Bool
    /// Earlier messages in the same thread (chronological order, oldest to newest).
    public let priorMessages: [PriorThreadMessage]

    public init(
        htmlBody: String? = nil,
        textBody: String? = nil,
        subject: String? = nil,
        senderEmail: String? = nil,
        hasReplyHeader: Bool = false,
        priorMessages: [PriorThreadMessage] = []
    ) {
        self.htmlBody = htmlBody
        self.textBody = textBody
        self.subject = subject
        self.senderEmail = senderEmail
        self.hasReplyHeader = hasReplyHeader
        self.priorMessages = priorMessages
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
    public let expandedHTML: String?
    public let quotedHTML: String?
    public let collapsedPlainText: String?
    public let expandedPlainText: String?
    public let quotedPlainText: String?
    public let strategy: QuoteDetectionStrategy
    /// Short diagnostic snippet around the detected cut point (for testing/auditing).
    public let matchedSnippet: String?

    public init(
        hasQuotedText: Bool,
        collapsedHTML: String?,
        expandedHTML: String?,
        quotedHTML: String? = nil,
        collapsedPlainText: String?,
        expandedPlainText: String?,
        quotedPlainText: String? = nil,
        strategy: QuoteDetectionStrategy,
        matchedSnippet: String? = nil
    ) {
        self.hasQuotedText = hasQuotedText
        self.collapsedHTML = collapsedHTML
        self.expandedHTML = expandedHTML
        self.quotedHTML = quotedHTML
        self.collapsedPlainText = collapsedPlainText
        self.expandedPlainText = expandedPlainText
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

    public static func collapse(_ input: QuoteCollapseInput) -> QuotedTextCollapseResult {
        if let html = input.htmlBody, !html.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return collapseHTML(
                html,
                subject: input.subject,
                senderEmail: input.senderEmail,
                hasReplyHeader: input.hasReplyHeader,
                priorMessages: input.priorMessages
            )
        }
        if let text = input.textBody, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return collapsePlainText(
                text,
                subject: input.subject,
                senderEmail: input.senderEmail,
                hasReplyHeader: input.hasReplyHeader,
                priorMessages: input.priorMessages
            )
        }
        return QuotedTextCollapseResult(
            hasQuotedText: false,
            collapsedHTML: input.htmlBody,
            expandedHTML: input.htmlBody,
            collapsedPlainText: input.textBody,
            expandedPlainText: input.textBody,
            strategy: .none
        )
    }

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
                expandedHTML: rawHTML,
                collapsedPlainText: nil,
                expandedPlainText: nil,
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
                expandedHTML: rawHTML,
                collapsedPlainText: nil,
                expandedPlainText: nil,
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
                expandedHTML: rawHTML,
                collapsedPlainText: nil,
                expandedPlainText: nil,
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
            expandedHTML: rawHTML,
            quotedHTML: quotedOnly.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : quotedOnly,
            collapsedPlainText: nil,
            expandedPlainText: nil,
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
                expandedHTML: nil,
                collapsedPlainText: normalized,
                expandedPlainText: normalized,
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
                    expandedHTML: nil,
                    collapsedPlainText: visiblePart,
                    expandedPlainText: normalized,
                    quotedPlainText: quotedPart.isEmpty ? nil : quotedPart,
                    strategy: decision.strategy,
                    matchedSnippet: decision.snippet
                )
            }
        }

        return QuotedTextCollapseResult(
            hasQuotedText: false,
            collapsedHTML: nil,
            expandedHTML: nil,
            collapsedPlainText: normalized,
            expandedPlainText: normalized,
            strategy: .none
        )
    }
}

// MARK: - Work Budget

/// Several searches look back or ahead over siblings or lines, and run once for every line that
/// could start a quote. A sender can make all of them such lines, which is quadratic, so the
/// searches share this allowance, which grows with the message. Real mail uses a small part of it.
/// Past it, searching stops, and `search` gives up a cut not yet found.
private final class WorkBudget {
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
private func search<Cut>(_ budget: WorkBudget, _ stages: (Cut?) -> Cut?...) -> Cut? {
    var cut: Cut?
    for stage in stages {
        let next = stage(cut)
        if budget.isExhausted { return cut }
        cut = next
    }
    return cut
}

// MARK: - Context & Prior Message Indexing

private struct PriorAnchor {
    let normalized: String
    let isSignatureOrFooter: Bool
    let isWeakAnchor: Bool
    let isSameSender: Bool
    let messageIndex: Int
}

private struct CollapseContext {
    let subject: String
    let senderEmail: String?
    let subjectIsReply: Bool
    let subjectIsForward: Bool
    let hasReplyHeader: Bool
    let priorMessages: [PriorThreadMessage]
    let isStandaloneForward: Bool
    let isLikelyReply: Bool
    let priorAnchors: [PriorAnchor]
    let priorAnchorSet: Set<String>
    let priorSenderEmails: Set<String>
    let budget = WorkBudget()

    init(subject: String?, senderEmail: String?, hasReplyHeader: Bool, priorMessages: [PriorThreadMessage]) {
        let subj = (subject ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        self.subject = subj
        let normalizedSender = senderEmail.flatMap(Self.extractCanonicalEmail)
        self.senderEmail = normalizedSender
        let prefix = Self.detectSubjectPrefix(subj)
        self.subjectIsReply = (prefix == .reply)
        self.subjectIsForward = (prefix == .forward)
        self.hasReplyHeader = hasReplyHeader
        self.priorMessages = priorMessages
        self.isStandaloneForward = self.subjectIsForward && priorMessages.isEmpty
        self.isLikelyReply = !priorMessages.isEmpty || hasReplyHeader || self.subjectIsReply

        var anchors: [PriorAnchor] = []
        var anchorSet: Set<String> = []
        var emails: Set<String> = []

        for (msgIdx, msg) in priorMessages.enumerated() {
            if anchors.count >= 600 { break }
            let priorEmail = msg.senderEmail.flatMap(Self.extractCanonicalEmail)
            if let priorEmail, !priorEmail.isEmpty {
                emails.insert(priorEmail)
            }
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
        self.priorSenderEmails = emails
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

// MARK: - Lightweight Balanced DOM Tree

private final class DOMNode {
    enum Kind {
        case document
        case doctype(String)
        case comment(String)
        case text(String)
        case element(name: String, attributes: [HTMLAttribute], selfClosing: Bool)
        case rawTextElement(name: String, attributes: [HTMLAttribute], content: String)
    }

    let kind: Kind
    weak var parent: DOMNode?
    var indexInParent: Int = 0
    var children: [DOMNode] = []
    var excluded: Bool = false

    // Computed metrics (populated once by computeMetrics())
    var docOrder: Int = 0
    /// Capped at 1024 chars on non-leaf containers to guarantee O(N) time and memory on huge emails.
    var decodedText: String = ""
    var hasVisibleText: Bool = false
    var hasVisibleImage: Bool = false
    var isHiddenByStyle: Bool = false
    var hasBlockDescendant: Bool = false
    var hasBRDescendant: Bool = false
    var blockDescendantCount: Int = 0
    var cachedContainerKind: ContainerKind? = nil
    var cachedIsFooterOrSignatureOnly: Bool? = nil
    /// The message's, shared by its nodes so that the searches over them needn't pass it along.
    var budget: WorkBudget?

    /// Charges a search for looking at this node.
    func spend() -> Bool {
        budget?.spend(on: decodedText) ?? true
    }

    var hasBudget: Bool { budget?.isExhausted != true }

    init(kind: Kind) {
        self.kind = kind
    }

    var tagName: String? {
        switch kind {
        case .element(let name, _, _), .rawTextElement(let name, _, _):
            return name
        default:
            return nil
        }
    }

    var attributes: [HTMLAttribute] {
        switch kind {
        case .element(_, let attrs, _), .rawTextElement(_, let attrs, _):
            return attrs
        default:
            return []
        }
    }

    func attributeValue(_ name: String) -> String? {
        for attr in attributes where attr.name == name {
            return attr.value
        }
        return nil
    }

    var idValue: String {
        (attributeValue("id") ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var classList: [String] {
        guard let cls = attributeValue("class"), !cls.isEmpty else { return [] }
        return cls.split(whereSeparator: { $0.isWhitespace }).map(String.init)
    }

    var styleValue: String {
        (attributeValue("style") ?? "").lowercased()
    }

    func appendChild(_ child: DOMNode) {
        child.parent = self
        child.indexInParent = children.count
        children.append(child)
    }

    func childIndex(of target: DOMNode) -> Int? {
        guard target.parent === self,
              target.indexInParent < children.count,
              children[target.indexInParent] === target else {
            return children.firstIndex(where: { $0 === target })
        }
        return target.indexInParent
    }

    var isMeaningfulVisible: Bool {
        !isHiddenByStyle && (hasVisibleText || hasVisibleImage)
    }

    /// Computes visibility, document order, and stripped text metrics bottom-up.
    func computeMetrics(nextOrder: inout Int, budget: WorkBudget) {
        self.budget = budget
        docOrder = nextOrder
        nextOrder += 1
        switch kind {
        case .doctype, .comment:
            isHiddenByStyle = true
            hasVisibleText = false
            hasVisibleImage = false
            decodedText = ""
            return

        case .rawTextElement:
            // <style>, <script>, <title>, etc. are non-visible metadata/styling
            isHiddenByStyle = true
            hasVisibleText = false
            hasVisibleImage = false
            decodedText = ""
            return

        case .text(let raw):
            let decoded = HTMLTokenizer.decodeHTMLEntities(raw)
            decodedText = decoded
            hasVisibleText = !TextNormalizer.stripInvisibleAndWhitespace(decoded).isEmpty
            hasVisibleImage = false
            isHiddenByStyle = false
            return

        case .document:
            var joined = ""
            var anyText = false
            var anyImg = false
            for child in children {
                child.computeMetrics(nextOrder: &nextOrder, budget: budget)
                if !child.isHiddenByStyle {
                    if child.hasVisibleText { anyText = true }
                    if child.hasVisibleImage { anyImg = true }
                    if joined.utf8.count < 1024 && !child.decodedText.isEmpty {
                        joined.append(child.decodedText)
                    }
                }
            }
            hasVisibleText = anyText
            hasVisibleImage = anyImg
            decodedText = joined.utf8.count > 1024 ? String(joined.prefix(1024)) : joined
            isHiddenByStyle = false
            cachedContainerKind = nil

        case .element(let name, _, _):
            if name == "head" || name == "style" || name == "script" || name == "meta" || name == "link" || name == "title" {
                isHiddenByStyle = true
                hasVisibleText = false
                hasVisibleImage = false
                decodedText = ""
                return
            }

            if Self.hasHiddenInlineStyle(styleValue) || attributeValue("hidden") != nil {
                isHiddenByStyle = true
                hasVisibleText = false
                hasVisibleImage = false
                decodedText = ""
                return
            }

            if name == "img" {
                isHiddenByStyle = false
                hasVisibleText = false
                // Ignore 1x1 tracking pixels for safety-valve visibility checks
                hasVisibleImage = !isLikelyTrackingPixel()
                decodedText = ""
                return
            }

            if name == "br" {
                isHiddenByStyle = false
                hasVisibleText = false
                hasVisibleImage = false
                decodedText = "\n"
                return
            }

            if name == "hr" {
                isHiddenByStyle = false
                hasVisibleText = false
                hasVisibleImage = false
                decodedText = "\n"
                return
            }

            var joined = ""
            var anyText = false
            var anyImg = false
            var anyBlockDesc = false
            var anyBRDesc = false
            var blockCount = 0
            for child in children {
                child.computeMetrics(nextOrder: &nextOrder, budget: budget)
                if let childTag = child.tagName {
                    if childTag == "br" { anyBRDesc = true }
                    if DOMBuilder.blockTags.contains(childTag) {
                        anyBlockDesc = true
                        if blockCount < 16 { blockCount += 1 }
                    }
                }
                if child.hasBlockDescendant { anyBlockDesc = true }
                if child.hasBRDescendant { anyBRDesc = true }
                if blockCount < 16 { blockCount = min(16, blockCount + child.blockDescendantCount) }
                if !child.isHiddenByStyle {
                    if child.hasVisibleText { anyText = true }
                    if child.hasVisibleImage { anyImg = true }
                    if joined.utf8.count < 1024 && !child.decodedText.isEmpty {
                        joined.append(child.decodedText)
                    }
                }
            }
            isHiddenByStyle = false
            hasVisibleText = anyText
            hasVisibleImage = anyImg
            hasBlockDescendant = anyBlockDesc
            hasBRDescendant = anyBRDesc
            blockDescendantCount = blockCount
            let capped = joined.utf8.count > 1024 ? String(joined.prefix(1024)) : joined
            if DOMBuilder.blockTags.contains(name) {
                decodedText = "\n" + capped + "\n"
            } else {
                decodedText = capped
            }
            cachedContainerKind = computeClientContainerKind(self)
        }
    }

    private func isLikelyTrackingPixel() -> Bool {
        if let w = attributeValue("width").flatMap({ Int($0.trimmingCharacters(in: CharacterSet.decimalDigits.inverted)) }),
           let h = attributeValue("height").flatMap({ Int($0.trimmingCharacters(in: CharacterSet.decimalDigits.inverted)) }),
           w <= 2 && h <= 2 {
            return true
        }
        return false
    }

    private static func hasHiddenInlineStyle(_ style: String) -> Bool {
        guard !style.isEmpty else { return false }
        let compact = style.replacingOccurrences(of: " ", with: "")
        // `String.contains` goes by characters and is slow; without the bytes it can't match.
        func has(_ needle: StaticString) -> Bool {
            compact.containsBytes(needle) && compact.contains("\(needle)")
        }
        if has("display:none") { return true }
        if has("visibility:hidden") { return true }
        if has("mso-hide:all") && has("max-height:0") { return true }
        if has("font-size:0") && has("max-height:0") { return true }
        return false
    }

    /// Gives `take` each logical line in turn until it says to stop, charging every node read, so that
    /// an early answer doesn't cost the whole subtree. Returns `false` if it stopped early.
    func forEachLogicalLine(_ take: (String) -> Bool) -> Bool {
        var lines: [String] = []
        let readAll = collectLogicalLines(into: &lines) { node, lines in
            guard node.spend() else { return false }
            // All but the last line are complete.
            guard lines.count > 1 else { return true }
            let goOn = lines.dropLast().allSatisfy(take)
            lines.removeFirst(lines.count - 1)
            return goOn
        }
        return readAll && lines.allSatisfy(take)
    }

    /// Collects logical text lines (splitting on block boundaries and `<br>`), as long as `goOn` returns
    /// `true` for each node about to be read.
    @discardableResult
    func collectLogicalLines(
        into out: inout [String], while goOn: (DOMNode, inout [String]) -> Bool = { _, _ in true }
    ) -> Bool {
        if isHiddenByStyle { return true }
        guard goOn(self, &out) else { return false }
        switch kind {
        case .text(let raw):
            let decoded = HTMLTokenizer.decodeHTMLEntities(raw)
            appendInlineText(decoded, into: &out)
        case .element(let name, _, _):
            if name == "head" || name == "style" || name == "script" { return true }
            if name == "br" || name == "hr" {
                out.append("")
                return true
            }
            let isBlock = DOMBuilder.blockTags.contains(name)
            if isBlock { out.append("") }
            for child in children {
                guard child.collectLogicalLines(into: &out, while: goOn) else { return false }
            }
            if isBlock { out.append("") }
        case .document:
            for child in children {
                guard child.collectLogicalLines(into: &out, while: goOn) else { return false }
            }
        default:
            break
        }
        return true
    }

    private func appendInlineText(_ text: String, into out: inout [String]) {
        let normalized = text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let pieces = normalized.components(separatedBy: "\n")
        for (idx, piece) in pieces.enumerated() {
            if idx == 0 {
                if out.isEmpty {
                    out.append(piece)
                } else {
                    out[out.count - 1].append(piece)
                }
            } else {
                out.append(piece)
            }
        }
    }

    func serializeExcludingCut() -> String {
        var tokens: [HTMLToken] = []
        collectTokens(into: &tokens)
        return HTMLTokenizer.serialize(tokens)
    }

    /// Serializes only the excluded (quoted) subtrees in document order so callers can render
    /// quoted replies inside an inline collapsible container without duplicating the main body.
    func serializeCutOnly() -> String {
        var tokens: [HTMLToken] = []
        collectCutTokens(into: &tokens, insideCut: false)
        return HTMLTokenizer.serialize(tokens)
    }

    private func collectCutTokens(into tokens: inout [HTMLToken], insideCut: Bool) {
        let nowInside = insideCut || excluded
        if !nowInside {
            for child in children {
                child.collectCutTokens(into: &tokens, insideCut: false)
            }
            return
        }
        switch kind {
        case .document:
            for child in children {
                child.collectCutTokens(into: &tokens, insideCut: true)
            }
        case .doctype(let raw):
            tokens.append(.doctype(raw))
        case .comment(let body):
            tokens.append(.comment(body))
        case .text(let t):
            tokens.append(.text(t))
        case .rawTextElement(let name, let attrs, let content):
            tokens.append(.rawTextElement(name: name, attributes: attrs, content: content))
        case .element(let name, let attrs, let selfClosing):
            tokens.append(.startTag(name: name, attributes: attrs, selfClosing: selfClosing))
            if !DOMBuilder.voidTags.contains(name) && !selfClosing {
                for child in children {
                    child.collectCutTokens(into: &tokens, insideCut: true)
                }
                tokens.append(.endTag(name: name))
            }
        }
    }

    private func collectTokens(into tokens: inout [HTMLToken]) {
        if excluded { return }
        switch kind {
        case .document:
            for child in children {
                child.collectTokens(into: &tokens)
            }
        case .doctype(let raw):
            tokens.append(.doctype(raw))
        case .comment(let body):
            tokens.append(.comment(body))
        case .text(let t):
            tokens.append(.text(t))
        case .rawTextElement(let name, let attrs, let content):
            tokens.append(.rawTextElement(name: name, attributes: attrs, content: content))
        case .element(let name, let attrs, let selfClosing):
            tokens.append(.startTag(name: name, attributes: attrs, selfClosing: selfClosing))
            if !DOMBuilder.voidTags.contains(name) && !selfClosing {
                for child in children {
                    child.collectTokens(into: &tokens)
                }
                tokens.append(.endTag(name: name))
            }
        }
    }

    /// Recomputes whether any non-excluded visible content remains in this subtree.
    func hasRemainingMeaningfulContent() -> Bool {
        if excluded || isHiddenByStyle { return false }
        switch kind {
        case .text:
            return hasVisibleText
        case .element(let name, _, _):
            if name == "img" { return hasVisibleImage }
            if name == "br" || name == "hr" { return false }
            for child in children {
                if child.hasRemainingMeaningfulContent() { return true }
            }
            return false
        case .document:
            for child in children {
                if child.hasRemainingMeaningfulContent() { return true }
            }
            return false
        default:
            return false
        }
    }
}

private enum DOMBuilder {
    static let voidTags: Set<String> = [
        "area", "base", "br", "col", "embed", "hr", "img", "input",
        "link", "meta", "param", "source", "track", "wbr"
    ]

    static let blockTags: Set<String> = [
        "address", "article", "aside", "blockquote", "dd", "details", "dialog",
        "div", "dl", "dt", "fieldset", "figcaption", "figure", "footer", "form",
        "h1", "h2", "h3", "h4", "h5", "h6", "header", "hr", "li", "main", "nav",
        "ol", "p", "pre", "section", "table", "tbody", "td", "tfoot", "th", "thead", "tr", "ul"
    ]

    private static let pClosingTags: Set<String> = [
        "address", "article", "aside", "blockquote", "div", "dl", "fieldset",
        "footer", "form", "h1", "h2", "h3", "h4", "h5", "h6", "header", "hr",
        "main", "nav", "ol", "p", "pre", "section", "table", "ul"
    ]

    /// Maximum DOM nesting depth permitted before failing closed to prevent stack overflow
    /// on maliciously or pathologically nested HTML on constrained background executor stacks.
    static let maxNestingDepth = 256

    static func build(from tokens: [HTMLToken]) -> DOMNode? {
        let root = DOMNode(kind: .document)
        var stack: [DOMNode] = [root]

        for token in tokens {
            let current = stack.last!
            switch token {
            case .doctype(let raw):
                current.appendChild(DOMNode(kind: .doctype(raw)))
            case .comment(let body):
                current.appendChild(DOMNode(kind: .comment(body)))
            case .text(let str):
                current.appendChild(DOMNode(kind: .text(str)))
            case .rawTextElement(let name, let attrs, let content):
                current.appendChild(DOMNode(kind: .rawTextElement(name: name, attributes: attrs, content: content)))
            case .startTag(let name, let attrs, let selfClosing):
                // Handle common HTML5 implicit closures to avoid misnested trees in Outlook/Gmail HTML.
                if pClosingTags.contains(name), stack.last?.tagName == "p" {
                    stack.removeLast()
                } else if name == "li", stack.last?.tagName == "li" {
                    stack.removeLast()
                } else if (name == "td" || name == "th"), let top = stack.last?.tagName, (top == "td" || top == "th") {
                    stack.removeLast()
                } else if name == "tr" {
                    while let top = stack.last?.tagName, (top == "td" || top == "th" || top == "tr") {
                        stack.removeLast()
                    }
                }

                let node = DOMNode(kind: .element(name: name, attributes: attrs, selfClosing: selfClosing))
                stack.last!.appendChild(node)
                if !voidTags.contains(name) && !selfClosing {
                    stack.append(node)
                    if stack.count > maxNestingDepth {
                        // Break parent/child chains iteratively before returning nil so deallocation
                        // cannot trigger deep recursive ARC release.
                        for n in stack { n.children.removeAll() }
                        return nil
                    }
                }

            case .endTag(let name):
                // Search backward on stack for a matching open tag without crossing root.
                if let matchIdx = stack.lastIndex(where: { $0.tagName == name }), matchIdx > 0 {
                    // Don't let stray mismatched closing tags close `html` or `body` prematurely unless exact.
                    let distance = stack.count - 1 - matchIdx
                    if distance <= 12 || name == "body" || name == "html" || name == "table" || name == "blockquote" || name == "div" {
                        stack.removeSubrange(matchIdx..<stack.count)
                    }
                }
            }
        }

        return root
    }
}

private func findBodyNode(in root: DOMNode) -> DOMNode? {
    for child in root.children {
        if child.tagName == "body" {
            return child
        }
        if let found = findBodyNode(in: child) {
            return found
        }
    }
    return nil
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
private enum ContainerKind {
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
private enum TrailingReplyTokenKind {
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
private func computeTrailingReplyDP(kinds: [TrailingReplyTokenKind]) -> [UInt8] {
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

private func computePlainTextTrailingReplyDP(
    lines: [String],
    matchedAnchors: [PriorAnchor?]
) -> [UInt8] {
    var kinds: [TrailingReplyTokenKind] = []
    kinds.reserveCapacity(lines.count)
    for (i, raw) in lines.enumerated() {
        let t = raw.trimmingCharacters(in: .whitespaces)
        if t.isEmpty {
            kinds.append(.punctuationOther)
        } else if t.hasPrefix(">") {
            kinds.append(.explicitQuote)
        } else if let anchor = matchedAnchors[i] {
            kinds.append(anchor.isSignatureOrFooter ? .matchedFooter : .matchedBody)
        } else {
            let n = TextNormalizer.normalizeLine(t)
            if !n.contains(where: { $0.isLetter || $0.isNumber }) {
                let isDash = (n == "-" || n == "--" || n == "---")
                kinds.append(isDash ? .punctuationDash : .punctuationOther)
            } else if Patterns.isOriginalMessageDivider(t)
                || (Patterns.startsWithFromHeader(t)
                    && Patterns.containsMailHeaderBlock(lines[i..<min(lines.count, i + 6)].joined(separator: "\n"))) {
                kinds.append(.nestedQuoteHeader)
            } else if Patterns.isSingleMailHeaderLine(t) || Patterns.isAttributionLine(t) {
                kinds.append(.singleHeaderOrAttribution)
            } else if Patterns.isBoilerplateLine(n)
                || Patterns.isSignatureOrFooterStart(n)
                || Patterns.isDisclaimerOrFooterLine(n)
                || Patterns.isContactSignatureLine(n) {
                kinds.append(.footerOrSignoff)
            } else if Patterns.isWeakAnchorLine(n) || isBareURLOrLinkText(n) {
                kinds.append(.weakOrBareURL)
            } else {
                kinds.append(.freshProse)
            }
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

private func isBareURLOrLinkText(_ normalized: String) -> Bool {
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

private func matchPriorAnchor(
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

private func computeClientContainerKind(_ node: DOMNode) -> ContainerKind? {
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

// MARK: - Plain-Text Pipeline

private struct PlainTextCut {
    let lineIndex: Int
    let strategy: QuoteDetectionStrategy
    let snippet: String?
}

private func findPlainTextCut(lines: [String], context: CollapseContext) -> PlainTextCut? {
    if context.isStandaloneForward {
        return nil
    }

    return search(
        context.budget,
        { _ in structuralPlainTextCut(lines: lines, context: context) },
        { structuralCut in refinedPlainTextCut(structuralCut, lines: lines, context: context) }
    )
}

private func structuralPlainTextCut(lines: [String], context: CollapseContext) -> PlainTextCut? {
    // Stage 2/3 first (skipped when outermost subject prefix is a forward inside a thread,
    // which only collapses via Stage 1 when duplicating a prior thread message).
    var structuralCut: PlainTextCut?
    if !context.subjectIsForward {
        for idx in 1..<lines.count {
            if context.budget.isExhausted { break }
            let trimmed = lines[idx].trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty else { continue }

            // Attribution line (allow 2-line wrapped `On ... \n ... wrote:`)
            if Patterns.isAttributionLine(trimmed, strict: !context.isLikelyReply) {
                if let nextIdx = nextNonEmptyLineIndex(in: lines, budget: context.budget, after: idx) {
                    if lines[nextIdx].trimmingCharacters(in: .whitespaces).hasPrefix(">")
                        && hasNonQuotedPlainTextAfter(lines: lines, budget: context.budget, from: nextIdx) {
                        continue
                    }
                    let cutIdx = expandPlainTextBackward(lines: lines, budget: context.budget, from: idx, allowForwardHeader: false)
                    if cutIdx > 0 && hasNonEmptyPlainText(lines[..<cutIdx]) {
                        structuralCut = PlainTextCut(lineIndex: cutIdx, strategy: .attributionLine, snippet: String(trimmed.prefix(120)))
                        break
                    }
                }
            } else if idx + 1 < lines.count {
                let twoLine = trimmed + " " + lines[idx + 1].trimmingCharacters(in: .whitespaces)
                if twoLine.count <= 260 && Patterns.isAttributionLine(twoLine, strict: !context.isLikelyReply) {
                    if let nextIdx = nextNonEmptyLineIndex(in: lines, budget: context.budget, after: idx + 1) {
                        if lines[nextIdx].trimmingCharacters(in: .whitespaces).hasPrefix(">")
                            && hasNonQuotedPlainTextAfter(lines: lines, budget: context.budget, from: nextIdx) {
                            continue
                        }
                        let cutIdx = expandPlainTextBackward(lines: lines, budget: context.budget, from: idx, allowForwardHeader: false)
                        if cutIdx > 0 && hasNonEmptyPlainText(lines[..<cutIdx]) {
                            structuralCut = PlainTextCut(lineIndex: cutIdx, strategy: .attributionLine, snippet: String(twoLine.prefix(120)))
                            break
                        }
                    }
                }
            }

            // `-----Original Message-----`
            if context.isLikelyReply && Patterns.isOriginalMessageDivider(trimmed) {
                if let nextIdx = nextNonEmptyLineIndex(in: lines, budget: context.budget, after: idx) {
                    if lines[nextIdx].trimmingCharacters(in: .whitespaces).hasPrefix(">")
                        && hasNonQuotedPlainTextAfter(lines: lines, budget: context.budget, from: nextIdx) {
                        continue
                    }
                    let cutIdx = expandPlainTextBackward(lines: lines, budget: context.budget, from: idx, allowForwardHeader: false)
                    if cutIdx > 0 && hasNonEmptyPlainText(lines[..<cutIdx]) {
                        structuralCut = PlainTextCut(lineIndex: cutIdx, strategy: .headerBlock, snippet: String(trimmed.prefix(120)))
                        break
                    }
                }
            }

            // Mail header block (`From:` + `Sent:`/`Date:` + ...)
            if Patterns.startsWithFromHeader(trimmed) {
                let windowEnd = min(lines.count, idx + 6)
                let block = lines[idx..<windowEnd].joined(separator: "\n")
                if Patterns.containsMailHeaderBlock(block) {
                    if !context.isLikelyReply && Patterns.isForwardedMarker(block) {
                        continue
                    }
                    // Find first non-header line after the header block to check for inline-reply `>` quoting.
                    var bodyStart = idx + 1
                    while bodyStart < lines.count && context.budget.spend(on: lines[bodyStart]) {
                        let t = lines[bodyStart].trimmingCharacters(in: .whitespaces)
                        if t.isEmpty || Patterns.isSingleMailHeaderLine(t) {
                            bodyStart += 1
                            continue
                        }
                        break
                    }
                    if bodyStart < lines.count,
                       lines[bodyStart].trimmingCharacters(in: .whitespaces).hasPrefix(">"),
                       hasNonQuotedPlainTextAfter(lines: lines, budget: context.budget, from: bodyStart) {
                        continue
                    }
                    let cutIdx = expandPlainTextBackward(lines: lines, budget: context.budget, from: idx, allowForwardHeader: false)
                    if cutIdx > 0 && hasNonEmptyPlainText(lines[..<cutIdx]) {
                        structuralCut = PlainTextCut(lineIndex: cutIdx, strategy: .headerBlock, snippet: String(trimmed.prefix(120)))
                        break
                    }
                }
            }
        }
    }

    return structuralCut
}

private func refinedPlainTextCut(_ structuralCut: PlainTextCut?, lines: [String], context: CollapseContext) -> PlainTextCut? {
    // Stage 1: Thread-aware match against prior messages (non-signature body anchors only)
    if !context.priorAnchors.isEmpty {
        let searchLimit = structuralCut?.lineIndex ?? lines.count
        let matchedAnchors: [PriorAnchor?] = lines.map {
            let norm = TextNormalizer.normalizeLine($0)
            return matchPriorAnchor(norm, anchors: context.priorAnchors, exactSet: context.priorAnchorSet)
        }
        var suffixBodyLines = Array(repeating: 0, count: lines.count + 1)
        for i in stride(from: lines.count - 1, through: 0, by: -1) {
            suffixBodyLines[i] = suffixBodyLines[i + 1]
            if let a = matchedAnchors[i], !a.isSignatureOrFooter && !a.isWeakAnchor {
                suffixBodyLines[i] += 1
            }
        }
        let plainTrailingReplyDP = computePlainTextTrailingReplyDP(lines: lines, matchedAnchors: matchedAnchors)

        for idx in 1..<searchLimit {
            let trimmed = lines[idx].trimmingCharacters(in: .whitespaces)
            if context.budget.isExhausted { break }
            guard !trimmed.isEmpty else { continue }
            guard let anchor = matchedAnchors[idx] else { continue }
            if anchor.isSignatureOrFooter || anchor.isWeakAnchor { continue }

            let isQuotedLine = trimmed.hasPrefix(">")
            let cutIdx = expandPlainTextBackward(lines: lines, budget: context.budget, from: idx, allowForwardHeader: true)
            let precededByCue = cutIdx < idx || isQuotedLine

            let matchedLines = suffixBodyLines[idx]
            if anchor.normalized.count < 28 && !precededByCue && matchedLines < 2 { continue }
            if structuralCut != nil && anchor.normalized.count < 36 && matchedLines < 2 { continue }

            if isQuotedLine && hasNonQuotedPlainTextAfter(lines: lines, budget: context.budget, from: idx) {
                continue
            }

            // Strict Option A on unquoted flat plain-text path: O(1) lookup via precomputed suffix DP
            // so inline replies between a quoted excerpt and a repeated footer or later quote are NEVER hidden!
            if !isQuotedLine && (plainTrailingReplyDP[idx + 1] & 1) != 0 {
                continue
            }

            if cutIdx > 0 && hasNonEmptyPlainText(lines[..<cutIdx]) {
                return PlainTextCut(lineIndex: cutIdx, strategy: .threadMatch, snippet: String(trimmed.prefix(120)))
            }
        }
    }

    if let structuralCut {
        return structuralCut
    }

    // Stage 4: Trailing `>` quoted block (strictly trailing!)
    if context.isLikelyReply && !context.subjectIsForward {
        var firstTrailingQuote: Int?
        var i = lines.count - 1
        while i >= 0 {
            let trimmed = lines[i].trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty {
                i -= 1
                continue
            }
            if trimmed.hasPrefix(">") {
                firstTrailingQuote = i
                i -= 1
                continue
            }
            break
        }
        if let qIdx = firstTrailingQuote {
            let cutIdx = expandPlainTextBackward(lines: lines, budget: context.budget, from: qIdx, allowForwardHeader: false)
            if cutIdx > 0 && hasNonEmptyPlainText(lines[..<cutIdx]) {
                return PlainTextCut(lineIndex: cutIdx, strategy: .plainTextPrefix, snippet: String(lines[qIdx].prefix(120)))
            }
        }
    }

    return nil
}

private func expandPlainTextBackward(lines: [String], budget: WorkBudget, from start: Int, allowForwardHeader: Bool) -> Int {
    var cut = start
    var probe = start - 1
    while probe >= 0 && budget.spend(on: lines[probe]) {
        let trimmed = lines[probe].trimmingCharacters(in: .whitespaces)
        if trimmed.isEmpty {
            probe -= 1
            continue
        }
        if Patterns.isAttributionLine(trimmed, strict: false)
            || Patterns.isOriginalMessageDivider(trimmed)
            || Patterns.isSingleMailHeaderLine(trimmed)
            || (allowForwardHeader && Patterns.isForwardedMarker(trimmed))
            || (trimmed.count >= 10 && trimmed.allSatisfy({ $0 == "_" || $0 == "-" || $0 == "─" })) {
            cut = probe
            probe -= 1
            continue
        }
        // Check 2-line wrapped attribution line (`On ...\n... wrote:`)
        if probe > 0 {
            let prev = lines[probe - 1].trimmingCharacters(in: .whitespaces)
            let joined = prev + " " + trimmed
            if !prev.isEmpty && joined.count <= 260 && Patterns.isAttributionLine(joined, strict: false) {
                cut = probe - 1
                probe -= 2
                continue
            }
        }
        break
    }
    return cut
}

private func nextNonEmptyLineIndex(in lines: [String], budget: WorkBudget, after idx: Int) -> Int? {
    guard idx + 1 < lines.count else { return nil }
    for i in (idx + 1)..<lines.count {
        guard budget.spend(on: lines[i]) else { break }
        if !lines[i].trimmingCharacters(in: .whitespaces).isEmpty {
            return i
        }
    }
    return nil
}

private func hasNonQuotedPlainTextAfter(lines: [String], budget: WorkBudget, from start: Int) -> Bool {
    var sawQuote = false
    var inFooterOrSignoff = false
    for i in start..<lines.count {
        guard budget.spend(on: lines[i]) else { break }
        let trimmed = lines[i].trimmingCharacters(in: .whitespaces)
        if trimmed.isEmpty { continue }
        if trimmed.hasPrefix(">") {
            sawQuote = true
            inFooterOrSignoff = false
            continue
        }
        // Ignore punctuation-only lines (e.g. Fastmail markdown-wrapped `**`, `--`, `—`),
        // bare wrapped URLs (`<https://...>`), and trailing `Attachments:` summaries.
        let norm = TextNormalizer.normalizeLine(trimmed)
        if !trimmed.contains(where: { $0.isLetter || $0.isNumber }) {
            if norm == "-" || norm == "--" || norm == "---" {
                inFooterOrSignoff = true
            }
            continue
        }
        let lower = trimmed.lowercased()
        if lower == "attachments:" {
            break
        }
        if lower.hasPrefix("<http://") || lower.hasPrefix("<https://") || lower.hasPrefix("http://") || lower.hasPrefix("https://") {
            continue
        }
        if sawQuote {
            if Patterns.isDisclaimerOrFooterLine(norm)
                || Patterns.isContactSignatureLine(norm)
                || Patterns.isSignatureOrFooterStart(norm) {
                inFooterOrSignoff = true
                continue
            }
            if inFooterOrSignoff && (Patterns.isWeakAnchorLine(norm) || Patterns.isBoilerplateLine(norm)) {
                continue
            }
            return true
        }
    }
    return false
}

private func hasNonEmptyPlainText(_ slice: ArraySlice<String>) -> Bool {
    slice.contains { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
}

// MARK: - Text Normalization & Pattern Matchers

private enum TextNormalizer {
    static func stripInvisibleAndWhitespace(_ s: String) -> String {
        var out = String()
        out.reserveCapacity(s.count)
        for scalar in s.unicodeScalars {
            // Strip whitespace, NBSP, zero-width space/joiners, BOM, soft hyphen, combining grapheme joiner
            if CharacterSet.whitespacesAndNewlines.contains(scalar) { continue }
            switch scalar.value {
            case 0x00A0, 0x00AD, 0x034F, 0x200B, 0x200C, 0x200D, 0x200E, 0x200F, 0x202F, 0x2060, 0xFEFF:
                continue
            default:
                out.unicodeScalars.append(scalar)
            }
        }
        return out
    }

    /// Normalizes a line of text for fuzzy thread-aware comparison.
    static func normalizeLine(_ raw: String) -> String {
        var s = HTMLTokenizer.decodeHTMLEntities(raw)
        // Strip leading quote prefixes like `> > `
        let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
        // In one go: a line can be all `>`.
        let unquoted = trimmed.hasPrefix(">")
            ? String(trimmed.unicodeScalars.drop { $0 == ">" || CharacterSet.whitespaces.contains($0) }) : trimmed
        s = unquoted.lowercased()

        var out = String()
        out.reserveCapacity(s.count)
        var lastWasSpace = true
        for scalar in s.unicodeScalars {
            switch scalar.value {
            case 0x00AD, 0x034F, 0x200B, 0x200C, 0x200D, 0x200E, 0x200F, 0x2060, 0xFEFF:
                continue
            case 0x00A0, 0x202F, 0x0009, 0x000A, 0x000D, 0x0020:
                if !lastWasSpace {
                    out.append(" ")
                    lastWasSpace = true
                }
            case 0x2018, 0x2019: // curly single quotes
                out.append("'")
                lastWasSpace = false
            case 0x201C, 0x201D: // curly double quotes
                out.append("\"")
                lastWasSpace = false
            case 0x2013, 0x2014: // en/em dash
                out.append("-")
                lastWasSpace = false
            default:
                if CharacterSet.whitespacesAndNewlines.contains(scalar) {
                    if !lastWasSpace {
                        out.append(" ")
                        lastWasSpace = true
                    }
                } else {
                    out.unicodeScalars.append(scalar)
                    lastWasSpace = false
                }
            }
        }
        return out.trimmingCharacters(in: .whitespaces)
    }
}

private enum Patterns {
    // Multilingual attribution lines: `On <date/person> wrote:`, German `Am ... schrieb ...:`,
    // French `Le ... a écrit :`, Spanish `El ... escribió:`, Italian `Il ... ha scritto:`,
    // Dutch `Op ... schreef ...:`, Portuguese `Em ... escreveu:`, Polish `W dniu ... napisał:`,
    // Scandinavian `Den ... skrev ...:`
    private static let attributionRegexes: [NSRegularExpression] = [
        // English: `On ... wrote:` (also `On ... at ..., ... wrote:`)
        try! NSRegularExpression(pattern: #"^on\s+.{4,240}\bwrote\s*:\s*$"#, options: [.caseInsensitive, .dotMatchesLineSeparators]),
        // German: `Am ... schrieb ...:`
        try! NSRegularExpression(pattern: #"^am\s+.{4,240}\bschrieb\b.{0,120}:\s*$"#, options: [.caseInsensitive, .dotMatchesLineSeparators]),
        // French: `Le ... a écrit :`
        try! NSRegularExpression(pattern: #"^le\s+.{4,240}\ba\s+écrit\s*:\s*$"#, options: [.caseInsensitive, .dotMatchesLineSeparators]),
        // Spanish: `El ... escribió:`
        try! NSRegularExpression(pattern: #"^el\s+.{4,240}\bescribi[oó]\s*:\s*$"#, options: [.caseInsensitive, .dotMatchesLineSeparators]),
        // Italian: `Il ... ha scritto:`
        try! NSRegularExpression(pattern: #"^(?:il|giorno)\s+.{4,240}\bha\s+scritto\s*:\s*$"#, options: [.caseInsensitive, .dotMatchesLineSeparators]),
        // Dutch: `Op ... schreef ...:`
        try! NSRegularExpression(pattern: #"^op\s+.{4,240}\bschreef\b.{0,120}:\s*$"#, options: [.caseInsensitive, .dotMatchesLineSeparators]),
        // Portuguese: `Em ... escreveu:`
        try! NSRegularExpression(pattern: #"^em\s+.{4,240}\bescreveu\s*:\s*$"#, options: [.caseInsensitive, .dotMatchesLineSeparators]),
        // Swedish/Danish/Norwegian: `Den ... skrev ...:`
        try! NSRegularExpression(pattern: #"^den\s+.{4,240}\bskrev\b.{0,120}:\s*$"#, options: [.caseInsensitive, .dotMatchesLineSeparators]),
        // Polish: `W dniu ... napisał:`
        try! NSRegularExpression(pattern: #"^w\s+dniu\s+.{4,240}\bnapisa[lł](?:\(a\))?\s*:\s*$"#, options: [.caseInsensitive, .dotMatchesLineSeparators]),
    ]

    private static let dateOrEmailCueRegex = try! NSRegularExpression(
        pattern: #"(?:\d{1,4}[:/\-\.]\d{1,2}|@\w|\b(?:20\d{2}|19\d{2}|jan|feb|mar|apr|may|jun|jul|aug|sep|oct|nov|dec|mon|tue|wed|thu|fri|sat|sun)\b)"#,
        options: [.caseInsensitive]
    )

    private static let originalMessageRegex = try! NSRegularExpression(
        pattern: #"^-{2,}\s*(?:original\s+message|ursprüngliche\s+nachricht|message\s+d['’]origine|mensaje\s+original)\s*-{2,}\s*$"#,
        options: [.caseInsensitive]
    )

    private static let forwardedMarkerRegex = try! NSRegularExpression(
        pattern: #"(?:^|\n)\s*(?:-{2,}\s*forwarded\s+message\s*-{2,}|begin\s+forwarded\s+message\s*:|-{2,}\s*weitergeleitete\s+nachricht\s*-{2,}|-{2,}\s*message\s+transféré\s*-{2,})"#,
        options: [.caseInsensitive]
    )

    private static let fromHeaderLineRegex = try! NSRegularExpression(
        pattern: #"^(?:from|von|de|da|van)\s*:\s*\S+"#,
        options: [.caseInsensitive]
    )

    private static let fromHeaderAnywhereRegex = try! NSRegularExpression(
        pattern: #"(?:^|\n)\s*(?:from|von|de|da|van)\s*:\s*\S+"#,
        options: [.caseInsensitive]
    )

    private static let singleMailHeaderRegex = try! NSRegularExpression(
        pattern: #"^(?:from|sent|date|to|cc|bcc|subject|reply-to|von|gesendet|datum|an|betreff|de|envoy[eé]|objet|para|asunto)\s*:\s*.{1,240}$"#,
        options: [.caseInsensitive]
    )

    private static let secondHeaderRegex = try! NSRegularExpression(
        pattern: #"(?:^|\n|\s{2,})(?:sent|date|gesendet|datum|envoy[eé]|enviado|inviato|verzonden)\s*:\s*\S+"#,
        options: [.caseInsensitive]
    )

    private static let thirdHeaderRegex = try! NSRegularExpression(
        pattern: #"(?:^|\n|\s{2,})(?:to|subject|cc|an|betreff|objet|para|asunto)\s*:\s*\S+"#,
        options: [.caseInsensitive]
    )

    private static let boilerplateExact: Set<String> = [
        "sent from my iphone",
        "sent from my ipad",
        "sent from outlook",
        "sent from outlook for ios",
        "sent from outlook for android",
        "sent from mail for windows",
        "get outlook for ios",
        "get outlook for android",
        "best regards",
        "best regards,",
        "kind regards",
        "kind regards,",
        "many thanks",
        "many thanks,",
        "thank you",
        "thank you,",
        "thank you!",
        "thanks",
        "thanks,",
        "thanks!",
        "cheers",
        "cheers,",
        "regards",
        "regards,",
        "sincerely",
        "sincerely,",
        "all the best",
        "all the best,"
    ]

    static func isBoilerplateLine(_ normalized: String) -> Bool {
        if boilerplateExact.contains(normalized) { return true }
        if normalized.hasPrefix("sent from my ") && normalized.count <= 45 { return true }
        if normalized.hasPrefix("get outlook for ") && normalized.count <= 45 { return true }
        if normalized.hasPrefix("sent from the ") && normalized.count <= 55 { return true }
        return false
    }

    /// Detects sign-off / signature delimiters inside a prior message so subsequent signature/disclaimer
    /// lines are tagged `isSignatureOrFooter` and never trigger an early cut on same-sender replies.
    static func isSignatureOrFooterStart(_ normalized: String) -> Bool {
        if boilerplateExact.contains(normalized) { return true }
        if normalized == "-" || normalized == "--" || normalized == "---" || normalized == "—" { return true }
        let prefixes = [
            "regards,", "best regards", "kind regards", "warm regards", "many thanks",
            "best wishes", "all the best", "sincerely,", "yours sincerely", "yours faithfully",
            "cheers,", "cheers", "sent from my ", "sent from the ", "get outlook for ",
            "reply to this email directly", "you are receiving this email because",
            "not interested in ", "to unsubscribe"
        ]
        for p in prefixes where normalized == p || (normalized.hasPrefix(p) && normalized.count <= 80) {
            return true
        }
        return false
    }

    /// Detects standalone legal disclaimers, unsubscribe links, and automated footers.
    static func isDisclaimerOrFooterLine(_ normalized: String) -> Bool {
        if normalized.contains("unsubscribe") && normalized.count <= 140 { return true }
        if normalized.contains("confidentiality") || normalized.contains("liability limited by a scheme") { return true }
        if normalized.hasPrefix("this email is sent on behalf of ") { return true }
        if normalized.hasPrefix("all communications to ") { return true }
        if normalized.hasPrefix("triage notifications on the go") { return true }
        if normalized.hasPrefix("you are receiving this email because") && normalized.count <= 180 { return true }
        if normalized.hasPrefix("reply to this email directly") && normalized.count <= 180 { return true }
        return false
    }

    /// Detects contact/pipe-separated corporate signature lines (e.g. `P +61 ... | M +61 ... | name@corp.com`).
    static func isContactSignatureLine(_ normalized: String) -> Bool {
        if normalized.contains(" | ") && (normalized.contains("@") || normalized.contains("www.") || normalized.contains("+")) {
            return true
        }
        if normalized.hasPrefix("p:") || normalized.hasPrefix("m:") || normalized.hasPrefix("t:") || normalized.hasPrefix("e:") || normalized.hasPrefix("w:") {
            return true
        }
        return false
    }

    /// Lines too generic/short to initiate an un-cued Stage 1 cut (bare email, bare URL, phone, 1–2 word name/greeting).
    static func isWeakAnchorLine(_ normalized: String) -> Bool {
        let words = normalized.split(separator: " ")
        // Bare email address, bare URL, or single token
        if words.count <= 1 { return true }
        // 2-word names/greetings without sentence structure (e.g. "alex buckland", "dear all,", "hi gary,")
        if words.count == 2 && normalized.count < 24 { return true }
        // Bare greetings like "dear committee members,"
        if normalized.hasPrefix("dear ") && words.count <= 4 && normalized.count < 32 { return true }
        return false
    }

    // The predicates below run on every block of a message. Each first looks for what its patterns
    // can't match without, which is far cheaper than preparing the text for them.

    /// Whether `text`, after leading whitespace, could start with one of the ASCII `initials` in
    /// either case. Anything outside ASCII is left to the pattern's case folding.
    private static func couldStart(_ text: String, withAnyOf initials: String) -> Bool {
        guard let first = text.unicodeScalars.first(where: { !CharacterSet.whitespacesAndNewlines.contains($0) }) else {
            return false
        }
        return !first.isASCII || initials.utf8.contains(UInt8(first.value) | 0x20)
    }

    static func isAttributionLine(_ text: String, strict: Bool = false) -> Bool {
        // Every pattern ends in a colon and starts with one of these words.
        guard text.utf8.contains(UInt8(ascii: ":")), couldStart(text, withAnyOf: "oaleigdw") else { return false }
        // Collapse internal line wraps (clients frequently wrap `On ... wrote:` across 2–3 lines).
        let collapsed = text
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "\u{00A0}", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)

        guard collapsed.count >= 12, collapsed.count <= 300 else { return false }
        let ns = collapsed as NSString
        let full = NSRange(location: 0, length: ns.length)

        var matched = false
        for regex in attributionRegexes {
            if regex.firstMatch(in: collapsed, range: full) != nil {
                matched = true
                break
            }
        }
        guard matched else { return false }

        // Require a date/time/email cue so prose like "On the blog he wrote:" NEVER matches!
        let hasCue = dateOrEmailCueRegex.firstMatch(in: collapsed, range: full) != nil
        if strict {
            // In standalone emails with no thread/reply context, require BOTH a digit AND (@ or time/year).
            let hasDigit = collapsed.unicodeScalars.contains(where: { $0 >= "0" && $0 <= "9" })
            return hasCue && hasDigit
        }
        return hasCue
    }

    static func isOriginalMessageDivider(_ text: String) -> Bool {
        guard couldStart(text, withAnyOf: "-") else { return false }
        let firstLine = text.components(separatedBy: .newlines).first?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !firstLine.isEmpty, firstLine.count <= 80 else { return false }
        let ns = firstLine as NSString
        return originalMessageRegex.firstMatch(in: firstLine, range: NSRange(location: 0, length: ns.length)) != nil
    }

    static func isForwardedMarker(_ text: String) -> Bool {
        let ns = text as NSString
        return forwardedMarkerRegex.firstMatch(in: text, range: NSRange(location: 0, length: ns.length)) != nil
    }

    static func startsWithFromHeader(_ text: String) -> Bool {
        guard text.utf8.contains(UInt8(ascii: ":")), couldStart(text, withAnyOf: "fvd") else { return false }
        let firstLine = text
            .replacingOccurrences(of: "\u{00A0}", with: " ")
            .components(separatedBy: .newlines)
            .first(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty })?
            .trimmingCharacters(in: .whitespaces) ?? ""
        guard !firstLine.isEmpty, firstLine.count <= 260 else { return false }
        let ns = firstLine as NSString
        return fromHeaderLineRegex.firstMatch(in: firstLine, range: NSRange(location: 0, length: ns.length)) != nil
    }

    static func isSingleMailHeaderLine(_ text: String) -> Bool {
        let cleaned = text.replacingOccurrences(of: "\u{00A0}", with: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.contains("\n"), cleaned.count >= 5, cleaned.count <= 260 else { return false }
        let ns = cleaned as NSString
        return singleMailHeaderRegex.firstMatch(in: cleaned, range: NSRange(location: 0, length: ns.length)) != nil
    }

    /// Returns true if `text` contains a standard email quote header block (`From:` + (`Sent:`/`Date:`) + optional `To:`/`Subject:`).
    static func containsMailHeaderBlock(_ text: String) -> Bool {
        let cleaned = text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .replacingOccurrences(of: "\u{00A0}", with: " ")
        let head = String(cleaned.prefix(700))
        let ns = head as NSString
        let range = NSRange(location: 0, length: ns.length)

        // Must have `From:` at start of a line
        guard fromHeaderAnywhereRegex.firstMatch(in: head, range: range) != nil else { return false }

        let hasDateOrSent = secondHeaderRegex.firstMatch(in: head, range: range) != nil
        let hasToOrSubject = thirdHeaderRegex.firstMatch(in: head, range: range) != nil
        // Outlook headers have From + Sent + (To/Subject); Apple/Fastmail have From + Subject + Date + To
        return hasDateOrSent || (hasToOrSubject && countHeaderLines(in: head) >= 3)
    }

    private static func countHeaderLines(in text: String) -> Int {
        var count = 0
        for line in text.components(separatedBy: "\n").prefix(8) {
            if isSingleMailHeaderLine(line) {
                count += 1
            }
        }
        return count
    }

    static func hasBodyAfterHeader(_ text: String) -> Bool {
        let lines = text.components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        var nonHeaderLines = 0
        for line in lines {
            if !isSingleMailHeaderLine(line) {
                nonHeaderLines += 1
            }
        }
        return nonHeaderLines >= 1
    }
}
