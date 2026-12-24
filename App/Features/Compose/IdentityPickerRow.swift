import DesignSystem
import Storage
import SwiftUI

/// Interactive "From" row allowing the user to switch between any exact JMAP `Identity`
/// or wildcard `*@domain` alias identity (with inline local-part customization).
struct IdentityPickerRow: View {
    @Environment(AppEnvironment.self) private var environment
    @Bindable var viewModel: ComposeViewModel
    var focusedField: FocusState<ComposeFocusField?>.Binding

    @State private var isPickerPresented: Bool = false

    var body: some View {
        VStack(spacing: 0) {
            Button {
                isPickerPresented = true
            } label: {
                HStack(spacing: DesignMetrics.spacingSM) {
                    Text("From:")
                        .font(Typography.messageHeaderLabel)
                        .foregroundStyle(ThemePalette.textSecondary)
                        .frame(minWidth: 32, alignment: .leading)

                    if let identity = viewModel.selectedIdentity {
                        VStack(alignment: .leading, spacing: 1) {
                            HStack(spacing: 6) {
                                if !identity.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                                    Text(identity.name)
                                        .font(Typography.messageHeaderTitle)
                                        .foregroundStyle(ThemePalette.textPrimary)
                                        .lineLimit(1)
                                }

                                if ComposeHelpers.isWildcard(identity) {
                                    Text("Alias")
                                        .font(Typography.labelPill)
                                        .foregroundStyle(ThemePalette.accent)
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 2)
                                        .background(
                                            Capsule()
                                                .fill(ThemePalette.accentSubtle)
                                        )
                                }
                            }

                            Text(viewModel.effectiveFromEmail)
                                .font(Typography.messageHeaderValue)
                                .foregroundStyle(ThemePalette.textSecondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                    } else if let address = viewModel.unavailableSender {
                        VStack(alignment: .leading, spacing: 1) {
                            Text(address)
                                .font(Typography.messageHeaderValue)
                                .foregroundStyle(ThemePalette.textSecondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            if viewModel.isSenderGone {
                                Text("You can no longer send from this address. Choose another.")
                                    .font(Typography.messageHeaderValue)
                                    .foregroundStyle(ThemePalette.destructive)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                        .accessibilityElement(children: .combine)
                    } else {
                        Text(environment.accountEmail ?? "Select sender")
                            .font(.subheadline)
                            .foregroundStyle(ThemePalette.textSecondary)
                    }

                    Spacer(minLength: DesignMetrics.spacingSM)

                    if viewModel.identities.count > 1 || viewModel.unavailableSender != nil {
                        Image(systemName: "chevron.up.chevron.down")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(ThemePalette.textTertiary)
                            .accessibilityHidden(true)
                    }
                }
                .padding(.horizontal, DesignMetrics.spacingLG)
                .padding(.vertical, DesignMetrics.spacingSM)
                .frame(minHeight: DesignMetrics.minimumTapTarget)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(viewModel.identities.isEmpty)
            .accessibilityIdentifier("compose.identityPicker")

            // Inline custom local-part editor when a wildcard `*@domain` identity is active
            if viewModel.isSelectedIdentityWildcard, let domain = viewModel.selectedWildcardDomain {
                let isValid = ComposeHelpers.isValidWildcardLocalPart(viewModel.wildcardLocalPart)
                HStack(spacing: DesignMetrics.spacingXS) {
                    Text("Alias:")
                        .font(Typography.messageHeaderLabel)
                        .foregroundStyle(ThemePalette.textSecondary)
                        .frame(minWidth: 32, alignment: .leading)

                    HStack(spacing: 2) {
                        TextField("alias", text: Binding(
                            get: { viewModel.wildcardLocalPart },
                            set: { newValue in
                                viewModel.wildcardLocalPart = newValue
                                viewModel.validationError = nil
                                viewModel.scheduleAutoSave(environment: environment)
                            }
                        ))
                        .font(.subheadline.monospaced())
                        .foregroundStyle(ThemePalette.textPrimary)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled(true)
                        .keyboardType(.emailAddress)
                        .focused(focusedField, equals: .wildcardAlias)
                        .accessibilityIdentifier("compose.wildcardLocalPartField")

                        Text("@\(domain)")
                            .font(.subheadline.monospaced())
                            .foregroundStyle(ThemePalette.textSecondary)
                            .lineLimit(1)
                    }
                    .padding(.horizontal, DesignMetrics.spacingSM)
                    .padding(.vertical, 6)
                    .background(
                        RoundedRectangle(cornerRadius: DesignMetrics.radiusSM, style: .continuous)
                            .fill(ThemePalette.backgroundSecondary)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: DesignMetrics.radiusSM, style: .continuous)
                            .strokeBorder(
                                isValid || viewModel.wildcardLocalPart.isEmpty
                                    ? ThemePalette.borderSubtle
                                    : ThemePalette.destructive,
                                lineWidth: DesignMetrics.hairlineWidth
                            )
                    )
                }
                .padding(.horizontal, DesignMetrics.spacingLG)
                .padding(.bottom, DesignMetrics.spacingSM)
                .transition(.opacity.combined(with: .move(edge: .top)))
            }

            Rectangle()
                .fill(ThemePalette.separator)
                .frame(height: DesignMetrics.hairlineWidth)
                .padding(.leading, DesignMetrics.spacingLG)
        }
        .sheet(isPresented: $isPickerPresented) {
            IdentitySelectionSheet(
                identities: viewModel.identities,
                selectedIdentityId: viewModel.selectedIdentity?.id,
                onSelect: { identity in
                    viewModel.selectIdentity(identity, environment: environment)
                    isPickerPresented = false
                }
            )
            .presentationDetents([.medium])
            .presentationDragIndicator(.visible)
        }
    }
}

// MARK: - Identity Selection Sheet

private struct IdentitySelectionSheet: View {
    @Environment(\.dismiss) private var dismiss

    let identities: [IdentityRecord]
    let selectedIdentityId: String?
    let onSelect: (IdentityRecord) -> Void

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: DesignMetrics.spacingSM) {
                    ForEach(identities, id: \.id) { identity in
                        let isSelected = identity.id == selectedIdentityId
                        let isWildcard = ComposeHelpers.isWildcard(identity)
                        let hasSig = !identity.textSignature.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty

                        Button {
                            onSelect(identity)
                        } label: {
                            HStack(spacing: DesignMetrics.spacingMD) {
                                Image(systemName: isWildcard ? "asterisk.circle.fill" : "person.crop.circle.fill")
                                    .font(.title3)
                                    .foregroundStyle(isSelected ? ThemePalette.accent : ThemePalette.textTertiary)
                                    .frame(width: 28)

                                VStack(alignment: .leading, spacing: 3) {
                                    HStack(spacing: 6) {
                                        Text(identity.name.isEmpty ? identity.email : identity.name)
                                            .font(Typography.messageHeaderTitle)
                                            .foregroundStyle(ThemePalette.textPrimary)
                                            .lineLimit(1)

                                        if isWildcard {
                                            Text("Wildcard")
                                                .font(Typography.labelPill)
                                                .foregroundStyle(ThemePalette.accent)
                                                .padding(.horizontal, 6)
                                                .padding(.vertical, 2)
                                                .background(
                                                    Capsule()
                                                        .fill(ThemePalette.accentSubtle)
                                                )
                                        }
                                    }

                                    Text(identity.email)
                                        .font(Typography.messageHeaderValue)
                                        .foregroundStyle(ThemePalette.textSecondary)
                                        .lineLimit(1)

                                    if hasSig {
                                        Text("Includes signature")
                                            .font(Typography.attachmentMeta)
                                            .foregroundStyle(ThemePalette.textTertiary)
                                    }
                                }

                                Spacer()

                                if isSelected {
                                    Image(systemName: "checkmark.circle.fill")
                                        .font(.body)
                                        .foregroundStyle(ThemePalette.accent)
                                }
                            }
                            .padding(DesignMetrics.spacingMD)
                            .background(
                                RoundedRectangle(cornerRadius: DesignMetrics.radiusMD, style: .continuous)
                                    .fill(isSelected ? ThemePalette.selectedRowBackground : ThemePalette.backgroundSecondary)
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: DesignMetrics.radiusMD, style: .continuous)
                                    .strokeBorder(
                                        isSelected ? ThemePalette.accent.opacity(0.45) : ThemePalette.borderSubtle,
                                        lineWidth: DesignMetrics.hairlineWidth
                                    )
                            )
                            .contentShape(RoundedRectangle(cornerRadius: DesignMetrics.radiusMD, style: .continuous))
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("compose.identityOption.\(identity.id)")
                    }
                }
                .padding(DesignMetrics.spacingLG)
            }
            .background(ThemePalette.backgroundPrimary)
            .navigationTitle("Send From")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                        .foregroundStyle(ThemePalette.accent)
                        .accessibilityIdentifier("compose.identityPicker.done")
                }
            }
        }
        .accessibilityIdentifier("compose.identityPickerSheet")
    }
}
