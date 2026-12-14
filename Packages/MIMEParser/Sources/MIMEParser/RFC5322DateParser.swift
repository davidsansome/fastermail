import Foundation

/// Pure-Swift, locale-independent RFC 5322 §3.3 / RFC 2822 date-time parser.
public enum RFC5322DateParser: Sendable {
    private static let monthMap: [String: Int] = [
        "jan": 1, "feb": 2, "mar": 3, "apr": 4,
        "may": 5, "jun": 6, "jul": 7, "aug": 8,
        "sep": 9, "oct": 10, "nov": 11, "dec": 12,
    ]

    /// Obsolete RFC 5322 §4.3 named time zones in seconds from GMT.
    private static let namedTimeZoneOffsets: [String: Int] = [
        "ut": 0, "utc": 0, "gmt": 0, "z": 0,
        "est": -5 * 3600, "edt": -4 * 3600,
        "cst": -6 * 3600, "cdt": -5 * 3600,
        "mst": -7 * 3600, "mdt": -6 * 3600,
        "pst": -8 * 3600, "pdt": -7 * 3600,
        "cet": 1 * 3600, "cest": 2 * 3600,
        "bst": 1 * 3600, "ist": 5 * 3600 + 1800,
        "jst": 9 * 3600, "aest": 10 * 3600, "aedt": 11 * 3600,
    ]

    /// Parses an RFC 5322 `Date` header value into a `Date`.
    /// Handles optional day-of-week, comments `(UTC)`, obsolete named zones,
    /// 2-digit years (RFC 5322 §4.3), optional seconds, and extra whitespace.
    public static func parse(_ raw: String?) -> Date? {
        guard let raw else { return nil }
        let stripped = HeaderParser.stripComments(raw).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !stripped.isEmpty else { return nil }

        // Remove optional day-of-week prefix `Mon,`
        var work = stripped
        if let commaIdx = work.firstIndex(of: ",") {
            let prefix = work[..<commaIdx].trimmingCharacters(in: .whitespaces)
            if prefix.count <= 9 && prefix.allSatisfy(\.isLetter) {
                work = String(work[work.index(after: commaIdx)...]).trimmingCharacters(in: .whitespaces)
            }
        }

        // Tokenize by whitespace.
        let tokens = work.split(whereSeparator: { $0 == " " || $0 == "\t" || $0 == "\r" || $0 == "\n" })
            .map(String.init)
        guard tokens.count >= 4 else {
            return parseISO8601Fallback(stripped)
        }

        // Standard order: `day month year time [zone]`
        // Occasionally mailers emit `month day year time [zone]` (asctime-like).
        let day: Int
        let month: Int
        let yearToken: String
        let timeToken: String
        let zoneToken: String?

        if let d = Int(tokens[0]), let m = monthMap[tokens[1].lowercased().prefix(3).description] {
            day = d
            month = m
            yearToken = tokens[2]
            timeToken = tokens[3]
            zoneToken = tokens.count >= 5 ? tokens[4] : nil
        } else if let m = monthMap[tokens[0].lowercased().prefix(3).description], let d = Int(tokens[1]) {
            // Alternate order: `Dec 14 2026 11:19:15 +0000` or `Dec 14 11:19:15 2026`
            day = d
            month = m
            if tokens[2].contains(":") && tokens.count >= 4 {
                timeToken = tokens[2]
                yearToken = tokens[3]
                zoneToken = tokens.count >= 5 ? tokens[4] : nil
            } else {
                yearToken = tokens[2]
                timeToken = tokens[3]
                zoneToken = tokens.count >= 5 ? tokens[4] : nil
            }
        } else {
            return parseISO8601Fallback(stripped)
        }

        guard (1...31).contains(day), let rawYear = Int(yearToken) else {
            return nil
        }

        let year: Int
        if yearToken.count <= 2 {
            // RFC 5322 §4.3: 00-49 => 2000-2049, 50-99 => 1950-1999
            year = rawYear < 50 ? 2000 + rawYear : 1900 + rawYear
        } else if yearToken.count == 3 {
            year = 1900 + rawYear
        } else {
            year = rawYear
        }
        guard (1...9999).contains(year) else { return nil }

        // Parse HH:MM[:SS]
        let timeParts = timeToken.split(separator: ":")
        guard timeParts.count == 2 || timeParts.count == 3,
              let hour = Int(timeParts[0]),
              let minute = Int(timeParts[1]) else {
            return nil
        }
        let second: Int
        if timeParts.count == 3 {
            // Handle optional fractional seconds if a non-conformant sender emits `12:34:56.789`
            let secPart = timeParts[2].split(separator: ".").first ?? timeParts[2]
            guard let s = Int(secPart) else { return nil }
            second = min(s, 59) // Clamp leap second 60 cleanly
        } else {
            second = 0
        }
        guard (0...23).contains(hour), (0...59).contains(minute), (0...59).contains(second) else {
            return nil
        }

        let offsetSeconds = parseTimeZoneOffset(zoneToken) ?? 0

        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: offsetSeconds) ?? TimeZone(secondsFromGMT: 0)!

        var components = DateComponents()
        components.calendar = calendar
        components.timeZone = calendar.timeZone
        components.year = year
        components.month = month
        components.day = day
        components.hour = hour
        components.minute = minute
        components.second = second

        return calendar.date(from: components)
    }

    private static func parseTimeZoneOffset(_ token: String?) -> Int? {
        guard var raw = token?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return 0
        }

        // Strip `GMT` or `UTC` prefix in forms like `GMT+0200` or `UTC-05:00`
        let lower = raw.lowercased()
        if lower.hasPrefix("gmt") && raw.count > 3 {
            raw = String(raw.dropFirst(3))
        } else if lower.hasPrefix("utc") && raw.count > 3 {
            raw = String(raw.dropFirst(3))
        }

        if let named = namedTimeZoneOffsets[raw.lowercased()] {
            return named
        }

        // Numeric offset: `+HHMM`, `-HHMM`, `+HH:MM`, `-HH:MM`
        let sign: Int
        if raw.hasPrefix("+") {
            sign = 1
            raw.removeFirst()
        } else if raw.hasPrefix("-") {
            sign = -1
            raw.removeFirst()
        } else if raw.count == 1, let ch = raw.lowercased().first, ch >= "a", ch <= "z", ch != "j" {
            // RFC 5322 §4.3 military zones are defined as -0000 for interoperability.
            return 0
        } else {
            return nil
        }

        let digits = raw.filter(\.isNumber)
        guard digits.count == 4,
              let hh = Int(digits.prefix(2)),
              let mm = Int(digits.suffix(2)),
              hh <= 23, mm <= 59 else {
            return nil
        }
        return sign * (hh * 3600 + mm * 60)
    }

    private static func parseISO8601Fallback(_ raw: String) -> Date? {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = formatter.date(from: raw) {
            return d
        }
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.date(from: raw)
    }
}
