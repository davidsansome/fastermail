import DesignSystem
import ImageIO
import SwiftUI
import UIKit

/// Native pinch-to-zoom and double-tap zoom image viewer for `.png`, `.jpg`, `.jpeg`, `.gif`,
/// `.webp`, `.heic`, and related bitmap formats.
public struct ImageAttachmentView: View {
    @Environment(\.dismiss) private var dismiss

    public let fileURL: URL
    public let filename: String
    public let fileSize: Int64

    @State private var loadedImage: UIImage?
    @State private var pixelSize: CGSize?
    @State private var loadFailed: Bool = false

    public init(fileURL: URL, filename: String, fileSize: Int64) {
        self.fileURL = fileURL
        self.filename = AttachmentChipView.sanitizedFilename(filename)
        self.fileSize = fileSize
    }

    public var body: some View {
        NavigationStack {
            Group {
                if let image = loadedImage {
                    ZStack(alignment: .bottom) {
                        ZoomableImageScrollView(image: image)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .background(ThemePalette.backgroundPrimary)
                            .accessibilityIdentifier("imageViewer.canvas")

                        metadataPill
                            .padding(.bottom, DesignMetrics.spacingLG)
                    }
                } else if loadFailed {
                    EmptyMailboxView(
                        systemImage: "photo.badge.exclamationmark",
                        title: "Unable to Display Image",
                        message: "“\(filename)” could not be decoded as a supported image.",
                        accessibilityIdentifier: "imageViewer.decodeFailed"
                    )
                } else {
                    ProgressView("Loading image…")
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background(ThemePalette.backgroundPrimary)
                        .accessibilityIdentifier("imageViewer.loading")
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

                ToolbarItem(placement: .topBarTrailing) {
                    ShareLink(item: fileURL) {
                        Image(systemName: "square.and.arrow.up")
                    }
                    .accessibilityLabel("Share \(filename)")
                    .accessibilityIdentifier("imageViewer.shareButton")
                }
            }
        }
        .task(id: fileURL) {
            await decodeImage()
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("imageViewer.root")
    }

    private var metadataPill: some View {
        HStack(spacing: DesignMetrics.spacingSM) {
            if let pixelSize, pixelSize.width > 0, pixelSize.height > 0 {
                Text("\(Int(pixelSize.width)) × \(Int(pixelSize.height))")
                    .font(Typography.attachmentMeta)
                    .foregroundStyle(ThemePalette.textPrimary)
                Text("•")
                    .font(Typography.attachmentMeta)
                    .foregroundStyle(ThemePalette.textTertiary)
            }
            Text(AttachmentChipView.formatByteCount(fileSize))
                .font(Typography.attachmentMeta)
                .foregroundStyle(ThemePalette.textSecondary)
        }
        .padding(.horizontal, DesignMetrics.spacingMD)
        .padding(.vertical, DesignMetrics.spacingXS + 2)
        .background(
            Capsule(style: .continuous)
                .fill(ThemePalette.backgroundElevated.opacity(0.92))
        )
        .overlay(
            Capsule(style: .continuous)
                .strokeBorder(ThemePalette.borderSubtle, lineWidth: DesignMetrics.hairlineWidth)
        )
        .shadow(color: ThemePalette.shadow, radius: 6, x: 0, y: 2)
        .accessibilityIdentifier("imageViewer.metadataPill")
    }

    private nonisolated static let maxStaticThumbnailPixelSize: Int = 4096
    private nonisolated static let maxSingleFramePixelCount: Int = 100_000_000
    private nonisolated static let maxAnimatedFrameCount: Int = 120
    private nonisolated static let maxAnimatedFrameDimension: Int = 1024
    /// Total decoded pixel budget across all frames of an animated GIF/WebP (~128 MB RGBA max).
    private nonisolated static let maxTotalAnimatedPixels: Int = 32_000_000

    private func decodeImage() async {
        loadedImage = nil
        pixelSize = nil
        loadFailed = false

        let url = fileURL
        let result = await Self.loadUIImageOffMainActor(from: url)

        guard !Task.isCancelled else { return }
        if let image = result.0 {
            loadedImage = image
            pixelSize = result.1
            loadFailed = false
        } else {
            loadedImage = nil
            loadFailed = true
        }
    }

    /// Runs bounded, downsampled ImageIO decoding off the main actor using a structured, cancellable task.
    private nonisolated static func loadUIImageOffMainActor(from url: URL) async -> (UIImage?, CGSize?) {
        let decodeTask = Task.detached(priority: .userInitiated) { () -> (UIImage?, CGSize?) in
            Self.loadUIImage(from: url)
        }
        return await withTaskCancellationHandler {
            await decodeTask.value
        } onCancel: {
            decodeTask.cancel()
        }
    }

    private nonisolated static func loadUIImage(from url: URL) -> (UIImage?, CGSize?) {
        guard !Task.isCancelled else { return (nil, nil) }

        let sourceOptions: [CFString: Any] = [
            kCGImageSourceShouldCache: false
        ]
        guard let source = CGImageSourceCreateWithURL(url as CFURL, sourceOptions as CFDictionary) else {
            return (nil, nil)
        }

        let frameCount = CGImageSourceGetCount(source)
        guard frameCount > 0 else { return (nil, nil) }

        // Check declared pixel dimensions BEFORE decoding any bitmap to stop decompression bombs.
        let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        let rawWidth = (properties?[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue ?? 0
        let rawHeight = (properties?[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue ?? 0
        guard rawWidth > 0, rawHeight > 0 else { return (nil, nil) }

        let (singleFramePixels, overflow) = rawWidth.multipliedReportingOverflow(by: rawHeight)
        guard !overflow, singleFramePixels <= maxSingleFramePixelCount else {
            return (nil, nil)
        }

        let pixelDimensions = CGSize(width: rawWidth, height: rawHeight)

        // Animated GIF / APNG / WebP: downsample every frame and enforce a strict total-pixel budget.
        if frameCount > 1 {
            let cappedFrames = min(frameCount, maxAnimatedFrameCount)
            let targetPixelsPerFrame = max(maxTotalAnimatedPixels / max(cappedFrames, 1), 65_536)
            let aspectRatio = max(Double(rawWidth), 1.0) / max(Double(rawHeight), 1.0)
            let budgetLongEdge: Int
            if aspectRatio >= 1.0 {
                budgetLongEdge = Int(sqrt(Double(targetPixelsPerFrame) * aspectRatio))
            } else {
                budgetLongEdge = Int(sqrt(Double(targetPixelsPerFrame) / aspectRatio))
            }
            let maxDimension = max(
                128,
                min(max(rawWidth, rawHeight), min(maxAnimatedFrameDimension, budgetLongEdge))
            )

            let thumbOptions: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: maxDimension,
                kCGImageSourceShouldCacheImmediately: true,
            ]

            var frames: [UIImage] = []
            var totalDuration: Double = 0
            var decodedPixelsTotal: Int = 0
            frames.reserveCapacity(cappedFrames)

            for index in 0..<cappedFrames {
                if Task.isCancelled { return (nil, nil) }
                guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, index, thumbOptions as CFDictionary) else {
                    continue
                }
                let framePixels = cgImage.width * cgImage.height
                if decodedPixelsTotal > 0 && decodedPixelsTotal + framePixels > maxTotalAnimatedPixels {
                    break
                }
                decodedPixelsTotal += framePixels
                frames.append(UIImage(cgImage: cgImage))
                totalDuration += frameDuration(source: source, index: index)
            }

            guard !Task.isCancelled else { return (nil, nil) }
            if !frames.isEmpty {
                let animated = UIImage.animatedImage(with: frames, duration: max(totalDuration, 0.1))
                return (animated, pixelDimensions)
            }
        }

        // Static image: always decode through ImageIO thumbnail downsampling (never unbounded full decode).
        let maxStaticDimension = min(max(rawWidth, rawHeight), maxStaticThumbnailPixelSize)
        let staticOptions: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: max(1, maxStaticDimension),
            kCGImageSourceShouldCacheImmediately: true,
        ]

        if let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, staticOptions as CFDictionary) {
            return (UIImage(cgImage: cgImage), pixelDimensions)
        }

        return (nil, nil)
    }

    private nonisolated static func frameDuration(source: CGImageSource, index: Int) -> Double {
        guard let props = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any] else {
            return 0.1
        }
        if let gifProps = props[kCGImagePropertyGIFDictionary] as? [CFString: Any] {
            if let unclamped = gifProps[kCGImagePropertyGIFUnclampedDelayTime] as? Double, unclamped > 0.01 {
                return unclamped
            }
            if let clamped = gifProps[kCGImagePropertyGIFDelayTime] as? Double, clamped > 0.01 {
                return clamped
            }
        }
        return 0.1
    }
}

// MARK: - UIScrollView Pinch + Double-Tap Zoom Bridge

private struct ZoomableImageScrollView: UIViewRepresentable {
    let image: UIImage

    func makeUIView(context: Context) -> ImageZoomScrollContainer {
        let scrollView = ImageZoomScrollContainer()
        scrollView.setImage(image)
        return scrollView
    }

    func updateUIView(_ uiView: ImageZoomScrollContainer, context: Context) {
        uiView.setImage(image)
    }
}

@MainActor
private final class ImageZoomScrollContainer: UIScrollView, UIScrollViewDelegate {
    private let imageView = UIImageView()
    private var lastBoundsSize: CGSize = .zero

    override init(frame: CGRect) {
        super.init(frame: frame)
        delegate = self
        minimumZoomScale = 1.0
        maximumZoomScale = 6.0
        bouncesZoom = true
        showsHorizontalScrollIndicator = false
        showsVerticalScrollIndicator = false
        decelerationRate = .fast
        backgroundColor = .clear

        imageView.contentMode = .scaleAspectFit
        imageView.isUserInteractionEnabled = true
        addSubview(imageView)

        let doubleTap = UITapGestureRecognizer(target: self, action: #selector(handleDoubleTap(_:)))
        doubleTap.numberOfTapsRequired = 2
        addGestureRecognizer(doubleTap)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func setImage(_ image: UIImage) {
        guard imageView.image !== image else { return }
        imageView.image = image
        lastBoundsSize = .zero
        setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard bounds.width > 0, bounds.height > 0 else { return }

        if bounds.size != lastBoundsSize {
            lastBoundsSize = bounds.size
            fitImageToBounds()
        } else {
            centerImageView()
        }
    }

    private func fitImageToBounds() {
        zoomScale = 1.0
        guard let image = imageView.image, image.size.width > 0, image.size.height > 0 else {
            imageView.frame = bounds
            contentSize = bounds.size
            return
        }

        let padding: CGFloat = 16
        let availableWidth = max(bounds.width - padding * 2, 1)
        let availableHeight = max(bounds.height - padding * 2, 1)

        // Display crisp aspect-fit size up to available bounds (also gently upscale tiny icons so they are inspectable).
        let widthRatio = availableWidth / image.size.width
        let heightRatio = availableHeight / image.size.height
        let fitScale = min(widthRatio, heightRatio)
        let clampedScale = min(fitScale, 4.0)

        let fittedSize = CGSize(
            width: max(image.size.width * clampedScale, 1),
            height: max(image.size.height * clampedScale, 1)
        )
        imageView.frame = CGRect(origin: .zero, size: fittedSize)
        contentSize = fittedSize
        centerImageView()
    }

    private func centerImageView() {
        let offsetX = max((bounds.width - contentSize.width) * 0.5, 0)
        let offsetY = max((bounds.height - contentSize.height) * 0.5, 0)
        imageView.center = CGPoint(
            x: contentSize.width * 0.5 + offsetX,
            y: contentSize.height * 0.5 + offsetY
        )
    }

    @objc private func handleDoubleTap(_ gesture: UITapGestureRecognizer) {
        if zoomScale > minimumZoomScale + 0.05 {
            setZoomScale(minimumZoomScale, animated: true)
            return
        }

        let targetScale: CGFloat = min(2.5, maximumZoomScale)
        let tapPoint = gesture.location(in: imageView)
        let zoomWidth = bounds.width / targetScale
        let zoomHeight = bounds.height / targetScale
        let zoomRect = CGRect(
            x: tapPoint.x - zoomWidth * 0.5,
            y: tapPoint.y - zoomHeight * 0.5,
            width: zoomWidth,
            height: zoomHeight
        )
        zoom(to: zoomRect, animated: true)
    }

    // MARK: - UIScrollViewDelegate

    func viewForZooming(in scrollView: UIScrollView) -> UIView? {
        imageView
    }

    func scrollViewDidZoom(_ scrollView: UIScrollView) {
        centerImageView()
    }
}
