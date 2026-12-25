import Foundation
import HTMLRendering
import JMAPClient
import Storage

/// Pure conversion helpers between `JMAPClient` network models and `Storage` SQLite records.
public enum SyncRecordMapper: Sendable {
    /// Converts a discovered `JMAPSession` into an `AccountRecord` for the given `accountId`.
    /// The limits kept with the account, for a launch that hasn't fetched the session yet.
    public static func limitsJson(from session: JMAPSession, accountId: String) -> String {
        StorageJSON.encode([
            "maxSizeUpload": session.maxSizeUpload,
            "maxSizeRequest": session.maxSizeRequest,
            "maxCallsInRequest": Int64(session.maxCallsInRequest),
            "maxObjectsInGet": Int64(session.maxObjectsInGet),
            "maxObjectsInSet": Int64(session.maxObjectsInSet),
            "maxDelayedSend": Int64(session.maxDelayedSend(for: accountId)),
        ])
    }

    public static func accountRecord(
        from session: JMAPSession,
        accountId: String,
        sessionUrl: URL?,
        existing: AccountRecord? = nil,
        now: Date = Date()
    ) -> AccountRecord {
        let jmapAccount = session.accounts[accountId]
        let displayName = jmapAccount?.name ?? existing?.displayName ?? session.username
        let email = existing?.email.isEmpty == false ? existing!.email : session.username

        let capabilitiesDict: [String: Bool] = [
            JMAPCapability.core: true,
            JMAPCapability.mail: session.supportsCapability(JMAPCapability.mail, accountId: accountId),
            JMAPCapability.submission: session.supportsCapability(JMAPCapability.submission, accountId: accountId),
            JMAPCapability.contacts: session.supportsContacts(accountId: accountId),
        ]

        // Detect folders vs labels mode from maxMailboxesPerEmail (1 == folders, nil or >1 == labels).
        let detectedMode: MailboxMode
        if let maxPerEmail = session.mailCapability(for: accountId)?.maxMailboxesPerEmail, maxPerEmail == 1 {
            detectedMode = .folders
        } else {
            detectedMode = existing?.parsedMailboxMode ?? .labels
        }

        let timestamp = now.timeIntervalSince1970
        return AccountRecord(
            accountId: accountId,
            displayName: displayName,
            email: email,
            username: session.username,
            sessionUrl: sessionUrl?.absoluteString ?? existing?.sessionUrl,
            apiUrl: session.apiUrl,
            downloadUrl: session.downloadUrl,
            uploadUrl: session.uploadUrl,
            eventSourceUrl: session.eventSourceUrl,
            capabilitiesJson: StorageJSON.encode(capabilitiesDict),
            limitsJson: limitsJson(from: session, accountId: accountId),
            mailboxMode: detectedMode.rawValue,
            lastFullSyncAt: existing?.lastFullSyncAt,
            lastSuccessfulNSEWriteAt: existing?.lastSuccessfulNSEWriteAt,
            createdAt: existing?.createdAt ?? timestamp,
            updatedAt: timestamp,
            lastNotifiedReceivedAt: existing?.lastNotifiedReceivedAt
        )
    }

    /// Converts a JMAP `Mailbox` to a `MailboxRecord`, preserving local color if already present.
    public static func mailboxRecord(
        from mailbox: Mailbox,
        accountId: String,
        existing: MailboxRecord? = nil
    ) -> MailboxRecord {
        MailboxRecord(
            accountId: accountId,
            id: mailbox.id,
            name: mailbox.name ?? existing?.name ?? "",
            parentId: mailbox.parentId,
            role: mailbox.role?.rawValue,
            sortOrder: mailbox.sortOrder ?? existing?.sortOrder ?? 0,
            totalEmails: mailbox.totalEmails ?? existing?.totalEmails ?? 0,
            unreadEmails: mailbox.unreadEmails ?? existing?.unreadEmails ?? 0,
            totalThreads: mailbox.totalThreads ?? existing?.totalThreads ?? 0,
            unreadThreads: mailbox.unreadThreads ?? existing?.unreadThreads ?? 0,
            localColor: existing?.localColor,
            isSubscribed: mailbox.isSubscribed ?? existing?.isSubscribed ?? true,
            sidebarVisibility: existing?.sidebarVisibility ?? .alwaysShow
        )
    }

    /// Converts a JMAP `Email` to an `EmailRecord`, including DKIM unsubscribe validation and body/attachment extraction.
    public static func emailRecord(
        from email: Email,
        accountId: String,
        bodyFetched: Bool = false,
        validator: DKIMUnsubscribeValidator = DKIMUnsubscribeValidator()
    ) -> EmailRecord {
        let fromValues = (email.from ?? []).map { EmailAddressValue(name: $0.name, email: $0.email) }
        let toValues = (email.to ?? []).map { EmailAddressValue(name: $0.name, email: $0.email) }
        let ccValues = (email.cc ?? []).map { EmailAddressValue(name: $0.name, email: $0.email) }
        let bccValues = (email.bcc ?? []).map { EmailAddressValue(name: $0.name, email: $0.email) }
        let replyToValues = (email.replyTo ?? []).map { EmailAddressValue(name: $0.name, email: $0.email) }

        let keywordsMap = (email.keywords ?? [:]).filter { $0.value }
        let mailboxMap = (email.mailboxIds ?? [:]).filter { $0.value }

        let normalizedMessageId = email.messageId?.first.map(normalizeMessageID)

        let listUnsubJson: String?
        if let urls = email.listUnsubscribeURLs, !urls.isEmpty {
            listUnsubJson = StorageJSON.encode(urls)
        } else {
            listUnsubJson = nil
        }

        let dkimPass: Bool?
        if let urls = email.listUnsubscribeURLs, !urls.isEmpty {
            let decision = validator.validate(
                authenticationResults: email.authenticationResultsAll ?? [],
                dkimSignatures: email.dkimSignatures ?? [],
                listUnsubscribeURLs: urls,
                listUnsubscribePost: email.listUnsubscribePost
            )
            if case .oneClickPost = decision {
                dkimPass = true
            } else {
                dkimPass = false
            }
        } else {
            dkimPass = nil
        }

        // Extract text & HTML body values if present.
        let extractedText = extractBodyString(parts: email.textBody, values: email.bodyValues)
        let extractedHTML = extractBodyString(parts: email.htmlBody, values: email.bodyValues)
        let resolvedBodyFetched = bodyFetched || extractedText != nil || extractedHTML != nil

        let attachments = (email.attachments ?? []).compactMap(mapBodyPartToAttachment)
        let inlineParts = extractInlineParts(from: email.bodyStructure)

        let inReplyToJson = email.inReplyTo.map { list in
            StorageJSON.encode(list.map(normalizeMessageID).filter { !$0.isEmpty })
        }
        let referencesJson = email.references.map { list in
            StorageJSON.encode(list.map(normalizeMessageID).filter { !$0.isEmpty })
        }

        return EmailRecord(
            accountId: accountId,
            id: email.id,
            threadId: email.threadId ?? email.id,
            blobId: email.blobId,
            messageIdHeader: normalizedMessageId,
            receivedAt: (email.receivedAt ?? email.sentAt ?? Date()).timeIntervalSince1970,
            sentAt: email.sentAt?.timeIntervalSince1970,
            subject: email.subject ?? "",
            fromJson: StorageJSON.encode(fromValues),
            toJson: StorageJSON.encode(toValues),
            ccJson: StorageJSON.encode(ccValues),
            bccJson: StorageJSON.encode(bccValues),
            replyToJson: StorageJSON.encode(replyToValues),
            preview: email.preview ?? "",
            size: email.size ?? 0,
            hasAttachment: email.hasAttachment ?? !attachments.isEmpty,
            keywordsJson: StorageJSON.encode(keywordsMap),
            mailboxIdsJson: StorageJSON.encode(mailboxMap),
            listUnsubscribeJson: listUnsubJson,
            listUnsubscribePost: email.listUnsubscribePost,
            dkimPass: dkimPass,
            bodyFetched: resolvedBodyFetched,
            needsFtsIndex: true,
            ftsIndexedAt: nil,
            plainTextExtracted: extractedText,
            textBody: extractedText,
            htmlBody: extractedHTML,
            attachmentsJson: StorageJSON.encode(attachments),
            inlinePartsJson: StorageJSON.encode(inlineParts),
            inReplyToJson: inReplyToJson,
            referencesJson: referencesJson
        )
    }

    /// Converts a JMAP `EmailSubmission` to an `EmailSubmissionRecord`.
    public static func submissionRecord(
        from submission: EmailSubmission,
        accountId: String,
        now: Date = Date()
    ) -> EmailSubmissionRecord {
        let envelopeJson: String?
        if let envelope = submission.envelope,
           let data = try? JMAPCoding.makeEncoder().encode(envelope),
           let string = String(data: data, encoding: .utf8) {
            envelopeJson = string
        } else {
            envelopeJson = nil
        }

        let deliveryStatusJson: String?
        if let status = submission.deliveryStatus,
           let data = try? JMAPCoding.makeEncoder().encode(status),
           let string = String(data: data, encoding: .utf8) {
            deliveryStatusJson = string
        } else {
            deliveryStatusJson = nil
        }

        return EmailSubmissionRecord(
            accountId: accountId,
            id: submission.id,
            identityId: submission.identityId ?? "",
            emailId: submission.emailId ?? "",
            threadId: submission.threadId,
            envelopeJson: envelopeJson,
            sendAt: submission.sendAt?.timeIntervalSince1970,
            undoStatus: (submission.undoStatus ?? .final).rawValue,
            deliveryStatusJson: deliveryStatusJson,
            dsnBlobIdsJson: StorageJSON.encode(submission.dsnBlobIds ?? []),
            mdnBlobIdsJson: StorageJSON.encode(submission.mdnBlobIds ?? []),
            updatedAt: now.timeIntervalSince1970
        )
    }

    /// Converts a JMAP `Identity` to an `IdentityRecord`.
    public static func identityRecord(
        from identity: Identity,
        accountId: String
    ) -> IdentityRecord {
        let replyTo = (identity.replyTo ?? []).map { EmailAddressValue(name: $0.name, email: $0.email) }
        let bcc = (identity.bcc ?? []).map { EmailAddressValue(name: $0.name, email: $0.email) }
        return IdentityRecord(
            accountId: accountId,
            id: identity.id,
            name: identity.name ?? "",
            email: identity.email,
            replyToJson: StorageJSON.encode(replyTo),
            bccJson: StorageJSON.encode(bcc),
            textSignature: identity.textSignature ?? "",
            htmlSignature: identity.htmlSignature ?? "",
            mayDelete: identity.mayDelete ?? false
        )
    }

    /// Converts a JMAP `ContactCard` into one or more `ContactCacheRecord`s (one per email address).
    public static func contactRecords(
        from card: ContactCard,
        accountId: String,
        now: Date = Date()
    ) -> [ContactCacheRecord] {
        let sortedEmails = card.sortedEmails
        guard !sortedEmails.isEmpty else { return [] }
        let displayName = card.displayName ?? ""
        let timestamp = now.timeIntervalSince1970

        return sortedEmails.enumerated().map { index, contactEmail in
            let recordId = index == 0 ? card.id : "\(card.id)#\(index)"
            return ContactCacheRecord(
                accountId: accountId,
                id: recordId,
                displayName: displayName,
                email: contactEmail.address,
                normalizedEmail: contactEmail.address.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
                photoBlobId: card.photoBlobId,
                frequency: 0,
                lastUsedAt: nil,
                updatedAt: timestamp
            )
        }
    }

    /// Normalizes an RFC 5322 Message-ID by stripping optional surrounding `<` and `>` and whitespace.
    public static func normalizeMessageID(_ raw: String) -> String {
        var trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("<") {
            trimmed.removeFirst()
        }
        if trimmed.hasSuffix(">") {
            trimmed.removeLast()
        }
        return trimmed.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Formats a Message-ID with RFC 5322 angle brackets `<...>`.
    public static func bracketedMessageID(_ raw: String) -> String {
        let normalized = normalizeMessageID(raw)
        return "<\(normalized)>"
    }

    // MARK: - Private Body/Attachment Helpers

    private static func extractBodyString(
        parts: [EmailBodyPart]?,
        values: [String: EmailBodyValue]?
    ) -> String? {
        guard let parts, let values, !parts.isEmpty else { return nil }
        var segments: [String] = []
        for part in parts {
            if let partId = part.partId, let bodyValue = values[partId] {
                segments.append(bodyValue.value)
            }
        }
        return segments.isEmpty ? nil : segments.joined(separator: "\n")
    }

    private static func mapBodyPartToAttachment(_ part: EmailBodyPart) -> EmailAttachmentValue? {
        guard let blobId = part.blobId, !blobId.isEmpty else { return nil }
        return EmailAttachmentValue(
            partId: part.partId,
            blobId: blobId,
            name: part.name,
            type: part.type ?? "application/octet-stream",
            size: part.size ?? 0,
            cid: part.cid,
            disposition: part.disposition
        )
    }

    private static func extractInlineParts(from structure: EmailBodyPart?) -> [EmailAttachmentValue] {
        guard let structure else { return [] }
        var results: [EmailAttachmentValue] = []

        func walk(_ part: EmailBodyPart) {
            if let cid = part.cid, !cid.isEmpty, let mapped = mapBodyPartToAttachment(part) {
                results.append(mapped)
            }
            if let subParts = part.subParts {
                for sub in subParts {
                    walk(sub)
                }
            }
        }

        walk(structure)
        return results
    }
}
