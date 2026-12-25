import Storage
import SwiftUI
import Testing
import UIKit
@testable import Fastermail

@MainActor
@Suite("Typing recipients")
struct RecipientFieldTests {
    private struct Host: View {
        let viewModel: ComposeViewModel
        @FocusState private var focused: ComposeFocusField?
        var body: some View { RecipientSectionView(viewModel: viewModel, focusedField: $focused) }
    }

    private func textField(in view: UIView) -> UITextField? {
        (view as? UITextField) ?? view.subviews.lazy.compactMap { textField(in: $0) }.first
    }

    @Test("What became a chip leaves the field, typed or pasted", arguments: [
        ["a@example.test,"], ["a@example.test", ","], ["a", "@example.test;"], ["a@example.test "],
        ["a@example.test, b@example.test,"],
    ])
    func completed(_ pieces: [String]) async throws {
        let environment = AppEnvironment(
            database: try .openInMemory(), keychain: InMemoryKeychain(),
            attachmentCache: try AttachmentDiskCache(
                rootDirectory: FileManager.default.temporaryDirectory.appendingPathComponent("field-\(UUID().uuidString)")
            ),
            settings: AppSettings(defaults: UserDefaults(suiteName: "field-\(UUID().uuidString)")!),
            router: AppRouter()
        )
        let viewModel = ComposeViewModel(context: .new())
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIHostingController(rootView: Host(viewModel: viewModel).environment(environment))
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        try await waitUntil { textField(in: window) != nil }
        try #require(textField(in: window)).becomeFirstResponder()

        for piece in pieces {
            try #require(textField(in: window)).insertText(piece)
            try await Task.sleep(for: .milliseconds(50))
        }
        let expected = pieces.joined().contains("b@") ? ["a@example.test", "b@example.test"] : ["a@example.test"]
        try await waitUntil("chips") { viewModel.toRecipients.map(\.email) == expected }
        try await waitUntil("empty field") { textField(in: window)?.text == "" }
        #expect(viewModel.toInputText.isEmpty)

        // What isn't complete stays.
        try #require(textField(in: window)).insertText("c@ex")
        try await waitUntil { viewModel.toInputText == "c@ex" }
        #expect(textField(in: window)?.text == "c@ex")
    }
}
