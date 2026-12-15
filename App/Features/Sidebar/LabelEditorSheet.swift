import DesignSystem
import GRDB
import Storage
import SwiftUI
import SyncEngine

/// Mode for the Label/Folder CRUD sheet.
enum LabelEditorMode: Identifiable {
    case create(defaultParentId: String? = nil)
    case edit(MailboxRecord)

    var id: String {
        switch self {
        case .create(let parent): "create.\(parent ?? "root")"
        case .edit(let mb): "edit.\(mb.id)"
        }
    }
}

/// Sheet for creating or editing a user Label/Folder (name, parent hierarchy, and palette color).
struct LabelEditorSheet: View {
    @Environment(AppEnvironment.self) private var environment
    @Environment(\.dismiss) private var dismiss

    let mode: LabelEditorMode
    let allUserMailboxes: [MailboxRecord]
    let onComplete: () -> Void

    @State private var name: String
    @State private var selectedParentId: String?
    @State private var selectedColorId: String
    @State private var selectedVisibility: SidebarVisibility
    @State private var isSaving: Bool = false
    @State private var errorMessage: String?

    private var isFolderMode: Bool {
        environment.settings.mailboxMode == .folders
    }

    private var entitySingular: String {
        isFolderMode ? "Folder" : "Label"
    }

    private var sheetTitle: String {
        switch mode {
        case .create: "New \(entitySingular)"
        case .edit: "Edit \(entitySingular)"
        }
    }

    private var eligibleParents: [MailboxRecord] {
        switch mode {
        case .create:
            return allUserMailboxes.sorted {
                $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
            }
        case .edit(let existing):
            var excluded = SidebarDataLoader.descendantIds(of: existing.id, in: allUserMailboxes)
            excluded.insert(existing.id)
            return allUserMailboxes
                .filter { !excluded.contains($0.id) }
                .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        }
    }

    private var trimmedName: String {
        name.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var selectedColorToken: LabelColorToken {
        ThemePalette.labelColor(id: selectedColorId) ?? ThemePalette.labelColor(at: 0)
    }

    init(
        mode: LabelEditorMode,
        allUserMailboxes: [MailboxRecord],
        onComplete: @escaping () -> Void
    ) {
        self.mode = mode
        self.allUserMailboxes = allUserMailboxes
        self.onComplete = onComplete

        switch mode {
        case .create(let defaultParentId):
            _name = State(initialValue: "")
            _selectedParentId = State(initialValue: defaultParentId)
            _selectedColorId = State(initialValue: ThemePalette.labelColors.first?.id ?? "teal")
            _selectedVisibility = State(initialValue: .alwaysShow)
        case .edit(let mailbox):
            _name = State(initialValue: mailbox.name)
            _selectedParentId = State(initialValue: mailbox.parentId)
            let resolved = MailboxColorResolver.labelColor(for: mailbox)
            _selectedColorId = State(initialValue: resolved.id)
            _selectedVisibility = State(initialValue: mailbox.sidebarVisibility)
        }
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    HStack(spacing: DesignMetrics.spacingMD) {
                        Circle()
                            .fill(selectedColorToken.foreground.color)
                            .frame(width: 14, height: 14)
                            .overlay(
                                Circle()
                                    .strokeBorder(selectedColorToken.border.color, lineWidth: DesignMetrics.hairlineWidth)
                            )

                        TextField("\(entitySingular) name", text: $name)
                            .font(.body)
                            .foregroundStyle(ThemePalette.textPrimary)
                            .autocorrectionDisabled()
                            .accessibilityIdentifier("labelEditor.nameField")
                    }

                    if !trimmedName.isEmpty {
                        HStack {
                            Text("Preview")
                                .font(Typography.messageHeaderLabel)
                                .foregroundStyle(ThemePalette.textTertiary)
                            Spacer()
                            LabelPillView(
                                title: trimmedName,
                                color: selectedColorToken,
                                systemImage: isFolderMode ? "folder.fill" : "tag.fill",
                                accessibilityIdentifier: "labelEditor.previewPill"
                            )
                        }
                    }
                } header: {
                    Text("Details")
                        .font(Typography.sectionHeader)
                        .foregroundStyle(ThemePalette.textTertiary)
                }
                .listRowBackground(ThemePalette.backgroundElevated)

                Section {
                    Picker("Parent \(entitySingular)", selection: $selectedParentId) {
                        Text("None (Top Level)")
                            .tag(String?.none)
                        ForEach(eligibleParents, id: \.id) { parent in
                            Text(parentDisplayPath(for: parent))
                                .tag(Optional(parent.id))
                        }
                    }
                    .foregroundStyle(ThemePalette.textPrimary)
                    .accessibilityIdentifier("labelEditor.parentPicker")
                } header: {
                    Text("Nesting")
                        .font(Typography.sectionHeader)
                        .foregroundStyle(ThemePalette.textTertiary)
                }
                .listRowBackground(ThemePalette.backgroundElevated)

                Section {
                    Picker("Show in sidebar", selection: $selectedVisibility) {
                        ForEach(SidebarVisibility.allCases) { option in
                            Text(option.displayName)
                                .tag(option)
                        }
                    }
                    .foregroundStyle(ThemePalette.textPrimary)
                    .accessibilityIdentifier("labelEditor.visibilityPicker")
                } header: {
                    Text("Sidebar")
                        .font(Typography.sectionHeader)
                        .foregroundStyle(ThemePalette.textTertiary)
                }
                .listRowBackground(ThemePalette.backgroundElevated)

                Section {
                    LazyVGrid(
                        columns: Array(repeating: GridItem(.flexible(), spacing: DesignMetrics.spacingSM), count: 6),
                        spacing: DesignMetrics.spacingMD
                    ) {
                        ForEach(ThemePalette.labelColors) { token in
                            let isSelected = token.id == selectedColorId
                            Button {
                                selectedColorId = token.id
                            } label: {
                                ZStack {
                                    Circle()
                                        .fill(token.background.color)
                                        .frame(width: 38, height: 38)
                                        .overlay(
                                            Circle()
                                                .strokeBorder(
                                                    isSelected ? token.foreground.color : token.border.color,
                                                    lineWidth: isSelected ? 2.5 : DesignMetrics.hairlineWidth
                                                )
                                        )

                                    Circle()
                                        .fill(token.foreground.color)
                                        .frame(width: 18, height: 18)

                                    if isSelected {
                                        Image(systemName: "checkmark")
                                            .font(.caption2.weight(.bold))
                                            .foregroundStyle(ThemePalette.onAccent)
                                    }
                                }
                                .frame(minWidth: DesignMetrics.minimumTapTarget, minHeight: DesignMetrics.minimumTapTarget)
                                .contentShape(Circle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(token.name)
                            .accessibilityAddTraits(isSelected ? .isSelected : [])
                            .accessibilityIdentifier("labelEditor.color.\(token.id)")
                        }
                    }
                    .padding(.vertical, DesignMetrics.spacingXS)
                } header: {
                    Text("Color")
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
            .scrollContentBackground(.hidden)
            .background(ThemePalette.backgroundSecondary)
            .navigationTitle(sheetTitle)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        dismiss()
                    }
                    .foregroundStyle(ThemePalette.textSecondary)
                    .accessibilityIdentifier("labelEditor.cancelButton")
                }

                ToolbarItem(placement: .confirmationAction) {
                    Button(isSaving ? "Saving…" : "Save") {
                        Task { await save() }
                    }
                    .fontWeight(.semibold)
                    .foregroundStyle(trimmedName.isEmpty ? ThemePalette.textTertiary : ThemePalette.accent)
                    .disabled(trimmedName.isEmpty || isSaving)
                    .accessibilityIdentifier("labelEditor.saveButton")
                }
            }
        }
        .accessibilityIdentifier("labelEditor.root")
    }

    private func parentDisplayPath(for mailbox: MailboxRecord) -> String {
        let lookup = Dictionary(uniqueKeysWithValues: allUserMailboxes.map { ($0.id, $0) })
        var parts: [String] = [mailbox.name]
        var cursor = mailbox.parentId
        var guardSet: Set<String> = [mailbox.id]
        while let pid = cursor, let parent = lookup[pid], guardSet.insert(pid).inserted {
            parts.insert(parent.name, at: 0)
            cursor = parent.parentId
        }
        return parts.joined(separator: " / ")
    }

    private func save() async {
        guard !trimmedName.isEmpty,
              let accountId = environment.accountId,
              let engine = environment.syncEngine
        else { return }

        isSaving = true
        errorMessage = nil
        defer { isSaving = false }

        do {
            switch mode {
            case .create:
                _ = try await engine.outbox.createMailbox(
                    name: trimmedName,
                    parentId: selectedParentId,
                    sortOrder: (allUserMailboxes.map(\.sortOrder).max() ?? 10) + 1,
                    localColor: selectedColorId,
                    sidebarVisibility: selectedVisibility
                )

            case .edit(let existing):
                if existing.name != trimmedName {
                    _ = try await engine.outbox.renameMailbox(
                        mailboxId: existing.id,
                        newName: trimmedName
                    )
                }
                if existing.parentId != selectedParentId {
                    _ = try await engine.outbox.updateMailboxParent(
                        mailboxId: existing.id,
                        parentId: selectedParentId
                    )
                }
                let colorToSave = selectedColorId
                let visibilityToSave = selectedVisibility
                try await environment.database.writer.write { db in
                    try db.execute(
                        sql: "UPDATE mailboxes SET localColor = ? WHERE accountId = ? AND id = ?",
                        arguments: [colorToSave, accountId, existing.id]
                    )
                    try MailboxRecord.updateSidebarVisibility(
                        visibilityToSave,
                        accountId: accountId,
                        mailboxId: existing.id,
                        in: db
                    )
                }
            }

            onComplete()
            Task {
                _ = try? await engine.flushOutbox()
            }
            dismiss()
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}
