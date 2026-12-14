import DesignSystem
import Observation
import PDFKit
import SwiftUI
import UIKit

/// `PDFView` subclass that cleanly applies fit-to-width scaling once real layout bounds are known
/// (and on viewport width changes such as rotation or iPad split-view resize).
@MainActor
private final class FitWidthPDFView: PDFView {
    private var lastFittedWidth: CGFloat = 0

    override func layoutSubviews() {
        super.layoutSubviews()
        let currentWidth = bounds.width
        guard currentWidth > 0, document != nil else { return }
        if abs(currentWidth - lastFittedWidth) > 0.5 {
            lastFittedWidth = currentWidth
            autoScales = true
            let fitScale = scaleFactorForSizeToFit
            if fitScale > 0 {
                minScaleFactor = fitScale * 0.85
                maxScaleFactor = max(fitScale * 6.0, 4.0)
                scaleFactor = fitScale
            }
        }
    }
}

/// One-shot transfer container for moving a freshly parsed `PDFDocument` from a background task to `@MainActor`.
private final class UncheckedPDFDocumentBox: @unchecked Sendable {
    let document: PDFDocument
    init(_ document: PDFDocument) {
        self.document = document
    }
}

/// Intercepts untrusted PDF link clicks so PDFKit never opens external URLs without user confirmation.
@MainActor
private final class PDFLinkDelegate: NSObject, PDFViewDelegate {
    var onLinkClick: (@MainActor (URL) -> Void)?

    nonisolated func pdfViewWillClick(onLink sender: PDFView, with url: URL) {
        Task { @MainActor in
            self.onLinkClick?(url)
        }
    }
}

/// Read-only `PDFKit` document controller owning the single shared `PDFView` instance so
/// `PDFThumbnailView`, in-document text search highlighting, and page tracking stay synchronized.
@Observable
@MainActor
private final class PDFViewerController {
    let pdfView: PDFView
    let document: PDFDocument

    var isLocked: Bool
    var currentPageIndex: Int = 0
    var pageCount: Int = 0

    var isSearchVisible: Bool = false
    var searchQuery: String = ""
    var searchMatches: [PDFSelection] = []
    var currentMatchIndex: Int = 0

    private let linkDelegate = PDFLinkDelegate()
    private var pageObserver: NSObjectProtocol?

    init(document: PDFDocument, onLinkClick: @escaping @MainActor (URL) -> Void) {
        let view = FitWidthPDFView()
        view.displayMode = .singlePageContinuous
        view.displayDirection = .vertical
        view.autoScales = true
        view.usePageViewController(false)
        view.displaysPageBreaks = true
        view.pageBreakMargins = UIEdgeInsets(top: 10, left: 10, bottom: 10, right: 10)
        view.backgroundColor = ThemePalette.UIKit.backgroundSecondary
        // Strict read-only mode: never expose PDFKit markup/annotation editing tools.
        view.isInMarkupMode = false

        linkDelegate.onLinkClick = onLinkClick
        view.delegate = linkDelegate

        self.pdfView = view
        self.document = document
        self.isLocked = document.isLocked

        if !document.isLocked {
            view.document = document
            self.pageCount = document.pageCount
            if let currentPage = view.currentPage {
                self.currentPageIndex = document.index(for: currentPage)
            } else {
                self.currentPageIndex = 0
            }
        } else {
            self.pageCount = 0
            self.currentPageIndex = 0
        }
    }

    /// Idempotently attaches `.PDFViewPageChanged` observation (call in `onAppear` / after creation).
    func attachObserver() {
        guard pageObserver == nil else { return }
        pageObserver = NotificationCenter.default.addObserver(
            forName: .PDFViewPageChanged,
            object: pdfView,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.syncCurrentPageFromView()
            }
        }
        syncCurrentPageFromView()
    }

    func tearDown() {
        if let pageObserver {
            NotificationCenter.default.removeObserver(pageObserver)
            self.pageObserver = nil
        }
    }

    /// Attempts to unlock a password-protected PDF, disables all form widget annotations,
    /// and binds the unlocked document to `pdfView`.
    func unlock(withPassword password: String) -> Bool {
        guard document.unlock(withPassword: password), !document.isLocked else {
            return false
        }
        Self.disableFormWidgets(in: document)
        isLocked = false
        pdfView.document = document
        pageCount = document.pageCount
        if let currentPage = pdfView.currentPage {
            currentPageIndex = document.index(for: currentPage)
        } else {
            currentPageIndex = 0
        }
        return true
    }

    /// Makes all interactive PDF form widget annotations strictly read-only and clears widget actions.
    nonisolated static func disableFormWidgets(in document: PDFDocument) {
        let count = document.pageCount
        for pageIndex in 0..<count {
            guard let page = document.page(at: pageIndex) else { continue }
            for annotation in page.annotations {
                if annotation.type == PDFAnnotationSubtype.widget.rawValue {
                    annotation.isReadOnly = true
                    annotation.action = nil
                }
            }
        }
    }

    var pageIndicatorText: String {
        guard pageCount > 0 else { return "Page 0 of 0" }
        let clampedPage = min(max(currentPageIndex + 1, 1), pageCount)
        return "Page \(clampedPage) of \(pageCount)"
    }

    var searchCountText: String {
        let trimmed = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        guard !searchMatches.isEmpty else { return "0 of 0" }
        return "\(currentMatchIndex + 1) of \(searchMatches.count)"
    }

    func toggleSearch() {
        isSearchVisible.toggle()
        if !isSearchVisible {
            clearSearch()
        }
    }

    func performSearch(_ query: String) {
        searchQuery = query
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !isLocked else {
            clearHighlightsOnly()
            return
        }

        let matches = document.findString(trimmed, withOptions: [.caseInsensitive])
        for match in matches {
            match.color = UIColor.systemYellow.withAlphaComponent(0.55)
        }

        searchMatches = matches
        currentMatchIndex = 0

        if let first = matches.first {
            highlightAndFocusMatch(at: 0, selection: first)
        } else {
            pdfView.highlightedSelections = nil
            pdfView.clearSelection()
        }
    }

    func nextMatch() {
        guard !searchMatches.isEmpty else { return }
        let nextIndex = (currentMatchIndex + 1) % searchMatches.count
        currentMatchIndex = nextIndex
        highlightAndFocusMatch(at: nextIndex, selection: searchMatches[nextIndex])
    }

    func previousMatch() {
        guard !searchMatches.isEmpty else { return }
        let prevIndex = (currentMatchIndex - 1 + searchMatches.count) % searchMatches.count
        currentMatchIndex = prevIndex
        highlightAndFocusMatch(at: prevIndex, selection: searchMatches[prevIndex])
    }

    func clearSearch() {
        searchQuery = ""
        clearHighlightsOnly()
    }

    private func clearHighlightsOnly() {
        searchMatches = []
        currentMatchIndex = 0
        pdfView.highlightedSelections = nil
        pdfView.clearSelection()
    }

    private func highlightAndFocusMatch(at activeIndex: Int, selection: PDFSelection) {
        pdfView.highlightedSelections = nil
        for (idx, match) in searchMatches.enumerated() {
            match.color = idx == activeIndex
                ? ThemePalette.UIKit.accent.withAlphaComponent(0.45)
                : UIColor.systemYellow.withAlphaComponent(0.55)
        }
        pdfView.highlightedSelections = searchMatches
        pdfView.setCurrentSelection(selection, animate: true)
        if let page = selection.pages.first {
            let matchRect = selection.bounds(for: page)
            let paddedRect = matchRect.insetBy(dx: -24, dy: -80)
            pdfView.go(to: paddedRect, on: page)
        } else {
            pdfView.go(to: selection)
        }
        syncCurrentPageFromView()
    }

    private func syncCurrentPageFromView() {
        guard !isLocked, let page = pdfView.currentPage else { return }
        let idx = document.index(for: page)
        if idx != NSNotFound && idx != currentPageIndex {
            currentPageIndex = idx
        }
    }
}

/// Native read-only `PDFKit` attachment viewer with continuous vertical scrolling, pinch-to-zoom,
/// in-document text search highlighting (`"X of Y"` + Next/Previous), floating `"Page X of Y"`
/// pill, bottom `PDFThumbnailView` scrubber bar, password-protected PDF unlock flow, read-only form
/// widgets, and explicit link-confirmation guard.
public struct PDFAttachmentView: View {
    @Environment(AppRouter.self) private var router
    @Environment(\.dismiss) private var dismiss

    public let fileURL: URL
    public let filename: String

    @State private var controller: PDFViewerController?
    @State private var isLoadingDocument: Bool = true
    @State private var loadFailed: Bool = false
    @State private var passwordInput: String = ""
    @State private var unlockError: String?
    @State private var pendingExternalLink: URL?
    @State private var pendingLinkWarningReason: String?
    @FocusState private var isSearchFieldFocused: Bool

    public init(fileURL: URL, filename: String) {
        self.fileURL = fileURL
        self.filename = AttachmentChipView.sanitizedFilename(filename)
    }

    public var body: some View {
        NavigationStack {
            Group {
                if let controller {
                    if controller.isLocked {
                        lockedPDFView(controller: controller)
                    } else {
                        pdfContentBody(controller: controller)
                    }
                } else if loadFailed {
                    EmptyMailboxView(
                        systemImage: "doc.richtext",
                        title: "Unable to Open PDF",
                        message: "“\(filename)” appears to be damaged or is not a valid PDF document.",
                        accessibilityIdentifier: "pdfViewer.invalidDocument"
                    )
                } else {
                    ProgressView("Opening PDF…")
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background(ThemePalette.backgroundSecondary)
                        .accessibilityIdentifier("pdfViewer.loading")
                }
            }
            .navigationTitle(filename)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Done") {
                        dismiss()
                    }
                    .accessibilityIdentifier("attachmentViewer.doneButton")
                }

                ToolbarItemGroup(placement: .topBarTrailing) {
                    if let controller, !controller.isLocked {
                        Button {
                            withAnimation(.easeInOut(duration: 0.2)) {
                                controller.toggleSearch()
                            }
                            isSearchFieldFocused = controller.isSearchVisible
                        } label: {
                            Image(systemName: controller.isSearchVisible ? "magnifyingglass.circle.fill" : "magnifyingglass")
                        }
                        .accessibilityLabel(controller.isSearchVisible ? "Hide Search" : "Find in PDF")
                        .accessibilityIdentifier("pdfViewer.searchToggleButton")
                    }

                    ShareLink(item: fileURL) {
                        Image(systemName: "square.and.arrow.up")
                    }
                    .accessibilityLabel("Share \(filename)")
                    .accessibilityIdentifier("pdfViewer.shareButton")
                }
            }
            .alert(
                "Open Link from PDF?",
                isPresented: Binding(
                    get: { pendingExternalLink != nil },
                    set: { if !$0 { pendingExternalLink = nil; pendingLinkWarningReason = nil } }
                )
            ) {
                Button("Open Link", role: .destructive) {
                    if let url = pendingExternalLink {
                        if url.scheme?.lowercased() == "mailto" {
                            dismiss()
                            _ = router.handleURL(url)
                        } else {
                            UIApplication.shared.open(url)
                        }
                    }
                    pendingExternalLink = nil
                    pendingLinkWarningReason = nil
                }
                .accessibilityIdentifier("pdfViewer.linkAlert.open")

                Button("Cancel", role: .cancel) {
                    pendingExternalLink = nil
                    pendingLinkWarningReason = nil
                }
                .accessibilityIdentifier("pdfViewer.linkAlert.cancel")
            } message: {
                if let url = pendingExternalLink {
                    if let warning = pendingLinkWarningReason {
                        Text("\(warning)\n\nFull URL:\n\(url.absoluteString)")
                    } else if let host = url.host, !host.isEmpty {
                        Text("This PDF link opens “\(host)”.\n\nFull URL:\n\(url.absoluteString)")
                    } else {
                        Text("Open this link from the PDF?\n\n\(url.absoluteString)")
                    }
                }
            }
        }
        .task(id: fileURL) {
            await loadPDFOffMainActor()
        }
        .onAppear {
            controller?.attachObserver()
        }
        .onDisappear {
            controller?.tearDown()
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("pdfViewer.root")
    }

    private func loadPDFOffMainActor() async {
        controller?.tearDown()
        controller = nil
        isLoadingDocument = true
        loadFailed = false
        passwordInput = ""
        unlockError = nil

        let url = fileURL
        let loadedBox: UncheckedPDFDocumentBox? = await Task.detached(priority: .userInitiated) {
            guard let doc = PDFDocument(url: url) else { return nil }
            if !doc.isLocked {
                PDFViewerController.disableFormWidgets(in: doc)
            }
            return UncheckedPDFDocumentBox(doc)
        }.value

        guard !Task.isCancelled else { return }
        isLoadingDocument = false

        guard let loadedDocument = loadedBox?.document else {
            loadFailed = true
            return
        }

        let created = PDFViewerController(document: loadedDocument) { url in
            handlePDFLinkClick(url)
        }
        created.attachObserver()
        controller = created
    }

    private func handlePDFLinkClick(_ url: URL) {
        guard let scheme = url.scheme?.lowercased(),
              scheme == "https" || scheme == "http" || scheme == "mailto" || scheme == "tel" else {
            return
        }
        if let phishing = LinkPhishingInspector.inspect(url: url, anchorTextMap: [:]) {
            pendingLinkWarningReason = phishing.reason
        } else {
            pendingLinkWarningReason = nil
        }
        pendingExternalLink = url
    }

    private func lockedPDFView(controller: PDFViewerController) -> some View {
        VStack(spacing: DesignMetrics.spacingLG) {
            Spacer()

            ZStack {
                Circle()
                    .fill(ThemePalette.accentSubtle)
                    .frame(width: 68, height: 68)
                Image(systemName: "lock.doc")
                    .font(.title.weight(.semibold))
                    .foregroundStyle(ThemePalette.accent)
            }
            .accessibilityHidden(true)

            VStack(spacing: DesignMetrics.spacingXS) {
                Text("Password-Protected PDF")
                    .font(Typography.emptyStateTitle)
                    .foregroundStyle(ThemePalette.textPrimary)
                Text("Enter the password to view “\(filename)”.")
                    .font(Typography.emptyStateBody)
                    .foregroundStyle(ThemePalette.textSecondary)
                    .multilineTextAlignment(.center)
            }

            VStack(spacing: DesignMetrics.spacingSM) {
                SecureField("Password", text: $passwordInput)
                    .textFieldStyle(.roundedBorder)
                    .submitLabel(.done)
                    .onSubmit {
                        attemptUnlock(controller: controller)
                    }
                    .frame(maxWidth: 300)
                    .accessibilityIdentifier("pdfViewer.passwordField")

                if let unlockError {
                    Text(unlockError)
                        .font(Typography.messageHeaderValue)
                        .foregroundStyle(ThemePalette.destructive)
                }

                Button("Unlock PDF") {
                    attemptUnlock(controller: controller)
                }
                .buttonStyle(.borderedProminent)
                .disabled(passwordInput.isEmpty)
                .accessibilityIdentifier("pdfViewer.unlockButton")
            }

            Spacer()
        }
        .padding(DesignMetrics.spacingXL)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(ThemePalette.backgroundSecondary)
        .accessibilityIdentifier("pdfViewer.locked")
    }

    private func attemptUnlock(controller: PDFViewerController) {
        if controller.unlock(withPassword: passwordInput) {
            unlockError = nil
            passwordInput = ""
        } else {
            unlockError = "Incorrect password. Please try again."
        }
    }

    private func pdfContentBody(controller: PDFViewerController) -> some View {
        VStack(spacing: 0) {
            if controller.isSearchVisible {
                pdfSearchBar(controller: controller)
                    .transition(.move(edge: .top).combined(with: .opacity))
            }

            ZStack(alignment: .topTrailing) {
                PDFCanvasRepresentable(pdfView: controller.pdfView)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .accessibilityIdentifier("pdfViewer.canvas")

                if controller.pageCount > 0 {
                    pageIndicatorPill(controller: controller)
                        .padding(.top, DesignMetrics.spacingMD)
                        .padding(.trailing, DesignMetrics.spacingMD)
                }
            }

            if controller.pageCount > 0 {
                thumbnailScrubberBar(controller: controller)
            }
        }
        .background(ThemePalette.backgroundSecondary)
    }

    private func pdfSearchBar(controller: PDFViewerController) -> some View {
        HStack(spacing: DesignMetrics.spacingSM) {
            HStack(spacing: DesignMetrics.spacingXS) {
                Image(systemName: "magnifyingglass")
                    .font(.subheadline)
                    .foregroundStyle(ThemePalette.textTertiary)
                    .accessibilityHidden(true)

                TextField(
                    "Find in document",
                    text: Binding(
                        get: { controller.searchQuery },
                        set: { controller.performSearch($0) }
                    )
                )
                .font(.subheadline)
                .foregroundStyle(ThemePalette.textPrimary)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled(true)
                .submitLabel(.search)
                .focused($isSearchFieldFocused)
                .onSubmit {
                    if controller.searchMatches.isEmpty {
                        controller.performSearch(controller.searchQuery)
                    } else {
                        controller.nextMatch()
                    }
                }
                .accessibilityIdentifier("pdfViewer.searchField")

                if !controller.searchQuery.isEmpty {
                    Button {
                        controller.clearSearch()
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.subheadline)
                            .foregroundStyle(ThemePalette.textTertiary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Clear search")
                    .accessibilityIdentifier("pdfViewer.searchClearButton")
                }
            }
            .padding(.horizontal, DesignMetrics.spacingSM)
            .padding(.vertical, DesignMetrics.spacingSM)
            .background(
                RoundedRectangle(cornerRadius: DesignMetrics.radiusMD, style: .continuous)
                    .fill(ThemePalette.backgroundSecondary)
            )
            .overlay(
                RoundedRectangle(cornerRadius: DesignMetrics.radiusMD, style: .continuous)
                    .strokeBorder(ThemePalette.borderSubtle, lineWidth: DesignMetrics.hairlineWidth)
            )

            if !controller.searchCountText.isEmpty {
                Text(controller.searchCountText)
                    .font(Typography.badge)
                    .foregroundStyle(
                        controller.searchMatches.isEmpty
                            ? ThemePalette.destructive
                            : ThemePalette.textSecondary
                    )
                    .fixedSize()
                    .accessibilityIdentifier("pdfViewer.searchCount")
            }

            HStack(spacing: DesignMetrics.spacingXS) {
                Button {
                    isSearchFieldFocused = false
                    controller.previousMatch()
                } label: {
                    Image(systemName: "chevron.up")
                        .font(.subheadline.weight(.semibold))
                        .frame(width: 32, height: 32)
                }
                .disabled(controller.searchMatches.isEmpty)
                .accessibilityLabel("Previous match")
                .accessibilityIdentifier("pdfViewer.searchPrevButton")

                Button {
                    isSearchFieldFocused = false
                    controller.nextMatch()
                } label: {
                    Image(systemName: "chevron.down")
                        .font(.subheadline.weight(.semibold))
                        .frame(width: 32, height: 32)
                }
                .disabled(controller.searchMatches.isEmpty)
                .accessibilityLabel("Next match")
                .accessibilityIdentifier("pdfViewer.searchNextButton")
            }
        }
        .padding(.horizontal, DesignMetrics.spacingMD)
        .padding(.vertical, DesignMetrics.spacingSM)
        .background(ThemePalette.backgroundElevated)
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(ThemePalette.separator)
                .frame(height: DesignMetrics.hairlineWidth)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("pdfViewer.searchBar")
    }

    private func pageIndicatorPill(controller: PDFViewerController) -> some View {
        Text(controller.pageIndicatorText)
            .font(Typography.badge)
            .foregroundStyle(ThemePalette.textPrimary)
            .padding(.horizontal, DesignMetrics.spacingMD)
            .padding(.vertical, DesignMetrics.spacingXS + 2)
            .background(
                Capsule(style: .continuous)
                    .fill(ThemePalette.backgroundElevated.opacity(0.94))
            )
            .overlay(
                Capsule(style: .continuous)
                    .strokeBorder(ThemePalette.borderSubtle, lineWidth: DesignMetrics.hairlineWidth)
            )
            .shadow(color: ThemePalette.shadow, radius: 6, x: 0, y: 2)
            .accessibilityLabel(controller.pageIndicatorText)
            .accessibilityIdentifier("pdfViewer.pageIndicator")
    }

    private func thumbnailScrubberBar(controller: PDFViewerController) -> some View {
        VStack(spacing: 0) {
            Rectangle()
                .fill(ThemePalette.separator)
                .frame(height: DesignMetrics.hairlineWidth)

            PDFThumbnailBarRepresentable(pdfView: controller.pdfView)
                .frame(height: 58)
                .padding(.horizontal, DesignMetrics.spacingSM)
                .padding(.vertical, DesignMetrics.spacingXS)
                .background(ThemePalette.backgroundElevated)
                .accessibilityIdentifier("pdfViewer.thumbnailScrubber")
        }
    }
}

// MARK: - UIKit Bridges

private struct PDFCanvasRepresentable: UIViewRepresentable {
    let pdfView: PDFView

    func makeUIView(context: Context) -> PDFView {
        pdfView
    }

    func updateUIView(_ uiView: PDFView, context: Context) {
        uiView.backgroundColor = ThemePalette.UIKit.backgroundSecondary
        uiView.isInMarkupMode = false
    }
}

private struct PDFThumbnailBarRepresentable: UIViewRepresentable {
    let pdfView: PDFView

    func makeUIView(context: Context) -> PDFThumbnailView {
        let thumbnailView = PDFThumbnailView()
        thumbnailView.pdfView = pdfView
        thumbnailView.layoutMode = .horizontal
        thumbnailView.thumbnailSize = CGSize(width: 34, height: 46)
        thumbnailView.backgroundColor = .clear
        return thumbnailView
    }

    func updateUIView(_ uiView: PDFThumbnailView, context: Context) {
        if uiView.pdfView !== pdfView {
            uiView.pdfView = pdfView
        }
    }
}
