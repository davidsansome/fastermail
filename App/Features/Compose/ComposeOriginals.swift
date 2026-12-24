import Foundation
import GRDB
import JMAPClient
import Storage
import SyncEngine

extension ComposeViewModel {
    // MARK: - Reply / Reply All / Forward Hydration

    enum QuoteHydrationMode {
        case reply
        case replyAll
        case forward
    }

    func applyAnswer(
        to source: EmailRecord,
        mode: QuoteHydrationMode,
        quoting: Bool,
        sentMailboxId: String?,
        threading: ComposeThreadingContext,
        environment: AppEnvironment
    ) {
        threadId = source.threadId
        threadingContext = threading

        // Determine if this message is the user's own sent mail (belongs to Sent mailbox OR sent from an exact identity).
        let exactOwnEmails = Set(
            ([environment.accountEmail].compactMap { $0 } + identities.filter { !ComposeHelpers.isWildcard($0) }.map(\.email))
                .map(MailAddress.key)
        )
        let isInSentMailbox = sentMailboxId.map { source.parsedMailboxIds.contains($0) } ?? false
        let fromMatchesExactOwn = !source.parsedFrom.isEmpty && source.parsedFrom.allSatisfy {
            exactOwnEmails.contains(MailAddress.key($0.email))
        }
        let isOwnSentMail = isInSentMailbox || fromMatchesExactOwn

        // 1. Auto-match receiving Identity: ONLY match against To/Cc (never From unless replying to our own sent mail),
        //    so replying to a colleague at our wildcard domain never spoofs their From address.
        if let match = ComposeHelpers.bestMatchingReplyIdentity(
            in: identities,
            toAndCc: source.parsedTo + source.parsedCc,
            from: source.parsedFrom,
            isOwnSentMail: isOwnSentMail
        ) {
            selectedIdentityId = match.identity.id
            if ComposeHelpers.isWildcard(match.identity) {
                if let matchedEmail = match.matchedEmail {
                    let local = ComposeHelpers.localPart(of: matchedEmail)
                    wildcardLocalPart = ComposeHelpers.isValidWildcardLocalPart(local)
                        ? local
                        : defaultWildcardLocalPart(accountEmail: environment.accountEmail)
                } else {
                    wildcardLocalPart = defaultWildcardLocalPart(accountEmail: environment.accountEmail)
                }
            } else {
                wildcardLocalPart = ""
            }
        }

        // Build self-address checker so Reply All excludes our own address(es)
        let ownEmails = Set(
            ([environment.accountEmail].compactMap { $0 } + identities.filter { !ComposeHelpers.isWildcard($0) }.map(\.email) + [effectiveFromEmail])
                .map(MailAddress.key)
                .filter { !$0.isEmpty && !$0.hasPrefix("*@") }
        )
        func isSelfAddress(_ addr: EmailAddressValue) -> Bool {
            ownEmails.contains(MailAddress.key(addr.email))
        }

        let replyToAddrs = StorageJSON.parseAddresses(from: source.replyToJson)
        let fromAddrs = source.parsedFrom
        let toAddrs = source.parsedTo
        let ccAddrs = source.parsedCc

        let primaryTargets: [EmailAddressValue]
        if !replyToAddrs.isEmpty {
            primaryTargets = replyToAddrs
        } else if !fromAddrs.isEmpty, (fromAddrs.allSatisfy(isSelfAddress) || isInSentMailbox), !toAddrs.isEmpty {
            // Replying to our own sent message -> reply to its recipients
            primaryTargets = toAddrs
        } else {
            primaryTargets = fromAddrs
        }

        switch mode {
        case .reply:
            inReplyToEmailId = source.id

            toRecipients = primaryTargets.withoutDuplicates()
            subject = prefixSubject(source.subject, with: "Re:")

            setReplyBody(to: source, quoting: quoting)

        case .replyAll:
            inReplyToEmailId = source.id

            toRecipients = primaryTargets.withoutDuplicates()
            let toKeys = Set(toRecipients.map { MailAddress.key($0.email) })

            // Combine To + Cc (+ From if Reply-To differed), deduplicated excluding To and excluding self
            var ccPool: [EmailAddressValue] = []
            if !replyToAddrs.isEmpty {
                ccPool.append(contentsOf: fromAddrs)
            }
            ccPool.append(contentsOf: toAddrs)
            ccPool.append(contentsOf: ccAddrs)

            ccRecipients = ccPool.withoutDuplicates().filter { addr in
                !toKeys.contains(MailAddress.key(addr.email)) && !isSelfAddress(addr)
            }
            if !ccRecipients.isEmpty {
                showCcBcc = true
            }

            subject = prefixSubject(source.subject, with: "Re:")

            setReplyBody(to: source, quoting: quoting)

        case .forward:
            inReplyToEmailId = nil
            subject = prefixSubject(source.subject, with: "Fwd:")

            let bodyText = extractReadableBody(from: source)
            let forwardedBlock = formatForwardedBlock(source: source, bodyText: bodyText)
            let forwardedHTML = Self.formatForwardedHTML(source: source, plainBodyText: bodyText)
            setInitialBodyWithSignature(trailingBlock: forwardedBlock, trailingHTML: forwardedHTML)

            // Carry forward existing attachments by reusing their `blobId`s directly (zero re-upload!),
            // preserving disposition/cid and sanitizing filenames.
            let existingAttachments = StorageJSON.decode([EmailAttachmentValue].self, from: source.attachmentsJson) ?? []
            attachments = existingAttachments
                .filter { att in
                    let disp = att.disposition?.lowercased()
                    return !(disp == "inline" && att.cid != nil)
                }
                .map { att in
                    ComposeAttachmentItem(
                        filename: ComposeHelpers.sanitizeAttachmentFilename(att.name ?? "attachment"),
                        mimeType: att.type,
                        byteCount: att.size,
                        state: .reused(blobId: att.blobId),
                        cid: att.cid,
                        disposition: att.disposition ?? "attachment"
                    )
                }
        }
    }

    /// Without a quote if the original's body isn't here.
    private func setReplyBody(to source: EmailRecord, quoting: Bool) {
        guard quoting else {
            insertInitialSignatureIfPresent()
            return
        }
        let bodyText = extractReadableBody(from: source)
        setInitialBodyWithSignature(
            trailingBlock: formatQuotedReply(source: source, bodyText: bodyText),
            trailingHTML: Self.formatQuotedReplyHTML(source: source, plainBodyText: bodyText)
        )
    }

    private func setInitialBodyWithSignature(trailingBlock: String, trailingHTML: String) {
        let sig = selectedIdentity?.textSignature.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let sigHTML = Self.signatureHTML(for: selectedIdentity)
        if sig.isEmpty && sigHTML.isEmpty {
            bodyMarkdown = "\n\n\(trailingBlock)"
            bodyHTMLInner = "<div><br></div><div><br></div>\(trailingHTML)"
            appliedSignature = nil
            appliedSignatureRange = nil
        } else {
            let prefix = "\n\n"
            bodyMarkdown = "\(prefix)\(sig)\n\n\(trailingBlock)"
            bodyHTMLInner = "<div><br></div><div><br></div>\(sigHTML)<div><br></div>\(trailingHTML)"
            appliedSignature = sig.isEmpty ? nil : sig
            appliedSignatureRange = sig.isEmpty ? nil : NSRange(location: (prefix as NSString).length, length: (sig as NSString).length)
        }
        isBodyEmpty = false
        editorController.setHTML(bodyHTMLInner, moveCursorToStart: true)
    }

    // MARK: - Edit Draft Hydration

    func applyLocalDraft(
        _ draft: LocalDraftRecord,
        serverCopy: EmailRecord?,
        threading: RestoredThreading,
        environment: AppEnvironment
    ) {
        localDraftId = draft.clientId
        serverEmailId = draft.serverEmailId ?? serverEmailId
        threadId = draft.threadId
        inReplyToEmailId = draft.inReplyToEmailId
        let from = draft.fromEmail.flatMap { $0.isEmpty ? nil : $0 }
        let chosen = identities.first { $0.id == draft.identityId }
        if let chosen, from.map({ ComposeHelpers.matches(chosen, emailAddress: $0) }) ?? true {
            selectedIdentityId = chosen.id
        } else if let address = from ?? serverCopy?.parsedFrom.first?.email, !address.isEmpty {
            setSender(address, chosenId: draft.identityId)
        }
        toRecipients = StorageJSON.parseAddresses(from: draft.toJson).withoutDuplicates()
        ccRecipients = StorageJSON.parseAddresses(from: draft.ccJson).withoutDuplicates()
        bccRecipients = StorageJSON.parseAddresses(from: draft.bccJson).withoutDuplicates()
        draftReplyToJson = draft.replyToJson
        if !ccRecipients.isEmpty || !bccRecipients.isEmpty {
            showCcBcc = true
        }
        subject = draft.subject
        bodyMarkdown = draft.bodyMarkdown
        if let existingHTML = draft.bodyHtml, !existingHTML.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            bodyHTMLInner = Self.sanitizeAndExtractBodyHTML(existingHTML)
            isBodyEmpty = false
        } else if !draft.bodyMarkdown.isEmpty {
            bodyHTMLInner = Self.escapePlainTextToHTML(draft.bodyMarkdown)
            isBodyEmpty = false
        } else {
            bodyHTMLInner = ""
            isBodyEmpty = true
        }
        editorController.setHTML(bodyHTMLInner, moveCursorToStart: true)
        attachments = draft.parsedAttachments.map { att in
            // `resumeUploads` sees to those without a blob.
            ComposeAttachmentItem(att, state: att.isUploaded ? .uploaded(blobId: att.blobId) : .uploading(progress: 0.1))
        }
        detectExistingSignature()
        hasSavedDraftLocally = true
        draftSaveStatus = draft.serverEmailId != nil ? .syncedRemote : .savedLocal

        // Restore wildcard local part from persisted `local_drafts.fromEmail` first,
        // falling back to server email (strictly rejecting `*` or invalid local parts).
        if let identity = selectedIdentity, ComposeHelpers.isWildcard(identity) {
            if let persistedFrom = draft.fromEmail,
               ComposeHelpers.matches(identity, emailAddress: persistedFrom) {
                let local = ComposeHelpers.localPart(of: persistedFrom)
                if ComposeHelpers.isValidWildcardLocalPart(local) {
                    wildcardLocalPart = local
                }
            }
            if wildcardLocalPart.isEmpty,
               let from = serverCopy?.parsedFrom.first,
               ComposeHelpers.matches(identity, emailAddress: from.email) {
                let local = ComposeHelpers.localPart(of: from.email)
                if ComposeHelpers.isValidWildcardLocalPart(local) {
                    wildcardLocalPart = local
                }
            }
            if !ComposeHelpers.isValidWildcardLocalPart(wildcardLocalPart) {
                wildcardLocalPart = defaultWildcardLocalPart(accountEmail: environment.accountEmail)
            }
        }

        apply(threading)
    }

    func applyServerDraft(
        _ draftEmail: EmailRecord,
        threading: RestoredThreading
    ) {
        serverEmailId = draftEmail.id
        threadId = draftEmail.threadId
        toRecipients = draftEmail.parsedTo.withoutDuplicates()
        ccRecipients = draftEmail.parsedCc.withoutDuplicates()
        bccRecipients = StorageJSON.parseAddresses(from: draftEmail.bccJson).withoutDuplicates()
        if !ccRecipients.isEmpty || !bccRecipients.isEmpty {
            showCcBcc = true
        }
        subject = draftEmail.subject
        bodyMarkdown = extractReadableBody(from: draftEmail)
        if let existingHTML = draftEmail.htmlBody, !existingHTML.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            bodyHTMLInner = Self.sanitizeAndExtractBodyHTML(existingHTML)
            isBodyEmpty = false
        } else if !bodyMarkdown.isEmpty {
            bodyHTMLInner = Self.escapePlainTextToHTML(bodyMarkdown)
            isBodyEmpty = false
        } else {
            bodyHTMLInner = ""
            isBodyEmpty = true
        }
        editorController.setHTML(bodyHTMLInner, moveCursorToStart: true)

        let match = ComposeHelpers.bestMatchingIdentity(in: identities, for: draftEmail.parsedFrom)
        if let address = match?.matchedEmail ?? draftEmail.parsedFrom.first?.email, !address.isEmpty {
            setSender(address, chosenId: nil)
        }

        draftReplyToJson = ComposeHelpers.chosenReplyTo(draftEmail.replyToJson, identity: selectedIdentity)

        apply(threading)

        let storedAtts = StorageJSON.decode([EmailAttachmentValue].self, from: draftEmail.attachmentsJson) ?? []
        attachments = storedAtts
            .filter { !($0.disposition?.lowercased() == "inline" && $0.cid != nil) }
            .map { att in
                ComposeAttachmentItem(
                    filename: ComposeHelpers.sanitizeAttachmentFilename(att.name ?? "attachment"),
                    mimeType: att.type,
                    byteCount: att.size,
                    state: .uploaded(blobId: att.blobId),
                    cid: att.cid,
                    disposition: att.disposition ?? "attachment"
                )
            }
        detectExistingSignature()
        draftSaveStatus = .syncedRemote
    }

    private func apply(_ threading: RestoredThreading) {
        if let context = threading.context {
            threadingContext = context
        }
        if let parentId = threading.parentId {
            inReplyToEmailId = parentId
        }
    }

    func restoredThreading(
        of draftEmail: EmailRecord,
        accountId: String,
        environment: AppEnvironment
    ) async -> RestoredThreading {
        let restoredInReplyTo = draftEmail.parsedInReplyTo
            .map { SyncRecordMapper.normalizeMessageID($0) }
            .filter { !$0.isEmpty }
        let restoredRefs = draftEmail.parsedReferences
            .map { SyncRecordMapper.normalizeMessageID($0) }
            .filter { !$0.isEmpty }

        guard !restoredInReplyTo.isEmpty || !restoredRefs.isEmpty else { return RestoredThreading() }

        var threading = RestoredThreading()
        threading.context = ComposeThreadingContext(
            inReplyTo: restoredInReplyTo,
            references: restoredRefs
        )

        // Best-effort locate the parent email row locally so `inReplyToEmailId` is populated too.
        if let parentMsgId = restoredInReplyTo.first {
            threading.parentId = try? await environment.database.reader.read { db in
                try String.fetchOne(
                    db,
                    sql: """
                        SELECT id FROM emails
                        WHERE accountId = ?
                          AND (messageIdHeader = ? OR messageIdHeader = ?)
                        LIMIT 1
                    """,
                    arguments: [accountId, parentMsgId, "<\(parentMsgId)>"]
                )
            }
        }
        return threading
    }

    private func detectExistingSignature() {
        guard let sig = selectedIdentity?.textSignature.trimmingCharacters(in: .whitespacesAndNewlines),
              !sig.isEmpty,
              let range = ComposeHelpers.findExistingSignatureRange(of: sig, in: bodyMarkdown)
        else {
            appliedSignature = nil
            appliedSignatureRange = nil
            return
        }
        appliedSignature = sig
        appliedSignatureRange = range
    }

    func loadThreadingContext(
        for parent: EmailRecord,
        accountId: String,
        environment: AppEnvironment
    ) async -> ComposeThreadingContext {
        guard let parentMsgId = parent.messageIdHeader, !parentMsgId.isEmpty else {
            return ComposeThreadingContext()
        }
        let normalizedParent = SyncRecordMapper.normalizeMessageID(parentMsgId)
        guard !normalizedParent.isEmpty else {
            return ComposeThreadingContext()
        }

        // RFC 5322 §3.6.4: `References` = parent's `References` followed by parent's `Message-ID` last.
        var refs: [String] = []
        var seen = Set<String>()

        let storedParentRefs = parent.parsedReferences
            .map { SyncRecordMapper.normalizeMessageID($0) }
            .filter { !$0.isEmpty }

        if !storedParentRefs.isEmpty {
            for ref in storedParentRefs where ref != normalizedParent {
                if seen.insert(ref).inserted {
                    refs.append(ref)
                }
            }
        } else {
            // Fallback when parent's `References` header wasn't stored: gather only non-draft,
            // non-scheduled ancestor messages in the thread received at or before the parent.
            let ancestorMsgIds: [String] = (try? await environment.database.reader.read { db in
                let excludedMailboxIds = try String.fetchAll(
                    db,
                    sql: "SELECT id FROM mailboxes WHERE accountId = ? AND LOWER(role) IN (?, ?)",
                    arguments: [
                        accountId,
                        StorageConstants.MailboxRole.drafts,
                        StorageConstants.MailboxRole.scheduled,
                    ]
                )
                let excludedSet = Set(excludedMailboxIds)

                let rows = try Row.fetchAll(
                    db,
                    sql: """
                        SELECT id, messageIdHeader, keywordsJson, mailboxIdsJson
                        FROM emails
                        WHERE accountId = ?
                          AND threadId = ?
                          AND messageIdHeader IS NOT NULL
                          AND receivedAt <= ?
                          AND id != ?
                        ORDER BY receivedAt ASC, rowid ASC
                    """,
                    arguments: [accountId, parent.threadId, parent.receivedAt, parent.id]
                )

                var eligible: [String] = []
                for row in rows {
                    let keywordsJson: String = row["keywordsJson"]
                    let keywords = StorageJSON.parseKeywords(from: keywordsJson)
                    if keywords[EmailKeyword.draft] == true {
                        continue
                    }
                    let mbJson: String = row["mailboxIdsJson"]
                    let mbIds = StorageJSON.parseMailboxIDs(from: mbJson)
                    if !excludedSet.isEmpty && !mbIds.isDisjoint(with: excludedSet) {
                        continue
                    }
                    if let msgId: String = row["messageIdHeader"], !msgId.isEmpty {
                        eligible.append(msgId)
                    }
                }
                return eligible
            }) ?? []

            for raw in ancestorMsgIds {
                let norm = SyncRecordMapper.normalizeMessageID(raw)
                if !norm.isEmpty && norm != normalizedParent && seen.insert(norm).inserted {
                    refs.append(norm)
                }
            }
        }

        // Always append parent's Message-ID strictly LAST per RFC 5322.
        refs.append(normalizedParent)

        // Bound `References` length (keep root + last 19 entries including parent) so long threads stay RFC-friendly.
        let maxReferences = 20
        if refs.count > maxReferences {
            let root = refs[0]
            let tail = Array(refs.suffix(maxReferences - 1))
            refs = [root] + tail
        }

        return ComposeThreadingContext(inReplyTo: [normalizedParent], references: refs)
    }
}
