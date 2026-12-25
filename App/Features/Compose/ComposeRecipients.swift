import Foundation
import GRDB
import JMAPClient
import Storage

extension ComposeViewModel {
    /// The offline autocomplete index. Large, so the message doesn't wait for it.
    func loadContacts(environment: AppEnvironment) async {
        guard let accountId = environment.accountId else { return }
        if let contacts = try? await environment.database.reader.read({ db in
            try Self.buildMergedContacts(accountId: accountId, in: db)
        }) {
            contactIndex = contacts
        }
    }

    var identityBcc: [EmailAddressValue] {
        StorageJSON.parseAddresses(from: selectedIdentity?.bccJson ?? "[]").withoutDuplicates()
    }

    /// Replaces the previous identity's automatic Bcc with the selected one's, leaving what the user typed.
    func applyIdentityBcc() {
        bccRecipients.removeAll { identityBccKeys.contains(MailAddress.key($0.email)) }
        let taken = Set((toRecipients + ccRecipients + bccRecipients).map { MailAddress.key($0.email) })
        let added = identityBcc.filter {
            !taken.contains(MailAddress.key($0.email)) && !removedBccKeys.contains(MailAddress.key($0.email))
        }
        identityBccKeys = Set(added.map { MailAddress.key($0.email) })
        bccRecipients += added
        if !added.isEmpty {
            showCcBcc = true
        }
    }

    // MARK: - Recipient Token Operations & Autocomplete

    func recipients(for field: ComposeRecipientFieldKind) -> [EmailAddressValue] {
        switch field {
        case .to: toRecipients
        case .cc: ccRecipients
        case .bcc: bccRecipients
        }
    }

    func inputText(for field: ComposeRecipientFieldKind) -> String {
        switch field {
        case .to: toInputText
        case .cc: ccInputText
        case .bcc: bccInputText
        }
    }

    /// Turns what has been typed into chips once it is complete. Call it when the text has changed, not while it
    /// is being set: a field given text and emptied in one go, as by pasting an address with a comma, would see
    /// no change, and go on showing it.
    func takeCompletedInput(for field: ComposeRecipientFieldKind, environment: AppEnvironment) {
        let value = inputText(for: field)
        // Quote-aware delimiter check: do not split `"Doe, John" <j@x.com>` on commas inside quotes/angles.
        if ComposeHelpers.hasUnquotedTrailingDelimiter(value) {
            let candidate = String(value.dropLast())
            setRawInputText("", for: field)
            for part in ComposeHelpers.splitAddressList(candidate) {
                if let parsed = ComposeHelpers.parseAddressInput(part) {
                    addRecipient(parsed, to: field, environment: environment)
                }
            }
            return
        }

        // If user typed space after a complete valid email address, commit as chip
        if value.hasSuffix(" ") {
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            if ComposeHelpers.isValidEmail(trimmed),
               let parsed = ComposeHelpers.parseAddressInput(trimmed) {
                setRawInputText("", for: field)
                addRecipient(parsed, to: field, environment: environment)
            }
        }
    }

    func setInputText(_ value: String, for field: ComposeRecipientFieldKind) {
        setRawInputText(value, for: field)
        validationError = nil
    }

    private func setRawInputText(_ value: String, for field: ComposeRecipientFieldKind) {
        switch field {
        case .to: toInputText = value
        case .cc: ccInputText = value
        case .bcc: bccInputText = value
        }
    }

    func commitInput(
        for field: ComposeRecipientFieldKind,
        environment: AppEnvironment,
        triggerAutoSave: Bool = true
    ) {
        let raw = inputText(for: field).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { return }

        // Quote-aware split so `"Doe, John" <j@x.com>, alice@example.com` parses cleanly.
        let parts = ComposeHelpers.splitAddressList(raw)

        setRawInputText("", for: field)
        for part in parts {
            if let parsed = ComposeHelpers.parseAddressInput(part) {
                addRecipient(parsed, to: field, environment: environment, triggerAutoSave: triggerAutoSave)
            }
        }
    }

    func commitAllPendingRecipientInputs(
        environment: AppEnvironment,
        triggerAutoSave: Bool = true
    ) {
        guard isReady else { return }
        for field in ComposeRecipientFieldKind.allCases {
            commitInput(for: field, environment: environment, triggerAutoSave: triggerAutoSave)
        }
    }

    func addRecipient(
        _ address: EmailAddressValue,
        to field: ComposeRecipientFieldKind,
        environment: AppEnvironment,
        triggerAutoSave: Bool = true
    ) {
        let trimmedEmail = address.email.trimmingCharacters(in: .whitespacesAndNewlines)
        let key = MailAddress.key(trimmedEmail)
        guard !key.isEmpty else { return }
        let normalized = EmailAddressValue(name: address.name, email: trimmedEmail)

        switch field {
        case .to:
            if !toRecipients.contains(where: { MailAddress.key($0.email) == key }) {
                toRecipients.append(normalized)
            }
        case .cc:
            showCcBcc = true
            if !ccRecipients.contains(where: { MailAddress.key($0.email) == key }) {
                ccRecipients.append(normalized)
            }
        case .bcc:
            showCcBcc = true
            if !bccRecipients.contains(where: { MailAddress.key($0.email) == key }) {
                bccRecipients.append(normalized)
            }
            // Typed, so it stays whatever the identity.
            identityBccKeys.remove(key)
            removedBccKeys.remove(key)
        }
        if field != .bcc, followsIdentityBcc {
            applyIdentityBcc()
        }
        validationError = nil
        if triggerAutoSave {
            scheduleAutoSave(environment: environment)
        }
    }

    func removeRecipient(_ address: EmailAddressValue, from field: ComposeRecipientFieldKind, environment: AppEnvironment) {
        let key = MailAddress.key(address.email)
        switch field {
        case .to:
            toRecipients.removeAll { MailAddress.key($0.email) == key }
        case .cc:
            ccRecipients.removeAll { MailAddress.key($0.email) == key }
        case .bcc:
            bccRecipients.removeAll { MailAddress.key($0.email) == key }
            identityBccKeys.remove(key)
            removedBccKeys.insert(key)
        }
        if field != .bcc, followsIdentityBcc {
            applyIdentityBcc()
        }
        validationError = nil
        scheduleAutoSave(environment: environment)
    }

    func selectSuggestion(
        _ suggestion: ComposeContactSuggestion,
        for field: ComposeRecipientFieldKind,
        environment: AppEnvironment
    ) {
        setRawInputText("", for: field)
        addRecipient(suggestion.asEmailAddressValue, to: field, environment: environment)
    }

    /// Instant offline prefix/substring autocomplete ranked by prefix match, interaction count, and recency.
    func autocompleteSuggestions(for field: ComposeRecipientFieldKind) -> [ComposeContactSuggestion] {
        let rawQuery = inputText(for: field).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !rawQuery.isEmpty else { return [] }

        let alreadyAdded = Set(recipients(for: field).map { $0.email.lowercased() })

        var scored: [(suggestion: ComposeContactSuggestion, isPrefix: Bool)] = []
        for candidate in contactIndex {
            guard !alreadyAdded.contains(candidate.normalizedEmail) else { continue }
            let lowerName = candidate.displayName.lowercased()
            let lowerEmail = candidate.normalizedEmail

            let nameWords = lowerName.split(whereSeparator: { $0.isWhitespace })
            let isPrefix = lowerEmail.hasPrefix(rawQuery)
                || lowerName.hasPrefix(rawQuery)
                || nameWords.contains(where: { $0.hasPrefix(rawQuery) })
            let isSubstring = isPrefix
                || lowerEmail.contains(rawQuery)
                || lowerName.contains(rawQuery)

            if isSubstring {
                scored.append((candidate, isPrefix))
            }
        }

        scored.sort { lhs, rhs in
            if lhs.isPrefix != rhs.isPrefix {
                return lhs.isPrefix
            }
            if lhs.suggestion.interactionCount != rhs.suggestion.interactionCount {
                return lhs.suggestion.interactionCount > rhs.suggestion.interactionCount
            }
            if lhs.suggestion.lastUsedAt != rhs.suggestion.lastUsedAt {
                return lhs.suggestion.lastUsedAt > rhs.suggestion.lastUsedAt
            }
            if lhs.suggestion.source != rhs.suggestion.source {
                return lhs.suggestion.source == .contactCard
            }
            return lhs.suggestion.primaryTitle.localizedCaseInsensitiveCompare(rhs.suggestion.primaryTitle) == .orderedAscending
        }

        return Array(scored.prefix(6).map(\.suggestion))
    }

    // MARK: - Contact Index

    private nonisolated static func buildMergedContacts(
        accountId: String,
        in db: Database
    ) throws -> [ComposeContactSuggestion] {
        struct MutableEntry {
            var id: String
            var displayName: String
            var email: String
            var source: ComposeContactSource
            var interactionCount: Int
            var lastUsedAt: Double
        }

        var map: [String: MutableEntry] = [:]

        // 1. Read-only JMAP ContactCards from `contacts_cache`
        let cachedContacts = try ContactCacheRecord.fetchAll(
            db,
            sql: """
                SELECT * FROM contacts_cache
                WHERE accountId = ?
                ORDER BY frequency DESC, lastUsedAt DESC
            """,
            arguments: [accountId]
        )

        for contact in cachedContacts {
            let norm = contact.normalizedEmail.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard !norm.isEmpty else { continue }
            if var existing = map[norm] {
                if existing.displayName.isEmpty && !contact.displayName.isEmpty {
                    existing.displayName = contact.displayName
                }
                existing.interactionCount = max(existing.interactionCount, contact.frequency)
                existing.lastUsedAt = max(existing.lastUsedAt, contact.lastUsedAt ?? 0)
                map[norm] = existing
            } else {
                map[norm] = MutableEntry(
                    id: "cc:\(contact.id)",
                    displayName: contact.displayName,
                    email: contact.email,
                    source: .contactCard,
                    interactionCount: contact.frequency,
                    lastUsedAt: contact.lastUsedAt ?? 0
                )
            }
        }

        // 2. Merge cached email history participants from `emails` (bounded to recent 500 emails for instant load)
        let rows = try Row.fetchAll(
            db,
            sql: """
                SELECT fromJson, toJson, ccJson, receivedAt
                FROM emails
                WHERE accountId = ?
                ORDER BY receivedAt DESC
                LIMIT 500
            """,
            arguments: [accountId]
        )

        for row in rows {
            let receivedAt: Double = row["receivedAt"]
            let fromList = StorageJSON.parseAddresses(from: row["fromJson"])
            let toList = StorageJSON.parseAddresses(from: row["toJson"])
            let ccList = StorageJSON.parseAddresses(from: row["ccJson"])

            for addr in fromList + toList + ccList {
                let email = addr.email.trimmingCharacters(in: .whitespacesAndNewlines)
                let norm = email.lowercased()
                guard !norm.isEmpty, norm.contains("@") else { continue }
                let cleanName = addr.name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

                if var existing = map[norm] {
                    existing.interactionCount += 1
                    existing.lastUsedAt = max(existing.lastUsedAt, receivedAt)
                    if existing.displayName.isEmpty && !cleanName.isEmpty {
                        existing.displayName = cleanName
                    }
                    map[norm] = existing
                } else {
                    map[norm] = MutableEntry(
                        id: "hist:\(norm)",
                        displayName: cleanName,
                        email: email,
                        source: .emailHistory,
                        interactionCount: 1,
                        lastUsedAt: receivedAt
                    )
                }
            }
        }

        return map.values.map { entry in
            ComposeContactSuggestion(
                id: entry.id,
                displayName: entry.displayName,
                email: entry.email,
                normalizedEmail: entry.email.lowercased(),
                source: entry.source,
                interactionCount: entry.interactionCount,
                lastUsedAt: entry.lastUsedAt
            )
        }
    }
}
