import Foundation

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

// MARK: - Plain-Text Pipeline

struct PlainTextCut {
    let lineIndex: Int
    let strategy: QuoteDetectionStrategy
    let snippet: String?
}

func findPlainTextCut(lines: [String], context: CollapseContext) -> PlainTextCut? {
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
