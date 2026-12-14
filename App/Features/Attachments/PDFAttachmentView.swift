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

/// Read-only `PDFKit` document controller owning the single shared `PDFView` instance so
/// `PDFThumbnailView`, in-document text search highlighting, and page tracking stay synchronized.
@Observable
@MainActor
private final class PDFViewerController {
    let pdfView: PDFView
    let document: PDFDocument?

    var currentPageIndex: Int = 0
    var pageCount: Int = 0

    var isSearchVisible: Bool = false
    var searchQuery: String = ""
    var searchMatches: [PDFSelection] = []
    var currentMatchIndex: Int = 0

    private var pageObserver: NSObjectProtocol?

    init(fileURL: URL) {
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

        let doc = PDFDocument(url: fileURL)
        view.document = doc

        self.pdfView = view
        self.document = doc
        self.pageCount = doc?.pageCount ?? 0

        if let doc, let currentPage = view.currentPage {
            self.currentPageIndex = doc.index(for: currentPage)
        } else {
            self.currentPageIndex = 0
        }

        pageObserver = NotificationCenter.default.addObserver(
            forName: .PDFViewPageChanged,
            object: view,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.syncCurrentPageFromView()
            }
        }
    }

    func tearDown() {
        if let pageObserver {
            NotificationCenter.default.removeObserver(pageObserver)
            self.pageObserver = nil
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
        guard !trimmed.isEmpty, let document else {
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
        guard let document, let page = pdfView.currentPage else { return }
        let idx = document.index(for: page)
        if idx != NSNotFound && idx != currentPageIndex {
            currentPageIndex = idx
        }
    }
}

/// Native read-only `PDFKit` attachment viewer with continuous vertical scrolling, pinch-to-zoom,
/// in-document text search highlighting (`"X of Y"` + Next/Previous), floating `"Page X of Y"`
/// pill, and bottom `PDFThumbnailView` scrubber bar.
public struct PDFAttachmentView: View {
    @Environment(\.dismiss) private var dismiss

    public let fileURL: URL
    public let filename: String

    @State private var controller: PDFViewerController
    @FocusState private var isSearchFieldFocused: Bool

    public init(fileURL: URL, filename: String) {
        self.fileURL = fileURL
        self.filename = AttachmentChipView.sanitizedFilename(filename)
        _controller = State(initialValue: PDFViewerController(fileURL: fileURL))
    }

    public var body: some View {
        NavigationStack {
            Group {
                if controller.document != nil {
                    pdfContentBody
                } else {
                    EmptyMailboxView(
                        systemImage: "doc.richtext",
                        title: "Unable to Open PDF",
                        message: "“\(filename)” appears to be damaged or is not a valid PDF document.",
                        accessibilityIdentifier: "pdfViewer.invalidDocument"
                    )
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
                    if controller.document != nil {
                        Button {
                            withAnimation(.easeInOut(duration: 0.2)) {
                                controller.toggleSearch()
                            }
                            if controller.isSearchVisible {
                                isSearchFieldFocused = true
                            } else {
                                isSearchFieldFocused = false
                            }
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
        }
        .onDisappear {
            controller.tearDown()
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("pdfViewer.root")
    }

    private var pdfContentBody: some View {
        VStack(spacing: 0) {
            if controller.isSearchVisible {
                pdfSearchBar
                    .transition(.move(edge: .top).combined(with: .opacity))
            }

            ZStack(alignment: .topTrailing) {
                PDFCanvasRepresentable(pdfView: controller.pdfView)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .accessibilityIdentifier("pdfViewer.canvas")

                if controller.pageCount > 0 {
                    pageIndicatorPill
                        .padding(.top, DesignMetrics.spacingMD)
                        .padding(.trailing, DesignMetrics.spacingMD)
                }
            }

            if controller.pageCount > 0 {
                thumbnailScrubberBar
            }
        }
        .background(ThemePalette.backgroundSecondary)
    }

    private var pdfSearchBar: some View {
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

    private var pageIndicatorPill: some View {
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

    private var thumbnailScrubberBar: some View {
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
