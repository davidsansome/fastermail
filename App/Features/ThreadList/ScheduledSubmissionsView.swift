import DesignSystem
import GRDB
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
    @State private var alertMessage: String?
    @State private var localReloadToken: Int = 0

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
                    localReloadToken &+= 1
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
                set: { if !$0 { alertMessage = nil; alertTitle = nil } }
            )
        ) {
            Button("OK", role: .cancel) {
                alertMessage = nil
                alertTitle = nil
            }
        } message: {
            if let alertMessage {
                Text(alertMessage)
            }
        }
        .task(id: ReloadKey(accountId: environment.accountId, dbRev: environment.dbChangeRevision, localRev: localReloadToken)) {
            loadScheduledItems()
        }
        .accessibilityIdentifier("scheduled.root")
    }

    private struct ReloadKey: Equatable {
        let accountId: String?
        let dbRev: Int
        let localRev: Int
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

    private func loadScheduledItems() {
        guard let accountId = environment.accountId else {
            items = []
            return
        }

        let loaded = try? environment.database.reader.read { db -> [ScheduledSubmissionItem] in
            let submissions = try EmailSubmissionRecord.fetchAll(
                db,
                sql: """
                    SELECT * FROM email_submissions
                    WHERE accountId = ? AND undoStatus = ?
                    ORDER BY COALESCE(sendAt, updatedAt) ASC
                """,
                arguments: [accountId, SubmissionUndoStatus.pending.rawValue]
            )
            return try submissions.map { sub in
                let email = try EmailRecord.fetchOne(accountId: accountId, id: sub.emailId, in: db)
                return ScheduledSubmissionItem(submission: sub, email: email)
            }
        }
        items = loaded ?? []
    }

    private func cancelToDraft(item: ScheduledSubmissionItem) async {
        guard let engine = environment.syncEngine else { return }
        activeActionSubmissionId = item.id
        defer { activeActionSubmissionId = nil }

        do {
            let result = try await engine.submissionManager.cancelSubmission(submissionId: item.submission.id)
            localReloadToken &+= 1
            switch result {
            case .canceled(let restoredEmailId):
                router.showUndoBanner(
                    message: "Moved scheduled message to Drafts",
                    systemImage: "doc.text",
                    undoTitle: "Open Draft",
                    onUndo: {
                        router.presentCompose(.editDraft(serverEmailId: restoredEmailId, threadId: item.email?.threadId))
                    }
                )
            case .canceledOffline:
                router.showUndoBanner(
                    message: "Canceled queued message",
                    systemImage: "doc.text"
                )
            case .alreadySent:
                alertTitle = "Already Sent"
                alertMessage = "This message was already released for delivery and could not be canceled."
                Task { await environment.triggerSync() }
            }
        } catch {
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

        do {
            // Step 1: Cancel existing scheduled submission via strict two-step protocol.
            let cancelResult = try await engine.submissionManager.cancelSubmission(submissionId: item.submission.id)
            switch cancelResult {
            case .alreadySent:
                localReloadToken &+= 1
                alertTitle = "Already Sent"
                alertMessage = "This message was already sent and can no longer be rescheduled."
                Task { await environment.triggerSync() }
                return

            case .canceledOffline:
                localReloadToken &+= 1
                return

            case .canceled(let restoredEmailId):
                // Step 2: Fetch full email body if needed so rescheduling preserves content & attachments.
                var restoredEmail = try await environment.database.reader.read { db in
                    try EmailRecord.fetchOne(accountId: accountId, id: restoredEmailId, in: db)
                }
                if let current = restoredEmail, !current.bodyFetched {
                    restoredEmail = (try? await engine.fetchEmailBody(emailId: restoredEmailId)) ?? current
                }
                guard let source = restoredEmail ?? item.email else {
                    alertTitle = "Reschedule Failed"
                    alertMessage = "The message was moved to Drafts, but its contents could not be loaded for rescheduling."
                    localReloadToken &+= 1
                    return
                }

                let draft = LocalDraftRecord(
                    accountId: accountId,
                    serverEmailId: source.id,
                    threadId: source.threadId,
                    identityId: item.submission.identityId,
                    subject: source.subject,
                    toJson: source.toJson,
                    ccJson: source.ccJson,
                    bccJson: source.bccJson,
                    bodyMarkdown: source.textBody ?? source.plainTextExtracted ?? source.preview,
                    bodyHtml: source.htmlBody,
                    attachmentsJson: source.attachmentsJson,
                    scheduledSendAt: newDate.timeIntervalSince1970
                )

                let sendResult = try await engine.submissionManager.send(
                    draft: draft,
                    mode: .scheduled(sendAt: newDate),
                    isOffline: environment.isOffline
                )
                localReloadToken &+= 1

                let displayDate = sendResult.effectiveScheduledSendAt ?? newDate
                router.showUndoBanner(
                    message: "Rescheduled for \(Self.scheduledDateFormatter.string(from: displayDate))",
                    systemImage: "clock"
                )
            }
        } catch {
            localReloadToken &+= 1
            alertTitle = "Reschedule Failed"
            alertMessage = error.localizedDescription
        }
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
                        onConfirm(selectedDate)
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
        onConfirm(date)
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
        let weekday = cal.component(.weekday, from: now)
        let daysUntilMonday = ((9 - weekday) % 7) == 0 ? 7 : ((9 - weekday) % 7)
        let monday = cal.date(byAdding: .day, value: daysUntilMonday, to: now) ?? now.addingTimeInterval(86400 * 7)
        return cal.date(bySettingHour: 8, minute: 0, second: 0, of: monday) ?? monday
    }
}
