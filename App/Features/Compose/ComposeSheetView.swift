import DesignSystem
import SwiftUI

/// Compose sheet entry point (stub for Wave 4 Compose worker).
public struct ComposeSheetView: View {
    @Environment(\.dismiss) private var dismiss

    public let context: ComposeContext

    public init(context: ComposeContext) {
        self.context = context
    }

    public var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: DesignMetrics.spacingMD) {
                if !context.to.isEmpty {
                    Text("To: \(context.to.joined(separator: ", "))")
                        .font(Typography.messageHeaderTitle)
                        .foregroundStyle(ThemePalette.textPrimary)
                }
                if !context.subject.isEmpty {
                    Text("Subject: \(context.subject)")
                        .font(Typography.subjectUnread)
                        .foregroundStyle(ThemePalette.textSecondary)
                }
                Spacer()
            }
            .padding(DesignMetrics.spacingLG)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(ThemePalette.backgroundPrimary)
            .navigationTitle("New Message")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Cancel") { dismiss() }
                        .accessibilityIdentifier("compose.cancelButton")
                }
            }
        }
        .accessibilityIdentifier("compose.root")
    }
}
