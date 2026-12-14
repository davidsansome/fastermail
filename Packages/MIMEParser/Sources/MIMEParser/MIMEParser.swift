import Foundation

/// Structured errors and limit warnings produced by `MIMEParser`.
public enum MIMEParserError: Error, Sendable, Hashable, Codable, CustomStringConvertible {
    case emptyInput
    case inputTooLarge(limit: Int)
    case maxNestingDepthExceeded(limit: Int)
    case maxPartCountExceeded(limit: Int)
    case maxDecodedBytesExceeded(limit: Int)
    case headerTooLarge(limit: Int)
    case tooManyHeaders(limit: Int)
    case malformedMultipart(String)

    public var description: String {
        switch self {
        case .emptyInput:
            return "Empty MIME message input."
        case .inputTooLarge(let limit):
            return "Raw MIME input exceeded limit of \(limit) bytes."
        case .maxNestingDepthExceeded(let limit):
            return "MIME nesting depth exceeded limit of \(limit)."
        case .maxPartCountExceeded(let limit):
            return "MIME part count exceeded limit of \(limit)."
        case .maxDecodedBytesExceeded(let limit):
            return "Total decoded MIME bytes exceeded limit of \(limit) bytes."
        case .headerTooLarge(let limit):
            return "MIME header block exceeded limit of \(limit) bytes."
        case .tooManyHeaders(let limit):
            return "MIME header block exceeded limit of \(limit) header fields."
        case .malformedMultipart(let detail):
            return "Malformed multipart MIME structure: \(detail)"
        }
    }
}

/// Configurable DoS-protection limits for `MIMEParser`.
public struct MIMEParserLimits: Sendable, Hashable {
    /// Maximum raw input size accepted by `parse(_:)`. Default: `100 MB`.
    public var maxInputBytes: Int
    /// Maximum recursive nesting depth across `multipart/*` and embedded `message/rfc822` parts. Default: `10`.
    public var maxNestingDepth: Int
    /// Maximum total MIME parts processed in a single parse invocation (including nested `.eml` parts). Default: `200`.
    public var maxPartCount: Int
    /// Maximum cumulative decoded payload bytes across all parts. Default: `50 MB`.
    public var maxTotalDecodedBytes: Int
    /// Maximum bytes allowed for any single header block. Default: `1 MB`.
    public var maxHeaderBytes: Int
    /// Maximum header fields parsed in any single header block. Default: `2,000`.
    public var maxHeaderCount: Int
    /// When `true`, exceeding any limit throws `MIMEParserError`.
    /// When `false` (default), over-limit parts are safely truncated/skipped and recorded in `ParsedEmail.warnings`.
    public var strictLimits: Bool

    public static let `default` = MIMEParserLimits()

    public init(
        maxInputBytes: Int = 100 * 1024 * 1024,
        maxNestingDepth: Int = 10,
        maxPartCount: Int = 200,
        maxTotalDecodedBytes: Int = 50 * 1024 * 1024,
        maxHeaderBytes: Int = 1 * 1024 * 1024,
        maxHeaderCount: Int = 2_000,
        strictLimits: Bool = false
    ) {
        self.maxInputBytes = max(1, maxInputBytes)
        self.maxNestingDepth = max(0, maxNestingDepth)
        self.maxPartCount = max(1, maxPartCount)
        self.maxTotalDecodedBytes = max(0, maxTotalDecodedBytes)
        self.maxHeaderBytes = max(1, maxHeaderBytes)
        self.maxHeaderCount = max(1, maxHeaderCount)
        self.strictLimits = strictLimits
    }
}

/// Fast, hardened, pure-Swift 6 offline RFC 5322 / MIME parser.
///
/// Thread-safe and `Sendable`: a single `MIMEParser` instance can parse messages concurrently.
public struct MIMEParser: Sendable {
    public let limits: MIMEParserLimits

    public init(limits: MIMEParserLimits = .default) {
        self.limits = limits
    }

    /// Parses raw RFC 5322 / MIME message bytes into a structured `ParsedEmail`.
    public func parse(_ data: Data) throws -> ParsedEmail {
        guard !data.isEmpty else {
            throw MIMEParserError.emptyInput
        }
        guard data.count <= limits.maxInputBytes else {
            throw MIMEParserError.inputTooLarge(limit: limits.maxInputBytes)
        }
        var state = SharedParseState(limits: limits)
        return try parseEmail(data, depth: 0, state: &state)
    }

    /// Convenience overload for parsing a UTF-8 RFC 5322 / MIME string.
    public func parse(_ string: String) throws -> ParsedEmail {
        try parse(Data(string.utf8))
    }

    // MARK: - Internal Parse Engine

    private struct SharedParseState {
        let limits: MIMEParserLimits
        var partCount: Int = 0
        var decodedBytes: Int = 0

        var remainingPartBudget: Int {
            max(0, limits.maxPartCount - partCount)
        }

        var remainingByteBudget: Int {
            max(0, limits.maxTotalDecodedBytes - decodedBytes)
        }

        mutating func consumePart(local: inout LocalParseContext) throws -> Bool {
            if partCount >= limits.maxPartCount {
                try local.recordLimitError(.maxPartCountExceeded(limit: limits.maxPartCount), strict: limits.strictLimits)
                return false
            }
            partCount += 1
            return true
        }

        mutating func recordDecoded(
            byteCount: Int,
            wasTruncated: Bool,
            local: inout LocalParseContext
        ) throws {
            decodedBytes += byteCount
            if wasTruncated {
                try local.recordLimitError(.maxDecodedBytesExceeded(limit: limits.maxTotalDecodedBytes), strict: limits.strictLimits)
            }
        }
    }

    private struct LocalParseContext {
        var textBodies: [String] = []
        var htmlBodies: [String] = []
        var inlineParts: [String: InlinePart] = [:]
        var attachments: [MIMEAttachment] = []
        var warnings: [MIMEParserError] = []
        var isTruncated: Bool = false

        mutating func recordLimitError(_ error: MIMEParserError, strict: Bool) throws {
            isTruncated = true
            if !warnings.contains(error) {
                warnings.append(error)
            }
            if strict {
                throw error
            }
        }

        mutating func recordWarning(_ error: MIMEParserError) {
            if !warnings.contains(error) {
                warnings.append(error)
            }
        }
    }

    private func parseEmail(
        _ data: Data,
        depth: Int,
        state: inout SharedParseState
    ) throws -> ParsedEmail {
        var local = LocalParseContext()

        if depth > state.limits.maxNestingDepth {
            try local.recordLimitError(.maxNestingDepthExceeded(limit: state.limits.maxNestingDepth), strict: state.limits.strictLimits)
            return emptyEmail(warnings: local.warnings, isTruncated: true)
        }

        let split = HeaderParser.splitHeaderAndBody(data)
        let headerParse = HeaderParser.parseHeaders(
            from: split.headerData,
            maxHeaderBytes: state.limits.maxHeaderBytes,
            maxHeaderCount: state.limits.maxHeaderCount
        )
        if let headerWarning = headerParse.warning {
            try local.recordLimitError(headerWarning, strict: state.limits.strictLimits)
        }
        let headers = headerParse.headers

        let contentType = HeaderParser.parseContentType(headers["Content-Type"], default: .textPlainASCII)

        // Parse body / MIME tree starting at `depth`.
        try parseEntity(
            headers: headers,
            contentType: contentType,
            body: split.bodyData,
            depth: depth,
            inRelatedContext: false,
            isTopLevelMessage: true,
            state: &state,
            local: &local
        )

        // Structured RFC 5322 headers
        let subject = headers["Subject"].map { RFC2047Decoder.decode($0) }
        let from = AddressParser.parseAddressList(headers["From"])
        let sender = AddressParser.parseAddressList(headers["Sender"]).first
        let replyTo = AddressParser.parseAddressList(headers["Reply-To"])
        let to = AddressParser.parseAddressList(headers["To"])
        let cc = AddressParser.parseAddressList(headers["Cc"])
        let bcc = AddressParser.parseAddressList(headers["Bcc"])
        let rawDate = headers["Date"]
        let date = RFC5322DateParser.parse(rawDate)
        let messageID = headers["Message-ID"]?.trimmingCharacters(in: .whitespacesAndNewlines)
        let inReplyTo = headers["In-Reply-To"]?.trimmingCharacters(in: .whitespacesAndNewlines)
        let references = parseMessageIDList(headers.values(for: "References").joined(separator: " "))

        let listUnsubscribe = SecurityHeaderParser.parseListUnsubscribe(
            listUnsubscribe: headers["List-Unsubscribe"],
            listUnsubscribePost: headers["List-Unsubscribe-Post"]
        )
        let authenticationResults = headers.values(for: "Authentication-Results")
            .compactMap(SecurityHeaderParser.parseAuthenticationResults)
        let dkimSignatures = headers.values(for: "DKIM-Signature")
            .compactMap(SecurityHeaderParser.parseDKIMSignature)

        let textBody: String? = local.textBodies.isEmpty ? nil : local.textBodies.joined(separator: "\n")
        let htmlBody: String? = local.htmlBodies.isEmpty ? nil : local.htmlBodies.joined(separator: "\n")

        return ParsedEmail(
            headers: headers,
            subject: subject,
            from: from,
            sender: sender,
            replyTo: replyTo,
            to: to,
            cc: cc,
            bcc: bcc,
            date: date,
            rawDate: rawDate,
            messageID: messageID,
            inReplyTo: inReplyTo,
            references: references,
            contentType: contentType,
            textBody: textBody,
            htmlBody: htmlBody,
            inlineParts: local.inlineParts,
            attachments: local.attachments,
            listUnsubscribe: listUnsubscribe,
            authenticationResults: authenticationResults,
            dkimSignatures: dkimSignatures,
            warnings: local.warnings,
            isTruncated: local.isTruncated
        )
    }

    private func parseEntity(
        headers: MIMEHeaders,
        contentType: ContentType,
        body: Data,
        depth: Int,
        inRelatedContext: Bool,
        isTopLevelMessage: Bool,
        state: inout SharedParseState,
        local: inout LocalParseContext
    ) throws {
        if depth > state.limits.maxNestingDepth {
            try local.recordLimitError(.maxNestingDepthExceeded(limit: state.limits.maxNestingDepth), strict: state.limits.strictLimits)
            return
        }

        guard try state.consumePart(local: &local) else {
            return
        }

        // 1. Multipart container
        if contentType.isMultipart {
            try parseMultipart(
                headers: headers,
                contentType: contentType,
                body: body,
                depth: depth,
                inRelatedContext: inRelatedContext,
                state: &state,
                local: &local
            )
            return
        }

        // 2. Embedded `message/rfc822` (or `message/global`) inside a message
        if contentType.isMessageRFC822 && !isTopLevelMessage {
            try parseEmbeddedMessage(
                headers: headers,
                contentType: contentType,
                body: body,
                depth: depth,
                state: &state,
                local: &local
            )
            return
        }

        // 3. Leaf part (text, html, inline resource, or file attachment)
        try parseLeafPart(
            headers: headers,
            contentType: contentType,
            body: body,
            inRelatedContext: inRelatedContext,
            state: &state,
            local: &local
        )
    }

    private func parseMultipart(
        headers: MIMEHeaders,
        contentType: ContentType,
        body: Data,
        depth: Int,
        inRelatedContext: Bool,
        state: inout SharedParseState,
        local: inout LocalParseContext
    ) throws {
        guard let boundary = contentType.boundary, !boundary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            local.recordWarning(.malformedMultipart("Missing boundary for \(contentType.mimeType)"))
            if !body.isEmpty {
                try parseLeafPart(
                    headers: headers,
                    contentType: .textPlainASCII,
                    body: body,
                    inRelatedContext: false,
                    state: &state,
                    local: &local
                )
            }
            return
        }

        if depth + 1 > state.limits.maxNestingDepth {
            try local.recordLimitError(.maxNestingDepthExceeded(limit: state.limits.maxNestingDepth), strict: state.limits.strictLimits)
            return
        }

        // Pre-split child headers so `multipart/related` can honor `start="<cid>"` ordering
        // and `multipart/signed` can identify detached cryptographic signature parts.
        struct PreparedChild {
            let headers: MIMEHeaders
            let contentType: ContentType
            let body: Data
        }

        let defaultChildType: ContentType = (contentType.subtype == "digest") ? .messageRFC822 : .textPlainASCII

        var children: [PreparedChild] = []
        do {
            // `parseEntity` has already consumed at least 1 part, so `remainingPartBudget <= Int.max - 1`.
            let maxChildParts = state.remainingPartBudget + 1
            let splitResult = MultipartSplitter.split(body, boundary: boundary, maxParts: maxChildParts)
            if splitResult.hitPartLimit {
                try local.recordLimitError(.maxPartCountExceeded(limit: state.limits.maxPartCount), strict: state.limits.strictLimits)
            }

            // If no boundary delimiter line appeared anywhere in a non-empty body,
            // fall back to plain text instead of silently dropping content.
            if !splitResult.foundAnyDelimiter && !body.isEmpty {
                local.recordWarning(.malformedMultipart("Boundary '\(boundary)' not found in \(contentType.mimeType)"))
                try parseLeafPart(
                    headers: headers,
                    contentType: .textPlainASCII,
                    body: body,
                    inRelatedContext: false,
                    state: &state,
                    local: &local
                )
                return
            }

            children.reserveCapacity(splitResult.parts.count)
            for rawPart in splitResult.parts {
                let partSplit = HeaderParser.splitHeaderAndBody(rawPart)
                let partHeadersResult = HeaderParser.parseHeaders(
                    from: partSplit.headerData,
                    maxHeaderBytes: state.limits.maxHeaderBytes,
                    maxHeaderCount: state.limits.maxHeaderCount
                )
                if let warning = partHeadersResult.warning {
                    try local.recordLimitError(warning, strict: state.limits.strictLimits)
                }
                let partHeaders = partHeadersResult.headers
                let partContentType = HeaderParser.parseContentType(partHeaders["Content-Type"], default: defaultChildType)
                children.append(PreparedChild(
                    headers: partHeaders,
                    contentType: partContentType,
                    body: partSplit.bodyData
                ))
            }
        }

        if contentType.subtype == "related", let startParam = contentType.parameters["start"] {
            let startCID = ParsedEmail.normalizeContentID(startParam)
            if let rootIdx = children.firstIndex(where: { child in
                guard let cid = child.headers["Content-ID"] else { return false }
                return ParsedEmail.normalizeContentID(cid).caseInsensitiveCompare(startCID) == .orderedSame
            }), rootIdx != 0 {
                let root = children.remove(at: rootIdx)
                children.insert(root, at: 0)
            }
        }

        for (index, child) in children.enumerated() {
            // For `multipart/signed` (RFC 1847), skip the detached signature part (index 1) from user attachments
            // while still counting it toward part limits.
            if contentType.subtype == "signed" && index == 1 && isDetachedSignatureType(child.contentType) {
                guard try state.consumePart(local: &local) else { return }
                continue
            }

            // Per RFC 2387, index 0 of `multipart/related` is the root presentation part (often `text/html`
            // carrying its own `Content-ID` for `start=`); sibling parts (`index > 0`) are inline related resources.
            let childInRelated = inRelatedContext || (contentType.subtype == "related" && index > 0)

            try parseEntity(
                headers: child.headers,
                contentType: child.contentType,
                body: child.body,
                depth: depth + 1,
                inRelatedContext: childInRelated,
                isTopLevelMessage: false,
                state: &state,
                local: &local
            )
        }
    }

    private func parseEmbeddedMessage(
        headers: MIMEHeaders,
        contentType: ContentType,
        body: Data,
        depth: Int,
        state: inout SharedParseState,
        local: inout LocalParseContext
    ) throws {
        let transferEncoding = headers["Content-Transfer-Encoding"]
        let decoded = ContentTransferDecoder.decode(
            body,
            encoding: transferEncoding,
            maxOutputBytes: state.remainingByteBudget
        )
        try state.recordDecoded(byteCount: decoded.data.count, wasTruncated: decoded.wasTruncated, local: &local)

        let embedded: ParsedEmail?
        if decoded.data.isEmpty {
            embedded = nil
        } else if depth + 1 > state.limits.maxNestingDepth {
            try local.recordLimitError(.maxNestingDepthExceeded(limit: state.limits.maxNestingDepth), strict: state.limits.strictLimits)
            embedded = nil
        } else {
            let parsed = try parseEmail(decoded.data, depth: depth + 1, state: &state)
            if parsed.isTruncated {
                local.isTruncated = true
                for warning in parsed.warnings where !local.warnings.contains(warning) {
                    local.warnings.append(warning)
                }
            }
            embedded = parsed
        }

        let disposition = HeaderParser.parseContentDisposition(headers["Content-Disposition"])
        let normalizedCID = headers["Content-ID"].map(ParsedEmail.normalizeContentID)
        let filename = resolveEmbeddedEmailFilename(
            disposition: disposition,
            contentType: contentType,
            embedded: embedded
        )

        let attachment = MIMEAttachment(
            filename: filename,
            mimeType: contentType.mimeType,
            contentID: normalizedCID?.isEmpty == true ? nil : normalizedCID,
            isInline: disposition?.isInline ?? false,
            data: decoded.data,
            headers: headers,
            embeddedEmail: embedded
        )
        local.attachments.append(attachment)
    }

    private func parseLeafPart(
        headers: MIMEHeaders,
        contentType: ContentType,
        body: Data,
        inRelatedContext: Bool,
        state: inout SharedParseState,
        local: inout LocalParseContext
    ) throws {
        let transferEncoding = headers["Content-Transfer-Encoding"]
        let decoded = ContentTransferDecoder.decode(
            body,
            encoding: transferEncoding,
            maxOutputBytes: state.remainingByteBudget
        )
        try state.recordDecoded(byteCount: decoded.data.count, wasTruncated: decoded.wasTruncated, local: &local)

        let disposition = HeaderParser.parseContentDisposition(headers["Content-Disposition"])
        let rawCID = headers["Content-ID"]
        let normalizedCID: String? = rawCID.flatMap {
            let norm = ParsedEmail.normalizeContentID($0)
            return norm.isEmpty ? nil : norm
        }
        let contentLocation = headers["Content-Location"]?.trimmingCharacters(in: .whitespacesAndNewlines)
        let explicitFilename = disposition?.filename ?? contentType.name

        let isExplicitAttachment = disposition?.isAttachment ?? false
        let isExplicitInline = disposition?.isInline ?? false
        let isPrimaryBodyType = (contentType.mimeType == "text/plain" || contentType.mimeType == "text/html")

        // 1. Inline-only `cid:` resources belong exclusively to `multipart/related` non-text siblings
        //    (when not explicitly marked as attachments). Duplicate CIDs preserve the first inline part
        //    and keep the second part as an attachment so nothing is silently lost.
        if !isPrimaryBodyType, let cid = normalizedCID {
            let inlinePart = InlinePart(
                contentID: cid,
                mimeType: contentType.mimeType,
                filename: explicitFilename,
                contentLocation: contentLocation,
                data: decoded.data,
                headers: headers
            )
            if inRelatedContext && !isExplicitAttachment {
                if local.inlineParts[cid] == nil {
                    local.inlineParts[cid] = inlinePart
                    return
                }
                // Duplicate Content-ID: fall through to preserve as an attachment.
            } else {
                // Outside `multipart/related` (e.g., Apple Mail inline photo in `multipart/mixed`
                // with `Content-Disposition: inline` + `Content-ID`), register for `cid:` lookup
                // AND still include in `attachments` so users can view/save the file.
                if local.inlineParts[cid] == nil {
                    local.inlineParts[cid] = inlinePart
                }
            }
        }

        // 2. Body text parts (`text/plain` or `text/html`) when not explicitly marked as an attachment.
        if !isExplicitAttachment && isPrimaryBodyType {
            // Treat a named text part as a file attachment unless it is explicitly inline and no body exists yet.
            let hasAnyBody = !local.textBodies.isEmpty || !local.htmlBodies.isEmpty
            if let filename = explicitFilename, (!isExplicitInline || hasAnyBody) {
                let attachment = MIMEAttachment(
                    filename: filename,
                    mimeType: contentType.mimeType,
                    contentID: normalizedCID,
                    isInline: isExplicitInline,
                    data: decoded.data,
                    headers: headers
                )
                local.attachments.append(attachment)
                return
            }

            let text = CharsetDecoder.decode(decoded.data, charset: contentType.charset)
            if contentType.mimeType == "text/plain" {
                local.textBodies.append(text)
            } else {
                local.htmlBodies.append(text)
            }
            return
        }

        // 3. Remaining leaf parts (PDF, Office docs, images without cid:, Apple Mail inline photos, calendar invites, explicit attachments).
        let filename = explicitFilename ?? fallbackFilename(for: contentType)
        let attachment = MIMEAttachment(
            filename: filename,
            mimeType: contentType.mimeType,
            contentID: normalizedCID,
            isInline: isExplicitInline,
            data: decoded.data,
            headers: headers
        )
        local.attachments.append(attachment)
    }

    // MARK: - Helpers

    private func isDetachedSignatureType(_ contentType: ContentType) -> Bool {
        let mime = contentType.mimeType
        return mime == "application/pgp-signature"
            || mime == "application/pkcs7-signature"
            || mime == "application/x-pkcs7-signature"
    }

    private func resolveEmbeddedEmailFilename(
        disposition: ContentDisposition?,
        contentType: ContentType,
        embedded: ParsedEmail?
    ) -> String {
        if let name = disposition?.filename, !name.isEmpty {
            return name
        }
        if let name = contentType.name, !name.isEmpty {
            return name
        }
        if let subject = embedded?.subject?.trimmingCharacters(in: .whitespacesAndNewlines), !subject.isEmpty {
            let sanitized = subject
                .replacingOccurrences(of: "/", with: "-")
                .replacingOccurrences(of: ":", with: "-")
                .replacingOccurrences(of: "\r", with: "")
                .replacingOccurrences(of: "\n", with: "")
            let truncated = String(sanitized.prefix(80)).trimmingCharacters(in: .whitespacesAndNewlines)
            if !truncated.isEmpty {
                return truncated.lowercased().hasSuffix(".eml") ? truncated : "\(truncated).eml"
            }
        }
        return "message.eml"
    }

    private func fallbackFilename(for contentType: ContentType) -> String {
        switch contentType.mimeType {
        case "application/pdf": return "attachment.pdf"
        case "image/png": return "image.png"
        case "image/jpeg", "image/jpg": return "image.jpg"
        case "image/gif": return "image.gif"
        case "image/webp": return "image.webp"
        case "image/heic": return "image.heic"
        case "text/calendar": return "invite.ics"
        case "text/csv": return "attachment.csv"
        case "text/plain": return "attachment.txt"
        case "text/html": return "attachment.html"
        case "message/rfc822", "message/global": return "message.eml"
        default:
            let safeSub = contentType.subtype.filter { $0.isLetter || $0.isNumber }
            return safeSub.isEmpty ? "attachment.bin" : "attachment.\(safeSub)"
        }
    }

    private func parseMessageIDList(_ raw: String) -> [String] {
        guard !raw.isEmpty else { return [] }
        var ids: [String] = []
        var current = ""
        var inAngle = false

        for ch in raw {
            if ch == "<" {
                inAngle = true
                current = "<"
            } else if ch == ">" && inAngle {
                current.append(">")
                inAngle = false
                ids.append(current)
                current = ""
            } else if inAngle {
                current.append(ch)
            }
        }
        return ids
    }

    private func emptyEmail(warnings: [MIMEParserError], isTruncated: Bool) -> ParsedEmail {
        ParsedEmail(
            headers: MIMEHeaders(),
            subject: nil,
            from: [],
            sender: nil,
            replyTo: [],
            to: [],
            cc: [],
            bcc: [],
            date: nil,
            rawDate: nil,
            messageID: nil,
            inReplyTo: nil,
            references: [],
            contentType: .textPlainASCII,
            textBody: nil,
            htmlBody: nil,
            inlineParts: [:],
            attachments: [],
            listUnsubscribe: nil,
            authenticationResults: [],
            dkimSignatures: [],
            warnings: warnings,
            isTruncated: isTruncated
        )
    }
}
