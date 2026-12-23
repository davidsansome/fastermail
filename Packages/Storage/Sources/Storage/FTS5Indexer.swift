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

/// What a search result shows of an email. A type of its own, so that it can't be written over the stored
/// email, or opened as a message with no body.
public struct SearchResultEmail: Equatable, Sendable, FetchableRecord {
    public let id: String
    public let threadId: String
    public let receivedAt: Double
    public let subject: String
    public let fromJson: String
    public let preview: String
    /// The start of the text, to show for an email with no preview.
    public let textStart: String?
    public let hasAttachment: Bool
    public let keywordsJson: String
    public let mailboxIdsJson: String

    private static let textStartLength = 1000

    /// Only columns stored ahead of the bodies, except for the text of an email with no preview.
    fileprivate static let columnsSQL = """
        emails.id, emails.threadId, emails.receivedAt, emails.subject, emails.fromJson, emails.preview,
        emails.hasAttachment, emails.keywordsJson, emails.mailboxIdsJson,
        CASE WHEN emails.preview = '' THEN
            substr(ltrim(emails.plainTextExtracted, char(9, 10, 13, 32)), 1, \(textStartLength))
        END AS textStart
        """

    public init(row: Row) {
        id = row["id"]
        threadId = row["threadId"]
        receivedAt = row["receivedAt"]
        subject = row["subject"]
        fromJson = row["fromJson"]
        preview = row["preview"]
        textStart = row["textStart"]
        hasAttachment = row["hasAttachment"]
        keywordsJson = row["keywordsJson"]
        mailboxIdsJson = row["mailboxIdsJson"]
    }

    /// For a match from the server, which may not be stored.
    public init(_ record: EmailRecord) {
        id = record.id
        threadId = record.threadId
        receivedAt = record.receivedAt
        subject = record.subject
        fromJson = record.fromJson
        preview = record.preview
        textStart = record.preview.isEmpty
            ? record.plainTextExtracted.map {
                String($0.drop(while: \.isWhitespace).prefix(Self.textStartLength))
            }
            : nil
        hasAttachment = record.hasAttachment
        keywordsJson = record.keywordsJson
        mailboxIdsJson = record.mailboxIdsJson
    }

    public var parsedFrom: [EmailAddressValue] {
        StorageJSON.parseAddresses(from: fromJson)
    }

    public var parsedMailboxIds: Set<String> {
        StorageJSON.parseMailboxIDs(from: mailboxIdsJson)
    }

    public var isUnread: Bool {
        StorageJSON.parseKeywords(from: keywordsJson)["$seen"] != true
    }

    public var isPinned: Bool {
        let keywords = StorageJSON.parseKeywords(from: keywordsJson)
        return keywords["$flagged"] == true || keywords["$pinned"] == true
    }
}

public struct SearchHit: Equatable, Sendable {
    public let email: SearchResultEmail
    /// How well it matches, less being better. 0 unless sorted by relevance.
    public let rank: Double

    public init(email: SearchResultEmail, rank: Double) {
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

    /// Indexes up to `batchSize` pending emails (`needsFtsIndex = 1`), newest received first, inside an
    /// active write transaction.
    ///
    /// For any row that was previously indexed (`ftsIndexedAt != nil`), deletes the existing
    /// FTS5 entry (`DELETE FROM emails_fts WHERE rowid = ?`) before inserting the updated
    /// terms so the contentless index remains 100% consistent and passes `integrity-check`.
    ///
    /// A row that can't be indexed is left pending and added to `unindexable`, which later batches
    /// pass over. Errors that aren't about one row (the database closing, a full disk) are thrown.
    ///
    /// - Returns: The number of rows taken up, so zero means there was nothing left to try.
    @discardableResult
    public func indexPending(
        accountId: String? = nil,
        batchSize: Int = 100,
        now: Date = Date(),
        unindexable: inout Set<Int64>,
        in db: Database
    ) throws -> Int {
        let rowids = try pendingRowids(accountId: accountId, limit: max(1, batchSize), skipping: unindexable, in: db)

        for rowid in rowids {
            do {
                // Undoes a row that fails part way, so the rest of the batch stands.
                try db.inSavepoint {
                    try index(rowid: rowid, now: now, in: db)
                    return .commit
                }
            } catch where Self.isAboutOneRow(error) {
                unindexable.insert(rowid)
            }
        }
        return rowids.count
    }

    /// One batch, without remembering what failed.
    @discardableResult
    public func indexPending(
        accountId: String? = nil,
        batchSize: Int = 100,
        now: Date = Date(),
        in db: Database
    ) throws -> Int {
        var unindexable: Set<Int64> = []
        return try indexPending(
            accountId: accountId,
            batchSize: batchSize,
            now: now,
            unindexable: &unindexable,
            in: db
        )
    }

    private func pendingRowids(
        accountId: String?,
        limit: Int,
        skipping unindexable: Set<Int64>,
        in db: Database
    ) throws -> [Int64] {
        var conditions = "needsFtsIndex = 1"
        var arguments: StatementArguments = []
        if let accountId {
            conditions += " AND accountId = ?"
            arguments += [accountId]
        }
        if !unindexable.isEmpty {
            conditions += " AND rowid NOT IN (SELECT value FROM json_each(?))"
            arguments += ["[\(unindexable.map(String.init).joined(separator: ","))]"]
        }
        arguments += [limit]
        // Ties in the order of the index, so that nothing is sorted.
        return try Int64.fetchAll(
            db,
            sql: "SELECT rowid FROM emails WHERE \(conditions) ORDER BY receivedAt DESC, rowid ASC LIMIT ?",
            arguments: arguments
        )
    }

    /// Only what is known to be one row's fault: its values not decoding, or SQLite refusing them. Anything
    /// else would mark every row in turn.
    private static func isAboutOneRow(_ error: Error) -> Bool {
        if error is CancellationError { return false }
        guard let code = (error as? DatabaseError)?.resultCode else { return true }
        return [.SQLITE_CONSTRAINT, .SQLITE_TOOBIG, .SQLITE_MISMATCH, .SQLITE_RANGE].contains(code)
    }

    private func index(rowid: Int64, now: Date, in db: Database) throws {
        guard let email = try EmailRecord.fetchOne(
            db,
            sql: "SELECT * FROM emails WHERE rowid = ?",
            arguments: [rowid]
        ) else { return }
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
            arguments: [now.timeIntervalSince1970, rowid]
        )
    }

    /// Indexes everything pending, each batch in its own write transaction with a pause after it, so
    /// that the app's own writes get in between. Stops between batches, or within one, when cancelled.
    ///
    /// - Returns: The number of rows taken up.
    @discardableResult
    public func indexAllPending(
        accountId: String? = nil,
        batchSize: Int = 100,
        now: @Sendable () -> Date = { Date() },
        unindexable: inout Set<Int64>,
        in writer: any DatabaseWriter
    ) async throws -> Int {
        var total = 0
        while true {
            try Task.checkCancellation()
            let skipped = unindexable
            // Most looks find nothing, and shouldn't take the writer to learn it.
            let isPending = try await writer.read { db in
                try !pendingRowids(accountId: accountId, limit: 1, skipping: skipped, in: db).isEmpty
            }
            guard isPending else { return total }
            let timestamp = now()
            let (count, failed) = try await writer.write { db in
                var failed = skipped
                let count = try indexPending(
                    accountId: accountId,
                    batchSize: batchSize,
                    now: timestamp,
                    unindexable: &failed,
                    in: db
                )
                return (count, failed)
            }
            unindexable = failed
            total += count
            if count < max(1, batchSize) {
                return total
            }
            try await Task.sleep(for: .milliseconds(10))
        }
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
        among emailIds: [String]? = nil,
        in db: Database
    ) throws -> [SearchHit] {
        guard emailIds != nil || !parsedQuery.isEmpty else { return [] }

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
        if ftsClauses.isEmpty && !hasSQLOperators && emailIds == nil {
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

        if let emailIds {
            guard !emailIds.isEmpty else { return [] }
            whereClauses.append("emails.id IN (\(Array(repeating: "?", count: emailIds.count).joined(separator: ", ")))")
            for id in emailIds {
                arguments.append(id)
            }
        }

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
        // Ranking looks up every matching word again, about half the time a search for one letter takes.
        let isRanked = useFTS && sort == .relevance
        if isRanked {
            orderBy = "ftsRank ASC, emails.receivedAt DESC, emails.rowid DESC"
        } else {
            orderBy = "emails.receivedAt DESC, emails.rowid DESC"
        }

        let sql: String
        if useFTS {
            sql = """
                SELECT \(SearchResultEmail.columnsSQL), \(isRanked ? "bm25(emails_fts)" : "0.0") AS ftsRank
                FROM emails_fts
                JOIN emails ON emails.rowid = emails_fts.rowid
                WHERE \(whereClauses.joined(separator: " AND "))
                ORDER BY \(orderBy)
                LIMIT ? OFFSET ?
            """
        } else {
            sql = """
                SELECT \(SearchResultEmail.columnsSQL), 0.0 AS ftsRank
                FROM emails
                WHERE \(whereClauses.joined(separator: " AND "))
                ORDER BY \(orderBy)
                LIMIT ? OFFSET ?
            """
        }

        arguments.append(clampedLimit)
        arguments.append(clampedOffset)

        let rows = try Row.fetchAll(db, sql: sql, arguments: StatementArguments(arguments))
        return rows.map { row in
            SearchHit(email: SearchResultEmail(row: row), rank: row["ftsRank"])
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
