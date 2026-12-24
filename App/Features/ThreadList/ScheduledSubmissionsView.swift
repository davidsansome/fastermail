import DesignSystem
import GRDB
import JMAPClient
import Storage
import SwiftUI
import SyncEngine

/// Pending scheduled email joined with its local `EmailRecord` metadata.
struct ScheduledSubmissionItem: Identifiable, Equatable, Sendable {
    var id: String { submission.id }
    let submission: EmailSubmissionRecord
    let email: EmailRecord?

    var subject: String {
        let raw = email?.subject.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return raw.isEmpty ? "(No Subject)" : raw
    }

    var preview: String {
        email?.preview ?? ""
    }

    var recipientsSummary: String {
        let toList = email?.parsedTo ?? []
        if !toList.isEmpty {
            return toList.map(\.displayName).prefix(3).joined(separator: ", ")
        }
        return "Recipients"
    }

    var sendDate: Date? {
        submission.sendAt.map { Date(timeIntervalSince1970: $0) }
    }
}

/// View for `SidebarDestination.scheduled`: displays pending `email_submissions` joined with
/// email metadata, scheduled send time, one-tap Cancel to Draft (handling `.alreadySent`),
/// and a Reschedule picker!
struct ScheduledSubmissionsView: View {
    @Environment(AppEnvironment.self) private var environment
    @Environment(AppRouter.self) private var router

    @State private var items: [ScheduledSubmissionItem] = []
    @State private var activeActionSubmissionId: String?
    @State private var reschedulingItem: ScheduledSubmissionItem?
    @State private var alertTitle: String?
    @State private var isOnScreen = false
    @State private var alertMessage: String?
    @State private var alertDraftContext: ComposeContext?

    private static let scheduledDateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateStyle = .medium
        f.timeStyle = .short
        return f
    }()

    var body: some View {
        Group {
            if items.isEmpty {
                EmptyMailboxView(
                    systemImage: "clock",
                    title: "No scheduled messages",
                    message: "Messages you schedule to send later will appear here until delivery.",
                    accessibilityIdentifier: "scheduled.emptyState"
                )
            } else {
                List {
                    ForEach(items) { item in
                        scheduledRow(item)
                            .listRowBackground(ThemePalette.backgroundPrimary)
                            .listRowSeparatorTint(ThemePalette.separator)
                            .accessibilityIdentifier("scheduled.row.\(item.id)")
                    }
                }
                .listStyle(.plain)
                .scrollContentBackground(.hidden)
                .background(ThemePalette.backgroundPrimary)
                .refreshable {
                    await environment.triggerSync()
                        }
                .accessibilityIdentifier("scheduled.list")
            }
        }
        .sheet(item: $reschedulingItem) { item in
            RescheduleSubmissionSheet(
                item: item,
                onConfirm: { newDate in
                    Task { await reschedule(item: item, to: newDate) }
                }
            )
        }
        .alert(
            alertTitle ?? "Scheduled Send",
            isPresented: Binding(
                get: { alertMessage != nil },
                set: {
                    if !$0 {
                        alertMessage = nil
                        alertTitle = nil
                        alertDraftContext = nil
                    }
                }
            )
        ) {
            if let draftContext = alertDraftContext {
                Button("Open Draft") {
                    let target = draftContext
                    alertMessage = nil
                    alertTitle = nil
                    alertDraftContext = nil
                    router.presentCompose(target)
                }
            }
            Button("OK", role: .cancel) {
                alertMessage = nil
                alertTitle = nil
                alertDraftContext = nil
            }
        } message: {
            if let alertMessage {
                Text(alertMessage)
            }
        }
        .onAppear { isOnScreen = true }
        .onDisappear { isOnScreen = false }
        .task(id: environment.accountId) {
            await followScheduledItems()
        }
        .accessibilityIdentifier("scheduled.root")
    }

    @ViewBuilder
    private func scheduledRow(_ item: ScheduledSubmissionItem) -> some View {
        let isBusy = activeActionSubmissionId == item.id

        VStack(alignment: .leading, spacing: DesignMetrics.spacingSM) {
            HStack(spacing: DesignMetrics.spacingXS) {
                Image(systemName: "clock.badge.checkmark")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(ThemePalette.warning)

                if let sendDate = item.sendDate {
                    Text("Scheduled for \(Self.scheduledDateFormatter.string(from: sendDate))")
                        .font(Typography.labelPill)
                        .foregroundStyle(ThemePalette.warning)
                } else {
                    Text("Scheduled")
                        .font(Typography.labelPill)
                        .foregroundStyle(ThemePalette.warning)
                }

                Spacer()

                if isBusy {
                    ProgressView()
                        .tint(ThemePalette.accent)
                }
            }
            .padding(.horizontal, DesignMetrics.spacingSM)
            .padding(.vertical, DesignMetrics.spacingXS)
            .background(
                RoundedRectangle(cornerRadius: DesignMetrics.radiusSM, style: .continuous)
                    .fill(ThemePalette.pinBackground)
            )

            VStack(alignment: .leading, spacing: DesignMetrics.spacingXXS) {
                Text("To: \(item.recipientsSummary)")
                    .font(Typography.senderUnread)
                    .foregroundStyle(ThemePalette.textPrimary)
                    .lineLimit(1)

                Text(item.subject)
                    .font(Typography.subjectUnread)
                    .foregroundStyle(ThemePalette.textPrimary)
                    .lineLimit(1)

                if !item.preview.isEmpty {
                    Text(item.preview)
                        .font(Typography.previewSnippet)
                        .foregroundStyle(ThemePalette.textSecondary)
                        .lineLimit(2)
                }
            }

            ViewThatFits(in: .horizontal) {
                HStack(spacing: DesignMetrics.spacingSM) {
                    cancelButton(for: item, isBusy: isBusy)
                    rescheduleButton(for: item, isBusy: isBusy)
                    Spacer(minLength: 0)
                }

                VStack(alignment: .leading, spacing: DesignMetrics.spacingXS) {
                    cancelButton(for: item, isBusy: isBusy)
                    rescheduleButton(for: item, isBusy: isBusy)
                }
            }
        }
        .padding(.vertical, DesignMetrics.spacingSM)
    }

    private func cancelButton(for item: ScheduledSubmissionItem, isBusy: Bool) -> some View {
        Button {
            Task { await cancelToDraft(item: item) }
        } label: {
            HStack(spacing: DesignMetrics.spacingXS) {
                Image(systemName: "arrow.uturn.backward")
                    .font(.caption.weight(.semibold))
                Text("Cancel to Draft")
                    .font(.footnote.weight(.semibold))
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
            }
            .foregroundStyle(ThemePalette.destructive)
            .padding(.horizontal, DesignMetrics.spacingSM + 2)
            .frame(minHeight: 34)
            .background(
                RoundedRectangle(cornerRadius: DesignMetrics.radiusSM, style: .continuous)
                    .fill(ThemePalette.backgroundSecondary)
            )
            .overlay(
                RoundedRectangle(cornerRadius: DesignMetrics.radiusSM, style: .continuous)
                    .strokeBorder(ThemePalette.borderSubtle, lineWidth: DesignMetrics.hairlineWidth)
            )
        }
        .buttonStyle(.plain)
        .disabled(isBusy)
        .accessibilityIdentifier("scheduled.cancel.\(item.id)")
    }

    private func rescheduleButton(for item: ScheduledSubmissionItem, isBusy: Bool) -> some View {
        Button {
            reschedulingItem = item
        } label: {
            HStack(spacing: DesignMetrics.spacingXS) {
                Image(systemName: "calendar.badge.clock")
                    .font(.caption.weight(.semibold))
                Text("Reschedule")
                    .font(.footnote.weight(.semibold))
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
            }
            .foregroundStyle(ThemePalette.accent)
            .padding(.horizontal, DesignMetrics.spacingSM + 2)
            .frame(minHeight: 34)
            .background(
                RoundedRectangle(cornerRadius: DesignMetrics.radiusSM, style: .continuous)
                    .fill(ThemePalette.accentSubtle)
            )
        }
        .buttonStyle(.plain)
        .disabled(isBusy)
        .accessibilityIdentifier("scheduled.reschedule.\(item.id)")
    }

    // MARK: - Queries & Actions

    private func followScheduledItems() async {
        guard let accountId = environment.accountId else {
            items = []
            return
        }
        await follow(environment.database.reader) { db -> [ScheduledSubmissionItem] in
            let submissions = try EmailSubmissionRecord.fetchScheduled(accountId: accountId, in: db)
            return try submissions.map { sub in
                let email = try EmailRecord.fetchOne(accountId: accountId, id: sub.emailId, in: db)
                return ScheduledSubmissionItem(submission: sub, email: email)
            }
        } onChange: { loaded in
            items = loaded
        }
    }

    private func cancelToDraft(item: ScheduledSubmissionItem) async {
        guard let accountId = environment.accountId,
              let engine = environment.syncEngine
        else { return }
        activeActionSubmissionId = item.id
        defer { activeActionSubmissionId = nil }

        do {
            let result = try await engine.submissionManager.cancelSubmission(submissionId: item.submission.id)
            switch result {
            case .canceled(let restoredEmailId):
                let restored = await buildRestoredDraft(
                    accountId: accountId,
                    restoredEmailId: restoredEmailId,
                    item: item,
                    scheduledSendAt: nil,
                    engine: engine
                )
                var openedLocalDraftId: String? = restored?.draft.clientId
                if let draftToSave = restored?.draft {
                    // The server already has it, and more completely than a copy rebuilt from cache may.
                    if let saved = try? await engine.draftSync.saveLocalDraft(draftToSave, owesUpload: false) {
                        openedLocalDraftId = saved.clientId
                    }
                }
                let threadId = restored?.draft.threadId ?? item.email?.threadId
                router.showUndoBanner(
                    message: "Moved scheduled message to Drafts",
                    systemImage: "doc.text",
                    undoTitle: "Open Draft",
                    onUndo: {
                        router.presentCompose(
                            .editDraft(
                                localDraftId: openedLocalDraftId,
                                serverEmailId: restoredEmailId,
                                threadId: threadId
                            )
                        )
                    }
                )
            case .canceledOffline:
                let restored = await buildRestoredDraft(
                    accountId: accountId,
                    restoredEmailId: item.submission.emailId,
                    item: item,
                    scheduledSendAt: nil,
                    engine: engine
                )
                var openedLocalDraftId: String? = restored?.draft.clientId
                if let draftToSave = restored?.draft {
                    if let saved = try? await engine.draftSync.saveLocalDraft(draftToSave) {
                        openedLocalDraftId = saved.clientId
                    }
                }
                if let draftId = openedLocalDraftId {
                    let serverId = restored?.draft.serverEmailId
                    let threadId = restored?.draft.threadId ?? item.email?.threadId
                    router.showUndoBanner(
                        message: "Canceled queued message — saved in Drafts",
                        systemImage: "doc.text",
                        undoTitle: "Open Draft",
                        onUndo: {
                            router.presentCompose(
                                .editDraft(
                                    localDraftId: draftId,
                                    serverEmailId: serverId,
                                    threadId: threadId
                                )
                            )
                        }
                    )
                } else {
                    router.showUndoBanner(
                        message: "Canceled queued message — saved in Drafts",
                        systemImage: "doc.text"
                    )
                }
            case .cancelPending:
                alertDraftContext = nil
                alertTitle = "Not Canceled Yet"
                alertMessage = "It will be canceled if it hasn't been sent."
            case .unconfirmed:
                alertDraftContext = nil
                alertTitle = "Couldn't Confirm"
                alertMessage = "Couldn't confirm that this message was sent."
            case .alreadySent:
                alertDraftContext = nil
                alertTitle = "Already Sent"
                alertMessage = "This message was already released for delivery and could not be canceled."
                Task { await environment.triggerSync() }
            case .noLongerScheduled:
                alertDraftContext = nil
                alertTitle = "No Longer Scheduled"
                alertMessage = "Fastmail no longer has this scheduled send. It was probably already sent, so check your Sent folder."
                Task { await environment.triggerSync() }
            }
        } catch {
            alertDraftContext = nil
            alertTitle = "Could Not Cancel"
            alertMessage = error.localizedDescription
        }
    }

    private func reschedule(item: ScheduledSubmissionItem, to newDate: Date) async {
        guard let accountId = environment.accountId,
              let engine = environment.syncEngine
        else { return }

        activeActionSubmissionId = item.id
        defer { activeActionSubmissionId = nil }

        let outcome = environment.makeOutcomeHold(on: engine)
        let cancelResult: CancelSubmissionResult
        do {
            // Step 1: Cancel existing scheduled submission via strict two-step protocol. Not if it is known
            // that it couldn't be scheduled again.
            guard let planned = await buildRestoredDraft(
                accountId: accountId,
                restoredEmailId: item.submission.emailId,
                item: item,
                scheduledSendAt: newDate,
                engine: engine
            ) else {
                alertDraftContext = nil
                alertTitle = "Not Rescheduled"
                alertMessage = "The message couldn't be loaded. It is still scheduled as before."
                return
            }
            cancelResult = try await engine.submissionManager.cancelToReschedule(
                submissionId: item.submission.id,
                identityId: planned.draft.identityId,
                address: planned.fromEmailOverride,
                hold: outcome
            )
        } catch SyncEngineError.senderUnavailable(let address) {
            alertDraftContext = nil
            alertTitle = "Not Rescheduled"
            alertMessage = "You can no longer send from \(address). The message is still scheduled as before. To send it from another address, cancel it to a draft."
            return
        } catch {
            alertDraftContext = nil
            alertTitle = "Reschedule Failed"
            alertMessage = error.localizedDescription
            return
        }

        switch cancelResult {
        case .cancelPending:
            alertDraftContext = nil
            alertTitle = "Not Rescheduled"
            alertMessage = "It will be canceled if it hasn't been sent."
            return

        case .unconfirmed:
            alertDraftContext = nil
            alertTitle = "Not Rescheduled"
            alertMessage = "Couldn't confirm that this message was sent."
            return

        case .alreadySent:
            alertDraftContext = nil
            alertTitle = "Already Sent"
            alertMessage = "This message was already sent and can no longer be rescheduled."
            Task { await environment.triggerSync() }
            return

        case .noLongerScheduled:
            alertDraftContext = nil
            alertTitle = "No Longer Scheduled"
            alertMessage = "Fastmail no longer has this scheduled send, so it wasn't rescheduled. It was probably already sent, so check your Sent folder."
            Task { await environment.triggerSync() }
            return

        case .canceledOffline:
            // Never drop the message on `.canceledOffline`: restore local draft and reschedule cleanly.
            guard let rebuilt = await buildRestoredDraft(
                accountId: accountId,
                restoredEmailId: item.submission.emailId,
                item: item,
                scheduledSendAt: newDate,
                engine: engine
            ) else {
                    alertDraftContext = nil
                alertTitle = "Reschedule Failed"
                alertMessage = "The queued scheduled send was canceled offline, but the original message could not be loaded to reschedule."
                return
            }

            await sendRescheduledDraft(
                rebuilt: rebuilt,
                restoredServerEmailId: rebuilt.draft.serverEmailId,
                newDate: newDate,
                outcome: outcome,
                engine: engine
            )

        case .canceled(let restoredEmailId):
            // Step 2: Reconstruct full draft (preferring existing local_drafts row, preserving Bcc, wildcard From, and threading).
            guard let rebuilt = await buildRestoredDraft(
                accountId: accountId,
                restoredEmailId: restoredEmailId,
                item: item,
                scheduledSendAt: newDate,
                engine: engine
            ) else {
                await environment.tellOutcome(of: outcome, isOnScreen: isOnScreen) {
                    alertDraftContext = .editDraft(serverEmailId: restoredEmailId, threadId: item.email?.threadId)
                    alertTitle = "Moved to Drafts"
                    alertMessage = "The original scheduled send was canceled and moved to Drafts, but its contents could not be loaded for rescheduling."
                }
                return
            }

            await sendRescheduledDraft(
                rebuilt: rebuilt,
                restoredServerEmailId: restoredEmailId,
                newDate: newDate,
                outcome: outcome,
                engine: engine
            )
        }
    }

    private struct RebuiltScheduledDraft {
        let draft: LocalDraftRecord
        let fromEmailOverride: String?
        /// As it was scheduled with.
        let sender: IdentityRecord?
        let threading: ComposeThreadingContext?
    }

    private func sendRescheduledDraft(
        rebuilt: RebuiltScheduledDraft,
        restoredServerEmailId: String?,
        newDate: Date,
        outcome: OutcomeHold,
        engine: SyncEngine
    ) async {
        do {
            let sendResult = try await engine.submissionManager.send(
                draft: rebuilt.draft,
                mode: .scheduled(sendAt: newDate),
                fromEmailOverride: rebuilt.fromEmailOverride,
                sender: rebuilt.sender,
                threading: rebuilt.threading,
                isOffline: environment.isOffline,
                hold: outcome
            )

            let displayDate = sendResult.effectiveScheduledSendAt ?? newDate
            router.showUndoBanner(
                message: "Rescheduled for \(Self.scheduledDateFormatter.string(from: displayDate))",
                systemImage: "clock"
            )
        } catch {
            // Original submission was already canceled — persist reconstructed draft safely in Drafts with Open Draft action.
            var fallbackDraft = rebuilt.draft
            fallbackDraft.clientId = UUID().uuidString
            fallbackDraft.serverEmailId = restoredServerEmailId ?? fallbackDraft.serverEmailId
            fallbackDraft.scheduledSendAt = nil
            fallbackDraft.updatedAt = Date().timeIntervalSince1970
            let savedDraft = (try? await engine.draftSync.saveLocalDraft(fallbackDraft, replacing: rebuilt.draft.clientId))
                ?? fallbackDraft

            await environment.tellOutcome(of: outcome, isOnScreen: isOnScreen) {
                alertDraftContext = .editDraft(
                    localDraftId: savedDraft.clientId,
                    serverEmailId: savedDraft.serverEmailId ?? restoredServerEmailId,
                    threadId: savedDraft.threadId
                )
                alertTitle = "Moved to Drafts"
                alertMessage = if case SyncEngineError.senderUnavailable = error {
                    "\(error.localizedDescription) Your message is safely saved in Drafts."
                } else {
                    "Could not reschedule (\(error.localizedDescription)). Your message is safely saved in Drafts."
                }
            }
        }
    }

    /// The text of a draft rebuilt from `email`, or `nil` if its body isn't stored: a preview saved as the
    /// draft would take the place of the whole message.
    static func restoredBody(of email: EmailRecord) -> (markdown: String, html: String?)? {
        guard email.bodyFetched else { return nil }
        return (email.textBody ?? email.plainTextExtracted ?? "", email.htmlBody)
    }

    /// Reconstructs a `LocalDraftRecord`, concrete `fromEmailOverride` (preserving wildcard aliases),
    /// Bcc recipients (reconstructed from `submission.envelopeJson` when stripped from headers),
    /// and RFC 5322 `inReplyTo`/`references` threading headers. `nil` if the message isn't all here.
    private func buildRestoredDraft(
        accountId: String,
        restoredEmailId: String,
        item: ScheduledSubmissionItem,
        scheduledSendAt: Date?,
        engine: SyncEngine
    ) async -> RebuiltScheduledDraft? {
        let existingLocalDraft: LocalDraftRecord? = try? await environment.database.reader.read { db in
            let ids = Array(Set([restoredEmailId, item.submission.emailId])).filter { !$0.isEmpty }
            for emailId in ids {
                if let found = try LocalDraftRecord.fetchOne(
                    db,
                    sql: "SELECT * FROM local_drafts WHERE accountId = ? AND serverEmailId = ? ORDER BY updatedAt DESC LIMIT 1",
                    arguments: [accountId, emailId]
                ) {
                    return found
                }
            }
            return nil
        }

        var emailRecord = try? await environment.database.reader.read { db in
            try EmailRecord.fetchOne(accountId: accountId, id: restoredEmailId, in: db)
                ?? EmailRecord.fetchOne(accountId: accountId, id: item.submission.emailId, in: db)
        }
        if let current = emailRecord, !current.bodyFetched, !environment.isOffline {
            emailRecord = (try? await engine.fetchEmailBody(emailId: current.id)) ?? current
        } else if emailRecord == nil, !environment.isOffline, !restoredEmailId.isEmpty {
            emailRecord = try? await engine.fetchEmailBody(emailId: restoredEmailId)
        }

        let source = emailRecord ?? item.email
        let envelope = StorageJSON.decode(Envelope.self, from: item.submission.envelopeJson)

        func concreteEmail(_ raw: String?) -> String? {
            guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !trimmed.isEmpty,
                  !trimmed.hasPrefix("*@")
            else { return nil }
            return trimmed
        }

        // Preserve concrete From address so wildcard `*@domain` identities never fall back to `*@domain`.
        let resolvedFromEmail: String? =
            concreteEmail(existingLocalDraft?.fromEmail)
            ?? concreteEmail(source?.parsedFrom.first?.email)
            ?? concreteEmail(envelope?.mailFrom.email)

        let sender = source.flatMap { source in
            source.parsedFrom.first.map {
                IdentityRecord(
                    accountId: accountId, id: item.submission.identityId, name: $0.name ?? "", email: $0.email,
                    replyToJson: source.replyToJson
                )
            }
        }

        // Reconstruct threading headers (`In-Reply-To` / `References`) from the stored EmailRecord.
        let threading: ComposeThreadingContext? = {
            guard let source else { return nil }
            let inReplyTo = source.parsedInReplyTo
            let references = source.parsedReferences
            guard !inReplyTo.isEmpty || !references.isEmpty else { return nil }
            return ComposeThreadingContext(inReplyTo: inReplyTo, references: references)
        }()

        // Helper to recover Bcc recipients from `submission.envelopeJson` (`rcptTo` minus `To`/`Cc`).
        func mergedBccJson(toJson: String, ccJson: String, existingBccJson: String) -> String {
            let toAddresses = StorageJSON.parseAddresses(from: toJson)
            let ccAddresses = StorageJSON.parseAddresses(from: ccJson)
            var bccAddresses = StorageJSON.parseAddresses(from: existingBccJson)

            let knownNonBcc = Set(
                (toAddresses + ccAddresses).map { MailAddress.key($0.email) }
            )
            var seenBcc = Set(
                bccAddresses.map { MailAddress.key($0.email) }
            )

            if let envelope {
                for rcpt in envelope.rcptTo {
                    let trimmed = rcpt.email.trimmingCharacters(in: .whitespacesAndNewlines)
                    let norm = MailAddress.key(trimmed)
                    guard !norm.isEmpty, !knownNonBcc.contains(norm), seenBcc.insert(norm).inserted else {
                        continue
                    }
                    bccAddresses.append(EmailAddressValue(name: nil, email: trimmed))
                }
            }
            return StorageJSON.encode(bccAddresses)
        }

        if var local = existingLocalDraft {
            local.clientId = UUID().uuidString
            local.serverEmailId = restoredEmailId.isEmpty ? local.serverEmailId : restoredEmailId
            local.identityId = local.identityId ?? item.submission.identityId
            local.fromEmail = resolvedFromEmail ?? local.fromEmail
            local.bccJson = mergedBccJson(toJson: local.toJson, ccJson: local.ccJson, existingBccJson: local.bccJson)
            local.scheduledSendAt = scheduledSendAt?.timeIntervalSince1970
            local.updatedAt = Date().timeIntervalSince1970
            return RebuiltScheduledDraft(
                draft: local,
                fromEmailOverride: resolvedFromEmail,
                sender: sender,
                threading: threading
            )
        }

        guard let source, let body = Self.restoredBody(of: source) else { return nil }

        let identities = (try? await environment.database.reader.read { db in
            try IdentityRecord.fetchAll(db, sql: "SELECT * FROM identities WHERE accountId = ?", arguments: [accountId])
        }) ?? []
        let identity = identities.first { $0.id == item.submission.identityId }
            ?? ComposeHelpers.bestMatchingIdentity(in: identities, for: source.parsedFrom)?.identity

        let reconstructedBccJson = mergedBccJson(
            toJson: source.toJson,
            ccJson: source.ccJson,
            existingBccJson: source.bccJson
        )
        let draft = LocalDraftRecord(
            accountId: accountId,
            clientId: UUID().uuidString,
            serverEmailId: restoredEmailId.isEmpty ? source.id : restoredEmailId,
            threadId: source.threadId,
            identityId: item.submission.identityId,
            inReplyToEmailId: nil,
            subject: source.subject,
            toJson: source.toJson,
            ccJson: source.ccJson,
            bccJson: reconstructedBccJson,
            bodyMarkdown: body.markdown,
            bodyHtml: body.html,
            attachmentsJson: source.attachmentsJson,
            scheduledSendAt: scheduledSendAt?.timeIntervalSince1970,
            updatedAt: Date().timeIntervalSince1970,
            fromEmail: resolvedFromEmail,
            replyToJson: ComposeHelpers.chosenReplyTo(source.replyToJson, identity: identity)
        )
        return RebuiltScheduledDraft(
            draft: draft,
            fromEmailOverride: resolvedFromEmail,
            sender: sender,
            threading: threading
        )
    }
}

/// Picker sheet for choosing a new future scheduled send time.
private struct RescheduleSubmissionSheet: View {
    @Environment(\.dismiss) private var dismiss

    let item: ScheduledSubmissionItem
    let onConfirm: (Date) -> Void

    @State private var selectedDate: Date

    init(item: ScheduledSubmissionItem, onConfirm: @escaping (Date) -> Void) {
        self.item = item
        self.onConfirm = onConfirm
        let defaultFuture = max(
            Date().addingTimeInterval(3600),
            (item.sendDate ?? Date()).addingTimeInterval(3600)
        )
        _selectedDate = State(initialValue: defaultFuture)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Button {
                        applyPreset(Date().addingTimeInterval(3600))
                    } label: {
                        presetRow(title: "In 1 hour", date: Date().addingTimeInterval(3600))
                    }
                    .accessibilityIdentifier("reschedule.preset.1hour")

                    Button {
                        applyPreset(tomorrowMorning())
                    } label: {
                        presetRow(title: "Tomorrow morning", date: tomorrowMorning())
                    }
                    .accessibilityIdentifier("reschedule.preset.tomorrow")

                    Button {
                        applyPreset(nextMondayMorning())
                    } label: {
                        presetRow(title: "Next Monday", date: nextMondayMorning())
                    }
                    .accessibilityIdentifier("reschedule.preset.nextMonday")
                } header: {
                    Text("Quick Presets")
                        .font(Typography.sectionHeader)
                        .foregroundStyle(ThemePalette.textTertiary)
                }
                .listRowBackground(ThemePalette.backgroundElevated)

                Section {
                    DatePicker(
                        "Send Date & Time",
                        selection: $selectedDate,
                        in: Date().addingTimeInterval(60)...,
                        displayedComponents: [.date, .hourAndMinute]
                    )
                    .datePickerStyle(.graphical)
                    .tint(ThemePalette.accent)
                    .accessibilityIdentifier("reschedule.datePicker")
                } header: {
                    Text("Custom Time")
                        .font(Typography.sectionHeader)
                        .foregroundStyle(ThemePalette.textTertiary)
                }
                .listRowBackground(ThemePalette.backgroundElevated)
            }
            .scrollContentBackground(.hidden)
            .background(ThemePalette.backgroundSecondary)
            .navigationTitle("Reschedule Send")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        dismiss()
                    }
                    .foregroundStyle(ThemePalette.textSecondary)
                }

                ToolbarItem(placement: .confirmationAction) {
                    Button("Schedule") {
                        let clamped = max(selectedDate, Date().addingTimeInterval(120))
                        onConfirm(clamped)
                        dismiss()
                    }
                    .fontWeight(.semibold)
                    .foregroundStyle(ThemePalette.accent)
                    .accessibilityIdentifier("reschedule.confirmButton")
                }
            }
        }
        .accessibilityIdentifier("reschedule.root")
    }

    private func applyPreset(_ date: Date) {
        let clamped = max(date, Date().addingTimeInterval(120))
        onConfirm(clamped)
        dismiss()
    }

    private func presetRow(title: String, date: Date) -> some View {
        HStack {
            Text(title)
                .font(.body)
                .foregroundStyle(ThemePalette.textPrimary)
            Spacer()
            Text(date, format: .dateTime.month(.abbreviated).day().hour().minute())
                .font(Typography.timestamp)
                .foregroundStyle(ThemePalette.textSecondary)
        }
    }

    private func tomorrowMorning() -> Date {
        let cal = Calendar.current
        let tomorrow = cal.date(byAdding: .day, value: 1, to: Date()) ?? Date().addingTimeInterval(86400)
        return cal.date(bySettingHour: 8, minute: 0, second: 0, of: tomorrow) ?? tomorrow
    }

    private func nextMondayMorning() -> Date {
        let cal = Calendar.current
        let now = Date()
        return cal.nextDate(
            after: now,
            matching: DateComponents(hour: 8, minute: 0, second: 0, weekday: 2),
            matchingPolicy: .nextTime
        ) ?? now.addingTimeInterval(86400 * 7)
    }
}
