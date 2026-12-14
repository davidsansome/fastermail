import DesignSystem
import GRDB
import Storage
import SwiftUI

/// Modal sheet for saving the active search query to SQLite `saved_searches` with a custom name and SF Symbol icon.
struct SaveSearchSheet: View {
    @Environment(AppEnvironment.self) private var environment
    @Environment(\.dismiss) private var dismiss

    let query: String
    let onSaved: (SavedSearchRecord, String) -> Void

    @State private var name: String
    @State private var selectedSymbol: String = "magnifyingglass"
    @State private var errorMessage: String?
    @State private var isSaving: Bool = false
    @FocusState private var isNameFocused: Bool

    private static let maxNameLength = 80

    private static let availableSymbols: [(symbol: String, label: String)] = [
        ("magnifyingglass", "Search"),
        ("star", "Star"),
        ("pin", "Pin"),
        ("paperclip", "Attachment"),
        ("envelope.badge", "Unread"),
        ("doc.text", "Document"),
        ("person", "Person"),
        ("tag", "Tag"),
        ("bolt", "Priority"),
        ("clock", "Recent"),
        ("flag", "Flag"),
        ("tray", "Mailbox"),
    ]

    init(
        query: String,
        onSaved: @escaping (SavedSearchRecord, String) -> Void
    ) {
        self.query = query
        self.onSaved = onSaved
        self._name = State(initialValue: Self.suggestedName(for: query))
        self._selectedSymbol = State(initialValue: Self.suggestedSymbol(for: query))
    }

    private var trimmedName: String {
        String(name.trimmingCharacters(in: .whitespacesAndNewlines).prefix(Self.maxNameLength))
    }

    private var canSave: Bool {
        !isSaving && !trimmedName.isEmpty && !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: DesignMetrics.spacingXL) {
                    previewCard
                    nameSection
                    iconPickerSection

                    if let errorMessage {
                        Text(errorMessage)
                            .font(Typography.previewSnippet)
                            .foregroundStyle(ThemePalette.destructive)
                            .padding(.horizontal, DesignMetrics.spacingXS)
                    }
                }
                .padding(DesignMetrics.spacingLG)
            }
            .background(ThemePalette.backgroundSecondary)
            .navigationTitle("Save Search")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                        .foregroundStyle(ThemePalette.textSecondary)
                        .accessibilityIdentifier("saveSearch.cancelButton")
                }

                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") { saveSearch() }
                        .font(Typography.buttonLabel)
                        .foregroundStyle(canSave ? ThemePalette.accent : ThemePalette.textTertiary)
                        .disabled(!canSave)
                        .accessibilityIdentifier("saveSearch.saveButton")
                }
            }
            .onAppear {
                isNameFocused = true
            }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
        .accessibilityIdentifier("saveSearch.root")
    }

    private var previewCard: some View {
        HStack(spacing: DesignMetrics.spacingMD) {
            ZStack {
                RoundedRectangle(cornerRadius: DesignMetrics.radiusMD, style: .continuous)
                    .fill(ThemePalette.accentSubtle)
                    .frame(width: 42, height: 42)
                Image(systemName: selectedSymbol)
                    .font(.body.weight(.semibold))
                    .foregroundStyle(ThemePalette.accent)
            }

            VStack(alignment: .leading, spacing: DesignMetrics.spacingXXS) {
                Text(trimmedName.isEmpty ? "Untitled Search" : trimmedName)
                    .font(Typography.messageHeaderTitle)
                    .foregroundStyle(ThemePalette.textPrimary)
                    .lineLimit(1)

                Text(query)
                    .font(Typography.monoCaption)
                    .foregroundStyle(ThemePalette.textSecondary)
                    .lineLimit(2)
            }

            Spacer(minLength: 0)
        }
        .padding(DesignMetrics.spacingMD)
        .background(
            RoundedRectangle(cornerRadius: DesignMetrics.radiusMD, style: .continuous)
                .fill(ThemePalette.backgroundElevated)
        )
        .overlay(
            RoundedRectangle(cornerRadius: DesignMetrics.radiusMD, style: .continuous)
                .strokeBorder(ThemePalette.borderSubtle, lineWidth: DesignMetrics.hairlineWidth)
        )
    }

    private var nameSection: some View {
        VStack(alignment: .leading, spacing: DesignMetrics.spacingSM) {
            Text("NAME")
                .font(Typography.sectionHeader)
                .foregroundStyle(ThemePalette.textTertiary)

            TextField("Saved search name", text: $name)
                .font(.body)
                .foregroundStyle(ThemePalette.textPrimary)
                .focused($isNameFocused)
                .submitLabel(.done)
                .onChange(of: name) { _, newValue in
                    if newValue.count > Self.maxNameLength {
                        name = String(newValue.prefix(Self.maxNameLength))
                    }
                }
                .onSubmit {
                    if canSave { saveSearch() }
                }
                .padding(.horizontal, DesignMetrics.spacingMD)
                .frame(minHeight: DesignMetrics.minimumTapTarget)
                .background(
                    RoundedRectangle(cornerRadius: DesignMetrics.radiusMD, style: .continuous)
                        .fill(ThemePalette.backgroundElevated)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: DesignMetrics.radiusMD, style: .continuous)
                        .strokeBorder(
                            isNameFocused ? ThemePalette.accent : ThemePalette.borderSubtle,
                            lineWidth: isNameFocused ? 1.5 : DesignMetrics.hairlineWidth
                        )
                )
                .accessibilityIdentifier("saveSearch.nameField")
        }
    }

    private var iconPickerSection: some View {
        let columns = [GridItem(.adaptive(minimum: 52), spacing: DesignMetrics.spacingSM)]

        return VStack(alignment: .leading, spacing: DesignMetrics.spacingSM) {
            Text("ICON")
                .font(Typography.sectionHeader)
                .foregroundStyle(ThemePalette.textTertiary)

            LazyVGrid(columns: columns, spacing: DesignMetrics.spacingSM) {
                ForEach(Self.availableSymbols, id: \.symbol) { entry in
                    let isSelected = selectedSymbol == entry.symbol
                    Button {
                        selectedSymbol = entry.symbol
                    } label: {
                        Image(systemName: entry.symbol)
                            .font(.body.weight(isSelected ? .semibold : .regular))
                            .foregroundStyle(isSelected ? ThemePalette.onAccent : ThemePalette.textPrimary)
                            .frame(maxWidth: .infinity)
                            .frame(height: DesignMetrics.minimumTapTarget)
                            .background(
                                RoundedRectangle(cornerRadius: DesignMetrics.radiusMD, style: .continuous)
                                    .fill(isSelected ? ThemePalette.accent : ThemePalette.backgroundElevated)
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: DesignMetrics.radiusMD, style: .continuous)
                                    .strokeBorder(
                                        isSelected ? ThemePalette.accent : ThemePalette.borderSubtle,
                                        lineWidth: DesignMetrics.hairlineWidth
                                    )
                            )
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(entry.label)
                    .accessibilityAddTraits(isSelected ? .isSelected : [])
                    .accessibilityIdentifier("saveSearch.icon.\(entry.symbol)")
                }
            }
        }
    }

    private func saveSearch() {
        guard !isSaving else { return }
        guard let accountId = environment.accountId else {
            errorMessage = "Sign in to save searches."
            return
        }

        let finalName = trimmedName
        let trimmedQuery = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !finalName.isEmpty, !trimmedQuery.isEmpty else { return }

        let chosenSymbol = selectedSymbol
        let database = environment.database
        let now = Date().timeIntervalSince1970

        isSaving = true
        errorMessage = nil

        Task {
            defer { isSaving = false }
            do {
                let savedRecord = try await database.writer.write { db -> SavedSearchRecord in
                    let maxOrder = try Int.fetchOne(
                        db,
                        sql: "SELECT COALESCE(MAX(sortOrder), -1) FROM saved_searches WHERE accountId = ?",
                        arguments: [accountId]
                    ) ?? -1
                    let record = SavedSearchRecord(
                        accountId: accountId,
                        id: UUID().uuidString,
                        name: finalName,
                        query: trimmedQuery,
                        sortOrder: maxOrder + 1,
                        createdAt: now,
                        updatedAt: now,
                        symbolName: chosenSymbol
                    )
                    try record.insert(db)
                    return record
                }
                // Bump AppEnvironment.dbChangeRevision immediately so Sidebar reloads saved searches.
                DarwinNotifier.shared.postDatabaseDidChange()
                onSaved(savedRecord, chosenSymbol)
                dismiss()
            } catch {
                errorMessage = "Couldn't save search: \(error.localizedDescription)"
            }
        }
    }

    private static func suggestedName(for query: String) -> String {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.lowercased() == "has:attachment" { return "With Attachments" }
        if trimmed.lowercased() == "is:unread" { return "Unread Mail" }
        if trimmed.lowercased() == "is:pinned" { return "Pinned Mail" }
        if trimmed.count <= 32 { return trimmed }
        return String(trimmed.prefix(32))
    }

    private static func suggestedSymbol(for query: String) -> String {
        let lower = query.lowercased()
        if lower.contains("has:attachment") { return "paperclip" }
        if lower.contains("is:unread") { return "envelope.badge" }
        if lower.contains("is:pinned") { return "pin" }
        if lower.contains("from:") { return "person" }
        if lower.contains("in:") { return "tray" }
        return "magnifyingglass"
    }
}
