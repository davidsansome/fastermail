import DesignSystem
import HTMLRendering
import PhotosUI
import SwiftUI
import UIKit
import WebKit

/// Native plain-text / Markdown editor paired with a live `MarkdownToEmailHTML` preview toggle.
struct MarkdownEditorView: View {
    @Environment(AppEnvironment.self) private var environment
    @Environment(\.colorScheme) private var colorScheme

    @Bindable var viewModel: ComposeViewModel

    var body: some View {
        Group {
            if viewModel.isPreviewMode {
                MarkdownPreviewView(
                    markdown: viewModel.bodyMarkdown,
                    colorScheme: colorScheme,
                    webViewPool: environment.webViewPool
                )
            } else {
                MarkdownTextView(
                    text: Binding(
                        get: { viewModel.bodyMarkdown },
                        set: { newValue in
                            viewModel.updateBodyMarkdown(newValue, environment: environment)
                        }
                    ),
                    selectedRange: $viewModel.selectedBodyRange,
                    placeholder: "Write your message…"
                )
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(ThemePalette.backgroundPrimary)
    }
}

// MARK: - Fast Native UITextView Wrapper

private final class PlaceholderTextView: UITextView {
    let placeholderLabel: UILabel = {
        let label = UILabel()
        label.font = UIFont.preferredFont(forTextStyle: .body)
        label.adjustsFontForContentSizeCategory = true
        label.textColor = ThemePalette.UIKit.textTertiary
        label.numberOfLines = 0
        label.isUserInteractionEnabled = false
        label.isAccessibilityElement = false
        return label
    }()

    override var text: String! {
        didSet {
            updatePlaceholderVisibility()
        }
    }

    override init(frame: CGRect, textContainer: NSTextContainer?) {
        super.init(frame: frame, textContainer: textContainer)
        addSubview(placeholderLabel)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func updatePlaceholderVisibility() {
        placeholderLabel.isHidden = !(text?.isEmpty ?? true)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let inset = textContainerInset
        let padding = textContainer.lineFragmentPadding
        let originX = inset.left + padding
        let originY = inset.top
        let maxWidth = max(0, bounds.width - originX - inset.right - padding)
        let fitted = placeholderLabel.sizeThatFits(
            CGSize(width: maxWidth, height: .greatestFiniteMagnitude)
        )
        placeholderLabel.frame = CGRect(
            x: originX,
            y: originY,
            width: maxWidth,
            height: fitted.height
        )
    }
}

private struct MarkdownTextView: UIViewRepresentable {
    @Binding var text: String
    @Binding var selectedRange: NSRange
    let placeholder: String

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    func makeUIView(context: Context) -> PlaceholderTextView {
        let textView = PlaceholderTextView()
        textView.delegate = context.coordinator
        textView.font = UIFont.preferredFont(forTextStyle: .body)
        textView.adjustsFontForContentSizeCategory = true
        textView.textColor = ThemePalette.UIKit.textPrimary
        textView.backgroundColor = ThemePalette.UIKit.backgroundPrimary
        textView.tintColor = ThemePalette.UIKit.accent
        textView.textContainer.lineFragmentPadding = 0
        textView.textContainerInset = UIEdgeInsets(
            top: DesignMetrics.spacingMD,
            left: DesignMetrics.spacingLG,
            bottom: DesignMetrics.spacingXL,
            right: DesignMetrics.spacingLG
        )
        textView.placeholderLabel.text = placeholder
        textView.keyboardDismissMode = .interactive
        textView.alwaysBounceVertical = true
        textView.autocapitalizationType = .sentences
        textView.autocorrectionType = .default
        textView.accessibilityIdentifier = "compose.bodyEditor"
        textView.accessibilityLabel = "Message body"
        textView.text = text
        textView.updatePlaceholderVisibility()
        return textView
    }

    func updateUIView(_ uiView: PlaceholderTextView, context: Context) {
        context.coordinator.parent = self
        if uiView.placeholderLabel.text != placeholder {
            uiView.placeholderLabel.text = placeholder
            uiView.setNeedsLayout()
        }
        if uiView.text != text {
            context.coordinator.isProgrammaticUpdate = true
            uiView.text = text
            let maxLen = (text as NSString).length
            let clampedLoc = min(max(0, selectedRange.location), maxLen)
            let clampedLen = min(max(0, selectedRange.length), maxLen - clampedLoc)
            uiView.selectedRange = NSRange(location: clampedLoc, length: clampedLen)
            context.coordinator.isProgrammaticUpdate = false
        }
        uiView.updatePlaceholderVisibility()
    }

    @MainActor
    final class Coordinator: NSObject, UITextViewDelegate {
        var parent: MarkdownTextView
        var isProgrammaticUpdate = false

        init(_ parent: MarkdownTextView) {
            self.parent = parent
        }

        func textViewDidChange(_ textView: UITextView) {
            if let placeholderTextView = textView as? PlaceholderTextView {
                placeholderTextView.updatePlaceholderVisibility()
            }
            guard !isProgrammaticUpdate else { return }
            let updated = textView.text ?? ""
            if parent.text != updated {
                parent.text = updated
            }
            parent.selectedRange = textView.selectedRange
        }

        func textViewDidChangeSelection(_ textView: UITextView) {
            guard !isProgrammaticUpdate else { return }
            let current = textView.selectedRange
            if parent.selectedRange != current {
                parent.selectedRange = current
            }
        }
    }
}

// MARK: - Sandboxed Live Markdown-to-HTML Preview

private struct MarkdownPreviewView: View {
    let markdown: String
    let colorScheme: ColorScheme
    let webViewPool: WebViewPool

    @State private var pooledWebView: PooledWebView?

    private var themeScheme: ThemeColorScheme {
        colorScheme == .dark ? .dark : .light
    }

    private var compiledPreview: (hasMarkdown: Bool, html: String) {
        let compiler = MarkdownToEmailHTML(
            textColor: ThemePalette.Tokens.textPrimary.resolved(for: themeScheme).hexString,
            linkColor: ThemePalette.Tokens.accent.resolved(for: themeScheme).hexString,
            quoteBorderColor: ThemePalette.Tokens.borderSubtle.resolved(for: themeScheme).hexString,
            quoteTextColor: ThemePalette.Tokens.textSecondary.resolved(for: themeScheme).hexString,
            codeBackgroundColor: ThemePalette.Tokens.backgroundSecondary.resolved(for: themeScheme).hexString
        )
        let plainCheck = compiler.compile(markdown, forceHTML: false)
        let forced = compiler.compile(markdown, forceHTML: true)
        let bgHex = ThemePalette.Tokens.backgroundPrimary.resolved(for: themeScheme).hexString

        // Inject responsive viewport & theme-matched padding into the compiled preview document.
        let baseHTML = forced.html ?? ""
        let previewCSS = """
        <meta name="viewport" content="width=device-width, initial-scale=1.0">
        <style>
          html, body {
            background-color: \(bgHex) !important;
            padding: 8px 16px 24px 16px !important;
            margin: 0 !important;
            word-wrap: break-word;
            overflow-wrap: break-word;
          }
        </style>
        """
        let styledHTML = baseHTML.replacingOccurrences(of: "</head>", with: "\(previewCSS)</head>")
        return (plainCheck.html != nil, styledHTML)
    }

    var body: some View {
        let preview = compiledPreview

        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: DesignMetrics.spacingSM) {
                Image(systemName: preview.hasMarkdown ? "doc.richtext" : "text.alignleft")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(ThemePalette.accent)

                Text(preview.hasMarkdown ? "Markdown → HTML Preview" : "Plain Text Preview")
                    .font(Typography.sectionHeader)
                    .foregroundStyle(ThemePalette.textSecondary)

                Spacer()

                Text(preview.hasMarkdown ? "Multipart HTML" : "Lightweight Text")
                    .font(Typography.labelPill)
                    .foregroundStyle(ThemePalette.badgeText)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(
                        Capsule()
                            .fill(ThemePalette.badgeBackground)
                    )
            }
            .padding(.horizontal, DesignMetrics.spacingLG)
            .padding(.vertical, DesignMetrics.spacingSM)
            .background(ThemePalette.backgroundSecondary)

            Rectangle()
                .fill(ThemePalette.separator)
                .frame(height: DesignMetrics.hairlineWidth)

            if markdown.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                VStack(spacing: DesignMetrics.spacingSM) {
                    Image(systemName: "eye.slash")
                        .font(.title2)
                        .foregroundStyle(ThemePalette.textTertiary)
                    Text("Nothing to preview yet")
                        .font(Typography.emptyStateBody)
                        .foregroundStyle(ThemePalette.textSecondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(ThemePalette.backgroundPrimary)
            } else if let pooledWebView {
                SandboxedPreviewWebView(pooled: pooledWebView, html: preview.html)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ProgressView()
                    .tint(ThemePalette.accent)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("compose.markdownPreview")
        .onAppear {
            if pooledWebView == nil {
                pooledWebView = webViewPool.acquire()
            }
        }
        .onDisappear {
            if let existing = pooledWebView {
                webViewPool.release(existing)
                pooledWebView = nil
            }
        }
    }
}

private struct SandboxedPreviewWebView: UIViewRepresentable {
    let pooled: PooledWebView
    let html: String

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeUIView(context: Context) -> WKWebView {
        context.coordinator.lastLoadedHTML = html
        pooled.loadSanitizedHTML(html)
        return pooled.webView
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {
        if context.coordinator.lastLoadedHTML != html {
            context.coordinator.lastLoadedHTML = html
            pooled.loadSanitizedHTML(html)
        }
    }

    final class Coordinator {
        var lastLoadedHTML: String = ""
    }
}

// MARK: - Compact Formatting & Attachment Accessory Bar

struct ComposeFormattingBar: View {
    @Binding var isPreviewMode: Bool
    @Binding var selectedPhotoItems: [PhotosPickerItem]
    let onFormat: (MarkdownFormatAction) -> Void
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
                            systemImage: "bold",
                            label: "Bold",
                            id: "compose.format.bold",
                            action: .bold
                        )
                        formatButton(
                            systemImage: "italic",
                            label: "Italic",
                            id: "compose.format.italic",
                            action: .italic
                        )
                        formatButton(
                            systemImage: "link",
                            label: "Link",
                            id: "compose.format.link",
                            action: .link
                        )
                        formatButton(
                            systemImage: "list.bullet",
                            label: "Bullet List",
                            id: "compose.format.bulletList",
                            action: .bulletList
                        )
                        formatButton(
                            systemImage: "text.quote",
                            label: "Blockquote",
                            id: "compose.format.blockquote",
                            action: .blockquote
                        )

                        Rectangle()
                            .fill(ThemePalette.separator)
                            .frame(width: DesignMetrics.hairlineWidth, height: 20)
                            .padding(.horizontal, 4)

                        Button(action: onAttachFile) {
                            Image(systemName: "paperclip")
                                .font(.subheadline.weight(.medium))
                                .foregroundStyle(ThemePalette.textPrimary)
                                .frame(width: 38, height: 38)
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
                                .frame(width: 38, height: 38)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(Text("Attach photo"))
                        .accessibilityIdentifier("compose.attachPhotoButton")
                    }
                    .padding(.leading, DesignMetrics.spacingSM)
                }

                Button {
                    withAnimation(.easeInOut(duration: 0.16)) {
                        isPreviewMode.toggle()
                    }
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: isPreviewMode ? "pencil" : "eye")
                            .font(.caption.weight(.semibold))
                        Text(isPreviewMode ? "Edit" : "Preview")
                            .font(Typography.labelPill)
                    }
                    .foregroundStyle(isPreviewMode ? ThemePalette.onAccent : ThemePalette.accent)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 7)
                    .background(
                        Capsule()
                            .fill(isPreviewMode ? ThemePalette.accent : ThemePalette.accentSubtle)
                    )
                }
                .buttonStyle(.plain)
                .padding(.trailing, DesignMetrics.spacingMD)
                .accessibilityIdentifier("compose.previewToggle")
            }
            .padding(.vertical, DesignMetrics.spacingXS)
            .background(ThemePalette.backgroundSecondary)
        }
    }

    private func formatButton(
        systemImage: String,
        label: String,
        id: String,
        action: MarkdownFormatAction
    ) -> some View {
        Button {
            onFormat(action)
        } label: {
            Image(systemName: systemImage)
                .font(.subheadline.weight(.medium))
                .foregroundStyle(isPreviewMode ? ThemePalette.textTertiary : ThemePalette.textPrimary)
                .frame(width: 38, height: 38)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(isPreviewMode)
        .accessibilityLabel(Text(label))
        .accessibilityIdentifier(id)
    }
}
