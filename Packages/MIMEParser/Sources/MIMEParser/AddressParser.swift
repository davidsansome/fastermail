import Foundation

/// RFC 5322 address and address-list parser.
///
/// Supports:
/// - `Display Name <user@example.com>`
/// - `"Quoted, \"Name\"" <user@example.com>`
/// - RFC 2047 encoded display names (both unquoted and quoted)
/// - Bare `user@example.com` and `<user@example.com>`
/// - Legacy comment display names `user@example.com (Display Name)`
/// - Multiple comma-separated addresses and RFC 5322 group syntax (`Team: a@b.com, c@d.com;`)
public enum AddressParser: Sendable {
    /// Parses a comma-separated RFC 5322 address list header (`From`, `To`, `Cc`, `Bcc`, `Reply-To`).
    public static func parseAddressList(_ raw: String?) -> [EmailAddress] {
        guard let raw, !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return []
        }

        let items = splitTopLevelAddresses(raw)
        var addresses: [EmailAddress] = []
        addresses.reserveCapacity(items.count)

        for item in items {
            let trimmed = item.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }

            // Check for RFC 5322 group syntax: `display-name : [mailbox-list] ;`
            if let groupMembers = parseGroupIfPresent(trimmed) {
                addresses.append(contentsOf: groupMembers)
                continue
            }

            if let addr = parseSingleAddress(trimmed) {
                addresses.append(addr)
            }
        }

        return addresses
    }

    /// Parses a single RFC 5322 mailbox into an `EmailAddress`.
    public static func parseSingleAddress(_ raw: String) -> EmailAddress? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        // Look for `<addr-spec>` outside quotes and comments.
        if let angleRange = findAngleBracketRange(in: trimmed) {
            let inside = String(trimmed[trimmed.index(after: angleRange.lowerBound)..<angleRange.upperBound])
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let before = String(trimmed[..<angleRange.lowerBound])
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let after = String(trimmed[trimmed.index(after: angleRange.upperBound)...])
                .trimmingCharacters(in: .whitespacesAndNewlines)

            // Strip optional RFC 5322 obsolete source-route `@domain1,@domain2:user@domain`.
            let addrSpec = stripObsoleteRoute(stripWhitespaceAndComments(inside))
            guard !addrSpec.isEmpty else { return nil }

            let rawDisplay: String
            if !before.isEmpty {
                rawDisplay = cleanDisplayName(before)
            } else if let trailingComment = extractFirstComment(after) {
                rawDisplay = RFC2047Decoder.decode(trailingComment).trimmingCharacters(in: .whitespacesAndNewlines)
            } else {
                rawDisplay = ""
            }

            return EmailAddress(
                name: rawDisplay.isEmpty ? nil : rawDisplay,
                address: addrSpec
            )
        }

        // No angle brackets: e.g. `user@example.com` or `user@example.com (Display Name)`
        let comment = extractFirstComment(trimmed)
        let stripped = HeaderParser.stripComments(trimmed).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !stripped.isEmpty else { return nil }

        // Remove any surrounding quotes on bare address only if malformed, otherwise keep as addr-spec.
        let addr = stripped.trimmingCharacters(in: CharacterSet(charactersIn: "<>"))
        guard !addr.isEmpty else { return nil }

        let displayName = comment.map {
            RFC2047Decoder.decode($0).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return EmailAddress(
            name: (displayName?.isEmpty == true) ? nil : displayName,
            address: addr
        )
    }

    // MARK: - Helpers

    private static func splitTopLevelAddresses(_ input: String) -> [String] {
        var result: [String] = []
        var current = ""
        var inQuotes = false
        var escaped = false
        var commentDepth = 0
        var angleDepth = 0
        var bracketDepth = 0
        var inGroup = false

        for ch in input {
            if escaped {
                current.append(ch)
                escaped = false
                continue
            }
            if ch == "\\" && (inQuotes || commentDepth > 0) {
                current.append(ch)
                escaped = true
                continue
            }
            if commentDepth == 0 && ch == "\"" {
                inQuotes.toggle()
                current.append(ch)
                continue
            }
            if !inQuotes {
                if ch == "(" {
                    commentDepth += 1
                    current.append(ch)
                    continue
                } else if ch == ")" && commentDepth > 0 {
                    commentDepth -= 1
                    current.append(ch)
                    continue
                }
            }
            if !inQuotes && commentDepth == 0 {
                if ch == "<" {
                    angleDepth += 1
                } else if ch == ">" && angleDepth > 0 {
                    angleDepth -= 1
                } else if ch == "[" {
                    bracketDepth += 1
                } else if ch == "]" && bracketDepth > 0 {
                    bracketDepth -= 1
                } else if ch == ":" && angleDepth == 0 && bracketDepth == 0 {
                    inGroup = true
                } else if ch == ";" && inGroup && angleDepth == 0 && bracketDepth == 0 {
                    inGroup = false
                } else if ch == "," && angleDepth == 0 && bracketDepth == 0 && !inGroup {
                    result.append(current)
                    current = ""
                    continue
                }
            }
            current.append(ch)
        }
        if !current.isEmpty {
            result.append(current)
        }
        return result
    }

    private static func parseGroupIfPresent(_ item: String) -> [EmailAddress]? {
        // Locate ':' outside quotes, comments, and angle brackets.
        var inQuotes = false
        var escaped = false
        var commentDepth = 0
        var angleDepth = 0
        var bracketDepth = 0
        var colonIndex: String.Index?

        for idx in item.indices {
            let ch = item[idx]
            if escaped {
                escaped = false
                continue
            }
            if ch == "\\" && (inQuotes || commentDepth > 0) {
                escaped = true
                continue
            }
            if commentDepth == 0 && ch == "\"" {
                inQuotes.toggle()
                continue
            }
            if !inQuotes {
                if ch == "(" { commentDepth += 1; continue }
                if ch == ")" && commentDepth > 0 { commentDepth -= 1; continue }
            }
            if !inQuotes && commentDepth == 0 {
                if ch == "<" { angleDepth += 1 }
                else if ch == ">" && angleDepth > 0 { angleDepth -= 1 }
                else if ch == "[" { bracketDepth += 1 }
                else if ch == "]" && bracketDepth > 0 { bracketDepth -= 1 }
                else if ch == ":" && angleDepth == 0 && bracketDepth == 0 {
                    colonIndex = idx
                    break
                }
            }
        }

        guard let colon = colonIndex else { return nil }
        var body = String(item[item.index(after: colon)...]).trimmingCharacters(in: .whitespacesAndNewlines)
        if body.hasSuffix(";") {
            body.removeLast()
        }
        // RFC 5322 forbids nested groups; parse group members iteratively (never recurse into parseAddressList)
        // so adversarial inputs like `To: ::::...` stay O(n) with O(1) stack depth.
        let members = splitCommaSeparatedMembers(body)
        var result: [EmailAddress] = []
        result.reserveCapacity(members.count)
        for member in members {
            let trimmed = member.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            if let addr = parseSingleAddress(trimmed) {
                result.append(addr)
            }
        }
        return result
    }

    private static func splitCommaSeparatedMembers(_ input: String) -> [String] {
        var result: [String] = []
        var current = ""
        var inQuotes = false
        var escaped = false
        var commentDepth = 0
        var angleDepth = 0
        var bracketDepth = 0

        for ch in input {
            if escaped {
                current.append(ch)
                escaped = false
                continue
            }
            if ch == "\\" && (inQuotes || commentDepth > 0) {
                current.append(ch)
                escaped = true
                continue
            }
            if commentDepth == 0 && ch == "\"" {
                inQuotes.toggle()
                current.append(ch)
                continue
            }
            if !inQuotes {
                if ch == "(" {
                    commentDepth += 1
                    current.append(ch)
                    continue
                } else if ch == ")" && commentDepth > 0 {
                    commentDepth -= 1
                    current.append(ch)
                    continue
                }
            }
            if !inQuotes && commentDepth == 0 {
                if ch == "<" {
                    angleDepth += 1
                } else if ch == ">" && angleDepth > 0 {
                    angleDepth -= 1
                } else if ch == "[" {
                    bracketDepth += 1
                } else if ch == "]" && bracketDepth > 0 {
                    bracketDepth -= 1
                } else if ch == "," && angleDepth == 0 && bracketDepth == 0 {
                    result.append(current)
                    current = ""
                    continue
                }
            }
            current.append(ch)
        }
        if !current.isEmpty {
            result.append(current)
        }
        return result
    }

    private static func findAngleBracketRange(in input: String) -> Range<String.Index>? {
        var inQuotes = false
        var escaped = false
        var commentDepth = 0
        var openIdx: String.Index?

        for idx in input.indices {
            let ch = input[idx]
            if escaped {
                escaped = false
                continue
            }
            if ch == "\\" && (inQuotes || commentDepth > 0) {
                escaped = true
                continue
            }
            if commentDepth == 0 && ch == "\"" {
                inQuotes.toggle()
                continue
            }
            if !inQuotes {
                if ch == "(" { commentDepth += 1; continue }
                if ch == ")" && commentDepth > 0 { commentDepth -= 1; continue }
            }
            if !inQuotes && commentDepth == 0 {
                if ch == "<" {
                    openIdx = idx
                } else if ch == ">", let start = openIdx {
                    return start..<idx
                }
            }
        }
        return nil
    }

    private static func cleanDisplayName(_ raw: String) -> String {
        // Strip comments outside quotes, then unquote quoted segments and decode RFC 2047.
        let withoutComments = HeaderParser.stripComments(raw).trimmingCharacters(in: .whitespacesAndNewlines)
        let unquoted = unquoteDisplayNameSegments(withoutComments)
        let decoded = RFC2047Decoder.decode(unquoted)
        // Collapse repeated spaces left over after comment stripping, preserving single spaces.
        return decoded.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func unquoteDisplayNameSegments(_ input: String) -> String {
        guard input.contains("\"") else { return input }
        var result = ""
        result.reserveCapacity(input.count)
        var inQuotes = false
        var escaped = false

        for ch in input {
            if escaped {
                result.append(ch)
                escaped = false
                continue
            }
            if ch == "\\" && inQuotes {
                escaped = true
                continue
            }
            if ch == "\"" {
                inQuotes.toggle()
                continue
            }
            result.append(ch)
        }
        if escaped {
            result.append("\\")
        }
        return result
    }

    private static func extractFirstComment(_ input: String) -> String? {
        var inQuotes = false
        var escaped = false
        var depth = 0
        var comment = ""
        var found = false

        for ch in input {
            if escaped {
                if depth > 0 { comment.append(ch) }
                escaped = false
                continue
            }
            if ch == "\\" && (inQuotes || depth > 0) {
                escaped = true
                continue
            }
            if depth == 0 && ch == "\"" {
                inQuotes.toggle()
                continue
            }
            if !inQuotes {
                if ch == "(" {
                    if depth > 0 { comment.append(ch) }
                    depth += 1
                    found = true
                    continue
                } else if ch == ")" && depth > 0 {
                    depth -= 1
                    if depth == 0 {
                        return comment.trimmingCharacters(in: .whitespacesAndNewlines)
                    }
                    comment.append(ch)
                    continue
                }
            }
            if depth > 0 {
                comment.append(ch)
            }
        }
        return found ? comment.trimmingCharacters(in: .whitespacesAndNewlines) : nil
    }

    private static func stripWhitespaceAndComments(_ input: String) -> String {
        let stripped = HeaderParser.stripComments(input)
        // Preserve quoted local-part spaces if quoted, otherwise strip linear whitespace.
        var out = ""
        out.reserveCapacity(stripped.count)
        var inQuotes = false
        var escaped = false
        for ch in stripped {
            if escaped {
                out.append(ch)
                escaped = false
                continue
            }
            if ch == "\\" && inQuotes {
                out.append(ch)
                escaped = true
                continue
            }
            if ch == "\"" {
                inQuotes.toggle()
                out.append(ch)
                continue
            }
            if !inQuotes && (ch == " " || ch == "\t" || ch == "\r" || ch == "\n") {
                continue
            }
            out.append(ch)
        }
        return out
    }

    private static func stripObsoleteRoute(_ addr: String) -> String {
        if addr.hasPrefix("@"), let colon = addr.firstIndex(of: ":") {
            return String(addr[addr.index(after: colon)...])
        }
        return addr
    }
}
