import DesignSystem
import GRDB
import Storage
import SwiftUI
import SyncEngine

/// Presentation payload for the Label / Move Picker sheet.
struct ThreadLabelMoveTarget: Identifiable, Equatable {
    let id = UUID()
    let threadIds: [String]
    let currentMailboxId: String?
    let currentMailboxRole: String?
    let isRealMailbox: Bool

    var isTrashOrJunk: Bool {
        let role = currentMailboxRole?.lowercased()
        return role == StorageConstants.MailboxRole.trash || role == StorageConstants.MailboxRole.junk
    }
}

/// Fastmail-style Label & Move picker supporting both Labels mode (apply/remove multiple labels
/// or move exclusively) and Folders mode (single-tap move).
struct ThreadLabelMoveSheet: View {
    @Environment(AppEnvironment.self) private var environment
    @Environment(AppRouter.self) private var router
    @Environment(\.dismiss) private var dismiss

    let target: ThreadLabelMoveTarget
    let onApplied: () -> Void

    @State private var systemMailboxes: [MailboxRecord] = []
    @State private var userMailboxes: [MailboxRecord] = []
    @State private var initialAppliedIds: Set<String> = []
    @State private var selectedLabelIds: Set<String> = []
    @State private var isApplying: Bool = false
    @State private var errorMessage: String?

    private var isLabelsMode: Bool {
        environment.settings.mailboxMode == .labels
    }

    private var titleText: String {
        let count = target.threadIds.count
        if isLabelsMode {
            return count == 1 ? "Labels & Move" : "Label \(count) Conversations"
        } else {
            return count == 1 ? "Move to Folder" : "Move \(count) Conversations"
        }
    }

    private var hasLabelChanges: Bool {
        selectedLabelIds != initialAppliedIds
    }

    var body: some View {
        NavigationStack {
            List {
                if isLabelsMode && !userMailboxes.isEmpty {
                    Section {
                        ForEach(userMailboxes, id: \.id) { mailbox in
                            let colorToken = MailboxColorResolver.labelColor(for: mailbox)
                            let isChecked = selectedLabelIds.contains(mailbox.id)
                            Button {
                                if isChecked {
                                    selectedLabelIds.remove(mailbox.id)
                                } else {
                                    selectedLabelIds.insert(mailbox.id)
                                }
                            } label: {
                                HStack(spacing: DesignMetrics.spacingMD) {
                                    Circle()
                                        .fill(colorToken.foreground.color)
                                        .frame(width: 12, height: 12)
                                        .overlay(
                                            Circle()
                                                .strokeBorder(colorToken.border.color, lineWidth: DesignMetrics.hairlineWidth)
                                        )

                                    Text(displayPath(for: mailbox))
                                        .font(.body)
                                        .foregroundStyle(ThemePalette.textPrimary)
                                        .lineLimit(1)

                                    Spacer()

                                    Image(systemName: isChecked ? "checkmark.circle.fill" : "circle")
                                        .font(.body)
                                        .foregroundStyle(isChecked ? ThemePalette.accent : ThemePalette.borderSubtle)
                                }
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityIdentifier("labelMoveSheet.label.\(mailbox.id)")
                        }
                    } header: {
                        Text("Apply Labels")
                            .font(Typography.sectionHeader)
                            .foregroundStyle(ThemePalette.textTertiary)
                    }
                    .listRowBackground(ThemePalette.backgroundElevated)
                }

                Section {
                    ForEach(systemMailboxes, id: \.id) { mailbox in
                        Button {
                            Task { await moveExclusive(to: mailbox) }
                        } label: {
                            HStack(spacing: DesignMetrics.spacingMD) {
                                Image(systemName: MailboxColorResolver.systemIcon(for: mailbox.role))
                                    .font(.subheadline.weight(.medium))
                                    .foregroundStyle(ThemePalette.accent)
                                    .frame(width: 22)

                                Text(mailbox.role?.lowercased() == StorageConstants.MailboxRole.archive ? "All Mail" : mailbox.name)
                                    .font(.body)
                                    .foregroundStyle(ThemePalette.textPrimary)

                                Spacer()

                                Image(systemName: "arrow.right")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(ThemePalette.textTertiary)
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .disabled(isApplying)
                        .accessibilityIdentifier("labelMoveSheet.move.\(mailbox.id)")
                    }

                    if !isLabelsMode {
                        ForEach(userMailboxes, id: \.id) { mailbox in
                            let colorToken = MailboxColorResolver.labelColor(for: mailbox)
                            Button {
                                Task { await moveExclusive(to: mailbox) }
                            } label: {
                                HStack(spacing: DesignMetrics.spacingMD) {
                                    Circle()
                                        .fill(colorToken.foreground.color)
                                        .frame(width: 12, height: 12)

                                    Text(displayPath(for: mailbox))
                                        .font(.body)
                                        .foregroundStyle(ThemePalette.textPrimary)
                                        .lineLimit(1)

                                    Spacer()

                                    Image(systemName: "arrow.right")
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(ThemePalette.textTertiary)
                                }
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .disabled(isApplying)
                            .accessibilityIdentifier("labelMoveSheet.move.\(mailbox.id)")
                        }
                    }
                } header: {
                    Text(isLabelsMode ? "Move Conversation To" : "Folders")
                        .font(Typography.sectionHeader)
                        .foregroundStyle(ThemePalette.textTertiary)
                }
                .listRowBackground(ThemePalette.backgroundElevated)

                if let errorMessage {
                    Section {
                        Text(errorMessage)
                            .font(Typography.previewSnippet)
                            .foregroundStyle(ThemePalette.destructive)
                    }
                    .listRowBackground(ThemePalette.backgroundElevated)
                }
            }
            .listStyle(.insetGrouped)
            .scrollContentBackground(.hidden)
            .background(ThemePalette.backgroundSecondary)
            .navigationTitle(titleText)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        dismiss()
                    }
                    .foregroundStyle(ThemePalette.textSecondary)
                    .accessibilityIdentifier("labelMoveSheet.cancelButton")
                }

                if isLabelsMode {
                    ToolbarItem(placement: .confirmationAction) {
                        Button(isApplying ? "Saving…" : "Apply") {
                            Task { await applyLabelChanges() }
                        }
                        .fontWeight(.semibold)
                        .foregroundStyle(hasLabelChanges ? ThemePalette.accent : ThemePalette.textTertiary)
                        .disabled(!hasLabelChanges || isApplying)
                        .accessibilityIdentifier("labelMoveSheet.applyButton")
                    }
                }
            }
            .task {
                await loadMailboxesAndState()
            }
        }
        .accessibilityIdentifier("labelMoveSheet.root")
    }

    private func displayPath(for mailbox: MailboxRecord) -> String {
        let lookup = Dictionary(uniqueKeysWithValues: userMailboxes.map { ($0.id, $0) })
        var parts: [String] = [mailbox.name]
        var cursor = mailbox.parentId
        var guardSet: Set<String> = [mailbox.id]
        while let pid = cursor, let parent = lookup[pid], guardSet.insert(pid).inserted {
            parts.insert(parent.name, at: 0)
            cursor = parent.parentId
        }
        return parts.joined(separator: " / ")
    }

    private func loadMailboxesAndState() async {
        guard let accountId = environment.accountId else { return }
        let loaded = try? await environment.database.reader.read { db -> ([MailboxRecord], [MailboxRecord], Set<String>) in
            let all = try MailboxRecord.fetchAll(
                db,
                sql: "SELECT * FROM mailboxes WHERE accountId = ? ORDER BY sortOrder ASC, name COLLATE NOCASE ASC",
                arguments: [accountId]
            )
            let movableRoles: Set<String> = [
                StorageConstants.MailboxRole.inbox,
                StorageConstants.MailboxRole.archive,
                StorageConstants.MailboxRole.junk,
                StorageConstants.MailboxRole.trash,
            ]
            let system = all.filter { mb in
                guard let r = mb.role?.lowercased() else { return false }
                return movableRoles.contains(r)
            }.sorted { lhs, rhs in
                let lo = SystemMailboxRoleOrder.from(role: lhs.role)?.rawValue ?? 99
                let ro = SystemMailboxRoleOrder.from(role: rhs.role)?.rawValue ?? 99
                return lo < ro
            }
            let user = all.filter { $0.role == nil || $0.role?.isEmpty == true }

            let trashOrJunkIds = Set(
                all.filter { $0.isTrashOrJunk }.map(\.id)
            )

            var applied = Set<String>()
            if !target.threadIds.isEmpty {
                let placeholders = Array(repeating: "?", count: target.threadIds.count).joined(separator: ", ")
                let emails: [EmailRecord]
                if target.isTrashOrJunk, let currentId = target.currentMailboxId {
                    var args: [any DatabaseValueConvertible] = [accountId]
                    args.append(contentsOf: target.threadIds)
                    args.append(currentId)
                    emails = try EmailRecord.fetchAll(
                        db,
                        sql: """
                            SELECT DISTINCT e.*
                            FROM emails e
                            JOIN email_mailboxes em
                              ON em.accountId = e.accountId AND em.emailId = e.id
                            WHERE e.accountId = ? AND e.threadId IN (\(placeholders)) AND em.mailboxId = ?
                        """,
                        arguments: StatementArguments(args)
                    )
                } else {
                    var args: [any DatabaseValueConvertible] = [accountId]
                    args.append(contentsOf: target.threadIds)
                    emails = try EmailRecord.fetchAll(
                        db,
                        sql: "SELECT * FROM emails WHERE accountId = ? AND threadId IN (\(placeholders))",
                        arguments: StatementArguments(args)
                    ).filter { $0.parsedMailboxIds.isDisjoint(with: trashOrJunkIds) }
                }
                let userIdSet = Set(user.map(\.id))
                for email in emails {
                    applied.formUnion(email.parsedMailboxIds.intersection(userIdSet))
                }
            }
            return (system, user, applied)
        }

        if let loaded {
            systemMailboxes = loaded.0
            userMailboxes = loaded.1
            initialAppliedIds = loaded.2
            selectedLabelIds = loaded.2
        }
    }

    private func applyLabelChanges() async {
        guard let accountId = environment.accountId,
              let engine = environment.syncEngine
        else { return }

        isApplying = true
        errorMessage = nil
        defer { isApplying = false }

        do {
            // Exclude Trash/Junk messages when labeling from non-Trash/non-Junk views.
            let snapshots: [EmailMailboxUndoSnapshot]
            if target.isTrashOrJunk, let currentId = target.currentMailboxId {
                snapshots = try await ThreadListDataLoader.snapshotEmails(
                    accountId: accountId,
                    threadIds: target.threadIds,
                    inMailboxId: currentId,
                    from: environment.database.reader
                )
            } else {
                snapshots = try await ThreadListDataLoader.snapshotEmails(
                    accountId: accountId,
                    threadIds: target.threadIds,
                    inMailboxId: nil,
                    excludingRoles: [StorageConstants.MailboxRole.trash, StorageConstants.MailboxRole.junk],
                    from: environment.database.reader
                )
            }
            let emailIds = snapshots.map(\.emailId)
            guard !emailIds.isEmpty else {
                dismiss()
                return
            }

            let toAdd = selectedLabelIds.subtracting(initialAppliedIds)
            let toRemove = initialAppliedIds.subtracting(selectedLabelIds)

            for mbId in toAdd {
                _ = try await engine.outbox.addLabel(emailIds: emailIds, mailboxId: mbId)
            }
            for mbId in toRemove {
                _ = try await engine.outbox.removeLabel(emailIds: emailIds, mailboxId: mbId)
            }

            onApplied()
            router.showUndoBanner(
                message: "Updated labels",
                systemImage: "tag",
                onUndo: nil
            )
            Task {
                _ = try? await engine.flushOutbox()
            }
            dismiss()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func moveExclusive(to destination: MailboxRecord) async {
        guard let accountId = environment.accountId,
              let engine = environment.syncEngine
        else { return }

        isApplying = true
        errorMessage = nil
        defer { isApplying = false }

        do {
            let scopedMailboxId: String? = target.isRealMailbox ? target.currentMailboxId : nil
            let excludedRoles: Set<String>
            if scopedMailboxId != nil {
                excludedRoles = []
            } else {
                // Without a concrete source mailbox (Smart View / Saved Search), leave Sent/Drafts/Trash/Junk copies intact.
                excludedRoles = [
                    StorageConstants.MailboxRole.trash,
                    StorageConstants.MailboxRole.junk,
                    StorageConstants.MailboxRole.sent,
                    StorageConstants.MailboxRole.drafts,
                ]
            }

            let snapshots = try await ThreadListDataLoader.snapshotEmails(
                accountId: accountId,
                threadIds: target.threadIds,
                inMailboxId: scopedMailboxId,
                excludingRoles: excludedRoles,
                from: environment.database.reader
            )
            let emailIds = snapshots.map(\.emailId)
            guard !emailIds.isEmpty else {
                dismiss()
                return
            }

            switch destination.role?.lowercased() {
            case StorageConstants.MailboxRole.archive:
                if target.currentMailboxRole?.lowercased() == StorageConstants.MailboxRole.inbox {
                    _ = try await engine.outbox.archive(emailIds: emailIds)
                } else {
                    _ = try await engine.outbox.moveToMailbox(
                        emailIds: emailIds,
                        toMailboxId: destination.id,
                        fromMailboxId: scopedMailboxId
                    )
                }
            case StorageConstants.MailboxRole.trash:
                _ = try await engine.outbox.moveToTrash(emailIds: emailIds)
            case StorageConstants.MailboxRole.junk:
                let mailboxes = try await environment.database.reader.read { db in
                    try MailboxRecord.fetchAll(db, sql: "SELECT * FROM mailboxes WHERE accountId = ?", arguments: [accountId])
                }
                let reportable = snapshots.filter {
                    SpamActionScope.canReport(
                        mailboxIds: $0.previousMailboxIds,
                        isDraft: $0.isDraft,
                        mailboxes: mailboxes,
                        viewedMailboxId: scopedMailboxId
                    )
                }.map(\.emailId)
                guard !reportable.isEmpty else {
                    errorMessage = "Your sent messages, drafts and mail in Trash are not moved to Spam."
                    return
                }
                _ = try await engine.outbox.reportSpam(emailIds: reportable)
            default:
                // Pass `fromMailboxId` when viewing a concrete mailbox so Sent/Drafts/Trash copies remain intact.
                _ = try await engine.outbox.moveToMailbox(
                    emailIds: emailIds,
                    toMailboxId: destination.id,
                    fromMailboxId: scopedMailboxId
                )
            }

            onApplied()
            router.showUndoBanner(
                message: "Moved to \(destination.name)",
                systemImage: MailboxColorResolver.systemIcon(for: destination.role),
                onUndo: nil
            )
            Task {
                _ = try? await engine.flushOutbox()
            }
            dismiss()
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}
