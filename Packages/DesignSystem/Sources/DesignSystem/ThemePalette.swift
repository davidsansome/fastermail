import Foundation
import SwiftUI

#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

// MARK: - Appearance Scheme

/// Explicit color scheme representation for resolving adaptive tokens outside a live UI trait collection.
public enum ThemeColorScheme: String, Sendable, CaseIterable, Hashable {
    case light
    case dark
}

// MARK: - RGBA Color Value

/// Platform-independent sRGB color definition with hex parsing and WCAG 2.1 contrast helpers.
/// All concrete color values in Fastermail are constructed exclusively within `ThemePalette.swift`.
public struct RGBAColor: Sendable, Hashable, Equatable {
    public let red: Double
    public let green: Double
    public let blue: Double
    public let alpha: Double

    /// Creates a color from normalized sRGB components clamped to `[0, 1]` (non-finite values resolve to `0` or `1`).
    public init(red: Double, green: Double, blue: Double, alpha: Double = 1.0) {
        self.red = Self.clamp(red)
        self.green = Self.clamp(green)
        self.blue = Self.clamp(blue)
        self.alpha = Self.clamp(alpha)
    }

    /// Creates a color from a 24-bit RGB hex integer (`0xRRGGBB`) and optional alpha.
    public init(hex: UInt32, alpha: Double = 1.0) {
        let r = Double((hex >> 16) & 0xFF) / 255.0
        let g = Double((hex >> 8) & 0xFF) / 255.0
        let b = Double(hex & 0xFF) / 255.0
        self.init(red: r, green: g, blue: b, alpha: alpha)
    }

    /// Parses `#RGB`, `RGB`, `#RRGGBB`, `RRGGBB`, `#RRGGBBAA`, or `RRGGBBAA` hex strings.
    public init?(hexString: String) {
        let trimmed = hexString.trimmingCharacters(in: .whitespacesAndNewlines)
        let stripped = trimmed.hasPrefix("#") ? String(trimmed.dropFirst()) : trimmed
        guard !stripped.isEmpty else { return nil }

        let expanded: String
        switch stripped.count {
        case 3:
            expanded = stripped.map { "\($0)\($0)" }.joined() + "FF"
        case 6:
            expanded = stripped + "FF"
        case 8:
            expanded = stripped
        default:
            return nil
        }

        guard let value = UInt64(expanded, radix: 16), expanded.allSatisfy(\.isHexDigit) else {
            return nil
        }

        let r = Double((value >> 24) & 0xFF) / 255.0
        let g = Double((value >> 16) & 0xFF) / 255.0
        let b = Double((value >> 8) & 0xFF) / 255.0
        let a = Double(value & 0xFF) / 255.0
        self.init(red: r, green: g, blue: b, alpha: a)
    }

    /// Uppercase `#RRGGBB` string when fully opaque, or `#RRGGBBAA` when translucent.
    public var hexString: String {
        let r = Int((red * 255.0).rounded())
        let g = Int((green * 255.0).rounded())
        let b = Int((blue * 255.0).rounded())
        let a = Int((alpha * 255.0).rounded())
        if a == 255 {
            return String(format: "#%02X%02X%02X", r, g, b)
        }
        return String(format: "#%02X%02X%02X%02X", r, g, b, a)
    }

    /// Returns a copy with a different alpha channel.
    public func withAlpha(_ alpha: Double) -> RGBAColor {
        RGBAColor(red: red, green: green, blue: blue, alpha: alpha)
    }

    /// WCAG 2.1 relative luminance in `[0, 1]`.
    public var relativeLuminance: Double {
        let r = Self.linearize(red)
        let g = Self.linearize(green)
        let b = Self.linearize(blue)
        return 0.2126 * r + 0.7152 * g + 0.0722 * b
    }

    /// WCAG 2.1 contrast ratio between `self` and an opaque `other` background color in `[1, 21]`.
    /// When `self` is translucent, it is alpha-composited over `other` before computing luminance.
    public func contrastRatio(with other: RGBAColor) -> Double {
        let foreground = alpha < 1.0 ? composited(over: other) : self
        let l1 = max(foreground.relativeLuminance, other.relativeLuminance)
        let l2 = min(foreground.relativeLuminance, other.relativeLuminance)
        return (l1 + 0.05) / (l2 + 0.05)
    }

    /// Alpha-composites `self` over an opaque background color (`background.alpha` is treated as `1.0`).
    public func composited(over background: RGBAColor) -> RGBAColor {
        let inv = 1.0 - alpha
        return RGBAColor(
            red: red * alpha + background.red * inv,
            green: green * alpha + background.green * inv,
            blue: blue * alpha + background.blue * inv,
            alpha: 1.0
        )
    }

    /// Euclidean RGB distance in `[0, sqrt(3)]` useful for verifying visual separation between palette entries.
    public func rgbDistance(to other: RGBAColor) -> Double {
        let dr = red - other.red
        let dg = green - other.green
        let db = blue - other.blue
        return sqrt(dr * dr + dg * dg + db * db)
    }

    /// Returns `true` when contrast ratio meets WCAG 2.1 AA (`>= 4.5` normal, `>= 3.0` large text).
    public func meetsWCAGAA(against background: RGBAColor, largeText: Bool = false) -> Bool {
        contrastRatio(with: background) >= (largeText ? 3.0 : 4.5)
    }

    /// Concrete SwiftUI `Color` for this static RGBA value.
    public var swiftUIColor: Color {
        Color(.sRGB, red: red, green: green, blue: blue, opacity: alpha)
    }

    #if canImport(UIKit)
    /// Concrete `UIColor` for this static RGBA value.
    public var uiColor: UIColor {
        UIColor(red: red, green: green, blue: blue, alpha: alpha)
    }
    #elseif canImport(AppKit)
    /// Concrete `NSColor` for this static RGBA value.
    public var nsColor: NSColor {
        NSColor(srgbRed: red, green: green, blue: blue, alpha: alpha)
    }
    #endif

    private static func clamp(_ value: Double) -> Double {
        guard !value.isNaN else { return 0.0 }
        if value == .infinity { return 1.0 }
        if value == -.infinity { return 0.0 }
        return min(max(value, 0.0), 1.0)
    }

    private static func linearize(_ channel: Double) -> Double {
        if channel <= 0.04045 {
            return channel / 12.92
        }
        return pow((channel + 0.055) / 1.055, 2.4)
    }
}

// MARK: - Adaptive Color Token

/// A semantic Light/Dark (and optional Increase Contrast) color pair backed by a single definition
/// with cached adaptive SwiftUI `Color` and UIKit/AppKit dynamic provider instances.
public struct ColorToken: Sendable, Hashable, Equatable {
    public let light: RGBAColor
    public let dark: RGBAColor
    public let highContrastLight: RGBAColor?
    public let highContrastDark: RGBAColor?

    /// Cached adaptive SwiftUI `Color` automatically tracking appearance and Increase Contrast.
    public let color: Color

    #if canImport(UIKit)
    /// Cached adaptive `UIColor` dynamic provider for zero-allocation 120Hz UIKit rendering.
    public let uiColor: UIColor
    #elseif canImport(AppKit)
    /// Cached adaptive `NSColor` dynamic provider on macOS.
    public let nsColor: NSColor
    #endif

    public init(
        light: RGBAColor,
        dark: RGBAColor,
        highContrastLight: RGBAColor? = nil,
        highContrastDark: RGBAColor? = nil
    ) {
        self.light = light
        self.dark = dark
        self.highContrastLight = highContrastLight
        self.highContrastDark = highContrastDark

        #if canImport(UIKit)
        let hcLight = highContrastLight
        let hcDark = highContrastDark
        let dynamicUI = UIColor { traits in
            let isDark = traits.userInterfaceStyle == .dark
            let isHighContrast = traits.accessibilityContrast == .high
            if isDark {
                return (isHighContrast ? (hcDark ?? dark) : dark).uiColor
            } else {
                return (isHighContrast ? (hcLight ?? light) : light).uiColor
            }
        }
        self.uiColor = dynamicUI
        self.color = Color(uiColor: dynamicUI)
        #elseif canImport(AppKit)
        let hcLight = highContrastLight
        let hcDark = highContrastDark
        let dynamicNS = NSColor(name: nil) { appearance in
            let match = appearance.bestMatch(from: [
                .accessibilityHighContrastDarkAqua,
                .accessibilityHighContrastAqua,
                .darkAqua,
                .aqua,
            ])
            switch match {
            case .accessibilityHighContrastDarkAqua:
                return (hcDark ?? dark).nsColor
            case .accessibilityHighContrastAqua:
                return (hcLight ?? light).nsColor
            case .darkAqua:
                return dark.nsColor
            default:
                return light.nsColor
            }
        }
        self.nsColor = dynamicNS
        self.color = Color(nsColor: dynamicNS)
        #else
        self.color = light.swiftUIColor
        #endif
    }

    public init(
        lightHex: UInt32,
        darkHex: UInt32,
        lightAlpha: Double = 1.0,
        darkAlpha: Double = 1.0,
        highContrastLightHex: UInt32? = nil,
        highContrastDarkHex: UInt32? = nil
    ) {
        self.init(
            light: RGBAColor(hex: lightHex, alpha: lightAlpha),
            dark: RGBAColor(hex: darkHex, alpha: darkAlpha),
            highContrastLight: highContrastLightHex.map { RGBAColor(hex: $0, alpha: lightAlpha) },
            highContrastDark: highContrastDarkHex.map { RGBAColor(hex: $0, alpha: darkAlpha) }
        )
    }

    public static func == (lhs: ColorToken, rhs: ColorToken) -> Bool {
        lhs.light == rhs.light
            && lhs.dark == rhs.dark
            && lhs.highContrastLight == rhs.highContrastLight
            && lhs.highContrastDark == rhs.highContrastDark
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(light)
        hasher.combine(dark)
        hasher.combine(highContrastLight)
        hasher.combine(highContrastDark)
    }

    /// Resolves the concrete `RGBAColor` for the given scheme and contrast preference.
    public func resolved(for scheme: ThemeColorScheme, highContrast: Bool = false) -> RGBAColor {
        switch scheme {
        case .light:
            return highContrast ? (highContrastLight ?? light) : light
        case .dark:
            return highContrast ? (highContrastDark ?? dark) : dark
        }
    }

    /// Returns a non-adaptive SwiftUI `Color` fixed to a specific light or dark scheme (useful for previews).
    public func color(for scheme: ThemeColorScheme, highContrast: Bool = false) -> Color {
        resolved(for: scheme, highContrast: highContrast).swiftUIColor
    }

    #if canImport(UIKit)
    /// Resolves `UIColor` for an explicit `UIUserInterfaceStyle` and optional contrast preference.
    public func uiColor(
        for style: UIUserInterfaceStyle,
        contrast: UIAccessibilityContrast = .normal
    ) -> UIColor {
        resolved(
            for: style == .dark ? .dark : .light,
            highContrast: contrast == .high
        ).uiColor
    }

    /// Resolves `UIColor` against an existing `UITraitCollection`.
    public func uiColor(for traitCollection: UITraitCollection) -> UIColor {
        uiColor.resolvedColor(with: traitCollection)
    }
    #endif
}

// MARK: - Named Token & Label Color Token

/// Metadata pairing a human-readable token name with its adaptive `ColorToken`.
public struct NamedColorToken: Sendable, Hashable, Equatable, Identifiable {
    public let id: String
    public let name: String
    public let category: Category
    public let token: ColorToken

    public enum Category: String, Sendable, CaseIterable, Hashable {
        case surfaces = "Surfaces"
        case typography = "Typography"
        case accents = "Accents & Status"
        case swipeActions = "Swipe Actions"
        case chrome = "Chrome & Privacy"
        case attachments = "Attachments"
    }

    public init(id: String, name: String, category: Category, token: ColorToken) {
        self.id = id
        self.name = name
        self.category = category
        self.token = token
    }
}

/// Curated label/folder pill color triad (tinted fill, legible foreground, crisp border) for both Light & Dark mode.
public struct LabelColorToken: Sendable, Hashable, Equatable, Identifiable {
    public let id: String
    public let name: String
    public let background: ColorToken
    public let foreground: ColorToken
    public let border: ColorToken

    public init(
        id: String,
        name: String,
        background: ColorToken,
        foreground: ColorToken,
        border: ColorToken
    ) {
        self.id = id
        self.name = name
        self.background = background
        self.foreground = foreground
        self.border = border
    }
}

// MARK: - ThemePalette (Single Source of Truth for ALL Fastermail Colors)

/// Central, self-contained color palette for the entire Fastermail app.
///
/// Swap the values in `ThemePalette.Tokens` and `ThemePalette.labelColors` to re-skin the entire app.
/// No other file in `DesignSystem` (or app modules) should declare raw hex values or `Color(...)` literals.
///
/// Aesthetic direction:
/// - **Light mode:** Warm alabaster paper (`#FCFCFB`), refined stone surfaces (`#F4F3F0` / `#EFECE7`),
///   deep charcoal ink (`#161B22`), and crisp sapphire-teal accent (`#0F6B7E`) with warm amber pins (`#9A5800`).
/// - **Dark mode:** Deep obsidian-graphite (`#111418`), layered ink surfaces (`#1A1F26` / `#222933`),
///   soft alabaster text (`#F0F3F6`), luminous cyan-sapphire accent (`#38B2C8`), and glowing amber pins (`#F0A83C`).
public enum ThemePalette: Sendable {

    // MARK: - Canonical Adaptive ColorTokens

    /// All raw Light/Dark `ColorToken` definitions live exclusively in this namespace.
    public enum Tokens: Sendable {
        // Surfaces
        public static let backgroundPrimary = ColorToken(
            lightHex: 0xFCFCFB, darkHex: 0x111418,
            highContrastLightHex: 0xFFFFFF, highContrastDarkHex: 0x0A0C0F
        )
        public static let backgroundSecondary = ColorToken(
            lightHex: 0xF4F3F0, darkHex: 0x1A1F26,
            highContrastLightHex: 0xECEBE7, highContrastDarkHex: 0x14181E
        )
        public static let backgroundElevated = ColorToken(
            lightHex: 0xFFFFFF, darkHex: 0x222933,
            highContrastLightHex: 0xFFFFFF, highContrastDarkHex: 0x1C222B
        )
        public static let sidebarBackground = ColorToken(
            lightHex: 0xEFECE7, darkHex: 0x0D1014,
            highContrastLightHex: 0xE7E3DC, highContrastDarkHex: 0x07090C
        )
        public static let selectedRowBackground = ColorToken(
            lightHex: 0xE2EFF2, darkHex: 0x19313B,
            highContrastLightHex: 0xD2E8EE, highContrastDarkHex: 0x1D3B47
        )
        public static let separator = ColorToken(
            lightHex: 0xE2DFD9, darkHex: 0x2A323D,
            highContrastLightHex: 0xB8B3AA, highContrastDarkHex: 0x485464
        )
        public static let borderSubtle = ColorToken(
            lightHex: 0xDAD7D0, darkHex: 0x333D4A,
            highContrastLightHex: 0x99948B, highContrastDarkHex: 0x586678
        )
        public static let shadow = ColorToken(lightHex: 0x0D1117, darkHex: 0x000000, lightAlpha: 0.14, darkAlpha: 0.42)
        public static let clear = ColorToken(lightHex: 0x000000, darkHex: 0x000000, lightAlpha: 0.0, darkAlpha: 0.0)

        // Typography (calibrated for WCAG AA >= 4.5:1 across all surfaces including selected rows & sidebar)
        public static let textPrimary = ColorToken(
            lightHex: 0x161B22, darkHex: 0xF0F3F6,
            highContrastLightHex: 0x000000, highContrastDarkHex: 0xFFFFFF
        )
        public static let textSecondary = ColorToken(
            lightHex: 0x4B545F, darkHex: 0xAAB6C3,
            highContrastLightHex: 0x2B333C, highContrastDarkHex: 0xCFD8E3
        )
        public static let textTertiary = ColorToken(
            lightHex: 0x5A626C, darkHex: 0x94A2B0,
            highContrastLightHex: 0x3D454F, highContrastDarkHex: 0xBAC6D4
        )

        // Accents & Status
        public static let accent = ColorToken(
            lightHex: 0x0F6B7E, darkHex: 0x38B2C8,
            highContrastLightHex: 0x0A5161, highContrastDarkHex: 0x5CD0E6
        )
        public static let accentSubtle = ColorToken(lightHex: 0xE2F2F5, darkHex: 0x15313A)
        public static let onAccent = ColorToken(lightHex: 0xFFFFFF, darkHex: 0x081A1F)
        /// Behind sender pictures in both modes, as logos with transparent areas expect white.
        public static let senderPictureBackground = ColorToken(lightHex: 0xFFFFFF, darkHex: 0xFFFFFF)
        public static let unreadIndicator = ColorToken(
            lightHex: 0x0F6B7E, darkHex: 0x38B2C8,
            highContrastLightHex: 0x0A5161, highContrastDarkHex: 0x5CD0E6
        )
        public static let pinHighlight = ColorToken(
            lightHex: 0x9A5800, darkHex: 0xF0A83C,
            highContrastLightHex: 0x7A4400, highContrastDarkHex: 0xFFBE55
        )
        public static let pinBackground = ColorToken(lightHex: 0xFDF6E7, darkHex: 0x251E12)
        public static let badgeBackground = ColorToken(lightHex: 0xE5E9EE, darkHex: 0x27313D)
        public static let badgeText = ColorToken(
            lightHex: 0x25303C, darkHex: 0xDCE3EB,
            highContrastLightHex: 0x0E151C, highContrastDarkHex: 0xFFFFFF
        )

        // Swipe Actions (all calibrated >= 4.5:1 with `onSwipeAction` white labels in both Light & Dark)
        public static let swipeArchive = ColorToken(lightHex: 0x1C7854, darkHex: 0x1B7552)
        public static let swipeDelete = ColorToken(lightHex: 0xC23535, darkHex: 0xC43737)
        public static let swipeRead = ColorToken(lightHex: 0x0F6B7E, darkHex: 0x157286)
        public static let swipePin = ColorToken(lightHex: 0xA25800, darkHex: 0x9C5500)
        public static let swipeMove = ColorToken(lightHex: 0x5848A6, darkHex: 0x6453B5)
        public static let onSwipeAction = ColorToken(lightHex: 0xFFFFFF, darkHex: 0xFFFFFF)

        // Semantic Status
        public static let destructive = ColorToken(
            lightHex: 0xC23535, darkHex: 0xF26868,
            highContrastLightHex: 0x9E2121, highContrastDarkHex: 0xFF8A8A
        )
        public static let success = ColorToken(
            lightHex: 0x1C7854, darkHex: 0x45BE8C,
            highContrastLightHex: 0x125C3E, highContrastDarkHex: 0x6CE0AE
        )
        public static let warning = ColorToken(
            lightHex: 0x9A5800, darkHex: 0xF0A83C,
            highContrastLightHex: 0x7A4400, highContrastDarkHex: 0xFFBE55
        )

        // Chrome, Toast, Privacy & Offline Banner
        public static let toastBackground = ColorToken(lightHex: 0x1A212B, darkHex: 0x28313D)
        public static let toastText = ColorToken(lightHex: 0xF5F7FA, darkHex: 0xF5F7FA)
        public static let toastAccent = ColorToken(lightHex: 0x56CAE0, darkHex: 0x56CAE0)
        public static let toastTrack = ColorToken(lightHex: 0x303B4A, darkHex: 0x3D4959)
        public static let trackerPillBackground = ColorToken(lightHex: 0xE5F3ED, darkHex: 0x142E25)
        public static let trackerPillText = ColorToken(lightHex: 0x155D41, darkHex: 0x6AD4A6)
        public static let offlineBannerBackground = ColorToken(lightHex: 0xFDF2DF, darkHex: 0x2B2012)
        public static let offlineBannerText = ColorToken(lightHex: 0x8C4B00, darkHex: 0xF5BA62)

        // Attachment File-Type Accents
        public static let attachmentPDF = ColorToken(lightHex: 0xB83232, darkHex: 0xF07171)
        public static let attachmentWord = ColorToken(lightHex: 0x2359A6, darkHex: 0x6DA3F2)
        public static let attachmentExcel = ColorToken(lightHex: 0x1B7349, darkHex: 0x57C78E)
        public static let attachmentEML = ColorToken(lightHex: 0x0F6B7E, darkHex: 0x4FC1D6)
        public static let attachmentImage = ColorToken(lightHex: 0x7A47A6, darkHex: 0xBA8CE8)
        public static let attachmentGeneric = ColorToken(lightHex: 0x525D69, darkHex: 0x9BA7B5)
    }

    // MARK: - Cached SwiftUI Semantic Color Accessors

    public static let backgroundPrimary: Color = Tokens.backgroundPrimary.color
    public static let backgroundSecondary: Color = Tokens.backgroundSecondary.color
    public static let backgroundElevated: Color = Tokens.backgroundElevated.color
    public static let sidebarBackground: Color = Tokens.sidebarBackground.color
    public static let selectedRowBackground: Color = Tokens.selectedRowBackground.color
    public static let separator: Color = Tokens.separator.color
    public static let borderSubtle: Color = Tokens.borderSubtle.color
    public static let shadow: Color = Tokens.shadow.color
    public static let clear: Color = Tokens.clear.color

    public static let textPrimary: Color = Tokens.textPrimary.color
    public static let textSecondary: Color = Tokens.textSecondary.color
    public static let textTertiary: Color = Tokens.textTertiary.color

    public static let accent: Color = Tokens.accent.color
    public static let accentSubtle: Color = Tokens.accentSubtle.color
    public static let onAccent: Color = Tokens.onAccent.color
    public static let unreadIndicator: Color = Tokens.unreadIndicator.color
    public static let pinHighlight: Color = Tokens.pinHighlight.color
    public static let pinBackground: Color = Tokens.pinBackground.color
    public static let badgeBackground: Color = Tokens.badgeBackground.color
    public static let badgeText: Color = Tokens.badgeText.color

    public static let swipeArchive: Color = Tokens.swipeArchive.color
    public static let swipeDelete: Color = Tokens.swipeDelete.color
    public static let swipeRead: Color = Tokens.swipeRead.color
    public static let swipePin: Color = Tokens.swipePin.color
    public static let swipeMove: Color = Tokens.swipeMove.color
    public static let onSwipeAction: Color = Tokens.onSwipeAction.color

    public static let destructive: Color = Tokens.destructive.color
    public static let success: Color = Tokens.success.color
    public static let warning: Color = Tokens.warning.color

    public static let toastBackground: Color = Tokens.toastBackground.color
    public static let toastText: Color = Tokens.toastText.color
    public static let toastAccent: Color = Tokens.toastAccent.color
    public static let toastTrack: Color = Tokens.toastTrack.color
    public static let trackerPillBackground: Color = Tokens.trackerPillBackground.color
    public static let trackerPillText: Color = Tokens.trackerPillText.color
    public static let offlineBannerBackground: Color = Tokens.offlineBannerBackground.color
    public static let offlineBannerText: Color = Tokens.offlineBannerText.color

    public static let attachmentPDF: Color = Tokens.attachmentPDF.color
    public static let attachmentWord: Color = Tokens.attachmentWord.color
    public static let attachmentExcel: Color = Tokens.attachmentExcel.color
    public static let attachmentEML: Color = Tokens.attachmentEML.color
    public static let attachmentImage: Color = Tokens.attachmentImage.color
    public static let attachmentGeneric: Color = Tokens.attachmentGeneric.color

    // MARK: - Cached UIKit Dynamic UIColor Providers (for 120Hz UIKit Thread List)

    #if canImport(UIKit)
    public enum UIKit: Sendable {
        public static let backgroundPrimary: UIColor = Tokens.backgroundPrimary.uiColor
        public static let backgroundSecondary: UIColor = Tokens.backgroundSecondary.uiColor
        public static let backgroundElevated: UIColor = Tokens.backgroundElevated.uiColor
        public static let sidebarBackground: UIColor = Tokens.sidebarBackground.uiColor
        public static let selectedRowBackground: UIColor = Tokens.selectedRowBackground.uiColor
        public static let separator: UIColor = Tokens.separator.uiColor
        public static let borderSubtle: UIColor = Tokens.borderSubtle.uiColor
        public static let shadow: UIColor = Tokens.shadow.uiColor
        public static let clear: UIColor = Tokens.clear.uiColor

        public static let textPrimary: UIColor = Tokens.textPrimary.uiColor
        public static let textSecondary: UIColor = Tokens.textSecondary.uiColor
        public static let textTertiary: UIColor = Tokens.textTertiary.uiColor

        public static let accent: UIColor = Tokens.accent.uiColor
        public static let accentSubtle: UIColor = Tokens.accentSubtle.uiColor
        public static let onAccent: UIColor = Tokens.onAccent.uiColor
        public static let senderPictureBackground: UIColor = Tokens.senderPictureBackground.uiColor
        public static let unreadIndicator: UIColor = Tokens.unreadIndicator.uiColor
        public static let pinHighlight: UIColor = Tokens.pinHighlight.uiColor
        public static let pinBackground: UIColor = Tokens.pinBackground.uiColor
        public static let badgeBackground: UIColor = Tokens.badgeBackground.uiColor
        public static let badgeText: UIColor = Tokens.badgeText.uiColor

        public static let swipeArchive: UIColor = Tokens.swipeArchive.uiColor
        public static let swipeDelete: UIColor = Tokens.swipeDelete.uiColor
        public static let swipeRead: UIColor = Tokens.swipeRead.uiColor
        public static let swipePin: UIColor = Tokens.swipePin.uiColor
        public static let swipeMove: UIColor = Tokens.swipeMove.uiColor
        public static let onSwipeAction: UIColor = Tokens.onSwipeAction.uiColor

        public static let destructive: UIColor = Tokens.destructive.uiColor
        public static let success: UIColor = Tokens.success.uiColor
        public static let warning: UIColor = Tokens.warning.uiColor

        public static let toastBackground: UIColor = Tokens.toastBackground.uiColor
        public static let toastText: UIColor = Tokens.toastText.uiColor
        public static let toastAccent: UIColor = Tokens.toastAccent.uiColor
        public static let toastTrack: UIColor = Tokens.toastTrack.uiColor
        public static let trackerPillBackground: UIColor = Tokens.trackerPillBackground.uiColor
        public static let trackerPillText: UIColor = Tokens.trackerPillText.uiColor
        public static let offlineBannerBackground: UIColor = Tokens.offlineBannerBackground.uiColor
        public static let offlineBannerText: UIColor = Tokens.offlineBannerText.uiColor

        public static let attachmentPDF: UIColor = Tokens.attachmentPDF.uiColor
        public static let attachmentWord: UIColor = Tokens.attachmentWord.uiColor
        public static let attachmentExcel: UIColor = Tokens.attachmentExcel.uiColor
        public static let attachmentEML: UIColor = Tokens.attachmentEML.uiColor
        public static let attachmentImage: UIColor = Tokens.attachmentImage.uiColor
        public static let attachmentGeneric: UIColor = Tokens.attachmentGeneric.uiColor
    }
    #endif

    // MARK: - Curated 12-Color Label & Folder Pill Palette

    /// Curated set of 12 visually distinct, WCAG-AA accessible label pill color triads for Light & Dark mode.
    public static let labelColors: [LabelColorToken] = [
        LabelColorToken(
            id: "teal",
            name: "Sapphire Teal",
            background: ColorToken(lightHex: 0xE0F2F5, darkHex: 0x13323B),
            foreground: ColorToken(lightHex: 0x0B5666, darkHex: 0x6BD5E8),
            border: ColorToken(lightHex: 0xB8DCE3, darkHex: 0x1F4F5C)
        ),
        LabelColorToken(
            id: "indigo",
            name: "Deep Indigo",
            background: ColorToken(lightHex: 0xEAE8FA, darkHex: 0x221F40),
            foreground: ColorToken(lightHex: 0x43388F, darkHex: 0xB3A8FA),
            border: ColorToken(lightHex: 0xCEC8F2, darkHex: 0x373266)
        ),
        LabelColorToken(
            id: "amber",
            name: "Warm Amber",
            background: ColorToken(lightHex: 0xFCF0D9, darkHex: 0x36260E),
            foreground: ColorToken(lightHex: 0x874C00, darkHex: 0xF7BE63),
            border: ColorToken(lightHex: 0xEED4A4, darkHex: 0x543C18)
        ),
        LabelColorToken(
            id: "emerald",
            name: "Pine Emerald",
            background: ColorToken(lightHex: 0xE1F4EC, darkHex: 0x123326),
            foreground: ColorToken(lightHex: 0x135E40, darkHex: 0x69D6A8),
            border: ColorToken(lightHex: 0xB7E0CE, darkHex: 0x1F523E)
        ),
        LabelColorToken(
            id: "crimson",
            name: "Berry Crimson",
            background: ColorToken(lightHex: 0xFCE8E8, darkHex: 0x3B181A),
            foreground: ColorToken(lightHex: 0x9E242B, darkHex: 0xFA9196),
            border: ColorToken(lightHex: 0xF0C2C4, darkHex: 0x5E272B)
        ),
        LabelColorToken(
            id: "plum",
            name: "Muted Plum",
            background: ColorToken(lightHex: 0xF3E8F8, darkHex: 0x301B3B),
            foreground: ColorToken(lightHex: 0x6D2D8A, darkHex: 0xD89EF2),
            border: ColorToken(lightHex: 0xDEC4EB, darkHex: 0x4C2B5E)
        ),
        LabelColorToken(
            id: "cobalt",
            name: "Slate Cobalt",
            background: ColorToken(lightHex: 0xE4EEFA, darkHex: 0x162942),
            foreground: ColorToken(lightHex: 0x1E4D8C, darkHex: 0x82B8FA),
            border: ColorToken(lightHex: 0xBFD5F0, darkHex: 0x254269)
        ),
        LabelColorToken(
            id: "terracotta",
            name: "Terracotta",
            background: ColorToken(lightHex: 0xFCEBE3, darkHex: 0x3B1F15),
            foreground: ColorToken(lightHex: 0x963B17, darkHex: 0xF5A07D),
            border: ColorToken(lightHex: 0xF0CCB9, darkHex: 0x5E3222)
        ),
        LabelColorToken(
            id: "olive",
            name: "Sage Olive",
            background: ColorToken(lightHex: 0xEEF3DF, darkHex: 0x262E14),
            foreground: ColorToken(lightHex: 0x495C16, darkHex: 0xB8D46E),
            border: ColorToken(lightHex: 0xD3DFB6, darkHex: 0x3E4C21)
        ),
        LabelColorToken(
            id: "rose",
            name: "Dusty Rose",
            background: ColorToken(lightHex: 0xFAE8F0, darkHex: 0x3A192B),
            foreground: ColorToken(lightHex: 0x94245B, darkHex: 0xF594C4),
            border: ColorToken(lightHex: 0xECC4D7, darkHex: 0x5C2845)
        ),
        LabelColorToken(
            id: "gold",
            name: "Warm Ochre",
            background: ColorToken(lightHex: 0xF7F1D5, darkHex: 0x332B0F),
            foreground: ColorToken(lightHex: 0x665100, darkHex: 0xE8CA5A),
            border: ColorToken(lightHex: 0xE0D39B, darkHex: 0x524518)
        ),
        LabelColorToken(
            id: "graphite",
            name: "Neutral Graphite",
            background: ColorToken(lightHex: 0xEAECEF, darkHex: 0x282E36),
            foreground: ColorToken(lightHex: 0x3B434E, darkHex: 0xC6CFD9),
            border: ColorToken(lightHex: 0xCFD5DC, darkHex: 0x3F4854)
        ),
    ]

    /// Safely returns a label color for any integer index (including negative or out-of-range values).
    public static func labelColor(at index: Int) -> LabelColorToken {
        let count = labelColors.count
        let wrapped = ((index % count) + count) % count
        return labelColors[wrapped]
    }

    /// Deterministically maps a label or folder name to a stable palette color using 64-bit FNV-1a hashing.
    public static func labelColor(for key: String) -> LabelColorToken {
        let normalized = key.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        var hash: UInt64 = 0xCBF29CE484222325
        for byte in normalized.utf8 {
            hash ^= UInt64(byte)
            hash &*= 0x100000001B3
        }
        let index = Int(hash % UInt64(labelColors.count))
        return labelColors[index]
    }

    /// Looks up a label color by its stable string identifier (e.g. `"teal"`, `"gold"`).
    public static func labelColor(id: String) -> LabelColorToken? {
        labelColors.first { $0.id == id }
    }

    // MARK: - Complete Token Registry (for Exhaustive Verification)

    /// Ordered list of every semantic color token exposed by `ThemePalette`.
    public static let allSemanticTokens: [NamedColorToken] = [
        // Surfaces
        NamedColorToken(id: "backgroundPrimary", name: "Background Primary", category: .surfaces, token: Tokens.backgroundPrimary),
        NamedColorToken(id: "backgroundSecondary", name: "Background Secondary", category: .surfaces, token: Tokens.backgroundSecondary),
        NamedColorToken(id: "backgroundElevated", name: "Background Elevated", category: .surfaces, token: Tokens.backgroundElevated),
        NamedColorToken(id: "sidebarBackground", name: "Sidebar Background", category: .surfaces, token: Tokens.sidebarBackground),
        NamedColorToken(id: "selectedRowBackground", name: "Selected Row", category: .surfaces, token: Tokens.selectedRowBackground),
        NamedColorToken(id: "separator", name: "Separator", category: .surfaces, token: Tokens.separator),
        NamedColorToken(id: "borderSubtle", name: "Border Subtle", category: .surfaces, token: Tokens.borderSubtle),
        NamedColorToken(id: "shadow", name: "Shadow", category: .surfaces, token: Tokens.shadow),

        // Typography
        NamedColorToken(id: "textPrimary", name: "Text Primary", category: .typography, token: Tokens.textPrimary),
        NamedColorToken(id: "textSecondary", name: "Text Secondary", category: .typography, token: Tokens.textSecondary),
        NamedColorToken(id: "textTertiary", name: "Text Tertiary", category: .typography, token: Tokens.textTertiary),

        // Accents & Status
        NamedColorToken(id: "accent", name: "Accent", category: .accents, token: Tokens.accent),
        NamedColorToken(id: "accentSubtle", name: "Accent Subtle", category: .accents, token: Tokens.accentSubtle),
        NamedColorToken(id: "onAccent", name: "On Accent", category: .accents, token: Tokens.onAccent),
        NamedColorToken(id: "unreadIndicator", name: "Unread Indicator", category: .accents, token: Tokens.unreadIndicator),
        NamedColorToken(id: "pinHighlight", name: "Pin Highlight", category: .accents, token: Tokens.pinHighlight),
        NamedColorToken(id: "pinBackground", name: "Pin Background", category: .accents, token: Tokens.pinBackground),
        NamedColorToken(id: "badgeBackground", name: "Badge Background", category: .accents, token: Tokens.badgeBackground),
        NamedColorToken(id: "badgeText", name: "Badge Text", category: .accents, token: Tokens.badgeText),
        NamedColorToken(id: "destructive", name: "Destructive", category: .accents, token: Tokens.destructive),
        NamedColorToken(id: "success", name: "Success", category: .accents, token: Tokens.success),
        NamedColorToken(id: "warning", name: "Warning", category: .accents, token: Tokens.warning),

        // Swipe Actions
        NamedColorToken(id: "swipeArchive", name: "Swipe Archive", category: .swipeActions, token: Tokens.swipeArchive),
        NamedColorToken(id: "swipeDelete", name: "Swipe Delete", category: .swipeActions, token: Tokens.swipeDelete),
        NamedColorToken(id: "swipeRead", name: "Swipe Read", category: .swipeActions, token: Tokens.swipeRead),
        NamedColorToken(id: "swipePin", name: "Swipe Pin", category: .swipeActions, token: Tokens.swipePin),
        NamedColorToken(id: "swipeMove", name: "Swipe Move", category: .swipeActions, token: Tokens.swipeMove),
        NamedColorToken(id: "onSwipeAction", name: "On Swipe Action", category: .swipeActions, token: Tokens.onSwipeAction),

        // Chrome & Privacy
        NamedColorToken(id: "toastBackground", name: "Toast Background", category: .chrome, token: Tokens.toastBackground),
        NamedColorToken(id: "toastText", name: "Toast Text", category: .chrome, token: Tokens.toastText),
        NamedColorToken(id: "toastAccent", name: "Toast Accent", category: .chrome, token: Tokens.toastAccent),
        NamedColorToken(id: "toastTrack", name: "Toast Track", category: .chrome, token: Tokens.toastTrack),
        NamedColorToken(id: "trackerPillBackground", name: "Tracker Pill Background", category: .chrome, token: Tokens.trackerPillBackground),
        NamedColorToken(id: "trackerPillText", name: "Tracker Pill Text", category: .chrome, token: Tokens.trackerPillText),
        NamedColorToken(id: "offlineBannerBackground", name: "Offline Banner Background", category: .chrome, token: Tokens.offlineBannerBackground),
        NamedColorToken(id: "offlineBannerText", name: "Offline Banner Text", category: .chrome, token: Tokens.offlineBannerText),

        // Attachments
        NamedColorToken(id: "attachmentPDF", name: "Attachment PDF", category: .attachments, token: Tokens.attachmentPDF),
        NamedColorToken(id: "attachmentWord", name: "Attachment Word", category: .attachments, token: Tokens.attachmentWord),
        NamedColorToken(id: "attachmentExcel", name: "Attachment Excel", category: .attachments, token: Tokens.attachmentExcel),
        NamedColorToken(id: "attachmentEML", name: "Attachment EML", category: .attachments, token: Tokens.attachmentEML),
        NamedColorToken(id: "attachmentImage", name: "Attachment Image", category: .attachments, token: Tokens.attachmentImage),
        NamedColorToken(id: "attachmentGeneric", name: "Attachment Generic", category: .attachments, token: Tokens.attachmentGeneric),
    ]
}
