import DesignSystem
import Storage
import SwiftUI
import SyncEngine

/// Multi-select Label picker (Labels mode) and single-select Move picker (Folders mode)
/// for assigning mailboxes/labels to all messages in the active conversation.
struct LabelFolderPickerSheet: View {
    @Environment(AppEnvironment.self) private var environment
    @Environment(AppRouter.self) private var router
    @Environment(\.dismiss) private var dismiss

    let threadId: String
    let emails: [EmailRecord]
    let mailboxes: [MailboxRecord]
    var mode: MailboxMode? = nil

    @State private var searchQuery = ""
    @State private var newLabelName = ""
    @State private var isCreatingLabel = false
    @State private var isApplying = false
    @State private var errorMessage: String?

    private var mailboxMode: MailboxMode {
        mode ?? environment.settings.mailboxMode
    }

    private var currentThreadMailboxIds: Set<String> {
        var ids = Set<String>()
        for email in emails {
            ids.formUnion(email.parsedMailboxIds)
        }
        return ids
    }

    private var hierarchyItems: [DisplayMailboxItem] {
        let all = DisplayMailboxItem.buildHierarchy(from: mailboxes)
        let eligible = all.filter { item in
            let role = item.mailbox.role?.lowercased()
            switch mailboxMode {
            case .labels:
                // Exclude draft/sent/scheduled/trash/junk from label toggles; keep Inbox, Archive, and all user labels.
                return role == nil
                    || role == StorageConstants.MailboxRole.inbox
                    || role == StorageConstants.MailboxRole.archive
            case .folders:
                // Allow moving into any folder except Drafts/Sent/Scheduled.
                return role != StorageConstants.MailboxRole.drafts
                    && role != StorageConstants.MailboxRole.sent
                    && role != StorageConstants.MailboxRole.scheduled
            }
        }

        let trimmed = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return eligible }
        return eligible.filter { $0.mailbox.name.localizedCaseInsensitiveContains(trimmed) }
    }

    private var customLabels: [DisplayMailboxItem] {
        hierarchyItems.filter { !$0.isSystemMailbox }
    }

    private var systemMailboxes: [DisplayMailboxItem] {
        hierarchyItems.filter { $0.isSystemMailbox }
    }

    var body: some View {
        NavigationStack {
            List {
                if let errorMessage {
                    Section {
                        Text(errorMessage)
                            .font(Typography.messageHeaderValue)
                            .foregroundStyle(ThemePalette.destructive)
                    }
                }

                if mailboxMode == .labels {
                    if !customLabels.isEmpty {
                        Section("Labels") {
                            ForEach(customLabels) { item in
                                labelRow(item)
                            }
                        }
                    }

                    if !systemMailboxes.isEmpty {
                        Section("Mailboxes") {
                            ForEach(systemMailboxes) { item in
                                labelRow(item)
                            }
                        }
                    }

                    Section("New Label") {
                        HStack(spacing: DesignMetrics.spacingSM) {
                            TextField("Create label…", text: $newLabelName)
                                .textInputAutocapitalization(.words)
                                .submitLabel(.done)
                                .onSubmit {
                                    Task { await createAndApplyLabel() }
                                }
                                .accessibilityIdentifier("labelPicker.newLabelField")

                            Button {
                                Task { await createAndApplyLabel() }
                            } label: {
                                if isCreatingLabel {
                                    ProgressView()
                                        .controlSize(.small)
                                } else {
                                    Text("Add")
                                        .font(Typography.buttonLabel)
                                        .foregroundStyle(ThemePalette.accent)
                                }
                            }
                            .disabled(newLabelName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || isCreatingLabel)
                            .accessibilityIdentifier("labelPicker.createButton")
                        }
                    }
                } else {
                    Section("Move Conversation To") {
                        ForEach(hierarchyItems) { item in
                            folderRow(item)
                        }
                    }
                }
            }
            .listStyle(.insetGrouped)
            .scrollContentBackground(.hidden)
            .background(ThemePalette.backgroundPrimary)
            .searchable(text: $searchQuery, prompt: mailboxMode == .labels ? "Filter labels" : "Filter folders")
            .navigationTitle(mailboxMode == .labels ? "Labels" : "Move to")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") {
                        dismiss()
                    }
                    .font(Typography.buttonLabel)
                    .foregroundStyle(ThemePalette.accent)
                    .accessibilityIdentifier("labelPicker.doneButton")
                }
            }
        }
        .accessibilityIdentifier("labelPicker.root")
    }

    private func labelRow(_ item: DisplayMailboxItem) -> some View {
        let isSelected = currentThreadMailboxIds.contains(item.mailbox.id)
        return Button {
            Task { await toggleLabel(item.mailbox, currentlyApplied: isSelected) }
        } label: {
            HStack(spacing: DesignMetrics.spacingMD) {
                if item.depth > 0 {
                    Spacer()
                        .frame(width: CGFloat(item.depth) * DesignMetrics.spacingLG)
                }

                Image(systemName: item.systemImage)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(item.isSystemMailbox ? ThemePalette.textSecondary : item.pillColor.foreground.color)
                    .frame(width: 22)

                Text(item.mailbox.name)
                    .font(.body)
                    .foregroundStyle(ThemePalette.textPrimary)
                    .lineLimit(1)

                Spacer()

                Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                    .font(.title3)
                    .foregroundStyle(isSelected ? ThemePalette.accent : ThemePalette.borderSubtle)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(isApplying)
        .listRowBackground(ThemePalette.backgroundElevated)
        .accessibilityIdentifier("labelPicker.item.\(item.mailbox.id)")
    }

    private func folderRow(_ item: DisplayMailboxItem) -> some View {
        let isCurrent = currentThreadMailboxIds.contains(item.mailbox.id)
        return Button {
            Task { await moveThread(to: item.mailbox) }
        } label: {
            HStack(spacing: DesignMetrics.spacingMD) {
                if item.depth > 0 {
                    Spacer()
                        .frame(width: CGFloat(item.depth) * DesignMetrics.spacingLG)
                }

                Image(systemName: item.systemImage)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(item.isSystemMailbox ? ThemePalette.textSecondary : item.pillColor.foreground.color)
                    .frame(width: 22)

                Text(item.mailbox.name)
                    .font(.body)
                    .foregroundStyle(ThemePalette.textPrimary)
                    .lineLimit(1)

                Spacer()

                if isCurrent {
                    Image(systemName: "checkmark")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(ThemePalette.accent)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(isApplying)
        .listRowBackground(ThemePalette.backgroundElevated)
        .accessibilityIdentifier("labelPicker.folder.\(item.mailbox.id)")
    }

    // MARK: - Mutations

    private func toggleLabel(_ mailbox: MailboxRecord, currentlyApplied: Bool) async {
        guard let engine = environment.syncEngine else { return }
        let emailIds = emails.map(\.id)
        guard !emailIds.isEmpty else { return }

        isApplying = true
        errorMessage = nil
        defer { isApplying = false }

        await router.perform("update labels", engine: engine, report: { errorMessage = $0 }, write: { outbox in
            if currentlyApplied {
                return try await outbox.removeLabel(emailIds: emailIds, mailboxId: mailbox.id)
            }
            return [try await outbox.addLabel(emailIds: emailIds, mailboxId: mailbox.id)]
        })
    }

    private func moveThread(to destination: MailboxRecord) async {
        guard let engine = environment.syncEngine else { return }
        let moving = destination.isJunk ? SpamActionScope.reportable(emails, mailboxes: mailboxes) : emails
        let emailIds = moving.map(\.id)
        guard !emailIds.isEmpty else {
            errorMessage = "Your sent messages, drafts and mail in Trash are not moved to Spam."
            return
        }

        isApplying = true
        errorMessage = nil
        defer { isApplying = false }

        await router.perform("move the conversation", engine: engine, report: { errorMessage = $0 }, write: {
            try await $0.moveToMailbox(emailIds: emailIds, toMailboxId: destination.id)
        }) {
            router.showUndoBanner(
                message: "Moved to \(destination.name)",
                systemImage: "folder"
            )
            dismiss()
        }
    }

    private func createAndApplyLabel() async {
        let trimmed = newLabelName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let engine = environment.syncEngine else { return }

        isCreatingLabel = true
        errorMessage = nil
        defer { isCreatingLabel = false }

        await router.perform("create the label", engine: engine, report: { errorMessage = $0 }, write: { outbox in
            let (created, creation) = try await outbox.createMailbox(name: trimmed)
            // It exists now, so Add mustn't make a second one.
            newLabelName = ""
            do {
                return [creation, try await outbox.addLabel(emailIds: emails.map(\.id), mailboxId: created.id)]
            } catch {
                throw ActionRefusal(message: "Created the label, but couldn't apply it.")
            }
        })
    }
}
