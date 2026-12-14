import DesignSystem
import SwiftUI

/// Attachment viewer sheet entry point (stub for Wave 4 Attachments worker).
public struct AttachmentViewerSheet: View {
    @Environment(\.dismiss) private var dismiss

    public let attachment: AttachmentPresentation

    public init(attachment: AttachmentPresentation) {
        self.attachment = attachment
    }

    public var body: some View {
        NavigationStack {
            EmptyMailboxView(
                systemImage: attachment.isEmbeddedEmail ? "envelope.badge" : "doc",
                title: attachment.filename,
                message: "\(attachment.mimeType) • \(ByteCountFormatter.string(fromByteCount: attachment.size, countStyle: .file))",
                accessibilityIdentifier: "attachmentViewer.placeholder"
            )
            .navigationTitle(attachment.filename)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Done") { dismiss() }
                        .accessibilityIdentifier("attachmentViewer.doneButton")
                }
            }
        }
        .accessibilityIdentifier("attachmentViewer.root")
    }
}
