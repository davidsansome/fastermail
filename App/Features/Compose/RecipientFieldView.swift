import DesignSystem
import Storage
import SwiftUI

/// Recipient header block containing To and collapsible Cc/Bcc token chip fields.
struct RecipientSectionView: View {
    @Bindable var viewModel: ComposeViewModel
    var focusedField: FocusState<ComposeFocusField?>.Binding

    var body: some View {
        VStack(spacing: 0) {
            RecipientFieldRow(
                kind: .to,
                viewModel: viewModel,
                focusedField: focusedField,
                showCcBccToggle: !viewModel.showCcBcc
            )

            if viewModel.showCcBcc {
                RecipientFieldRow(
                    kind: .cc,
                    viewModel: viewModel,
                    focusedField: focusedField,
                    showCcBccToggle: false
                )

                RecipientFieldRow(
                    kind: .bcc,
                    viewModel: viewModel,
                    focusedField: focusedField,
                    showCcBccToggle: false
                )
            }
        }
    }

    static func activeAutocompleteField(
        viewModel: ComposeViewModel,
        focusedField: ComposeFocusField?
    ) -> ComposeRecipientFieldKind? {
        if let focused = focusedField {
            switch focused {
            case .to: return .to
            case .cc: return .cc
            case .bcc: return .bcc
            default: break
            }
        }
        if let active = viewModel.activeRecipientField,
           !viewModel.inputText(for: active).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return active
        }
        for field in ComposeRecipientFieldKind.allCases {
            if !viewModel.inputText(for: field).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return field
            }
        }
        return nil
    }
}

// MARK: - Individual Recipient Row

private struct RecipientFieldRow: View {
    @Environment(AppEnvironment.self) private var environment
    let kind: ComposeRecipientFieldKind
    @Bindable var viewModel: ComposeViewModel
    var focusedField: FocusState<ComposeFocusField?>.Binding
    let showCcBccToggle: Bool

    @ScaledMetric(relativeTo: .subheadline) private var rowAnchorHeight: CGFloat = 28

    private var recipients: [EmailAddressValue] {
        viewModel.recipients(for: kind)
    }

    private var focusCase: ComposeFocusField {
        switch kind {
        case .to: .to
        case .cc: .cc
        case .bcc: .bcc
        }
    }

    private var textBinding: Binding<String> {
        Binding(
            get: { viewModel.inputText(for: kind) },
            set: { newValue in
                viewModel.activeRecipientField = kind
                viewModel.setInputText(newValue, for: kind)
            }
        )
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(alignment: .top, spacing: DesignMetrics.spacingSM) {
                Text("\(kind.label):")
                    .font(Typography.messageHeaderLabel)
                    .foregroundStyle(ThemePalette.textSecondary)
                    .frame(minWidth: 32, minHeight: rowAnchorHeight, alignment: .leading)

                RecipientFlowLayout(horizontalSpacing: 6, verticalSpacing: 6) {
                    ForEach(recipients, id: \.normalizedRecipientID) { recipient in
                        RecipientTokenChip(
                            address: recipient,
                            isValid: ComposeHelpers.isValidEmail(recipient.email),
                            minHeight: rowAnchorHeight,
                            onRemove: {
                                viewModel.removeRecipient(recipient, from: kind, environment: environment)
                            }
                        )
                    }

                    TextField(
                        recipients.isEmpty ? placeholderText : "",
                        text: textBinding
                    )
                    .font(.subheadline)
                    .foregroundStyle(ThemePalette.textPrimary)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled(true)
                    .keyboardType(.emailAddress)
                    .submitLabel(.done)
                    .focused(focusedField, equals: focusCase)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.vertical, 4)
                    .frame(minWidth: 84, minHeight: rowAnchorHeight, alignment: .leading)
                    .onChange(of: viewModel.inputText(for: kind)) {
                        viewModel.takeCompletedInput(for: kind, environment: environment)
                    }
                    .onSubmit {
                        viewModel.commitInput(for: kind, environment: environment)
                    }
                    .accessibilityIdentifier(kind.accessibilityIdentifier)
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                if showCcBccToggle {
                    Button {
                        withAnimation(.easeInOut(duration: 0.18)) {
                            viewModel.showCcBcc = true
                        }
                    } label: {
                        Text("Cc/Bcc")
                            .font(Typography.messageHeaderLabel)
                            .foregroundStyle(ThemePalette.accent)
                            .padding(.horizontal, DesignMetrics.spacingSM)
                            .padding(.vertical, DesignMetrics.spacingXS)
                            .background(
                                Capsule()
                                    .fill(ThemePalette.accentSubtle)
                            )
                    }
                    .buttonStyle(.plain)
                    .frame(minHeight: rowAnchorHeight)
                    .accessibilityIdentifier("compose.ccBccToggle")
                }
            }
            .padding(.horizontal, DesignMetrics.spacingLG)
            .padding(.vertical, DesignMetrics.spacingSM)
            .contentShape(Rectangle())
            .onTapGesture {
                viewModel.activeRecipientField = kind
                focusedField.wrappedValue = focusCase
            }

            Rectangle()
                .fill(ThemePalette.separator)
                .frame(height: DesignMetrics.hairlineWidth)
                .padding(.leading, DesignMetrics.spacingLG)
        }
    }

    private var placeholderText: String {
        switch kind {
        case .to: "Add recipients"
        case .cc: "Add Cc"
        case .bcc: "Add Bcc"
        }
    }
}

// MARK: - Recipient Token Chip

private struct RecipientTokenChip: View {
    let address: EmailAddressValue
    let isValid: Bool
    let minHeight: CGFloat
    let onRemove: () -> Void

    var body: some View {
        HStack(spacing: 4) {
            if !isValid {
                Image(systemName: "exclamationmark.circle.fill")
                    .font(.caption2)
                    .foregroundStyle(ThemePalette.destructive)
                    .accessibilityHidden(true)
            }

            Text(address.displayName)
                .font(.footnote.weight(.medium))
                .foregroundStyle(isValid ? ThemePalette.accent : ThemePalette.destructive)
                .lineLimit(1)
                .truncationMode(.middle)

            Button(action: onRemove) {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(isValid ? ThemePalette.accent.opacity(0.75) : ThemePalette.destructive)
                    .frame(width: 18, height: 18)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text("Remove \(address.displayName)"))
            .accessibilityIdentifier("compose.removeChip.\(address.email)")
        }
        .padding(.leading, 10)
        .padding(.trailing, 5)
        .padding(.vertical, 4)
        .frame(minHeight: minHeight)
        .background(
            Capsule()
                .fill(isValid ? ThemePalette.accentSubtle : ThemePalette.destructive.opacity(0.12))
        )
        .overlay(
            Capsule()
                .strokeBorder(
                    isValid ? ThemePalette.accent.opacity(0.25) : ThemePalette.destructive.opacity(0.55),
                    lineWidth: DesignMetrics.hairlineWidth
                )
        )
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("compose.recipientChip.\(address.email)")
    }
}

// MARK: - Autocomplete Dropdown

struct RecipientAutocompleteList: View {
    let suggestions: [ComposeContactSuggestion]
    let onSelect: (ComposeContactSuggestion) -> Void

    var body: some View {
        ScrollView {
            VStack(spacing: 0) {
                ForEach(Array(suggestions.enumerated()), id: \.element.id) { index, suggestion in
                    Button {
                        onSelect(suggestion)
                    } label: {
                        HStack(spacing: DesignMetrics.spacingMD) {
                            let avatarToken = ThemePalette.labelColor(for: suggestion.normalizedEmail)
                            Text(suggestion.initials)
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(avatarToken.foreground.color)
                                .frame(width: 32, height: 32)
                                .background(
                                    Circle()
                                        .fill(avatarToken.background.color)
                                )
                                .overlay(
                                    Circle()
                                        .strokeBorder(avatarToken.border.color, lineWidth: DesignMetrics.hairlineWidth)
                                )

                            VStack(alignment: .leading, spacing: 2) {
                                Text(suggestion.primaryTitle)
                                    .font(Typography.messageHeaderTitle)
                                    .foregroundStyle(ThemePalette.textPrimary)
                                    .lineLimit(1)

                                if suggestion.primaryTitle.lowercased() != suggestion.email.lowercased() {
                                    Text(suggestion.email)
                                        .font(Typography.messageHeaderValue)
                                        .foregroundStyle(ThemePalette.textSecondary)
                                        .lineLimit(1)
                                }
                            }

                            Spacer(minLength: DesignMetrics.spacingSM)

                            HStack(spacing: 4) {
                                Image(systemName: suggestion.source.systemImage)
                                    .font(.caption2)
                                Text(suggestion.source.badgeTitle)
                                    .font(Typography.labelPill)
                            }
                            .foregroundStyle(
                                suggestion.source == .contactCard
                                    ? ThemePalette.accent
                                    : ThemePalette.badgeText
                            )
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(
                                Capsule()
                                    .fill(
                                        suggestion.source == .contactCard
                                            ? ThemePalette.accentSubtle
                                            : ThemePalette.badgeBackground
                                    )
                            )
                        }
                        .padding(.horizontal, DesignMetrics.spacingLG)
                        .padding(.vertical, DesignMetrics.spacingSM)
                        .frame(minHeight: DesignMetrics.minimumTapTarget)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("compose.autocompleteRow.\(suggestion.normalizedEmail)")

                    if index < suggestions.count - 1 {
                        Rectangle()
                            .fill(ThemePalette.separator)
                            .frame(height: DesignMetrics.hairlineWidth)
                            .padding(.leading, 60)
                    }
                }
            }
        }
        .frame(maxHeight: min(CGFloat(suggestions.count) * 56, 224))
        .background(ThemePalette.backgroundElevated)
        .overlay(
            Rectangle()
                .fill(ThemePalette.borderSubtle)
                .frame(height: DesignMetrics.hairlineWidth),
            alignment: .bottom
        )
        .shadow(color: ThemePalette.shadow, radius: 10, x: 0, y: 5)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("compose.autocompleteList")
    }
}

// MARK: - Wrapping Flow Layout

struct RecipientFlowLayout: Layout {
    var horizontalSpacing: CGFloat = 6
    var verticalSpacing: CGFloat = 6
    var trailingFieldMinWidth: CGFloat = 84

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxWidth = proposal.width ?? .infinity
        var currentX: CGFloat = 0
        var currentY: CGFloat = 0
        var rowHeight: CGFloat = 0
        var maxRowWidth: CGFloat = 0

        for (index, subview) in subviews.enumerated() {
            let isLast = index == subviews.count - 1
            let rawSize = subview.sizeThatFits(ProposedViewSize(width: maxWidth, height: nil))
            let requiredWidth = isLast ? min(maxWidth, max(trailingFieldMinWidth, rawSize.width == maxWidth ? trailingFieldMinWidth : rawSize.width)) : min(rawSize.width, maxWidth)

            if currentX > 0 && currentX + requiredWidth > maxWidth {
                maxRowWidth = max(maxRowWidth, currentX - horizontalSpacing)
                currentX = 0
                currentY += rowHeight + verticalSpacing
                rowHeight = 0
            }
            currentX += requiredWidth + horizontalSpacing
            rowHeight = max(rowHeight, rawSize.height)
        }
        maxRowWidth = max(maxRowWidth, max(0, currentX - horizontalSpacing))
        return CGSize(
            width: maxWidth.isFinite ? maxWidth : maxRowWidth,
            height: currentY + rowHeight
        )
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        struct PlacedItem {
            let subview: LayoutSubview
            let x: CGFloat
            let width: CGFloat
            let height: CGFloat
        }

        var rows: [(y: CGFloat, height: CGFloat, items: [PlacedItem])] = []
        var currentX = bounds.minX
        var currentY = bounds.minY
        var rowHeight: CGFloat = 0
        var rowItems: [PlacedItem] = []

        for (index, subview) in subviews.enumerated() {
            let isLast = index == subviews.count - 1
            let rawSize = subview.sizeThatFits(ProposedViewSize(width: bounds.width, height: nil))
            let requiredWidth = isLast ? min(bounds.width, max(trailingFieldMinWidth, rawSize.width == bounds.width ? trailingFieldMinWidth : rawSize.width)) : min(rawSize.width, bounds.width)

            if currentX > bounds.minX && currentX + requiredWidth > bounds.maxX {
                rows.append((y: currentY, height: rowHeight, items: rowItems))
                rowItems = []
                currentX = bounds.minX
                currentY += rowHeight + verticalSpacing
                rowHeight = 0
            }

            let targetWidth: CGFloat = isLast ? max(requiredWidth, bounds.maxX - currentX) : requiredWidth
            let fitted = subview.sizeThatFits(ProposedViewSize(width: targetWidth, height: nil))
            rowItems.append(PlacedItem(subview: subview, x: currentX, width: targetWidth, height: fitted.height))
            currentX += targetWidth + horizontalSpacing
            rowHeight = max(rowHeight, fitted.height)
        }
        if !rowItems.isEmpty {
            rows.append((y: currentY, height: rowHeight, items: rowItems))
        }

        for row in rows {
            for item in row.items {
                let centeredY = row.y + (row.height - item.height) / 2
                item.subview.place(
                    at: CGPoint(x: item.x, y: centeredY),
                    proposal: ProposedViewSize(width: item.width, height: item.height)
                )
            }
        }
    }
}

private extension EmailAddressValue {
    var normalizedRecipientID: String {
        email.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }
}
