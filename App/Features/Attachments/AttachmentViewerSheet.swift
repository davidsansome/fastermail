import DesignSystem
import SwiftUI

/// Unified attachment viewer sheet entry point.
///
/// Handles on-demand caching via `SyncEngine.downloadAttachment(...)`, open-file LRU pinning via
/// `AttachmentDiskCache.pin/unpin`, security routing (never sending HTML/SVG to QuickLook),
/// and format-specific native viewers for PDF, Office (QuickLook), `.eml` popups, images,
/// sandboxed HTML, and blocked SVG notices.
public struct AttachmentViewerSheet: View {
    @Environment(AppEnvironment.self) private var environment
    @Environment(\.dismiss) private var dismiss

    public let attachment: AttachmentPresentation

    @State private var loader = AttachmentLoader()

    public init(attachment: AttachmentPresentation) {
        self.attachment = attachment
    }

    private var sanitizedFilename: String {
        AttachmentChipView.sanitizedFilename(attachment.filename)
    }

    public var body: some View {
        Group {
            switch loader.state {
            case .idle:
                loadingScaffold(statusMessage: "Preparing \(sanitizedFilename)…")

            case .loading(let statusMessage):
                loadingScaffold(statusMessage: statusMessage)

            case .failed(let message, let isOffline):
                errorScaffold(message: message, isOffline: isOffline)

            case .ready(let resolved):
                resolvedViewer(for: resolved)
            }
        }
        .task(id: attachment.id) {
            await loader.load(attachment: attachment, environment: environment)
        }
        .onDisappear {
            loader.releasePin()
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("attachmentViewer.root")
    }

    // MARK: - Format Routing

    @ViewBuilder
    private func resolvedViewer(for resolved: ResolvedAttachment) -> some View {
        switch resolved.kind {
        case .pdf:
            if let fileURL = resolved.localURL {
                PDFAttachmentView(fileURL: fileURL, filename: sanitizedFilename)
            } else {
                missingFileScaffold
            }

        case .office, .genericQuickLook:
            if let fileURL = resolved.localURL {
                QuickLookAttachmentView(
                    fileURL: fileURL,
                    filename: sanitizedFilename,
                    mimeType: attachment.mimeType,
                    fileSize: attachment.size
                )
            } else {
                missingFileScaffold
            }

        case .eml:
            if let parsedEmail = resolved.parsedEmail {
                EMLPopupView(
                    parsedEmail: parsedEmail,
                    filename: sanitizedFilename,
                    fileURL: resolved.localURL
                )
            } else {
                errorScaffold(
                    message: "Unable to decode attached email “\(sanitizedFilename)”.",
                    isOffline: false
                )
            }

        case .image:
            if let fileURL = resolved.localURL {
                ImageAttachmentView(
                    fileURL: fileURL,
                    filename: sanitizedFilename,
                    fileSize: attachment.size
                )
            } else {
                missingFileScaffold
            }

        case .html:
            if let fileURL = resolved.localURL {
                HTMLAttachmentView(fileURL: fileURL, filename: sanitizedFilename)
            } else {
                missingFileScaffold
            }

        case .blockedSVG:
            BlockedSVGAttachmentView(
                filename: sanitizedFilename,
                mimeType: attachment.mimeType,
                fileSize: attachment.size,
                fileURL: resolved.localURL
            )

        case .unsupportedShareOnly:
            if let fileURL = resolved.localURL {
                UnsupportedAttachmentShareView(
                    fileURL: fileURL,
                    filename: sanitizedFilename,
                    mimeType: attachment.mimeType,
                    fileSize: attachment.size
                )
            } else {
                missingFileScaffold
            }
        }
    }

    // MARK: - Loading & Error Scaffolds

    private func loadingScaffold(statusMessage: String) -> some View {
        let kind = AttachmentFileKind(filename: sanitizedFilename, mimeType: attachment.mimeType)
        return NavigationStack {
            VStack(spacing: DesignMetrics.spacingLG) {
                ZStack {
                    Circle()
                        .fill(kind.accentToken.color.opacity(0.14))
                        .frame(width: 72, height: 72)

                    Image(systemName: kind.systemImage)
                        .font(.title.weight(.medium))
                        .foregroundStyle(kind.accentToken.color)
                }
                .accessibilityHidden(true)

                VStack(spacing: DesignMetrics.spacingXS) {
                    Text(sanitizedFilename)
                        .font(Typography.emptyStateTitle)
                        .foregroundStyle(ThemePalette.textPrimary)
                        .multilineTextAlignment(.center)
                        .lineLimit(2)

                    if attachment.size > 0 {
                        Text(AttachmentChipView.formatByteCount(attachment.size))
                            .font(Typography.attachmentMeta)
                            .foregroundStyle(ThemePalette.textTertiary)
                    }
                }

                VStack(spacing: DesignMetrics.spacingSM) {
                    ProgressView()
                        .controlSize(.regular)
                        .tint(ThemePalette.accent)

                    Text(statusMessage)
                        .font(Typography.emptyStateBody)
                        .foregroundStyle(ThemePalette.textSecondary)
                        .multilineTextAlignment(.center)
                }
                .padding(.top, DesignMetrics.spacingXS)
            }
            .padding(DesignMetrics.spacingXL)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(ThemePalette.backgroundPrimary)
            .navigationTitle(sanitizedFilename)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Done") {
                        dismiss()
                    }
                    .accessibilityIdentifier("attachmentViewer.doneButton")
                }
            }
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("attachmentViewer.loading")
        }
    }

    private func errorScaffold(message: String, isOffline: Bool) -> some View {
        NavigationStack {
            EmptyMailboxView(
                systemImage: isOffline ? "wifi.slash" : "exclamationmark.triangle",
                title: isOffline ? "Unavailable Offline" : "Couldn’t Open Attachment",
                message: message,
                actionTitle: "Try Again",
                accessibilityIdentifier: "attachmentViewer.error",
                onAction: {
                    Task {
                        await loader.load(attachment: attachment, environment: environment)
                    }
                }
            )
            .navigationTitle(sanitizedFilename)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Done") {
                        dismiss()
                    }
                    .accessibilityIdentifier("attachmentViewer.doneButton")
                }
            }
        }
    }

    private var missingFileScaffold: some View {
        errorScaffold(
            message: "The local file for “\(sanitizedFilename)” is no longer available.",
            isOffline: environment.isOffline
        )
    }
}
