import DesignSystem
import PhotosUI
import Storage
import SwiftUI
import UniformTypeIdentifiers

/// Full-featured Compose sheet supporting New, Reply, Reply All, Forward, Draft editing, and `mailto:`.
public struct ComposeSheetView: View {
    @Environment(AppEnvironment.self) private var environment
    @Environment(AppRouter.self) private var router
    @Environment(\.dismiss) private var dismiss

    public let context: ComposeContext

    @State private var viewModel: ComposeViewModel
    @FocusState private var focusedField: ComposeFocusField?

    @State private var isFileImporterPresented: Bool = false
    @State private var selectedPhotoItems: [PhotosPickerItem] = []
    @State private var isScheduleSheetPresented: Bool = false
    @State private var pendingScheduledSendDate: Date?
    @State private var isDiscardDialogPresented: Bool = false
    @State private var isLinkAlertPresented: Bool = false
    @State private var linkURLInput: String = ""

    public init(context: ComposeContext) {
        self.context = context
        _viewModel = State(initialValue: ComposeViewModel(context: context))
    }

    public var body: some View {
        NavigationStack {
            ZStack {
                // There from the start, so that a new message opens at once and the editor is warm.
                editor
                    .opacity(showsEditor ? 1 : 0)
                    .accessibilityHidden(!showsEditor)
                    .allowsHitTesting(viewModel.isReady)
                    .disabled(!viewModel.isReady)
                if !showsEditor {
                    ComposeWaitingView(viewModel: viewModel)
                }
            }
            .background(ThemePalette.backgroundPrimary)
            .safeAreaInset(edge: .bottom, spacing: 0) {
                if showsEditor {
                    ComposeFormattingBar(
                        formatState: viewModel.editorController.formatState,
                        selectedPhotoItems: $selectedPhotoItems,
                        onFormat: { action in
                            handleFormatAction(action)
                        },
                        onAttachFile: {
                            isFileImporterPresented = true
                        }
                    )
                    .allowsHitTesting(viewModel.isReady)
                }
            }
            .alert("Insert Link", isPresented: $isLinkAlertPresented) {
                TextField("https://example.com", text: $linkURLInput)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled(true)
                    .keyboardType(.URL)
                Button("Insert") {
                    guard let safeURL = Self.normalizedSafeLinkURL(from: linkURLInput) else {
                        viewModel.validationError = "Please enter a valid http, https, mailto, or tel link."
                        return
                    }
                    viewModel.editorController.exec(.link, arg: safeURL)
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Enter the web address for the selected text.")
            }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Cancel") {
                        handleCancelTapped()
                    }
                    .foregroundStyle(ThemePalette.accent)
                    .accessibilityIdentifier("compose.cancelButton")
                }

                ToolbarItem(placement: .principal) {
                    VStack(spacing: 1) {
                        Text(viewModel.navigationTitle)
                            .font(.headline.weight(.semibold))
                            .foregroundStyle(ThemePalette.textPrimary)

                        if let statusLabel = viewModel.draftSaveStatus.label {
                            Text(statusLabel)
                                .font(Typography.attachmentMeta)
                                .foregroundStyle(ThemePalette.textTertiary)
                                .accessibilityIdentifier("compose.draftStatus")
                        }
                    }
                }

                ToolbarItemGroup(placement: .topBarTrailing) {
                    Button {
                        focusedField = nil
                        viewModel.commitAllPendingRecipientInputs(environment: environment)
                        isScheduleSheetPresented = true
                    } label: {
                        Image(systemName: "clock")
                            .font(.body.weight(.medium))
                            .foregroundStyle(
                                viewModel.canSend ? ThemePalette.accent : ThemePalette.textTertiary
                            )
                    }
                    .disabled(!viewModel.canSend)
                    .accessibilityLabel(Text("Schedule Send"))
                    .accessibilityIdentifier("compose.scheduleButton")

                    Button {
                        guard viewModel.beginSendPreparation() else { return }
                        focusedField = nil
                        viewModel.editorController.blur()
                        Task { @MainActor in
                            await viewModel.refreshFromEditorSnapshot()
                            viewModel.sendWithUndo(
                                environment: environment,
                                router: router,
                                dismiss: dismiss
                            )
                        }
                    } label: {
                        Image(systemName: "arrow.up.circle.fill")
                            .font(.title3.weight(.semibold))
                            .foregroundStyle(
                                viewModel.canSend ? ThemePalette.accent : ThemePalette.textTertiary
                            )
                    }
                    .disabled(!viewModel.canSend)
                    .accessibilityLabel(Text("Send"))
                    .accessibilityIdentifier("compose.sendButton")
                }
            }
            .interactiveDismissDisabled(viewModel.isDirty && viewModel.hasAnyContent)
            .confirmationDialog(
                "Save changes to this draft?",
                isPresented: $isDiscardDialogPresented,
                titleVisibility: .visible
            ) {
                Button("Save Draft") {
                    Task {
                        if await viewModel.close(.save, environment: environment) {
                            dismiss()
                        }
                    }
                }
                .accessibilityIdentifier("compose.saveDraftAction")

                Button("Discard Draft", role: .destructive) {
                    Task {
                        await viewModel.close(.discard, environment: environment)
                        dismiss()
                    }
                }
                .accessibilityIdentifier("compose.discardDraftAction")

                Button("Keep Editing", role: .cancel) {}
                    .accessibilityIdentifier("compose.keepEditingAction")
            }
            .fileImporter(
                isPresented: $isFileImporterPresented,
                allowedContentTypes: [.item],
                allowsMultipleSelection: true
            ) { result in
                if case .success(let urls) = result {
                    viewModel.attachFiles(urls: urls, environment: environment)
                }
            }
            .onChange(of: selectedPhotoItems) { _, newItems in
                guard !newItems.isEmpty else { return }
                let captured = newItems
                selectedPhotoItems = []
                viewModel.attachPhotoItems(captured, environment: environment)
            }
            .sheet(
                isPresented: $isScheduleSheetPresented,
                onDismiss: {
                    if let selectedDate = pendingScheduledSendDate {
                        pendingScheduledSendDate = nil
                        guard viewModel.beginSendPreparation() else { return }
                        Task { @MainActor in
                            await viewModel.refreshFromEditorSnapshot()
                            viewModel.sendScheduled(
                                at: selectedDate,
                                environment: environment,
                                router: router,
                                dismiss: dismiss
                            )
                        }
                    }
                }
            ) {
                ScheduledSendSheet(
                    maxDelayedSendSeconds: viewModel.maxDelayedSendSeconds,
                    supportsDelayedSend: viewModel.supportsDelayedSend,
                    onSchedule: { selectedDate in
                        // Defer send/dismiss until this child sheet finishes dismissing.
                        pendingScheduledSendDate = selectedDate
                    }
                )
                .presentationDetents([.fraction(0.70), .large])
                .presentationDragIndicator(.visible)
            }
            .task {
                await viewModel.loadInitialData(environment: environment)
            }
            .task(id: viewModel.isReady) {
                await viewModel.followIdentities(environment: environment)
            }
            .task(id: viewModel.isReady) {
                await viewModel.checkSender(environment: environment)
            }
            .onChange(of: environment.isOffline) {
                Task { await viewModel.connectionChanged(environment: environment) }
            }
        }
        // While a closing message is being stored.
        .allowsHitTesting(!viewModel.isClosed)
        // Swiped down, or taken away with the account. Does nothing after the other ways out.
        .onDisappear {
            Task { await viewModel.close(.leave, environment: environment) }
        }
        .animation(.easeInOut(duration: 0.18), value: viewModel.validationError)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("compose.root")
    }

    // MARK: - Subviews

    /// A new message is empty until it is ready anyway. Another would show empty fields before its own.
    private var showsEditor: Bool {
        viewModel.isReady || !context.mode.needsStoredMessage
    }

    private var editor: some View {
        VStack(spacing: 0) {
            if let errorMessage = viewModel.validationError {
                validationBanner(message: errorMessage)
                    .transition(.move(edge: .top).combined(with: .opacity))
            }

            // Recipient Header Fields (To, collapsible Cc/Bcc)
            RecipientSectionView(
                viewModel: viewModel,
                focusedField: $focusedField
            )

            // Content Area with Floating Autocomplete Dropdown Overlay
            ZStack(alignment: .top) {
                VStack(spacing: 0) {
                    IdentityPickerRow(
                        viewModel: viewModel,
                        focusedField: $focusedField
                    )

                    subjectRow

                    if !viewModel.attachments.isEmpty {
                        attachmentsStrip
                    }

                    // Rich Text Editor (fastmail/Squire + DOMPurify)
                    SquireEditorView(
                        viewModel: viewModel,
                        onEditorFocus: {
                            focusedField = .body
                        }
                    )
                }

                if let activeField = RecipientSectionView.activeAutocompleteField(
                    viewModel: viewModel,
                    focusedField: focusedField
                ) {
                    let suggestions = viewModel.autocompleteSuggestions(for: activeField)
                    if !suggestions.isEmpty {
                        RecipientAutocompleteList(
                            suggestions: suggestions,
                            onSelect: { suggestion in
                                viewModel.selectSuggestion(
                                    suggestion,
                                    for: activeField,
                                    environment: environment
                                )
                            }
                        )
                        .transition(.opacity.combined(with: .move(edge: .top)))
                    }
                }
            }
        }
    }

    private var subjectRow: some View {
        VStack(spacing: 0) {
            HStack(spacing: DesignMetrics.spacingSM) {
                TextField("Subject", text: Binding(
                    get: { viewModel.subject },
                    set: { newValue in
                        viewModel.subject = newValue
                        viewModel.scheduleAutoSave(environment: environment)
                    }
                ))
                .font(Typography.subjectUnread)
                .foregroundStyle(ThemePalette.textPrimary)
                .focused($focusedField, equals: .subject)
                .submitLabel(.next)
                .onSubmit {
                    focusedField = .body
                    viewModel.editorController.focus()
                }
                .accessibilityIdentifier("compose.subjectField")
            }
            .padding(.horizontal, DesignMetrics.spacingLG)
            .padding(.vertical, DesignMetrics.spacingMD)

            Rectangle()
                .fill(ThemePalette.separator)
                .frame(height: DesignMetrics.hairlineWidth)
        }
    }

    private var attachmentsStrip: some View {
        VStack(spacing: 0) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: DesignMetrics.spacingSM) {
                    ForEach(viewModel.attachments) { item in
                        ComposeAttachmentCard(
                            item: item,
                            onTap: {
                                if item.state.isFailed {
                                    viewModel.retryAttachment(item, environment: environment)
                                }
                            },
                            onRemove: {
                                viewModel.removeAttachment(item, environment: environment)
                            }
                        )
                    }
                }
                .padding(.horizontal, DesignMetrics.spacingLG)
                .padding(.vertical, DesignMetrics.spacingSM)
            }
            .background(ThemePalette.backgroundPrimary)
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("compose.attachmentsStrip")

            Rectangle()
                .fill(ThemePalette.separator)
                .frame(height: DesignMetrics.hairlineWidth)
        }
    }

    private func validationBanner(message: String) -> some View {
        HStack(spacing: DesignMetrics.spacingSM) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.footnote.weight(.semibold))
                .foregroundStyle(ThemePalette.destructive)

            Text(message)
                .font(Typography.offlineBanner)
                .foregroundStyle(ThemePalette.destructive)
                .frame(maxWidth: .infinity, alignment: .leading)

            Button {
                viewModel.validationError = nil
            } label: {
                Image(systemName: "xmark")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(ThemePalette.destructive)
                    .frame(width: 28, height: 28)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text("Dismiss error"))
        }
        .padding(.horizontal, DesignMetrics.spacingLG)
        .padding(.vertical, DesignMetrics.spacingSM)
        .background(ThemePalette.destructive.opacity(0.10))
        .overlay(
            Rectangle()
                .fill(ThemePalette.destructive.opacity(0.25))
                .frame(height: DesignMetrics.hairlineWidth),
            alignment: .bottom
        )
        .accessibilityIdentifier("compose.validationBanner")
    }

    // MARK: - Actions

    private func handleFormatAction(_ action: RichTextFormatAction) {
        if action == .link {
            if viewModel.editorController.formatState.link {
                viewModel.editorController.exec(.link, arg: nil)
            } else {
                linkURLInput = ""
                isLinkAlertPresented = true
            }
        } else {
            viewModel.editorController.exec(action)
        }
    }

    private func handleCancelTapped() {
        focusedField = nil
        viewModel.editorController.blur()
        viewModel.commitAllPendingRecipientInputs(environment: environment)
        Task { @MainActor in
            await viewModel.refreshFromEditorSnapshot()
            if viewModel.isDirty && viewModel.hasAnyContent {
                isDiscardDialogPresented = true
            } else {
                await viewModel.close(.leave, environment: environment)
                dismiss()
            }
        }
    }

    /// Validates and normalizes user-entered link URLs, allowing ONLY `http`, `https`, `mailto`, and `tel`
    /// schemes (rejecting `javascript:`, `file:`, `data:`, etc.) and prefixing `https://` when no scheme is present.
    private static func normalizedSafeLinkURL(from rawInput: String) -> String? {
        let trimmed = rawInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let allowedSchemes: Set<String> = ["http", "https", "mailto", "tel"]

        if let components = URLComponents(string: trimmed), let scheme = components.scheme?.lowercased() {
            guard allowedSchemes.contains(scheme), let urlString = components.url?.absoluteString else {
                return nil
            }
            return urlString
        }

        // Reject explicit disallowed scheme syntax like `javascript:...` or `data:...` that URLComponents might fail on.
        if let colonIndex = trimmed.firstIndex(of: ":") {
            let candidateScheme = String(trimmed[..<colonIndex]).lowercased()
            let isSchemeChars = !candidateScheme.isEmpty && candidateScheme.allSatisfy { ch in
                ch.isLetter || ch.isNumber || ch == "+" || ch == "-" || ch == "."
            }
            if isSchemeChars && !allowedSchemes.contains(candidateScheme) {
                return nil
            }
        }

        let prefixed = "https://\(trimmed)"
        guard let components = URLComponents(string: prefixed),
              components.scheme?.lowercased() == "https",
              let host = components.host, !host.isEmpty,
              let urlString = components.url?.absoluteString
        else {
            return nil
        }
        return urlString
    }
}

// MARK: - Waiting

/// In place of the editor until the message to quote, or the draft to edit, is all here.
private struct ComposeWaitingView: View {
    @Environment(AppEnvironment.self) private var environment

    let viewModel: ComposeViewModel

    @State private var isSlow = false

    private var isDraft: Bool {
        if case .editDraft = viewModel.context.mode { true } else { false }
    }

    var body: some View {
        // Scrolls once large text no longer fits.
        ScrollView {
            VStack(spacing: 0) {
                if case .missing(let missing) = viewModel.phase {
                    EmptyMailboxView(
                        systemImage: missing.systemImage,
                        title: missing.title(isDraft: isDraft),
                        message: missing.message(isDraft: isDraft),
                        actionTitle: missing == .failed ? "Try Again" : nil,
                        accessibilityIdentifier: "compose.missingOriginal",
                        onAction: {
                            Task { await viewModel.retry(environment: environment) }
                        }
                    )
                    replyWithoutQuotingButton
                } else if isSlow {
                    ProgressView {
                        Text(isDraft ? "Loading the draft…" : "Loading the original message…")
                            .font(Typography.emptyStateBody)
                            .foregroundStyle(ThemePalette.textSecondary)
                            .multilineTextAlignment(.center)
                    }
                    .padding(DesignMetrics.spacingXL)
                    replyWithoutQuotingButton
                }
            }
            .frame(maxWidth: .infinity)
        }
        .defaultScrollAnchor(.center, for: .alignment)
        .scrollBounceBehavior(.basedOnSize)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        // What is stored is there before anything needs to be said.
        .task(id: viewModel.phase) {
            isSlow = false
            guard viewModel.phase == .loading else { return }
            try? await Task.sleep(for: .milliseconds(500))
            isSlow = !Task.isCancelled
        }
    }

    @ViewBuilder
    private var replyWithoutQuotingButton: some View {
        if viewModel.canReplyWithoutQuoting {
            Button("Reply Without Quoting") {
                Task { await viewModel.replyWithoutQuoting(environment: environment) }
            }
            .font(Typography.buttonLabel)
            .foregroundStyle(ThemePalette.accent)
            .frame(minHeight: DesignMetrics.minimumTapTarget)
            .accessibilityIdentifier("compose.replyWithoutQuoting")
        }
    }
}

// MARK: - Compose Attachment Chip Card

private struct ComposeAttachmentCard: View {
    let item: ComposeAttachmentItem
    let onTap: () -> Void
    let onRemove: () -> Void

    private var downloadState: AttachmentDownloadState {
        switch item.state {
        case .uploading(let progress):
            return .downloading(progress: progress)
        case .uploaded, .reused:
            return .downloaded
        case .failed:
            return .failed
        }
    }

    var body: some View {
        HStack(spacing: 4) {
            VStack(alignment: .leading, spacing: 3) {
                AttachmentChipView(
                    filename: item.filename,
                    byteCount: item.byteCount,
                    mimeType: item.mimeType,
                    downloadState: downloadState,
                    accessibilityIdentifier: "compose.attachment.\(item.filename)",
                    onTap: item.state.isFailed ? onTap : nil
                )

                if item.state.isReused {
                    HStack(spacing: 4) {
                        Image(systemName: "arrow.uturn.right.circle.fill")
                            .font(.caption2)
                        Text("Forwarded · Ready")
                            .font(Typography.attachmentMeta)
                    }
                    .foregroundStyle(ThemePalette.accent)
                    .padding(.leading, DesignMetrics.spacingXS)
                } else if case .failed = item.state {
                    Text("Upload failed · Tap to retry")
                        .font(Typography.attachmentMeta)
                        .foregroundStyle(ThemePalette.destructive)
                        .padding(.leading, DesignMetrics.spacingXS)
                }
            }

            Button(action: onRemove) {
                Image(systemName: "xmark.circle.fill")
                    .font(.body)
                    .foregroundStyle(ThemePalette.textTertiary)
                    .frame(width: 28, height: 28)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text("Remove \(item.filename)"))
            .accessibilityIdentifier("compose.removeAttachment.\(item.filename)")
        }
    }
}
