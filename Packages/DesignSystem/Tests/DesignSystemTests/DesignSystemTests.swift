import Foundation
import SwiftUI
import Testing
@testable import DesignSystem

#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

@Suite("ThemePalette & Color Tokens")
struct ThemePaletteTests {

    @Test("All required semantic tokens exist and resolve cleanly in Light and Dark modes")
    func allSemanticTokensResolveCleanly() {
        let requiredIDs: Set<String> = [
            "backgroundPrimary",
            "backgroundSecondary",
            "backgroundElevated",
            "sidebarBackground",
            "selectedRowBackground",
            "separator",
            "textPrimary",
            "textSecondary",
            "textTertiary",
            "accent",
            "accentSubtle",
            "unreadIndicator",
            "pinHighlight",
            "pinBackground",
            "badgeBackground",
            "badgeText",
            "swipeArchive",
            "swipeDelete",
            "swipeRead",
            "swipePin",
            "swipeMove",
            "destructive",
            "success",
            "warning",
            "toastBackground",
            "toastText",
            "trackerPillBackground",
            "trackerPillText",
        ]

        let registeredIDs = Set(ThemePalette.allSemanticTokens.map(\.id))
        #expect(registeredIDs.count == ThemePalette.allSemanticTokens.count, "Duplicate semantic token IDs detected")
        #expect(requiredIDs.isSubset(of: registeredIDs))

        for entry in ThemePalette.allSemanticTokens {
            for scheme in ThemeColorScheme.allCases {
                for highContrast in [false, true] {
                    let rgba = entry.token.resolved(for: scheme, highContrast: highContrast)
                    #expect((0.0...1.0).contains(rgba.red), "Invalid red for \(entry.id) in \(scheme)")
                    #expect((0.0...1.0).contains(rgba.green), "Invalid green for \(entry.id) in \(scheme)")
                    #expect((0.0...1.0).contains(rgba.blue), "Invalid blue for \(entry.id) in \(scheme)")
                    #expect((0.0...1.0).contains(rgba.alpha), "Invalid alpha for \(entry.id) in \(scheme)")
                    #expect(rgba.alpha > 0.0, "Non-clear semantic token \(entry.id) should have positive alpha")
                    #expect(!rgba.hexString.isEmpty)

                    _ = entry.token.color
                    _ = entry.token.color(for: scheme, highContrast: highContrast)
                }
            }

            #if canImport(UIKit)
            let lightUI = entry.token.uiColor(for: .light)
            let darkUI = entry.token.uiColor(for: .dark)
            var lr: CGFloat = 0, lg: CGFloat = 0, lb: CGFloat = 0, la: CGFloat = 0
            var dr: CGFloat = 0, dg: CGFloat = 0, db: CGFloat = 0, da: CGFloat = 0
            #expect(lightUI.getRed(&lr, green: &lg, blue: &lb, alpha: &la))
            #expect(darkUI.getRed(&dr, green: &dg, blue: &db, alpha: &da))
            #expect(abs(Double(lr) - entry.token.light.red) < 0.005)
            #expect(abs(Double(dr) - entry.token.dark.red) < 0.005)
            #elseif canImport(AppKit)
            let nsColor = entry.token.nsColor
            let lightAppearance = NSAppearance(named: .aqua)
            let darkAppearance = NSAppearance(named: .darkAqua)
            var lightResolved: NSColor?
            var darkResolved: NSColor?
            lightAppearance?.performAsCurrentDrawingAppearance {
                lightResolved = nsColor.usingColorSpace(.sRGB)
            }
            darkAppearance?.performAsCurrentDrawingAppearance {
                darkResolved = nsColor.usingColorSpace(.sRGB)
            }
            #expect(lightResolved != nil, "NSColor failed to resolve in light appearance for \(entry.id)")
            #expect(darkResolved != nil, "NSColor failed to resolve in dark appearance for \(entry.id)")
            if let lightResolved, let darkResolved {
                #expect(abs(Double(lightResolved.redComponent) - entry.token.light.red) < 0.01)
                #expect(abs(Double(darkResolved.redComponent) - entry.token.dark.red) < 0.01)
            }
            #endif
        }

        // Verify cached adaptive Color instances compare equal across repeated accesses
        #expect(ThemePalette.backgroundPrimary == ThemePalette.Tokens.backgroundPrimary.color)
        #expect(ThemePalette.accent == ThemePalette.Tokens.accent.color)

        // Verify distinct light vs dark surface polarity
        #expect(ThemePalette.Tokens.backgroundPrimary.light.relativeLuminance > 0.9)
        #expect(ThemePalette.Tokens.backgroundPrimary.dark.relativeLuminance < 0.05)
        #expect(ThemePalette.Tokens.textPrimary.light.relativeLuminance < 0.05)
        #expect(ThemePalette.Tokens.textPrimary.dark.relativeLuminance > 0.85)
    }

    @Test("All text and semantic pairs meet WCAG AA contrast across every surface in Light and Dark modes")
    func semanticContrastMeetsWCAGAA() {
        let surfaces: [(name: String, token: ColorToken)] = [
            ("backgroundPrimary", ThemePalette.Tokens.backgroundPrimary),
            ("backgroundSecondary", ThemePalette.Tokens.backgroundSecondary),
            ("backgroundElevated", ThemePalette.Tokens.backgroundElevated),
            ("selectedRowBackground", ThemePalette.Tokens.selectedRowBackground),
            ("pinBackground", ThemePalette.Tokens.pinBackground),
            ("sidebarBackground", ThemePalette.Tokens.sidebarBackground),
        ]

        // Every text level must pass WCAG AA on every surface in both normal and Increase Contrast modes
        for surface in surfaces {
            for scheme in ThemeColorScheme.allCases {
                for highContrast in [false, true] {
                    let bg = surface.token.resolved(for: scheme, highContrast: highContrast)
                    let primaryRatio = ThemePalette.Tokens.textPrimary.resolved(for: scheme, highContrast: highContrast).contrastRatio(with: bg)
                    let secondaryRatio = ThemePalette.Tokens.textSecondary.resolved(for: scheme, highContrast: highContrast).contrastRatio(with: bg)
                    let tertiaryRatio = ThemePalette.Tokens.textTertiary.resolved(for: scheme, highContrast: highContrast).contrastRatio(with: bg)

                    #expect(primaryRatio >= 7.0, "textPrimary on \(surface.name) (\(scheme), hc=\(highContrast)) = \(String(format: "%.2f", primaryRatio))")
                    #expect(secondaryRatio >= 4.5, "textSecondary on \(surface.name) (\(scheme), hc=\(highContrast)) = \(String(format: "%.2f", secondaryRatio))")
                    #expect(tertiaryRatio >= 4.5, "textTertiary on \(surface.name) (\(scheme), hc=\(highContrast)) = \(String(format: "%.2f", tertiaryRatio))")
                }
            }
        }

        let pairs: [(name: String, fg: ColorToken, bg: ColorToken, minRatio: Double)] = [
            ("accent on backgroundPrimary", ThemePalette.Tokens.accent, ThemePalette.Tokens.backgroundPrimary, 4.5),
            ("onAccent on accent", ThemePalette.Tokens.onAccent, ThemePalette.Tokens.accent, 4.5),
            ("pinHighlight on pinBackground", ThemePalette.Tokens.pinHighlight, ThemePalette.Tokens.pinBackground, 4.5),
            ("pinHighlight on backgroundPrimary", ThemePalette.Tokens.pinHighlight, ThemePalette.Tokens.backgroundPrimary, 4.5),
            ("badgeText on badgeBackground", ThemePalette.Tokens.badgeText, ThemePalette.Tokens.badgeBackground, 4.5),
            ("toastText on toastBackground", ThemePalette.Tokens.toastText, ThemePalette.Tokens.toastBackground, 7.0),
            ("toastAccent on toastBackground", ThemePalette.Tokens.toastAccent, ThemePalette.Tokens.toastBackground, 4.5),
            ("trackerPillText on trackerPillBackground", ThemePalette.Tokens.trackerPillText, ThemePalette.Tokens.trackerPillBackground, 4.5),
            ("offlineBannerText on offlineBannerBackground", ThemePalette.Tokens.offlineBannerText, ThemePalette.Tokens.offlineBannerBackground, 4.5),
            ("destructive on backgroundPrimary", ThemePalette.Tokens.destructive, ThemePalette.Tokens.backgroundPrimary, 4.5),
            ("success on backgroundPrimary", ThemePalette.Tokens.success, ThemePalette.Tokens.backgroundPrimary, 4.5),
            ("warning on backgroundPrimary", ThemePalette.Tokens.warning, ThemePalette.Tokens.backgroundPrimary, 4.5),
            ("onSwipeAction on swipeArchive", ThemePalette.Tokens.onSwipeAction, ThemePalette.Tokens.swipeArchive, 4.5),
            ("onSwipeAction on swipeDelete", ThemePalette.Tokens.onSwipeAction, ThemePalette.Tokens.swipeDelete, 4.5),
            ("onSwipeAction on swipeRead", ThemePalette.Tokens.onSwipeAction, ThemePalette.Tokens.swipeRead, 4.5),
            ("onSwipeAction on swipePin", ThemePalette.Tokens.onSwipeAction, ThemePalette.Tokens.swipePin, 4.5),
            ("onSwipeAction on swipeMove", ThemePalette.Tokens.onSwipeAction, ThemePalette.Tokens.swipeMove, 4.5),
        ]

        for pair in pairs {
            for scheme in ThemeColorScheme.allCases {
                for highContrast in [false, true] {
                    let fg = pair.fg.resolved(for: scheme, highContrast: highContrast)
                    let bg = pair.bg.resolved(for: scheme, highContrast: highContrast)
                    let ratio = fg.contrastRatio(with: bg)
                    #expect(
                        ratio >= pair.minRatio,
                        "\(pair.name) in \(scheme) (hc=\(highContrast)) has contrast \(String(format: "%.2f", ratio)), expected >= \(pair.minRatio)"
                    )
                }
            }
        }
    }

    @Test("Hex parsing, formatting, and non-finite clamping handle all edge cases safely")
    func hexParsingAndClamping() {
        let sixDigit = RGBAColor(hexString: "#0F6B7E")
        #expect(sixDigit == RGBAColor(hex: 0x0F6B7E))
        #expect(sixDigit?.hexString == "#0F6B7E")

        let noHash = RGBAColor(hexString: "  0f6b7e \n")
        #expect(noHash == sixDigit)

        let threeDigit = RGBAColor(hexString: "#F0A")
        #expect(threeDigit == RGBAColor(hex: 0xFF00AA))
        #expect(threeDigit?.hexString == "#FF00AA")

        let eightDigit = RGBAColor(hexString: "#11223380")
        #expect(eightDigit != nil)
        #expect(eightDigit?.hexString == "#11223380")
        if let eightDigit {
            #expect(abs(eightDigit.alpha - (128.0 / 255.0)) < 0.0001)
        }

        // Non-finite inputs must clamp safely without trapping in hexString
        let nanColor = RGBAColor(red: .nan, green: .infinity, blue: -.infinity, alpha: .nan)
        #expect(nanColor.red == 0.0)
        #expect(nanColor.green == 1.0)
        #expect(nanColor.blue == 0.0)
        #expect(nanColor.alpha == 0.0)
        #expect(nanColor.hexString == "#00FF0000")

        // Invalid hex inputs
        #expect(RGBAColor(hexString: "") == nil)
        #expect(RGBAColor(hexString: "#") == nil)
        #expect(RGBAColor(hexString: "#12") == nil)
        #expect(RGBAColor(hexString: "#12345") == nil)
        #expect(RGBAColor(hexString: "#1234567") == nil)
        #expect(RGBAColor(hexString: "#GGGGGG") == nil)
        #expect(RGBAColor(hexString: "not-a-color") == nil)
    }

    @Test("WCAG luminance and contrast calculations match specification")
    func contrastHelpersAccuracy() {
        let black = RGBAColor(hex: 0x000000)
        let white = RGBAColor(hex: 0xFFFFFF)

        #expect(abs(black.relativeLuminance - 0.0) < 0.0001)
        #expect(abs(white.relativeLuminance - 1.0) < 0.0001)
        #expect(abs(black.contrastRatio(with: white) - 21.0) < 0.001)
        #expect(abs(white.contrastRatio(with: black) - 21.0) < 0.001)
        #expect(abs(white.contrastRatio(with: white) - 1.0) < 0.001)
        #expect(black.meetsWCAGAA(against: white))
        #expect(!white.meetsWCAGAA(against: white))

        let halfBlack = black.withAlpha(0.5)
        let composited = halfBlack.composited(over: white)
        #expect(abs(composited.red - 0.5) < 0.001)
        #expect(abs(composited.alpha - 1.0) < 0.001)
    }

    @Test("Curated label palette has 12 distinct, WCAG-AA accessible pairs and wraps any index safely")
    func labelPaletteAndIndexWrapping() {
        let count = ThemePalette.labelColors.count
        #expect(count == 12)

        let ids = Set(ThemePalette.labelColors.map(\.id))
        let names = Set(ThemePalette.labelColors.map(\.name))
        #expect(ids.count == count)
        #expect(names.count == count)

        // Verify safe positive, negative, and extreme index wrapping
        #expect(ThemePalette.labelColor(at: 0) == ThemePalette.labelColors[0])
        #expect(ThemePalette.labelColor(at: count) == ThemePalette.labelColors[0])
        #expect(ThemePalette.labelColor(at: count + 3) == ThemePalette.labelColors[3])
        #expect(ThemePalette.labelColor(at: -1) == ThemePalette.labelColors[count - 1])
        #expect(ThemePalette.labelColor(at: -count) == ThemePalette.labelColors[0])
        #expect(ThemePalette.labelColor(at: -count - 2) == ThemePalette.labelColors[count - 2])
        _ = ThemePalette.labelColor(at: Int.max)
        _ = ThemePalette.labelColor(at: Int.min + 1)

        // Verify deterministic name mapping (case- & whitespace-insensitive)
        let workA = ThemePalette.labelColor(for: "Work")
        let workB = ThemePalette.labelColor(for: "  work  ")
        #expect(workA == workB)
        #expect(ThemePalette.labelColor(id: "teal")?.name == "Sapphire Teal")
        #expect(ThemePalette.labelColor(id: "gold")?.name == "Warm Ochre")
        #expect(ThemePalette.labelColor(id: "nonexistent") == nil)

        // Every label pill must meet WCAG AA contrast in BOTH Light and Dark mode
        for label in ThemePalette.labelColors {
            for scheme in ThemeColorScheme.allCases {
                let fg = label.foreground.resolved(for: scheme)
                let bg = label.background.resolved(for: scheme)
                let ratio = fg.contrastRatio(with: bg)
                #expect(
                    ratio >= 4.5,
                    "Label '\(label.id)' in \(scheme) mode has contrast \(String(format: "%.2f", ratio)), expected >= 4.5"
                )
            }
        }

        // Verify all 12 label colors are visually distinct (no near-duplicate pairs)
        for i in 0..<count {
            for j in (i + 1)..<count {
                let a = ThemePalette.labelColors[i]
                let b = ThemePalette.labelColors[j]
                let lightDistance = a.foreground.light.rgbDistance(to: b.foreground.light)
                let darkDistance = a.foreground.dark.rgbDistance(to: b.foreground.dark)
                #expect(
                    max(lightDistance, darkDistance) >= 0.12,
                    "Labels '\(a.id)' and '\(b.id)' are too close (light=\(lightDistance), dark=\(darkDistance))"
                )
            }
        }
    }

    @Test("ThemePalette.swift is the sole color definition source in Sources/DesignSystem")
    func themePaletteIsSoleColorSource() throws {
        let testFileURL = URL(fileURLWithPath: #filePath)
        let packageRoot = testFileURL
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let sourcesURL = packageRoot.appendingPathComponent("Sources/DesignSystem")

        let enumerator = FileManager.default.enumerator(
            at: sourcesURL,
            includingPropertiesForKeys: nil
        )
        var checkedFiles: [String] = []
        var violations: [String] = []

        let systemColors = "red|blue|green|orange|yellow|purple|pink|cyan|indigo|teal|mint|brown|white|black|gray|clear|primary|secondary|accentColor"
        let forbiddenPatterns: [(label: String, regex: String)] = [
            ("Direct SwiftUI Color(...) initializer", #"\bColor(?:\.init)?\s*\("#),
            ("Direct UIColor(...) initializer", #"\bUIColor(?:\.init)?\s*\("#),
            ("Direct NSColor(...) initializer", #"\bNSColor(?:\.init)?\s*\("#),
            ("Direct UIColor/NSColor static color", #"\b(?:UIColor|NSColor)\.\w+"#),
            ("Hardcoded SwiftUI system color", #"\bColor\.("# + systemColors + #")\b"#),
            ("Shorthand SwiftUI system color argument", #"(?:foregroundStyle|foregroundColor|fill|tint|background|shadow)\s*\([^)]*(?<![A-Za-z0-9_])\.("# + systemColors + #")\b"#),
            ("Color literal", #"#colorLiteral\b"#),
            ("Hex color literal outside ThemePalette", #"0x[0-9A-Fa-f]{6,8}\b"#),
        ]

        while let fileURL = enumerator?.nextObject() as? URL {
            guard fileURL.pathExtension == "swift" else { continue }
            guard fileURL.lastPathComponent != "ThemePalette.swift" else { continue }

            checkedFiles.append(fileURL.lastPathComponent)
            let content = try String(contentsOf: fileURL, encoding: .utf8)

            for pattern in forbiddenPatterns {
                let regex = try NSRegularExpression(pattern: pattern.regex)
                let range = NSRange(content.startIndex..., in: content)
                if regex.firstMatch(in: content, range: range) != nil {
                    violations.append("\(fileURL.lastPathComponent): matched \(pattern.label)")
                }
            }
        }

        #expect(!checkedFiles.isEmpty, "Expected to scan component Swift files outside ThemePalette.swift")
        #expect(violations.isEmpty, "Found color definitions outside ThemePalette.swift: \(violations.joined(separator: "; "))")
    }
}

@Suite("DesignSystem Components & Formatting")
struct DesignSystemComponentTests {

    @Test("AttachmentFileKind classifies extensions and MIME types accurately")
    func attachmentFileKindClassification() {
        #expect(AttachmentFileKind(filename: "invoice.PDF") == .pdf)
        #expect(AttachmentFileKind(filename: "proposal.docx") == .word)
        #expect(AttachmentFileKind(filename: "legacy.doc") == .word)
        #expect(AttachmentFileKind(filename: "budget.xlsx") == .excel)
        #expect(AttachmentFileKind(filename: "export.csv") == .excel)
        #expect(AttachmentFileKind(filename: "forwarded.eml") == .eml)
        #expect(AttachmentFileKind(filename: "photo.HEIC") == .image)
        #expect(AttachmentFileKind(filename: "diagram.svg") == .image)
        #expect(AttachmentFileKind(filename: "archive.tar.gz") == .generic)
        #expect(AttachmentFileKind(filename: "README") == .generic)

        #expect(AttachmentFileKind(fileExtension: ".pdf") == .pdf)
        #expect(AttachmentFileKind(fileExtension: "XLSX") == .excel)

        // MIME fallback applies ONLY when filename has no extension (never overrides .exe/.html)
        #expect(AttachmentFileKind(filename: "attachment", mimeType: "application/pdf") == .pdf)
        #expect(AttachmentFileKind(filename: "attachment", mimeType: "message/rfc822") == .eml)
        #expect(AttachmentFileKind(filename: "attachment", mimeType: "image/webp; name=pic") == .image)
        #expect(AttachmentFileKind(filename: "attachment", mimeType: "text/csv") == .excel)
        #expect(AttachmentFileKind(filename: "attachment", mimeType: "application/octet-stream") == .generic)
        #expect(AttachmentFileKind(filename: "invoice.exe", mimeType: "application/pdf") == .generic)
        #expect(AttachmentFileKind(filename: "page.html", mimeType: "application/pdf") == .generic)

        for kind in AttachmentFileKind.allCases {
            #expect(!kind.systemImage.isEmpty)
            #expect(!kind.accessibilityTypeName.isEmpty)
            #expect(kind.accentToken.light.alpha == 1.0)
            #expect(kind.accentToken.dark.alpha == 1.0)
        }
    }

    @Test("AttachmentChipView strips Unicode format/bidi spoofing, control characters, and empty names")
    @MainActor
    func attachmentFilenameBidiSanitization() {
        let spoofed = "invoice\u{202E}fdp.exe"
        let sanitized = AttachmentChipView.sanitizedFilename(spoofed)
        #expect(sanitized == "invoicefdp.exe")
        #expect(!sanitized.contains("\u{202E}"))

        let withFormatChars = " \u{2066}\u{FEFF}re\u{200B}po\u{00AD}rt\n\t\u{200F}.pdf\u{2069} "
        #expect(AttachmentChipView.sanitizedFilename(withFormatChars) == "report.pdf")

        // All-stripped or blank filenames fall back to a safe placeholder
        #expect(AttachmentChipView.sanitizedFilename("\u{202E}\u{200B}\n\t") == "Untitled attachment")
        #expect(AttachmentChipView.sanitizedFilename("   ") == "Untitled attachment")

        let chip = AttachmentChipView(filename: spoofed, byteCount: 4096, mimeType: "application/pdf")
        #expect(chip.filename == "invoicefdp.exe")
        #expect(chip.fileKind == .generic)
        #expect(chip.accessibilityID == "attachmentChip.invoicefdp.exe")
    }

    @Test("AttachmentDownloadState clamps progress and byte formatting handles zero/positive values")
    func attachmentDownloadStateAndFormatting() {
        #expect(AttachmentDownloadState.idle.clampedProgress == 0.0)
        #expect(AttachmentDownloadState.downloading(progress: -0.4).clampedProgress == 0.0)
        #expect(AttachmentDownloadState.downloading(progress: .nan).clampedProgress == 0.0)
        #expect(AttachmentDownloadState.downloading(progress: 0.65).clampedProgress == 0.65)
        #expect(AttachmentDownloadState.downloading(progress: 1.8).clampedProgress == 1.0)
        #expect(AttachmentDownloadState.downloaded.clampedProgress == 1.0)
        #expect(AttachmentDownloadState.failed.clampedProgress == 0.0)

        let zero = AttachmentChipView.formatByteCount(0)
        let negative = AttachmentChipView.formatByteCount(-10)
        let megabytes = AttachmentChipView.formatByteCount(1_500_000)
        #expect(!zero.isEmpty)
        #expect(zero == negative)
        #expect(zero.contains("0"))
        #expect(!megabytes.isEmpty)
        #expect(megabytes != zero)
    }

    @Test("Tracker pill, offline banner, and unread count badge format singular and plural copy cleanly")
    func statusFormattingHelpers() {
        #expect(TrackerBlockedPillView.formattedLabel(for: 0) == "No trackers detected")
        #expect(TrackerBlockedPillView.formattedLabel(for: -3) == "No trackers detected")
        #expect(TrackerBlockedPillView.formattedLabel(for: 1) == "1 tracker blocked")
        #expect(TrackerBlockedPillView.formattedLabel(for: 4) == "4 trackers blocked")

        #expect(OfflineBannerView.formattedMessage(queuedActionCount: 0) == "Offline — showing cached mail")
        #expect(OfflineBannerView.formattedMessage(queuedActionCount: 1) == "Offline — 1 change queued")
        #expect(OfflineBannerView.formattedMessage(queuedActionCount: 3) == "Offline — 3 changes queued")

        #expect(UnreadCountBadgeView.format(count: 0) == "0")
        #expect(UnreadCountBadgeView.format(count: 42) == "42")
        #expect(UnreadCountBadgeView.format(count: 1_200, maxDisplayCount: 999) == "999+")
        #expect(UnreadCountBadgeView.format(count: 5, maxDisplayCount: 0) == "1+")
        #expect(UnreadCountBadgeView.accessibilityText(count: 5, kind: .unread) == "5 unread")
        #expect(UnreadCountBadgeView.accessibilityText(count: 1, kind: .messageCount) == "1 message")
        #expect(UnreadCountBadgeView.accessibilityText(count: 4, kind: .messageCount) == "4 messages")
    }

    @Test("All DesignSystem SwiftUI components and Typography tokens instantiate cleanly")
    @MainActor
    func componentsInstantiateCleanly() {
        _ = Typography.sender(isUnread: true)
        _ = Typography.sender(isUnread: false)
        _ = Typography.subject(isUnread: true)
        _ = Typography.subject(isUnread: false)
        _ = Typography.previewSnippet
        _ = Typography.timestamp
        _ = Typography.sectionHeader
        _ = Typography.messageSubject
        _ = Typography.messageHeaderTitle
        _ = Typography.messageHeaderLabel
        _ = Typography.messageHeaderValue
        _ = Typography.labelPill
        _ = Typography.badge

        let labelPill = LabelPillView(title: "Receipts", colorIndex: 3)
        #expect(labelPill.accessibilityID == "labelPill.Receipts")

        let unreadDot = UnreadDotView(isUnread: true)
        #expect(unreadDot.accessibilityID == "unreadDot")

        let pinBadge = PinBadgeView(style: .pill(title: "Pinned"))
        #expect(pinBadge.accessibilityID == "pinBadge")

        let countBadge = UnreadCountBadgeView(count: 3, kind: .messageCount)
        #expect(countBadge.accessibilityDescription == "3 messages")

        let chip = AttachmentChipView(
            filename: "report.pdf",
            byteCount: 245_760,
            downloadState: .downloading(progress: 0.45)
        )
        #expect(chip.fileKind == .pdf)
        #expect(chip.accessibilityID == "attachmentChip.report.pdf")

        let firstToastID = UUID()
        let secondToastID = UUID()
        let toastA = UndoToastView(
            presentationID: firstToastID,
            message: "Conversation archived",
            staticProgress: 0.5,
            onUndo: {}
        )
        let toastB = UndoToastView(
            presentationID: secondToastID,
            message: "Conversation archived",
            staticProgress: 0.5,
            onUndo: {}
        )
        #expect(toastA.presentationID != toastB.presentationID)
        #expect(toastA.accessibilityID == "undoToast")

        let trackerPill = TrackerBlockedPillView(blockedCount: 2)
        #expect(trackerPill.title == "2 trackers blocked")
        #expect(trackerPill.accessibilityID == "trackerBlockedPill")

        let emptyView = EmptyMailboxView.inboxZero()
        #expect(emptyView.accessibilityID == "emptyMailboxView.inbox")

        let offlineBanner = OfflineBannerView(queuedActionCount: 2)
        #expect(offlineBanner.displayMessage == "Offline — 2 changes queued")

        let preview = ThemePreviewView()
        #expect(preview.accessibilityID == "themePreviewView")
    }
}
