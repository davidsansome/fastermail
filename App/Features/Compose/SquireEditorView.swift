import DesignSystem
import Observation
import PhotosUI
import SwiftUI
import UIKit
import WebKit

// MARK: - Formatting State & Commands

struct SquireFormatState: Equatable, Sendable {
    var bold: Bool = false
    var italic: Bool = false
    var underline: Bool = false
    var strikethrough: Bool = false
    var ul: Bool = false
    var ol: Bool = false
    var quote: Bool = false
    var link: Bool = false
    var canUndo: Bool = false
    var canRedo: Bool = false
}

enum RichTextFormatAction: String, CaseIterable, Sendable {
    case undo
    case redo
    case bold
    case italic
    case underline
    case strikethrough
    case link
    case bulletList
    case numberedList
    case blockquote
    case clearFormatting

    var jsCommand: String {
        switch self {
        case .undo: return "undo"
        case .redo: return "redo"
        case .bold: return "bold"
        case .italic: return "italic"
        case .underline: return "underline"
        case .strikethrough: return "strikethrough"
        case .link: return "link"
        case .bulletList: return "ul"
        case .numberedList: return "ol"
        case .blockquote: return "quote"
        case .clearFormatting: return "clearFormatting"
        }
    }
}

struct SquireSnapshot: Sendable, Equatable {
    let html: String
    let plainText: String
    let isEmpty: Bool
}

// MARK: - Editor Bridge Controller

@Observable
@MainActor
final class SquireEditorController {
    var formatState = SquireFormatState()
    private(set) var isReady: Bool = false
    private(set) var lastKnownHTML: String = ""

    fileprivate weak var webView: WKWebView?
    private var pendingHTML: (html: String, moveCursorToStart: Bool)?
    private var pendingTheme: ThemeColorScheme?
    private var pendingFocus: Bool = false
    private var hasText = false

    /// The page can't be seen or touched until it has its text. What is typed into it before that would
    /// be reported as the whole body, and the text would then replace it.
    func attach(_ webView: WKWebView) {
        self.webView = webView
        self.isReady = false
        webView.alpha = 0
    }

    func detach() {
        self.webView = nil
        self.isReady = false
    }

    func markNotReady() {
        isReady = false
        webView?.alpha = 0
    }

    func recordKnownHTML(_ html: String) {
        lastKnownHTML = html
    }

    func markReady() {
        isReady = true
        if let theme = pendingTheme {
            pendingTheme = nil
            applyTheme(theme)
        }
        if let queued = pendingHTML {
            pendingHTML = nil
            setHTML(queued.html, moveCursorToStart: queued.moveCursorToStart)
        } else if hasText {
            setHTML(lastKnownHTML, moveCursorToStart: false)
        }
        if pendingFocus {
            pendingFocus = false
            focus()
        }
    }

    func applyTheme(_ scheme: ThemeColorScheme) {
        guard isReady, let webView else {
            pendingTheme = scheme
            return
        }
        let payload: [String: String] = [
            "bg": ThemePalette.Tokens.backgroundPrimary.resolved(for: scheme).hexString,
            "text": ThemePalette.Tokens.textPrimary.resolved(for: scheme).hexString,
            "placeholder": ThemePalette.Tokens.textTertiary.resolved(for: scheme).hexString,
            "accent": ThemePalette.Tokens.accent.resolved(for: scheme).hexString,
            "quoteBorder": ThemePalette.Tokens.borderSubtle.resolved(for: scheme).hexString,
            "quoteText": ThemePalette.Tokens.textSecondary.resolved(for: scheme).hexString,
        ]
        guard let json = Self.jsonLiteral(payload) else { return }
        webView.evaluateJavaScript("window.FastermailEditor && window.FastermailEditor.setTheme(\(json));")
    }

    func setHTML(_ html: String, moveCursorToStart: Bool = true) {
        lastKnownHTML = html
        hasText = true
        guard isReady, let webView else {
            pendingHTML = (html, moveCursorToStart)
            return
        }
        guard let htmlLiteral = Self.jsonLiteral(html) else { return }
        let moveFlag = moveCursorToStart ? "true" : "false"
        webView.evaluateJavaScript(
            "window.FastermailEditor && window.FastermailEditor.setHTML(\(htmlLiteral), \(moveFlag));"
        ) { [weak self] _, _ in
            guard let self, self.isReady else { return }
            self.webView?.alpha = 1
        }
    }

    func replaceSignature(_ sigHTML: String) {
        guard isReady, let webView else { return }
        guard let sigLiteral = Self.jsonLiteral(sigHTML) else { return }
        webView.evaluateJavaScript(
            "window.FastermailEditor && window.FastermailEditor.replaceSignature(\(sigLiteral));"
        )
    }

    func exec(_ action: RichTextFormatAction, arg: String? = nil) {
        guard isReady, let webView else { return }
        guard let cmdLiteral = Self.jsonLiteral(action.jsCommand) else { return }
        if let arg, let argLiteral = Self.jsonLiteral(arg) {
            webView.evaluateJavaScript(
                "window.FastermailEditor && window.FastermailEditor.exec(\(cmdLiteral), \(argLiteral));"
            )
        } else {
            webView.evaluateJavaScript(
                "window.FastermailEditor && window.FastermailEditor.exec(\(cmdLiteral));"
            )
        }
    }

    func focus() {
        guard isReady, let webView else {
            pendingFocus = true
            return
        }
        webView.evaluateJavaScript("window.FastermailEditor && window.FastermailEditor.exec('focus');")
    }

    func blur() {
        guard isReady, let webView else { return }
        webView.evaluateJavaScript("window.FastermailEditor && window.FastermailEditor.exec('blur');")
    }

    func captureSnapshot() async -> SquireSnapshot? {
        guard isReady, let webView else { return nil }
        do {
            let result = try await webView.evaluateJavaScript(
                "window.FastermailEditor ? window.FastermailEditor.getSnapshot() : null"
            )
            guard let dict = result as? [String: Any],
                  let html = dict["html"] as? String,
                  let plainText = dict["plainText"] as? String
            else {
                return nil
            }
            let isEmpty = (dict["isEmpty"] as? Bool) ?? plainText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            return SquireSnapshot(html: html, plainText: plainText, isEmpty: isEmpty)
        } catch {
            return nil
        }
    }

    private static func jsonLiteral<T: Encodable>(_ value: T) -> String? {
        guard let data = try? JSONEncoder().encode(value) else { return nil }
        return String(data: data, encoding: .utf8)
    }
}

// MARK: - SwiftUI Squire Editor View

struct SquireEditorView: View {
    @Environment(AppEnvironment.self) private var environment
    @Environment(\.colorScheme) private var colorScheme

    @Bindable var viewModel: ComposeViewModel
    let onEditorFocus: () -> Void

    private var themeScheme: ThemeColorScheme {
        colorScheme == .dark ? .dark : .light
    }

    var body: some View {
        SquireWebView(
            controller: viewModel.editorController,
            colorScheme: themeScheme,
            onContentChange: { snapshot in
                viewModel.handleEditorContentChange(snapshot, environment: environment)
            },
            onFocus: onEditorFocus
        )
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(ThemePalette.backgroundPrimary)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("compose.bodyEditor")
    }
}

// MARK: - WKWebView Wrapper

private struct SquireWebView: UIViewRepresentable {
    let controller: SquireEditorController
    let colorScheme: ThemeColorScheme
    let onContentChange: (SquireSnapshot) -> Void
    let onFocus: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    func makeUIView(context: Context) -> WKWebView {
        let contentController = WKUserContentController()
        contentController.add(WeakScriptMessageHandler(delegate: context.coordinator), name: "squire")

        let config = WKWebViewConfiguration()
        config.userContentController = contentController
        config.defaultWebpagePreferences.allowsContentJavaScript = true

        let webView = WKWebView(frame: .zero, configuration: config)
        webView.navigationDelegate = context.coordinator
        webView.isOpaque = false
        webView.backgroundColor = ThemePalette.UIKit.backgroundPrimary
        webView.scrollView.backgroundColor = ThemePalette.UIKit.backgroundPrimary
        webView.scrollView.keyboardDismissMode = .interactive
        webView.scrollView.alwaysBounceVertical = true
        webView.scrollView.contentInsetAdjustmentBehavior = .never
        webView.accessibilityIdentifier = "compose.bodyEditor"
        webView.accessibilityLabel = "Message body"

        controller.attach(webView)
        controller.applyTheme(colorScheme)

        if let editorURL = Self.resolveEditorHTMLURL() {
            context.coordinator.allowedEditorURL = editorURL.standardizedFileURL
            webView.loadFileURL(editorURL, allowingReadAccessTo: editorURL.deletingLastPathComponent())
        }

        return webView
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {
        context.coordinator.parent = self
        uiView.backgroundColor = ThemePalette.UIKit.backgroundPrimary
        uiView.scrollView.backgroundColor = ThemePalette.UIKit.backgroundPrimary
        if context.coordinator.lastThemeScheme != colorScheme {
            context.coordinator.lastThemeScheme = colorScheme
            controller.applyTheme(colorScheme)
        }
    }

    static func dismantleUIView(_ uiView: WKWebView, coordinator: Coordinator) {
        uiView.configuration.userContentController.removeScriptMessageHandler(forName: "squire")
        coordinator.parent.controller.detach()
    }

    private static func resolveEditorHTMLURL() -> URL? {
        if let url = Bundle.main.url(forResource: "editor", withExtension: "html", subdirectory: "Squire") {
            return url
        }
        return Bundle.main.url(forResource: "editor", withExtension: "html")
    }

    @MainActor
    final class Coordinator: NSObject, WKScriptMessageHandler, WKNavigationDelegate {
        var parent: SquireWebView
        var lastThemeScheme: ThemeColorScheme
        var allowedEditorURL: URL?

        init(_ parent: SquireWebView) {
            self.parent = parent
            self.lastThemeScheme = parent.colorScheme
        }

        func userContentController(
            _ userContentController: WKUserContentController,
            didReceive message: WKScriptMessage
        ) {
            guard message.name == "squire",
                  let body = message.body as? [String: Any],
                  let type = body["type"] as? String
            else {
                return
            }

            switch type {
            case "ready":
                parent.controller.markReady()

            case "change":
                let html = body["html"] as? String ?? ""
                let plainText = body["plainText"] as? String ?? ""
                let isEmpty = body["isEmpty"] as? Bool ?? plainText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                parent.controller.recordKnownHTML(html)
                parent.onContentChange(SquireSnapshot(html: html, plainText: plainText, isEmpty: isEmpty))

            case "formatState":
                let updated = SquireFormatState(
                    bold: body["bold"] as? Bool ?? false,
                    italic: body["italic"] as? Bool ?? false,
                    underline: body["underline"] as? Bool ?? false,
                    strikethrough: body["strikethrough"] as? Bool ?? false,
                    ul: body["ul"] as? Bool ?? false,
                    ol: body["ol"] as? Bool ?? false,
                    quote: body["quote"] as? Bool ?? false,
                    link: body["link"] as? Bool ?? false,
                    canUndo: body["canUndo"] as? Bool ?? false,
                    canRedo: body["canRedo"] as? Bool ?? false
                )
                if parent.controller.formatState != updated {
                    parent.controller.formatState = updated
                }

            case "focus":
                parent.onFocus()

            default:
                break
            }
        }

        func webView(
            _ webView: WKWebView,
            decidePolicyFor navigationAction: WKNavigationAction,
            decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void
        ) {
            // Allow ONLY the initial local file load of editor.html; block all other navigations.
            if navigationAction.navigationType == .other,
               let url = navigationAction.request.url,
               let allowed = allowedEditorURL,
               url.standardizedFileURL == allowed
            {
                decisionHandler(.allow)
            } else {
                decisionHandler(.cancel)
            }
        }

        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
            parent.controller.markNotReady()
            if let url = allowedEditorURL {
                webView.loadFileURL(url, allowingReadAccessTo: url.deletingLastPathComponent())
            }
        }
    }
}

private final class WeakScriptMessageHandler: NSObject, WKScriptMessageHandler {
    weak var delegate: WKScriptMessageHandler?

    init(delegate: WKScriptMessageHandler) {
        self.delegate = delegate
    }

    func userContentController(
        _ userContentController: WKUserContentController,
        didReceive message: WKScriptMessage
    ) {
        delegate?.userContentController(userContentController, didReceive: message)
    }
}

// MARK: - Rich Text Formatting & Attachment Accessory Bar

struct ComposeFormattingBar: View {
    let formatState: SquireFormatState
    @Binding var selectedPhotoItems: [PhotosPickerItem]
    let onFormat: (RichTextFormatAction) -> Void
    let onAttachFile: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            Rectangle()
                .fill(ThemePalette.separator)
                .frame(height: DesignMetrics.hairlineWidth)

            HStack(spacing: DesignMetrics.spacingXS) {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 2) {
                        formatButton(
                            systemImage: "arrow.uturn.backward",
                            label: "Undo",
                            id: "compose.format.undo",
                            isActive: false,
                            isDisabled: !formatState.canUndo,
                            action: .undo
                        )
                        formatButton(
                            systemImage: "arrow.uturn.forward",
                            label: "Redo",
                            id: "compose.format.redo",
                            isActive: false,
                            isDisabled: !formatState.canRedo,
                            action: .redo
                        )

                        divider

                        formatButton(
                            systemImage: "bold",
                            label: "Bold",
                            id: "compose.format.bold",
                            isActive: formatState.bold,
                            action: .bold
                        )
                        formatButton(
                            systemImage: "italic",
                            label: "Italic",
                            id: "compose.format.italic",
                            isActive: formatState.italic,
                            action: .italic
                        )
                        formatButton(
                            systemImage: "underline",
                            label: "Underline",
                            id: "compose.format.underline",
                            isActive: formatState.underline,
                            action: .underline
                        )
                        formatButton(
                            systemImage: "strikethrough",
                            label: "Strikethrough",
                            id: "compose.format.strikethrough",
                            isActive: formatState.strikethrough,
                            action: .strikethrough
                        )

                        divider

                        formatButton(
                            systemImage: "link",
                            label: formatState.link ? "Remove Link" : "Insert Link",
                            id: "compose.format.link",
                            isActive: formatState.link,
                            action: .link
                        )
                        formatButton(
                            systemImage: "list.bullet",
                            label: "Bulleted List",
                            id: "compose.format.bulletList",
                            isActive: formatState.ul,
                            action: .bulletList
                        )
                        formatButton(
                            systemImage: "list.number",
                            label: "Numbered List",
                            id: "compose.format.numberedList",
                            isActive: formatState.ol,
                            action: .numberedList
                        )
                        formatButton(
                            systemImage: "text.quote",
                            label: "Blockquote",
                            id: "compose.format.blockquote",
                            isActive: formatState.quote,
                            action: .blockquote
                        )
                        formatButton(
                            systemImage: "textformat.alt",
                            label: "Remove Formatting",
                            id: "compose.format.clearFormatting",
                            isActive: false,
                            action: .clearFormatting
                        )

                        divider

                        Button(action: onAttachFile) {
                            Image(systemName: "paperclip")
                                .font(.subheadline.weight(.medium))
                                .foregroundStyle(ThemePalette.textPrimary)
                                .frame(width: 36, height: 36)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(Text("Attach file"))
                        .accessibilityIdentifier("compose.attachFileButton")

                        PhotosPicker(
                            selection: $selectedPhotoItems,
                            maxSelectionCount: 10,
                            matching: .images
                        ) {
                            Image(systemName: "photo")
                                .font(.subheadline.weight(.medium))
                                .foregroundStyle(ThemePalette.textPrimary)
                                .frame(width: 36, height: 36)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(Text("Attach photo"))
                        .accessibilityIdentifier("compose.attachPhotoButton")
                    }
                    .padding(.horizontal, DesignMetrics.spacingSM)
                }
            }
            .padding(.vertical, DesignMetrics.spacingXS)
            .background(ThemePalette.backgroundSecondary)
        }
    }

    private var divider: some View {
        Rectangle()
            .fill(ThemePalette.separator)
            .frame(width: DesignMetrics.hairlineWidth, height: 20)
            .padding(.horizontal, 4)
    }

    private func formatButton(
        systemImage: String,
        label: String,
        id: String,
        isActive: Bool,
        isDisabled: Bool = false,
        action: RichTextFormatAction
    ) -> some View {
        Button {
            onFormat(action)
        } label: {
            Image(systemName: systemImage)
                .font(.subheadline.weight(isActive ? .bold : .medium))
                .foregroundStyle(
                    isDisabled
                        ? ThemePalette.textTertiary
                        : (isActive ? ThemePalette.accent : ThemePalette.textPrimary)
                )
                .frame(width: 36, height: 36)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(isActive ? ThemePalette.accentSubtle : Color.clear)
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(isDisabled)
        .accessibilityLabel(Text(label))
        .accessibilityAddTraits(isActive ? .isSelected : [])
        .accessibilityIdentifier(id)
    }
}
