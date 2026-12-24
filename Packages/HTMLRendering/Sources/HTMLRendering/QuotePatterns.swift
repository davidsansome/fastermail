import Foundation

// MARK: - Text Normalization & Pattern Matchers

enum TextNormalizer {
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

enum Patterns {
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
