import Foundation
import SwiftUI

/// Categorized email attachment type driving icon and semantic tinting.
public enum AttachmentFileKind: String, Sendable, CaseIterable, Hashable {
    case pdf
    case word
    case excel
    case eml
    case image
    case generic

    /// Infers the attachment kind from a filename's extension.
    /// Falls back to `mimeType` ONLY when the filename has no extension so an attacker's MIME header
    /// cannot disguise an executable or unknown extension (e.g. `invoice.exe`) as a trusted document.
    public init(filename: String, mimeType: String? = nil) {
        let safeName = AttachmentChipView.sanitizedFilename(filename)
        let ext = (safeName as NSString).pathExtension.lowercased()
        if !ext.isEmpty {
            self = Self.fromExtension(ext)
            return
        }
        if let mimeType {
            self = Self.fromMIMEType(mimeType)
            return
        }
        self = .generic
    }

    /// Infers the attachment kind from a bare file extension (with or without leading dot).
    public init(fileExtension: String) {
        let normalized = AttachmentChipView.sanitizedFilename(fileExtension)
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .trimmingCharacters(in: CharacterSet(charactersIn: "."))
        self = Self.fromExtension(normalized)
    }

    /// SF Symbol name representing this file kind.
    public var systemImage: String {
        switch self {
        case .pdf: "doc.richtext.fill"
        case .word: "doc.text.fill"
        case .excel: "tablecells.fill"
        case .eml: "envelope.fill"
        case .image: "photo.fill"
        case .generic: "paperclip"
        }
    }

    /// Short human-readable kind name for accessibility.
    public var accessibilityTypeName: String {
        switch self {
        case .pdf: "PDF document"
        case .word: "Word document"
        case .excel: "Spreadsheet"
        case .eml: "Email message"
        case .image: "Image"
        case .generic: "Attachment"
        }
    }

    /// Semantic icon tint token sourced exclusively from `ThemePalette`.
    public var accentToken: ColorToken {
        switch self {
        case .pdf: ThemePalette.Tokens.attachmentPDF
        case .word: ThemePalette.Tokens.attachmentWord
        case .excel: ThemePalette.Tokens.attachmentExcel
        case .eml: ThemePalette.Tokens.attachmentEML
        case .image: ThemePalette.Tokens.attachmentImage
        case .generic: ThemePalette.Tokens.attachmentGeneric
        }
    }

    private static func fromExtension(_ ext: String) -> AttachmentFileKind {
        switch ext {
        case "pdf":
            return .pdf
        case "doc", "docx", "rtf", "pages":
            return .word
        case "xls", "xlsx", "csv", "numbers":
            return .excel
        case "eml", "msg":
            return .eml
        case "png", "jpg", "jpeg", "heic", "heif", "gif", "webp", "svg", "tif", "tiff", "bmp":
            return .image
        default:
            return .generic
        }
    }

    private static func fromMIMEType(_ mimeType: String) -> AttachmentFileKind {
        let lower = mimeType
            .split(separator: ";")
            .first?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased() ?? ""

        if lower == "application/pdf" {
            return .pdf
        }
        if lower.contains("wordprocessingml") || lower == "application/msword" || lower == "application/rtf" {
            return .word
        }
        if lower.contains("spreadsheetml") || lower == "application/vnd.ms-excel" || lower == "text/csv" {
            return .excel
        }
        if lower == "message/rfc822" || lower == "application/vnd.ms-outlook" {
            return .eml
        }
        if lower.hasPrefix("image/") {
            return .image
        }
        return .generic
    }
}

/// Download progress state rendered in `AttachmentChipView`.
public enum AttachmentDownloadState: Sendable, Hashable, Equatable {
    case idle
    case downloading(progress: Double)
    case downloaded
    case failed

    /// Progress clamped to `[0, 1]` when downloading.
    public var clampedProgress: Double {
        switch self {
        case .downloading(let progress):
            guard progress.isFinite else { return 0.0 }
            return min(max(progress, 0.0), 1.0)
        case .downloaded:
            return 1.0
        case .idle, .failed:
            return 0.0
        }
    }
}

/// Compact email attachment chip showing file-type icon, bidi-sanitized filename, size, and download progress ring.
public struct AttachmentChipView: View {
    public let filename: String
    public let byteCount: Int64
    public let fileKind: AttachmentFileKind
    public let downloadState: AttachmentDownloadState
    public let accessibilityID: String
    public let onTap: (() -> Void)?

    @ScaledMetric(relativeTo: .body) private var iconBoxSize: CGFloat = 24
    @ScaledMetric(relativeTo: .subheadline) private var progressRingSize: CGFloat = DesignMetrics.progressRingSize

    public init(
        filename: String,
        byteCount: Int64,
        mimeType: String? = nil,
        fileKind: AttachmentFileKind? = nil,
        downloadState: AttachmentDownloadState = .idle,
        accessibilityIdentifier: String? = nil,
        onTap: (() -> Void)? = nil
    ) {
        let safeName = Self.sanitizedFilename(filename)
        self.filename = safeName
        self.byteCount = byteCount
        self.fileKind = fileKind ?? AttachmentFileKind(filename: safeName, mimeType: mimeType)
        self.downloadState = downloadState
        self.accessibilityID = accessibilityIdentifier ?? "attachmentChip.\(safeName)"
        self.onTap = onTap
    }

    public var formattedSize: String {
        Self.formatByteCount(byteCount)
    }

    /// Strips all Unicode format characters (bidi overrides/isolates, zero-width joiners/spaces,
    /// soft hyphens, BOM, tag characters) and control characters from untrusted attachment filenames
    /// to prevent extension spoofing, falling back to `"Untitled attachment"` if nothing remains.
    nonisolated public static func sanitizedFilename(_ raw: String) -> String {
        let filteredScalars = raw.unicodeScalars.filter { scalar in
            let category = scalar.properties.generalCategory
            if category == .format || category == .control {
                return false
            }
            return true
        }
        let cleaned = String(String.UnicodeScalarView(filteredScalars))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty ? "Untitled attachment" : cleaned
    }

    /// Formats a byte count in a compact human-readable representation (e.g. `"0 bytes"`, `"248 KB"`, `"1.5 MB"`).
    nonisolated public static func formatByteCount(_ byteCount: Int64) -> String {
        let clamped = max(byteCount, 0)
        return clamped.formatted(
            .byteCount(
                style: .file,
                allowedUnits: [.bytes, .kb, .mb, .gb],
                spellsOutZero: false
            )
        )
    }

    public var body: some View {
        if let onTap {
            Button(action: onTap) {
                chipContent
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text(accessibilityDescription))
            .accessibilityValue(Text(accessibilityStatusValue))
            .accessibilityHint(Text(accessibilityHintText))
            .accessibilityIdentifier(accessibilityID)
        } else {
            chipContent
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(Text(accessibilityDescription))
                .accessibilityValue(Text(accessibilityStatusValue))
                .accessibilityIdentifier(accessibilityID)
        }
    }

    private var accessibilityDescription: String {
        "\(fileKind.accessibilityTypeName): \(filename), \(formattedSize)"
    }

    private var chipContent: some View {
        HStack(spacing: DesignMetrics.spacingSM) {
            Image(systemName: fileKind.systemImage)
                .font(.body.weight(.medium))
                .foregroundStyle(fileKind.accentToken.color)
                .frame(width: iconBoxSize, height: iconBoxSize)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: DesignMetrics.spacingXXS) {
                Text(filename)
                    .font(Typography.attachmentName)
                    .foregroundStyle(ThemePalette.textPrimary)
                    .lineLimit(1)
                    .truncationMode(.middle)

                Text(formattedSize)
                    .font(Typography.attachmentMeta)
                    .foregroundStyle(ThemePalette.textTertiary)
                    .lineLimit(1)
            }

            trailingIndicator
        }
        .padding(.horizontal, DesignMetrics.spacingMD)
        .padding(.vertical, DesignMetrics.spacingSM)
        .frame(minHeight: DesignMetrics.minimumTapTarget)
        .background(
            RoundedRectangle(cornerRadius: DesignMetrics.radiusMD, style: .continuous)
                .fill(ThemePalette.backgroundSecondary)
        )
        .overlay(
            RoundedRectangle(cornerRadius: DesignMetrics.radiusMD, style: .continuous)
                .strokeBorder(ThemePalette.borderSubtle, lineWidth: DesignMetrics.hairlineWidth)
        )
        .contentShape(RoundedRectangle(cornerRadius: DesignMetrics.radiusMD, style: .continuous))
    }

    @ViewBuilder
    private var trailingIndicator: some View {
        switch downloadState {
        case .idle:
            Image(systemName: "arrow.down.circle")
                .font(.subheadline)
                .foregroundStyle(ThemePalette.textTertiary)
                .accessibilityHidden(true)

        case .downloading:
            let progress = downloadState.clampedProgress
            ZStack {
                Circle()
                    .stroke(
                        ThemePalette.separator,
                        lineWidth: DesignMetrics.progressRingLineWidth
                    )
                Circle()
                    .trim(from: 0, to: progress)
                    .stroke(
                        ThemePalette.accent,
                        style: StrokeStyle(
                            lineWidth: DesignMetrics.progressRingLineWidth,
                            lineCap: .round
                        )
                    )
                    .rotationEffect(.degrees(-90))
            }
            .frame(width: progressRingSize, height: progressRingSize)
            .accessibilityHidden(true)

        case .downloaded:
            Image(systemName: "checkmark.circle.fill")
                .font(.subheadline)
                .foregroundStyle(ThemePalette.success)
                .accessibilityHidden(true)

        case .failed:
            Image(systemName: "exclamationmark.circle.fill")
                .font(.subheadline)
                .foregroundStyle(ThemePalette.destructive)
                .accessibilityHidden(true)
        }
    }

    private var accessibilityStatusValue: String {
        switch downloadState {
        case .idle:
            return "Not downloaded"
        case .downloading:
            let percent = Int((downloadState.clampedProgress * 100).rounded())
            return "Downloading \(percent) percent"
        case .downloaded:
            return "Downloaded"
        case .failed:
            return "Download failed"
        }
    }

    private var accessibilityHintText: String {
        switch downloadState {
        case .idle:
            return "Activates download"
        case .downloading:
            return "Download in progress"
        case .downloaded:
            return "Opens attachment"
        case .failed:
            return "Retries download"
        }
    }
}
