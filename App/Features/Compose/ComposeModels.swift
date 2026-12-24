import CoreTransferable
import Foundation
import JMAPClient
import Storage
import UniformTypeIdentifiers

// MARK: - Focus Management

enum ComposeFocusField: Hashable, Sendable {
    case to
    case cc
    case bcc
    case wildcardAlias
    case subject
    case body
}

// MARK: - Recipient Field Kind

enum ComposeRecipientFieldKind: String, CaseIterable, Hashable, Sendable {
    case to
    case cc
    case bcc

    var label: String {
        switch self {
        case .to: "To"
        case .cc: "Cc"
        case .bcc: "Bcc"
        }
    }

    var accessibilityIdentifier: String {
        switch self {
        case .to: "compose.toField"
        case .cc: "compose.ccField"
        case .bcc: "compose.bccField"
        }
    }
}

// MARK: - Phase

enum ComposePhase: Hashable, Sendable {
    /// What the message starts from is being read or downloaded.
    case loading
    case missing(MissingOriginal)
    /// Filled in, and the user's from here on.
    case ready
}

/// Why there is no message to quote, or no draft to edit.
enum MissingOriginal: Error, Hashable, Sendable {
    case failed
    /// It is asked for again on reconnecting.
    case offline
    case notFound

    func title(isDraft: Bool) -> String {
        switch self {
        case .failed: isDraft ? "Couldn’t load the draft" : "Couldn’t load the original message"
        case .offline: "You’re offline"
        case .notFound: isDraft ? "Draft no longer on the server" : "Message no longer on the server"
        }
    }

    func message(isDraft: Bool) -> String {
        switch self {
        case .failed:
            isDraft
                ? "It can’t be edited until all of it is on this device."
                : "It can’t be quoted until all of it is on this device."
        case .offline:
            isDraft
                ? "This draft isn’t on this device. It will load when you’re back online."
                : "The original message isn’t on this device. It will load when you’re back online."
        case .notFound:
            isDraft
                ? "It may have been sent or deleted elsewhere."
                : "Its text can’t be loaded, so it can’t be quoted."
        }
    }

    var systemImage: String {
        switch self {
        case .failed: "exclamationmark.triangle"
        case .offline: "wifi.slash"
        case .notFound: "questionmark.folder"
        }
    }
}

extension Result where Failure == MissingOriginal {
    var isWorthAnotherRequest: Bool {
        switch self {
        case .success, .failure(.notFound): false
        case .failure(.failed), .failure(.offline): true
        }
    }
}

extension ComposeMode {
    /// Starts from a stored message, not from nothing.
    var needsStoredMessage: Bool {
        switch self {
        case .new, .mailto: false
        case .reply, .replyAll, .forward, .editDraft: true
        }
    }
}

// MARK: - Offline Contact Autocomplete Models

enum ComposeContactSource: String, Hashable, Sendable {
    case contactCard
    case emailHistory

    var badgeTitle: String {
        switch self {
        case .contactCard: "Contact"
        case .emailHistory: "Recent"
        }
    }

    var systemImage: String {
        switch self {
        case .contactCard: "person.crop.circle"
        case .emailHistory: "clock"
        }
    }
}

struct ComposeContactSuggestion: Identifiable, Hashable, Sendable {
    let id: String
    let displayName: String
    let email: String
    let normalizedEmail: String
    let source: ComposeContactSource
    let interactionCount: Int
    let lastUsedAt: Double

    var primaryTitle: String {
        let trimmed = displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? email : trimmed
    }

    var initials: String {
        let sourceText = primaryTitle
        let words = sourceText
            .split { $0.isWhitespace || $0 == "." || $0 == "_" || $0 == "-" }
            .filter { !$0.isEmpty }
        if words.count >= 2 {
            let first = words[0].prefix(1)
            let second = words[1].prefix(1)
            return "\(first)\(second)".uppercased()
        }
        return String(sourceText.prefix(2)).uppercased()
    }

    var asEmailAddressValue: EmailAddressValue {
        let trimmed = displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        return EmailAddressValue(name: trimmed.isEmpty ? nil : trimmed, email: email)
    }
}

// MARK: - Attachment Models

enum ComposeAttachmentState: Equatable, Sendable {
    case uploading(progress: Double)
    case uploaded(blobId: String)
    case reused(blobId: String)
    case failed(message: String)

    var blobId: String? {
        switch self {
        case .uploaded(let id), .reused(let id):
            return id
        case .uploading, .failed:
            return nil
        }
    }

    var isUploading: Bool {
        if case .uploading = self { return true }
        return false
    }

    var isReused: Bool {
        if case .reused = self { return true }
        return false
    }

    var isFailed: Bool {
        if case .failed = self { return true }
        return false
    }
}

struct ComposeAttachmentItem: Identifiable, Equatable, Sendable {
    let id: UUID
    let filename: String
    let mimeType: String
    var byteCount: Int64
    var state: ComposeAttachmentState
    /// The copy of the file in `DraftAttachmentStore`, for what the user attached, once it is made.
    var localFile: String?
    var lostBlobs: Int?
    var cid: String?
    var disposition: String?

    init(
        id: UUID = UUID(),
        filename: String,
        mimeType: String,
        byteCount: Int64,
        state: ComposeAttachmentState,
        localFile: String? = nil,
        cid: String? = nil,
        disposition: String? = "attachment"
    ) {
        self.id = id
        self.filename = ComposeHelpers.sanitizeAttachmentFilename(filename)
        self.mimeType = mimeType
        self.byteCount = byteCount
        self.state = state
        self.localFile = localFile
        self.cid = cid
        self.disposition = disposition
    }

    /// As stored in a draft, or in an email, with or without a blob.
    init(_ value: EmailAttachmentValue, state: ComposeAttachmentState) {
        self.init(
            filename: value.name ?? "attachment",
            mimeType: value.type,
            byteCount: value.size,
            state: state,
            localFile: value.localFile,
            cid: value.cid,
            disposition: value.disposition ?? "attachment"
        )
        lostBlobs = value.lostBlobs
    }

    /// `nil` if there is nothing to store: a file that is still being copied, or couldn't be.
    var asEmailAttachmentValue: EmailAttachmentValue? {
        guard localFile != nil || state.blobId != nil else { return nil }
        return EmailAttachmentValue(
            partId: nil,
            blobId: state.blobId ?? "",
            name: ComposeHelpers.sanitizeAttachmentFilename(filename),
            type: mimeType,
            size: byteCount,
            cid: cid,
            disposition: disposition ?? "attachment",
            localFile: localFile,
            lostBlobs: lostBlobs
        )
    }
}

/// Why a file could not be attached, or is no longer there to upload.
enum ComposeAttachmentError: Error {
    case fileTooLarge(limit: Int64)
    case totalTooLarge(limit: Int64)
    case unreadablePhoto
    case fileMissing(String)
    case droppedByServer

    var message: String {
        func text(_ limit: Int64) -> String {
            ByteCountFormatter.string(fromByteCount: limit, countStyle: .file)
        }
        return switch self {
        case .fileTooLarge(let limit): "File exceeds the \(text(limit)) upload limit."
        case .totalTooLarge(let limit): "Total attachments exceed the \(text(limit)) limit."
        case .unreadablePhoto: "Could not read photo"
        case .fileMissing(let name):
            "“\(name)” was not uploaded and is no longer on this device. Remove it and attach it again."
        case .droppedByServer: "The server no longer has this file."
        }
    }

    static func message(for error: any Error) -> String {
        if let error = error as? Self { return error.message }
        if error is DraftAttachmentStore.NotAFileError {
            return "Folders and packages can’t be attached."
        }
        if (error as? CocoaError)?.code == .fileWriteOutOfSpace {
            return "There isn’t enough space on this device to attach the file."
        }
        return error.localizedDescription
    }
}

/// A photo from the picker, as a file, so that it is never all in memory.
struct PickedPhoto: Transferable {
    /// In the temporary directory, for the receiver to move away or remove.
    let url: URL

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(importedContentType: .image) { received in
            // The received file goes once this returns. The copy shares its storage.
            let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.copyItem(at: received.file, to: url)
            return Self(url: url)
        }
    }
}

// MARK: - Draft Auto-Save Status

enum DraftSaveStatus: Equatable, Sendable {
    case idle
    case saving
    case savedLocal
    case syncedRemote
    case offline

    var label: String? {
        switch self {
        case .idle: nil
        case .saving: "Saving draft..."
        case .savedLocal: "Draft saved"
        case .syncedRemote: "Draft synced"
        case .offline: "Saved offline"
        }
    }
}

// MARK: - Scheduled Send Presets

struct ScheduledSendPreset: Identifiable, Equatable, Sendable {
    let id: String
    let title: String
    let subtitle: String
    let systemImage: String
    let date: Date
    let wasClamped: Bool

    static func presets(
        now: Date = Date(),
        maxDelayedSendSeconds: Int,
        calendar: Calendar = .current
    ) -> [ScheduledSendPreset] {
        let maxDate: Date? = maxDelayedSendSeconds > 0
            ? now.addingTimeInterval(TimeInterval(maxDelayedSendSeconds))
            : nil
        let minDate = now.addingTimeInterval(120)

        func clampDate(_ candidate: Date) -> (Date, Bool) {
            var resolved = max(candidate, minDate)
            var clamped = false
            if let maxDate, resolved > maxDate {
                resolved = maxDate
                clamped = true
            }
            return (resolved, clamped)
        }

        // 1. Later today (today 6:00 PM if >= 30m away, otherwise +2 hours rounded to 5m)
        let laterTodayCandidate: Date = {
            if let sixPM = calendar.date(bySettingHour: 18, minute: 0, second: 0, of: now),
               sixPM.timeIntervalSince(now) >= 1800 {
                return sixPM
            }
            let twoHours = now.addingTimeInterval(2 * 3600)
            let comps = calendar.dateComponents([.year, .month, .day, .hour, .minute], from: twoHours)
            let roundedMinute = ((comps.minute ?? 0) / 5) * 5
            return calendar.date(
                from: DateComponents(
                    year: comps.year,
                    month: comps.month,
                    day: comps.day,
                    hour: comps.hour,
                    minute: roundedMinute
                )
            ) ?? twoHours
        }()

        // 2. Tomorrow morning (tomorrow 8:00 AM)
        let tomorrowBase = calendar.date(byAdding: .day, value: 1, to: now) ?? now.addingTimeInterval(86400)
        let tomorrowMorningCandidate = calendar.date(
            bySettingHour: 8, minute: 0, second: 0, of: tomorrowBase
        ) ?? tomorrowBase

        // 3. Tomorrow afternoon (tomorrow 1:00 PM)
        let tomorrowAfternoonCandidate = calendar.date(
            bySettingHour: 13, minute: 0, second: 0, of: tomorrowBase
        ) ?? tomorrowBase.addingTimeInterval(5 * 3600)

        // 4. Next week (next Monday 8:00 AM using calendar.nextDate for calendar-system safety)
        let nextWeekCandidate: Date = {
            calendar.nextDate(
                after: now,
                matching: DateComponents(hour: 8, minute: 0, second: 0, weekday: 2),
                matchingPolicy: .nextTime
            ) ?? now.addingTimeInterval(7 * 86400)
        }()

        let specs: [(String, String, String, Date)] = [
            ("later-today", "Later today", "sun.haze", laterTodayCandidate),
            ("tomorrow-morning", "Tomorrow morning", "sunrise", tomorrowMorningCandidate),
            ("tomorrow-afternoon", "Tomorrow afternoon", "sun.max", tomorrowAfternoonCandidate),
            ("next-week", "Next week", "calendar", nextWeekCandidate),
        ]

        let formatter = DateFormatter()
        formatter.dateFormat = "EEE, MMM d 'at' h:mm a"

        var seenDates = Set<Int>()
        var results: [ScheduledSendPreset] = []
        for (id, title, icon, candidate) in specs {
            let (date, clamped) = clampDate(candidate)
            let minuteBucket = Int(date.timeIntervalSince1970 / 60)
            guard seenDates.insert(minuteBucket).inserted else { continue }
            results.append(
                ScheduledSendPreset(
                    id: id,
                    title: title,
                    subtitle: formatter.string(from: date),
                    systemImage: icon,
                    date: date,
                    wasClamped: clamped
                )
            )
        }
        return results
    }

    /// Recomputes a preset's target date at tap time, always clamped to `[now + 120s, maxDate]`.
    static func resolvedDate(
        forPresetId id: String,
        now: Date = Date(),
        maxDelayedSendSeconds: Int,
        calendar: Calendar = .current
    ) -> Date {
        let fresh = presets(now: now, maxDelayedSendSeconds: maxDelayedSendSeconds, calendar: calendar)
        if let matched = fresh.first(where: { $0.id == id }) {
            return matched.date
        }
        let minDate = now.addingTimeInterval(120)
        if maxDelayedSendSeconds > 0 {
            return min(minDate, now.addingTimeInterval(TimeInterval(maxDelayedSendSeconds)))
        }
        return minDate
    }
}

// MARK: - Pure Compose Helpers (Identity, Validation, Signatures, Markdown)

enum ComposeHelpers {
    static func wildcardDomain(_ identity: IdentityRecord) -> String? {
        let trimmed = identity.email.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("*@"), trimmed.count > 2 else { return nil }
        let domain = String(trimmed.dropFirst(2))
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        return domain.isEmpty ? nil : domain
    }

    static func isWildcard(_ identity: IdentityRecord) -> Bool {
        wildcardDomain(identity) != nil
    }

    static func matches(_ identity: IdentityRecord, emailAddress: String) -> Bool {
        let candidate = emailAddress.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard let atIdx = candidate.lastIndex(of: "@") else { return false }
        let local = String(candidate[..<atIdx])
        let domain = String(candidate[candidate.index(after: atIdx)...])
        guard !local.isEmpty, !domain.isEmpty, local != "*" else { return false }

        if let wildcardDomain = wildcardDomain(identity) {
            return domain == wildcardDomain && isValidWildcardLocalPart(local)
        }
        return identity.email.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == candidate
    }

    /// Finds the best matching identity for a list of receiving addresses (e.g., server draft `From`),
    /// preferring exact identity matches before wildcard `*@domain` matches.
    static func bestMatchingIdentity(
        in identities: [IdentityRecord],
        for addresses: [EmailAddressValue]
    ) -> (identity: IdentityRecord, matchedEmail: String)? {
        // Pass 1: exact match
        for addr in addresses {
            let candidate = addr.email.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !candidate.isEmpty else { continue }
            if let exact = identities.first(where: { !isWildcard($0) && matches($0, emailAddress: candidate) }) {
                return (exact, candidate)
            }
        }
        // Pass 2: wildcard `*@domain` match
        for addr in addresses {
            let candidate = addr.email.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !candidate.isEmpty else { continue }
            if let wildcard = identities.first(where: { isWildcard($0) && matches($0, emailAddress: candidate) }) {
                return (wildcard, candidate)
            }
        }
        return nil
    }

    /// Reply identity matcher that ONLY inspects `To`/`Cc` for incoming mail (and `From` ONLY when
    /// replying to the user's own sent message), preventing wildcard identities from spoofing a colleague's
    /// address at the same domain. When multiple wildcard addresses match in `To`/`Cc`, returns `matchedEmail: nil`
    /// so the caller falls back to the user's default alias local part.
    static func bestMatchingReplyIdentity(
        in identities: [IdentityRecord],
        toAndCc: [EmailAddressValue],
        from: [EmailAddressValue],
        isOwnSentMail: Bool
    ) -> (identity: IdentityRecord, matchedEmail: String?)? {
        // Pass 1: Exact non-wildcard identity match in To/Cc
        for addr in toAndCc {
            let candidate = addr.email.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !candidate.isEmpty else { continue }
            if let exact = identities.first(where: { !isWildcard($0) && matches($0, emailAddress: candidate) }) {
                return (exact, candidate)
            }
        }

        // Pass 2: Wildcard `*@domain` match in To/Cc only (check for ambiguity)
        var matchedWildcardIdentity: IdentityRecord?
        var distinctMatchedEmails: [String] = []
        var seenNorms = Set<String>()

        for addr in toAndCc {
            let candidate = addr.email.trimmingCharacters(in: .whitespacesAndNewlines)
            let norm = candidate.lowercased()
            guard !norm.isEmpty else { continue }
            if let wildcard = identities.first(where: { isWildcard($0) && matches($0, emailAddress: candidate) }) {
                if matchedWildcardIdentity == nil {
                    matchedWildcardIdentity = wildcard
                }
                if wildcard.id == matchedWildcardIdentity?.id, seenNorms.insert(norm).inserted {
                    distinctMatchedEmails.append(candidate)
                }
            }
        }

        if let wildcard = matchedWildcardIdentity {
            let unambiguousEmail = distinctMatchedEmails.count == 1 ? distinctMatchedEmails[0] : nil
            return (wildcard, unambiguousEmail)
        }

        // Pass 3: Only inspect `From` when replying to the user's own sent message
        if isOwnSentMail {
            if let match = bestMatchingIdentity(in: identities, for: from) {
                return (match.identity, match.matchedEmail)
            }
        }

        return nil
    }

    /// The Reply-To a stored message keeps as its own: one that differs from its identity's, so was
    /// chosen elsewhere. `nil` leaves it to whichever identity the draft ends up being sent from.
    static func chosenReplyTo(_ replyToJson: String, identity: IdentityRecord?) -> String? {
        func addresses(_ json: String) -> Set<String> {
            Set(StorageJSON.parseAddresses(from: json).map { $0.email.lowercased() })
        }
        let own = addresses(replyToJson)
        return own.isEmpty || own == addresses(identity?.replyToJson ?? "[]") ? nil : replyToJson
    }

    static func localPart(of email: String) -> String {
        let trimmed = email.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let atIdx = trimmed.lastIndex(of: "@") else { return trimmed }
        return String(trimmed[..<atIdx])
    }

    static func effectiveFromEmail(for identity: IdentityRecord, wildcardLocalPart: String) -> String {
        if let domain = wildcardDomain(identity) {
            let cleanedLocal = wildcardLocalPart.trimmingCharacters(in: .whitespacesAndNewlines)
            return cleanedLocal.isEmpty ? "*@\(domain)" : "\(cleanedLocal)@\(domain)"
        }
        return identity.email
    }

    /// Strict validator for user-chosen wildcard `*@domain` alias local parts:
    /// restricts to `[A-Za-z0-9._+-]`, rejects `*`, leading/trailing `.`, and `..`.
    static func isValidWildcardLocalPart(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 64 else { return false }
        guard !trimmed.hasPrefix("."), !trimmed.hasSuffix("."), !trimmed.contains("..") else { return false }
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._+-")
        return trimmed.unicodeScalars.allSatisfy { allowed.contains($0) }
    }

    static func isValidLocalPart(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 64 else { return false }
        guard !trimmed.hasPrefix("."), !trimmed.hasSuffix("."), !trimmed.contains("..") else { return false }
        guard !trimmed.contains("*") else { return false }
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789.!#$%&'+-/=?^_`{|}~")
        return trimmed.unicodeScalars.allSatisfy { allowed.contains($0) }
    }

    /// Sanitizes an attachment filename by stripping path separators and control characters.
    static func sanitizeAttachmentFilename(_ raw: String) -> String {
        let lastComponent = raw
            .replacingOccurrences(of: "\\", with: "/")
            .split(separator: "/")
            .last
            .map(String.init) ?? raw
        let filteredScalars = lastComponent.unicodeScalars.filter { scalar in
            !CharacterSet.controlCharacters.contains(scalar) && scalar != "/" && scalar != "\\" && scalar != "\0"
        }
        let cleaned = String(String.UnicodeScalarView(filteredScalars))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if cleaned.isEmpty || cleaned == "." || cleaned == ".." {
            return "attachment"
        }
        return cleaned
    }

    /// Splits a comma/semicolon/newline-delimited recipient list while respecting quoted display names
    /// (e.g., `"Doe, John" <j@x.com>, alice@example.com`) and angle-bracketed addresses.
    static func splitAddressList(_ raw: String) -> [String] {
        var results: [String] = []
        var current = ""
        var inQuotes = false
        var isEscaped = false
        var angleDepth = 0

        for ch in raw {
            if isEscaped {
                current.append(ch)
                isEscaped = false
                continue
            }
            if ch == "\\" && inQuotes {
                current.append(ch)
                isEscaped = true
                continue
            }
            if ch == "\"" {
                inQuotes.toggle()
                current.append(ch)
                continue
            }
            if !inQuotes {
                if ch == "<" {
                    angleDepth += 1
                    current.append(ch)
                    continue
                } else if ch == ">", angleDepth > 0 {
                    angleDepth -= 1
                    current.append(ch)
                    continue
                } else if (ch == "," || ch == ";" || ch == "\n") && angleDepth == 0 {
                    let trimmed = current.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty {
                        results.append(trimmed)
                    }
                    current = ""
                    continue
                }
            }
            current.append(ch)
        }

        let tail = current.trimmingCharacters(in: .whitespacesAndNewlines)
        if !tail.isEmpty {
            results.append(tail)
        }
        return results
    }

    /// Returns `true` when `raw` ends with an unquoted, outside-angle-bracket `,`, `;`, or `\n`.
    static func hasUnquotedTrailingDelimiter(_ raw: String) -> Bool {
        guard let last = raw.last, last == "," || last == ";" || last == "\n" else {
            return false
        }
        var inQuotes = false
        var isEscaped = false
        var angleDepth = 0

        for ch in raw.dropLast() {
            if isEscaped {
                isEscaped = false
                continue
            }
            if ch == "\\" && inQuotes {
                isEscaped = true
                continue
            }
            if ch == "\"" {
                inQuotes.toggle()
                continue
            }
            if !inQuotes {
                if ch == "<" {
                    angleDepth += 1
                } else if ch == ">", angleDepth > 0 {
                    angleDepth -= 1
                }
            }
        }
        return !inQuotes && angleDepth == 0
    }

    /// Validates an email address syntax (RFC-aligned local@domain.tld without spaces).
    static func isValidEmail(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 254 else { return false }
        let parts = trimmed.split(separator: "@", omittingEmptySubsequences: false)
        guard parts.count == 2 else { return false }
        let local = String(parts[0])
        let domain = String(parts[1])
        guard isValidLocalPart(local) else { return false }
        guard !domain.isEmpty, domain.count <= 253 else { return false }
        guard !domain.hasPrefix("."), !domain.hasSuffix("."), !domain.contains("..") else { return false }
        let labels = domain.split(separator: ".")
        guard labels.count >= 2 else { return false }
        let labelChars = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-")
        for label in labels {
            guard !label.isEmpty, label.count <= 63 else { return false }
            guard !label.hasPrefix("-"), !label.hasSuffix("-") else { return false }
            guard label.unicodeScalars.allSatisfy({ labelChars.contains($0) }) else { return false }
        }
        guard let tld = labels.last, tld.count >= 2 else { return false }
        return true
    }

    /// Parses either `"user@domain.com"` or `"Display Name <user@domain.com>"`.
    static func parseAddressInput(_ raw: String) -> EmailAddressValue? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        if let openAngle = trimmed.lastIndex(of: "<"),
           let closeAngle = trimmed.lastIndex(of: ">"),
           openAngle < closeAngle {
            let email = String(trimmed[trimmed.index(after: openAngle)..<closeAngle])
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let rawName = String(trimmed[..<openAngle])
                .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "\"")))
            guard !email.isEmpty else { return nil }
            return EmailAddressValue(name: rawName.isEmpty ? nil : rawName, email: email)
        }

        return EmailAddressValue(name: nil, email: trimmed)
    }

    /// Cleanly swaps an identity's text signature inside `body` using a tracked UTF-16 `NSRange`
    /// so user prose or quoted blocks that happen to contain the same text are never modified.
    static func swapSignature(
        in body: String,
        previousSignature: String?,
        previousRange: NSRange?,
        newSignature: String?
    ) -> (text: String, signatureRange: NSRange?) {
        let oldSig = previousSignature?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let nextSig = newSignature?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

        // Case 1: Tracked signature range is valid and still matches `oldSig` verbatim -> replace in place
        if !oldSig.isEmpty,
           let tracked = previousRange,
           let swiftRange = verifiedSignatureRange(tracked, matching: oldSig, in: body)
        {
            var working = body
            if nextSig.isEmpty {
                var removalStart = swiftRange.lowerBound
                while removalStart > working.startIndex {
                    let prev = working.index(before: removalStart)
                    if working[prev] == "\n" {
                        removalStart = prev
                    } else {
                        break
                    }
                }
                working.removeSubrange(removalStart..<swiftRange.upperBound)
                if working.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    working = ""
                }
                return (working, nil)
            } else {
                let startOffset = NSRange(swiftRange.lowerBound..<swiftRange.lowerBound, in: working).location
                working.replaceSubrange(swiftRange, with: nextSig)
                let newRange = NSRange(location: startOffset, length: (nextSig as NSString).length)
                return (working, newRange)
            }
        }

        // Case 2: No tracked previous signature; insert new signature if non-empty
        guard !nextSig.isEmpty else { return (body, nil) }

        // If there's a quoted reply or forwarded message block, insert signature right before it.
        if let insertIdx = findQuoteOrForwardBoundary(in: body) {
            let prefix = String(body[..<insertIdx]).trimmingCharacters(in: .newlines)
            let suffix = String(body[insertIdx...]).trimmingCharacters(in: .newlines)
            let leading = prefix.isEmpty ? "\n\n" : "\(prefix)\n\n"
            let combined = "\(leading)\(nextSig)\n\n\(suffix)"
            let sigRange = NSRange(location: (leading as NSString).length, length: (nextSig as NSString).length)
            return (combined, sigRange)
        }

        let trimmedBody = body.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedBody.isEmpty {
            let leading = "\n\n"
            let combined = "\(leading)\(nextSig)"
            let sigRange = NSRange(location: (leading as NSString).length, length: (nextSig as NSString).length)
            return (combined, sigRange)
        }
        let cleanedPrefix = body.replacingOccurrences(of: #"\n+$"#, with: "", options: .regularExpression)
        let leading = "\(cleanedPrefix)\n\n"
        let combined = "\(leading)\(nextSig)"
        let sigRange = NSRange(location: (leading as NSString).length, length: (nextSig as NSString).length)
        return (combined, sigRange)
    }

    /// Verifies that `nsRange` is in-bounds in `text` and exactly matches `signature`.
    static func verifiedSignatureRange(_ nsRange: NSRange, matching signature: String, in text: String) -> Range<String.Index>? {
        let nsText = text as NSString
        guard nsRange.location >= 0,
              nsRange.length > 0,
              nsRange.location + nsRange.length <= nsText.length,
              let swiftRange = Range(nsRange, in: text),
              text[swiftRange] == signature
        else {
            return nil
        }
        return swiftRange
    }

    /// Finds an existing signature when reopening a draft by checking only the signature slot
    /// (immediately before a quote/forward boundary, or at the end of the message).
    static func findExistingSignatureRange(of signature: String, in body: String) -> NSRange? {
        let sig = signature.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !sig.isEmpty else { return nil }

        let searchUpperBound = findQuoteOrForwardBoundary(in: body) ?? body.endIndex
        let candidateSlice = body[..<searchUpperBound]
        let trimmedEnd = candidateSlice.lastIndex(where: { !$0.isWhitespace && !$0.isNewline })
            .map { candidateSlice.index(after: $0) } ?? candidateSlice.startIndex
        let prefixUpToSigEnd = body[..<trimmedEnd]
        guard prefixUpToSigEnd.hasSuffix(sig) else { return nil }

        let sigStart = body.index(trimmedEnd, offsetBy: -sig.count)
        return NSRange(sigStart..<trimmedEnd, in: body)
    }

    private static func findQuoteOrForwardBoundary(in text: String) -> String.Index? {
        if let fwdRange = text.range(of: "---------- Forwarded message ----------") {
            return fwdRange.lowerBound
        }
        // Match standard reply attribution line `On ..., ... wrote:`
        if let attrRange = text.range(of: #"(?m)^On .+ wrote:$"#, options: .regularExpression) {
            return attrRange.lowerBound
        }
        if let quoteRange = text.range(of: #"(?m)^>"#, options: .regularExpression) {
            return quoteRange.lowerBound
        }
        return nil
    }

    /// Strips basic HTML tags as a clean plain-text fallback when an email only provides `htmlBody`.
    static func plainTextFallback(from html: String) -> String {
        var text = html
        text = text.replacingOccurrences(of: #"(?is)<(script|style)[^>]*>.*?</\1>"#, with: "", options: .regularExpression)
        text = text.replacingOccurrences(of: #"(?i)<br\s*/?>"#, with: "\n", options: .regularExpression)
        text = text.replacingOccurrences(of: #"(?i)</(p|div|li|tr|h[1-6]|blockquote)>"#, with: "\n", options: .regularExpression)
        text = text.replacingOccurrences(of: #"<[^>]+>"#, with: "", options: .regularExpression)
        text = text
            .replacingOccurrences(of: "&nbsp;", with: " ")
            .replacingOccurrences(of: "&amp;", with: "&")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&#39;", with: "'")
        text = text.replacingOccurrences(of: #"\n{3,}"#, with: "\n\n", options: .regularExpression)
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
