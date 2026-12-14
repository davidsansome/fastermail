import DesignSystem
import GRDB
import Storage
import SwiftUI

/// Thread detail feature entry point (stub for Wave 4 Thread Detail worker).
public struct ThreadDetailView: View {
    @Environment(AppEnvironment.self) private var environment
    @Environment(AppRouter.self) private var router

    public let threadId: String?

    @State private var emails: [EmailRecord] = []

    public init(threadId: String?) {
        self.threadId = threadId
    }

    public var body: some View {
        Group {
            if let threadId {
                if emails.isEmpty {
                    EmptyMailboxView(
                        systemImage: "envelope.open",
                        title: "Loading conversation",
                        message: "Thread \(threadId)",
                        accessibilityIdentifier: "threadDetail.loading"
                    )
                } else {
                    ScrollView {
                        VStack(alignment: .leading, spacing: DesignMetrics.spacingLG) {
                            Text(emails.first?.subject.isEmpty == false ? (emails.first?.subject ?? "") : "(No Subject)")
                                .font(Typography.messageSubject)
                                .foregroundStyle(ThemePalette.textPrimary)

                            ForEach(emails, id: \.id) { email in
                                VStack(alignment: .leading, spacing: DesignMetrics.spacingSM) {
                                    HStack {
                                        Text(email.parsedFrom.first?.displayName ?? "Unknown")
                                            .font(Typography.messageHeaderTitle)
                                            .foregroundStyle(ThemePalette.textPrimary)
                                        Spacer()
                                        Text(Date(timeIntervalSince1970: email.receivedAt), style: .date)
                                            .font(Typography.timestamp)
                                            .foregroundStyle(ThemePalette.textTertiary)
                                    }

                                    Text(email.textBody ?? email.preview)
                                        .font(.body)
                                        .foregroundStyle(ThemePalette.textSecondary)
                                }
                                .padding(DesignMetrics.spacingLG)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(
                                    RoundedRectangle(cornerRadius: DesignMetrics.radiusMD, style: .continuous)
                                        .fill(ThemePalette.backgroundElevated)
                                )
                                .overlay(
                                    RoundedRectangle(cornerRadius: DesignMetrics.radiusMD, style: .continuous)
                                        .strokeBorder(ThemePalette.borderSubtle, lineWidth: DesignMetrics.hairlineWidth)
                                )
                            }
                        }
                        .padding(DesignMetrics.spacingLG)
                    }
                    .background(ThemePalette.backgroundPrimary)
                }
            } else {
                EmptyMailboxView(
                    systemImage: "envelope",
                    title: "No Conversation Selected",
                    message: "Select a conversation from the list to read it.",
                    accessibilityIdentifier: "threadDetail.empty"
                )
            }
        }
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if let latest = emails.last {
                ToolbarItemGroup(placement: .topBarTrailing) {
                    Button {
                        router.presentCompose(.reply(emailId: latest.id, threadId: latest.threadId))
                    } label: {
                        Image(systemName: "arrowshape.turn.up.left")
                    }
                    .accessibilityLabel("Reply")
                    .accessibilityIdentifier("threadDetail.replyButton")
                }
            }
        }
        .task(id: threadId) {
            loadEmails()
        }
        .accessibilityIdentifier("threadDetail.root")
    }

    private func loadEmails() {
        guard let accountId = environment.accountId, let threadId else {
            emails = []
            return
        }
        emails = (try? environment.database.reader.read { db in
            try EmailRecord.fetchAll(
                db,
                sql: "SELECT * FROM emails WHERE accountId = ? AND threadId = ? ORDER BY receivedAt ASC",
                arguments: [accountId, threadId]
            )
        }) ?? []
    }
}
