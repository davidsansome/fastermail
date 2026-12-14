import Foundation
import GRDB

// MARK: - Search Query Models

public struct SearchTerm: Equatable, Hashable, Sendable {
    public let value: String
    public let isPhrase: Bool

    public init(value: String, isPhrase: Bool = false) {
        self.value = value
        self.isPhrase = isPhrase
    }
}

public struct ParsedSearchQuery: Equatable, Sendable {
    public var freeTextTerms: [SearchTerm]
    public var fromTerms: [SearchTerm]
    public var toTerms: [SearchTerm]
    public var subjectTerms: [SearchTerm]
    public var hasAttachment: Bool
    public var isUnread: Bool?
    public var isPinned: Bool?
    public var inMailboxes: [String]

    public init(
        freeTextTerms: [SearchTerm] = [],
        fromTerms: [SearchTerm] = [],
        toTerms: [SearchTerm] = [],
        subjectTerms: [SearchTerm] = [],
        hasAttachment: Bool = false,
        isUnread: Bool? = nil,
        isPinned: Bool? = nil,
        inMailboxes: [String] = []
    ) {
        self.freeTextTerms = freeTextTerms
        self.fromTerms = fromTerms
        self.toTerms = toTerms
        self.subjectTerms = subjectTerms
        self.hasAttachment = hasAttachment
        self.isUnread = isUnread
        self.isPinned = isPinned
        self.inMailboxes = inMailboxes
    }

    public var isEmpty: Bool {
        freeTextTerms.isEmpty
            && fromTerms.isEmpty
            && toTerms.isEmpty
            && subjectTerms.isEmpty
            && !hasAttachment
            && isUnread == nil
            && isPinned == nil
            && inMailboxes.isEmpty
    }
}

public enum SearchSortOrder: Sendable {
    case dateDescending
    case relevance
}

public struct SearchHit: Equatable, Sendable {
    public let email: EmailRecord
    public let rank: Double

    public init(email: EmailRecord, rank: Double) {
        self.email = email
        self.rank = rank
    }
}

// MARK: - Search Query Parser

/// Parses instant-search queries with Gmail/Fastmail-style operators:
/// `from:`, `to:`, `subject:`, `has:attachment`, `is:unread`, `is:read`,
/// `is:pinned`, `is:flagged`, and `in:<mailbox>`.
public enum SearchQueryParser: Sendable {
    public static func parse(_ rawQuery: String) -> ParsedSearchQuery {
        var result = ParsedSearchQuery()
        let tokens = tokenize(rawQuery)

        for token in tokens {
            guard !token.isQuoted, let colonIndex = token.value.firstIndex(of: ":") else {
                if !token.value.isEmpty {
                    result.freeTextTerms.append(SearchTerm(value: token.value, isPhrase: token.isQuoted))
                }
                continue
            }

            let prefix = token.value[..<colonIndex].lowercased()
            let rawValue = String(token.value[token.value.index(after: colonIndex)...])
            let (value, wasQuoted) = stripOuterQuotes(rawValue)
            guard !value.isEmpty else { continue }

            switch prefix {
            case "from":
                result.fromTerms.append(SearchTerm(value: value, isPhrase: wasQuoted))
            case "to":
                result.toTerms.append(SearchTerm(value: value, isPhrase: wasQuoted))
            case "subject":
                result.subjectTerms.append(SearchTerm(value: value, isPhrase: wasQuoted))
            case "has":
                let lower = value.lowercased()
                if lower == "attachment" || lower == "attachments" {
                    result.hasAttachment = true
                }
            case "is":
                switch value.lowercased() {
                case "unread":
                    result.isUnread = true
                case "read":
                    result.isUnread = false
                case "pinned", "flagged", "starred":
                    result.isPinned = true
                case "unpinned", "unflagged":
                    result.isPinned = false
                default:
                    break
                }
            case "in", "label", "folder":
                result.inMailboxes.append(value)
            default:
                // Unknown prefix — treat entire token as free text.
                result.freeTextTerms.append(SearchTerm(value: token.value, isPhrase: false))
            }
        }

        return result
    }

    private struct RawToken {
        let value: String
        let isQuoted: Bool
    }

    private static func tokenize(_ input: String) -> [RawToken] {
        var tokens: [RawToken] = []
        var current = ""
        var inQuotes = false
        var startedWithQuote = false

        var index = input.startIndex
        while index < input.endIndex {
            let ch = input[index]
            if ch == "\"" {
                if current.isEmpty && !inQuotes {
                    inQuotes = true
                    startedWithQuote = true
                } else if inQuotes {
                    inQuotes = false
                    if startedWithQuote {
                        tokens.append(RawToken(value: current, isQuoted: true))
                        current = ""
                        startedWithQuote = false
                    } else {
                        current.append(ch)
                    }
                } else {
                    // Opening quote inside an operator token such as from:"Alice Smith"
                    inQuotes = true
                    current.append(ch)
                }
            } else if ch.isWhitespace && !inQuotes {
                if !current.isEmpty {
                    tokens.append(RawToken(value: current, isQuoted: false))
                    current = ""
                }
            } else {
                current.append(ch)
            }
            index = input.index(after: index)
        }

        if !current.isEmpty {
            tokens.append(RawToken(value: current, isQuoted: startedWithQuote))
        }

        return tokens
    }

    private static func stripOuterQuotes(_ value: String) -> (String, Bool) {
        if value.hasPrefix("\""), value.hasSuffix("\""), value.count >= 2 {
            return (String(value.dropFirst().dropLast()), true)
        }
        if value.hasPrefix("\"") {
            return (String(value.dropFirst()), true)
        }
        return (value, false)
    }
}

// MARK: - FTS5Indexer

/// Manages batch indexing and instant full-text search against the contentless FTS5
/// virtual table (`emails_fts`, configured with `content='', contentless_delete=1`
/// and `tokenize='unicode61 remove_diacritics 2'`).
public struct FTS5Indexer: Sendable {
    public init() {}

    // MARK: - Batch Indexing

    /// Indexes up to `batchSize` pending emails (`needsFtsIndex = 1`) inside an active
    /// write transaction.
    ///
    /// For any row that was previously indexed (`ftsIndexedAt != nil`), deletes the existing
    /// FTS5 entry (`DELETE FROM emails_fts WHERE rowid = ?`) before inserting the updated
    /// terms so the contentless index remains 100% consistent and passes `integrity-check`.
    @discardableResult
    public func indexPending(
        accountId: String? = nil,
        batchSize: Int = 100,
        now: Date = Date(),
        in db: Database
    ) throws -> Int {
        let clampedBatch = max(1, batchSize)
        let pendingEmails: [EmailRecord]
        if let accountId {
            pendingEmails = try EmailRecord.fetchAll(
                db,
                sql: """
                    SELECT *
                    FROM emails
                    WHERE accountId = ? AND needsFtsIndex = 1
                    ORDER BY rowid ASC
                    LIMIT ?
                """,
                arguments: [accountId, clampedBatch]
            )
        } else {
            pendingEmails = try EmailRecord.fetchAll(
                db,
                sql: """
                    SELECT *
                    FROM emails
                    WHERE needsFtsIndex = 1
                    ORDER BY rowid ASC
                    LIMIT ?
                """,
                arguments: [clampedBatch]
            )
        }

        guard !pendingEmails.isEmpty else { return 0 }
        let timestamp = now.timeIntervalSince1970

        for email in pendingEmails {
            guard let rowid = email.rowid else { continue }

            // Critical for contentless_delete=1 FTS5: delete existing entry before re-inserting.
            if email.ftsIndexedAt != nil {
                try db.execute(
                    sql: "DELETE FROM emails_fts WHERE rowid = ?",
                    arguments: [rowid]
                )
            }

            let fromText = Self.formatAddresses(email.parsedFrom)
            let toText = Self.formatAddresses(email.parsedTo)
            let ccText = Self.formatAddresses(email.parsedCc)
            let bodyText = Self.extractSearchableBody(for: email)

            try db.execute(
                sql: """
                    INSERT INTO emails_fts (rowid, subject, fromText, toText, ccText, bodyText, preview)
                    VALUES (?, ?, ?, ?, ?, ?, ?)
                """,
                arguments: [
                    rowid,
                    email.subject,
                    fromText,
                    toText,
                    ccText,
                    bodyText,
                    email.preview,
                ]
            )

            try db.execute(
                sql: "UPDATE emails SET needsFtsIndex = 0, ftsIndexedAt = ? WHERE rowid = ?",
                arguments: [timestamp, rowid]
            )
        }

        return pendingEmails.count
    }

    /// Indexes all pending emails across batches, committing each batch in its own write
    /// transaction so the UI remains responsive.
    @discardableResult
    public func indexAllPending(
        accountId: String? = nil,
        batchSize: Int = 100,
        now: Date = Date(),
        in writer: any DatabaseWriter
    ) throws -> Int {
        var totalIndexed = 0
        while true {
            let batchCount = try writer.write { db in
                try indexPending(
                    accountId: accountId,
                    batchSize: batchSize,
                    now: now,
                    in: db
                )
            }
            totalIndexed += batchCount
            if batchCount < max(1, batchSize) {
                break
            }
        }
        return totalIndexed
    }

    /// Removes indexed entries for the given `emails.rowid` values from `emails_fts`.
    public func deleteFromIndex(rowids: [Int64], in db: Database) throws {
        for rowid in rowids {
            try db.execute(
                sql: "DELETE FROM emails_fts WHERE rowid = ?",
                arguments: [rowid]
            )
        }
    }

    /// Runs SQLite's built-in FTS5 integrity check:
    /// `INSERT INTO emails_fts(emails_fts) VALUES('integrity-check')`.
    public func verifyIntegrity(in db: Database) throws {
        try db.execute(sql: "INSERT INTO emails_fts(emails_fts) VALUES('integrity-check')")
    }

    // MARK: - Search

    /// Executes an instant search query supporting free text, quoted phrases, and operators:
    /// `from:`, `to:`, `subject:`, `has:attachment`, `is:unread`, `is:read`, `is:pinned`, `in:`.
    public func search(
        accountId: String,
        query rawQuery: String,
        limit: Int = 50,
        offset: Int = 0,
        sort: SearchSortOrder = .dateDescending,
        includeTrashAndJunk: Bool = false,
        in db: Database
    ) throws -> [SearchHit] {
        let parsed = SearchQueryParser.parse(rawQuery)
        return try search(
            accountId: accountId,
            parsedQuery: parsed,
            limit: limit,
            offset: offset,
            sort: sort,
            includeTrashAndJunk: includeTrashAndJunk,
            in: db
        )
    }

    public func search(
        accountId: String,
        parsedQuery: ParsedSearchQuery,
        limit: Int = 50,
        offset: Int = 0,
        sort: SearchSortOrder = .dateDescending,
        includeTrashAndJunk: Bool = false,
        in db: Database
    ) throws -> [SearchHit] {
        guard !parsedQuery.isEmpty else { return [] }

        let clampedLimit = max(1, limit)
        let clampedOffset = max(0, offset)

        // Build FTS5 MATCH expression.
        var ftsClauses: [String] = []
        for term in parsedQuery.freeTextTerms {
            if let expr = Self.buildFTSExpression(column: nil, term: term) {
                ftsClauses.append(expr)
            }
        }
        for term in parsedQuery.fromTerms {
            if let expr = Self.buildFTSExpression(column: "fromText", term: term) {
                ftsClauses.append(expr)
            }
        }
        for term in parsedQuery.toTerms {
            if let expr = Self.buildFTSExpression(column: "toText", term: term) {
                ftsClauses.append(expr)
            }
        }
        for term in parsedQuery.subjectTerms {
            if let expr = Self.buildFTSExpression(column: "subject", term: term) {
                ftsClauses.append(expr)
            }
        }

        // If user entered only non-alphanumeric text (e.g. "???") and no SQL operators, return empty.
        let hasSQLOperators = parsedQuery.hasAttachment
            || parsedQuery.isUnread != nil
            || parsedQuery.isPinned != nil
            || !parsedQuery.inMailboxes.isEmpty
        if ftsClauses.isEmpty && !hasSQLOperators {
            return []
        }

        var whereClauses: [String] = []
        var arguments: [any DatabaseValueConvertible] = []

        let matchExpression = ftsClauses.joined(separator: " AND ")
        let useFTS = !matchExpression.isEmpty

        if useFTS {
            whereClauses.append("emails_fts MATCH ?")
            arguments.append(matchExpression)
        }

        whereClauses.append("emails.accountId = ?")
        arguments.append(accountId)

        if parsedQuery.hasAttachment {
            whereClauses.append("emails.hasAttachment = 1")
        }

        if let isUnread = parsedQuery.isUnread {
            if isUnread {
                whereClauses.append("COALESCE(json_extract(emails.keywordsJson, '$.\"$seen\"'), 0) != 1")
            } else {
                whereClauses.append("COALESCE(json_extract(emails.keywordsJson, '$.\"$seen\"'), 0) = 1")
            }
        }

        if let isPinned = parsedQuery.isPinned {
            if isPinned {
                whereClauses.append(
                    "(COALESCE(json_extract(emails.keywordsJson, '$.\"$flagged\"'), 0) = 1 OR COALESCE(json_extract(emails.keywordsJson, '$.\"$pinned\"'), 0) = 1)"
                )
            } else {
                whereClauses.append(
                    "(COALESCE(json_extract(emails.keywordsJson, '$.\"$flagged\"'), 0) != 1 AND COALESCE(json_extract(emails.keywordsJson, '$.\"$pinned\"'), 0) != 1)"
                )
            }
        }

        // Resolve `in:` mailbox filters.
        var explicitlyTargetingTrashOrJunk = false
        for target in parsedQuery.inMailboxes {
            let resolved = try resolveMailboxIds(accountId: accountId, target: target, in: db)
            guard !resolved.ids.isEmpty else {
                return []
            }
            if resolved.includesTrashOrJunk {
                explicitlyTargetingTrashOrJunk = true
            }
            let placeholders = Array(repeating: "?", count: resolved.ids.count).joined(separator: ", ")
            whereClauses.append("""
                EXISTS (
                    SELECT 1 FROM email_mailboxes em
                    WHERE em.accountId = emails.accountId
                      AND em.emailId = emails.id
                      AND em.mailboxId IN (\(placeholders))
                )
            """)
            for mailboxId in resolved.ids {
                arguments.append(mailboxId)
            }
        }

        if !includeTrashAndJunk && !explicitlyTargetingTrashOrJunk {
            let trashOrJunkIds = try String.fetchAll(
                db,
                sql: """
                    SELECT id FROM mailboxes
                    WHERE accountId = ?
                      AND LOWER(COALESCE(role, '')) IN (?, ?)
                """,
                arguments: [
                    accountId,
                    StorageConstants.MailboxRole.trash,
                    StorageConstants.MailboxRole.junk,
                ]
            )
            if !trashOrJunkIds.isEmpty {
                let placeholders = Array(repeating: "?", count: trashOrJunkIds.count).joined(separator: ", ")
                whereClauses.append("""
                    NOT EXISTS (
                        SELECT 1 FROM email_mailboxes em
                        WHERE em.accountId = emails.accountId
                          AND em.emailId = emails.id
                          AND em.mailboxId IN (\(placeholders))
                    )
                """)
                for id in trashOrJunkIds {
                    arguments.append(id)
                }
            }
        }

        let orderBy: String
        if useFTS, sort == .relevance {
            orderBy = "ftsRank ASC, emails.receivedAt DESC, emails.rowid DESC"
        } else {
            orderBy = "emails.receivedAt DESC, emails.rowid DESC"
        }

        let sql: String
        if useFTS {
            sql = """
                SELECT emails.*, bm25(emails_fts) AS ftsRank
                FROM emails_fts
                JOIN emails ON emails.rowid = emails_fts.rowid
                WHERE \(whereClauses.joined(separator: " AND "))
                ORDER BY \(orderBy)
                LIMIT ? OFFSET ?
            """
        } else {
            sql = """
                SELECT emails.*, 0.0 AS ftsRank
                FROM emails
                WHERE \(whereClauses.joined(separator: " AND "))
                ORDER BY \(orderBy)
                LIMIT ? OFFSET ?
            """
        }

        arguments.append(clampedLimit)
        arguments.append(clampedOffset)

        let rows = try Row.fetchAll(db, sql: sql, arguments: StatementArguments(arguments))
        return try rows.map { row in
            let email = try EmailRecord(row: row)
            let rank: Double = row["ftsRank"]
            return SearchHit(email: email, rank: rank)
        }
    }

    // MARK: - Helpers

    private func resolveMailboxIds(
        accountId: String,
        target: String,
        in db: Database
    ) throws -> (ids: [String], includesTrashOrJunk: Bool) {
        let rows = try Row.fetchAll(
            db,
            sql: """
                SELECT id, LOWER(COALESCE(role, '')) AS lowerRole
                FROM mailboxes
                WHERE accountId = ?
                  AND (id = ? OR LOWER(COALESCE(role, '')) = LOWER(?) OR LOWER(name) = LOWER(?))
            """,
            arguments: [accountId, target, target, target]
        )
        let ids: [String] = rows.map { $0["id"] }
        let includesTrashOrJunk = rows.contains { row in
            let role: String = row["lowerRole"]
            return role == StorageConstants.MailboxRole.trash
                || role == StorageConstants.MailboxRole.junk
        }
        return (ids, includesTrashOrJunk)
    }

    private static func buildFTSExpression(column: String?, term: SearchTerm) -> String? {
        let trimmed = term.value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              trimmed.unicodeScalars.contains(where: { CharacterSet.alphanumerics.contains($0) })
        else {
            return nil
        }

        let escaped = trimmed.replacingOccurrences(of: "\"", with: "\"\"")
        let quoted = term.isPhrase ? "\"\(escaped)\"" : "\"\(escaped)\"*"

        if let column {
            return "\(column) : \(quoted)"
        }
        return quoted
    }

    private static func formatAddresses(_ addresses: [EmailAddressValue]) -> String {
        addresses
            .map { address in
                if let name = address.name, !name.isEmpty {
                    return "\(name) \(address.email)"
                }
                return address.email
            }
            .joined(separator: " ")
    }

    private static func extractSearchableBody(for email: EmailRecord) -> String {
        if let plain = email.plainTextExtracted, !plain.isEmpty {
            return plain
        }
        if let text = email.textBody, !text.isEmpty {
            return text
        }
        if let html = email.htmlBody, !html.isEmpty {
            return stripHTML(html)
        }
        return ""
    }

    private static func stripHTML(_ html: String) -> String {
        // Remove <style>, <script>, and <head> blocks so CSS/JS never pollute search tokens.
        var cleaned = html
        for tag in ["style", "script", "head"] {
            let pattern = "<\(tag)\\b[^>]*>[\\s\\S]*?</\(tag)>"
            if let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) {
                let range = NSRange(cleaned.startIndex..<cleaned.endIndex, in: cleaned)
                cleaned = regex.stringByReplacingMatches(in: cleaned, range: range, withTemplate: " ")
            }
        }

        var result = ""
        result.reserveCapacity(cleaned.count)
        var insideTag = false
        for char in cleaned {
            if char == "<" {
                insideTag = true
                result.append(" ")
            } else if char == ">" {
                insideTag = false
            } else if !insideTag {
                result.append(char)
            }
        }

        // Decode common HTML entities.
        return result
            .replacingOccurrences(of: "&nbsp;", with: " ")
            .replacingOccurrences(of: "&amp;", with: "&")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&#39;", with: "'")
            .replacingOccurrences(of: "&apos;", with: "'")
    }
}
