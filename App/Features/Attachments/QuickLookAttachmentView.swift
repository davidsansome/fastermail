import DesignSystem
import QuickLook
import SwiftUI
import UIKit

/// Native read-only QuickLook attachment viewer for Office documents (`.doc`, `.docx`, `.xls`,
/// `.xlsx`, `.ppt`, `.pptx`, `.rtf`, `.csv`) and safe generic document types.
///
/// Security invariants:
/// - Enforces strict read-only viewing (`previewController(_:editingModeFor:)` ALWAYS returns `.disabled`).
/// - Refuses to instantiate `QLPreviewController` if `.html`, `.htm`, `.svg`, or `.eml` ever reaches
///   this view (defense-in-depth guard).
/// - Blocks untrusted external URL navigation initiated inside QuickLook previews.
public struct QuickLookAttachmentView: View {
    @Environment(\.dismiss) private var dismiss

    public let fileURL: URL
    public let filename: String
    public let mimeType: String
    public let fileSize: Int64

    public init(fileURL: URL, filename: String, mimeType: String, fileSize: Int64) {
        self.fileURL = fileURL
        self.filename = AttachmentChipView.sanitizedFilename(filename)
        self.mimeType = mimeType
        self.fileSize = fileSize
    }

    private var isBlockedType: Bool {
        AttachmentViewerKind.isBlockedFromQuickLook(url: fileURL, mimeType: mimeType)
    }

    private var canPreviewItem: Bool {
        !isBlockedType && QLPreviewController.canPreview(fileURL as NSURL)
    }

    public var body: some View {
        Group {
            if isBlockedType {
                fallbackNavigationScaffold {
                    EmptyMailboxView(
                        systemImage: "shield.lefthalf.filled.slash",
                        title: "Preview Blocked for Security",
                        message: "“\(filename)” cannot be opened in QuickLook.",
                        accessibilityIdentifier: "quickLookViewer.securityBlocked"
                    )
                }
            } else if canPreviewItem {
                QuickLookNavigationRepresentable(
                    fileURL: fileURL,
                    title: filename,
                    onDismiss: { dismiss() }
                )
                .ignoresSafeArea()
                .accessibilityIdentifier("quickLookViewer.canvas")
            } else {
                fallbackNavigationScaffold {
                    EmptyMailboxView(
                        systemImage: AttachmentFileKind(filename: filename, mimeType: mimeType).systemImage,
                        title: filename,
                        message: "\(mimeType) • \(AttachmentChipView.formatByteCount(fileSize))\nThis file type isn’t supported for inline preview. Use Share to open it in another app.",
                        accessibilityIdentifier: "quickLookViewer.unsupported"
                    )
                }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("quickLookViewer.root")
    }

    private func fallbackNavigationScaffold<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        NavigationStack {
            content()
                .navigationTitle(filename)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .topBarLeading) {
                        Button("Done") {
                            dismiss()
                        }
                        .accessibilityIdentifier("attachmentViewer.doneButton")
                    }

                    if !isBlockedType {
                        ToolbarItem(placement: .topBarTrailing) {
                            ShareLink(item: fileURL) {
                                Image(systemName: "square.and.arrow.up")
                            }
                            .accessibilityLabel("Share \(filename)")
                            .accessibilityIdentifier("quickLookViewer.shareButton")
                        }
                    }
                }
        }
    }
}

/// Safe share-only fallback view for file types excluded from the QuickLook allowlist
/// (e.g. `.webarchive`, `.xml`, `.webloc`, `.mht`, `.rtfd`, and unknown file types).
public struct UnsupportedAttachmentShareView: View {
    @Environment(\.dismiss) private var dismiss

    public let fileURL: URL
    public let filename: String
    public let mimeType: String
    public let fileSize: Int64

    public init(fileURL: URL, filename: String, mimeType: String, fileSize: Int64) {
        self.fileURL = fileURL
        self.filename = AttachmentChipView.sanitizedFilename(filename)
        self.mimeType = mimeType
        self.fileSize = fileSize
    }

    public var body: some View {
        NavigationStack {
            VStack(spacing: DesignMetrics.spacingLG) {
                EmptyMailboxView(
                    systemImage: AttachmentFileKind(filename: filename, mimeType: mimeType).systemImage,
                    title: filename,
                    message: "\(mimeType.isEmpty ? "Unknown file type" : mimeType) • \(AttachmentChipView.formatByteCount(fileSize))\nInline preview is disabled for this file type for security. Use Share to export or open it in another app.",
                    accessibilityIdentifier: "unsupportedViewer.message"
                )

                ShareLink(item: fileURL) {
                    Label("Share or Export…", systemImage: "square.and.arrow.up")
                        .font(Typography.buttonLabel)
                        .foregroundStyle(ThemePalette.onAccent)
                        .padding(.horizontal, DesignMetrics.spacingXL)
                        .frame(minHeight: DesignMetrics.minimumTapTarget)
                        .background(
                            Capsule(style: .continuous)
                                .fill(ThemePalette.accent)
                        )
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("unsupportedViewer.exportButton")
                .padding(.bottom, DesignMetrics.spacingXL)
            }
            .background(ThemePalette.backgroundPrimary)
            .navigationTitle(filename)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Done") {
                        dismiss()
                    }
                    .accessibilityIdentifier("attachmentViewer.doneButton")
                }

                ToolbarItem(placement: .topBarTrailing) {
                    ShareLink(item: fileURL) {
                        Image(systemName: "square.and.arrow.up")
                    }
                    .accessibilityLabel("Share \(filename)")
                    .accessibilityIdentifier("unsupportedViewer.shareButton")
                }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("unsupportedViewer.root")
    }
}

// MARK: - UIKit QuickLook Navigation Host

private final class ReadOnlyQuickLookItem: NSObject, QLPreviewItem {
    let previewItemURL: URL?
    let previewItemTitle: String?

    init(url: URL, title: String) {
        self.previewItemURL = url
        self.previewItemTitle = title
        super.init()
    }
}

/// Hosts `QLPreviewController` directly as the root of a dedicated `UINavigationController`
/// so QuickLook's remote document renderer, multi-sheet `.xls`/`.xlsx` tabs, and `.doc`/`.docx`
/// pagination render natively offline in-app with a rock-solid `Done` bar button item.
@MainActor
private final class ReadOnlyQuickLookViewController: QLPreviewController, QLPreviewControllerDataSource, QLPreviewControllerDelegate {
    private var previewItem: ReadOnlyQuickLookItem
    private let onDismiss: @MainActor () -> Void
    private lazy var doneButton: UIBarButtonItem = {
        let item = UIBarButtonItem(
            barButtonSystemItem: .done,
            target: self,
            action: #selector(handleDoneTapped)
        )
        item.accessibilityIdentifier = "attachmentViewer.doneButton"
        return item
    }()

    init(fileURL: URL, title: String, onDismiss: @escaping @MainActor () -> Void) {
        self.previewItem = ReadOnlyQuickLookItem(url: fileURL, title: title)
        self.onDismiss = onDismiss
        super.init(nibName: nil, bundle: nil)
        self.dataSource = self
        self.delegate = self
        self.title = title
        self.navigationItem.title = title
        self.navigationItem.leftBarButtonItem = doneButton
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        installNavigationChrome()
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        installNavigationChrome()
    }

    func update(fileURL: URL, title: String) {
        guard previewItem.previewItemURL != fileURL || previewItem.previewItemTitle != title else {
            return
        }
        previewItem = ReadOnlyQuickLookItem(url: fileURL, title: title)
        self.title = title
        installNavigationChrome()
        reloadData()
    }

    private func installNavigationChrome() {
        navigationItem.title = previewItem.previewItemTitle
        navigationItem.leftBarButtonItem = doneButton
        navigationItem.hidesBackButton = true
    }

    @objc private func handleDoneTapped() {
        onDismiss()
    }

    // MARK: - QLPreviewControllerDataSource

    func numberOfPreviewItems(in controller: QLPreviewController) -> Int {
        1
    }

    func previewController(_ controller: QLPreviewController, previewItemAt index: Int) -> any QLPreviewItem {
        previewItem
    }

    // MARK: - QLPreviewControllerDelegate

    nonisolated func previewController(
        _ controller: QLPreviewController,
        editingModeFor previewItem: any QLPreviewItem
    ) -> QLPreviewItemEditingMode {
        // Strict read-only: disable markup, editing, and in-place writes.
        .disabled
    }

    nonisolated func previewController(
        _ controller: QLPreviewController,
        shouldOpen url: URL,
        for item: any QLPreviewItem
    ) -> Bool {
        // Prevent untrusted document hyperlinks from launching external URLs directly.
        false
    }
}

private struct QuickLookNavigationRepresentable: UIViewControllerRepresentable {
    let fileURL: URL
    let title: String
    let onDismiss: @MainActor () -> Void

    func makeUIViewController(context: Context) -> UINavigationController {
        let previewVC = ReadOnlyQuickLookViewController(
            fileURL: fileURL,
            title: title,
            onDismiss: onDismiss
        )
        let navController = UINavigationController(rootViewController: previewVC)
        navController.view.backgroundColor = ThemePalette.UIKit.backgroundPrimary
        return navController
    }

    func updateUIViewController(_ uiViewController: UINavigationController, context: Context) {
        if let previewVC = uiViewController.viewControllers.first as? ReadOnlyQuickLookViewController {
            previewVC.update(fileURL: fileURL, title: title)
        }
    }
}
