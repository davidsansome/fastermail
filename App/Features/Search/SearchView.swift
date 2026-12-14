import DesignSystem
import SwiftUI

/// Hybrid local+remote search sheet entry point (stub for Wave 4 Search worker).
public struct SearchView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var query: String = ""

    public init() {}

    public var body: some View {
        NavigationStack {
            EmptyMailboxView.noSearchResults(query: query) {
                query = ""
            }
            .searchable(text: $query, prompt: "Search mail")
            .navigationTitle("Search")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Done") { dismiss() }
                        .accessibilityIdentifier("search.doneButton")
                }
            }
        }
        .accessibilityIdentifier("search.root")
    }
}
