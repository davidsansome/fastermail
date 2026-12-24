import Foundation

// MARK: - Lightweight Balanced DOM Tree

final class DOMNode {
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

enum DOMBuilder {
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

func findBodyNode(in root: DOMNode) -> DOMNode? {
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
