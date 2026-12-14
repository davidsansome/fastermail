import Foundation

/// Strategy applied by ``DarkModeStyler`` to an HTML email.
public enum DarkModeStrategy: String, Sendable, Equatable {
    /// Email contains its own `@media (prefers-color-scheme: dark)` rules;
    /// `<meta name="color-scheme" content="light dark">` was emitted.
    case nativeDarkMode
    /// Email lacked native dark-mode CSS while Dark Mode is active;
    /// non-destructive dark adaptation CSS (preserving images) was injected.
    case injectedDarkAdaptation
    /// Per-email light-mode override was requested (`forceLightMode == true`).
    case forcedLightMode
    /// Light mode is active and no dark adaptation CSS was needed.
    case lightMode
}

/// Output of ``DarkModeStyler/apply(to:isDarkMode:forceLightMode:)``.
public struct DarkModeStyleResult: Sendable, Equatable {
    public let html: String
    public let supportsNativeDarkMode: Bool
    public let strategy: DarkModeStrategy

    public init(html: String, supportsNativeDarkMode: Bool, strategy: DarkModeStrategy) {
        self.html = html
        self.supportsNativeDarkMode = supportsNativeDarkMode
        self.strategy = strategy
    }
}

/// Adapts HTML emails cleanly for iOS/macOS Dark Mode without breaking email layouts or inverting images.
///
/// - Detects `@media (prefers-color-scheme: dark)` in the email's `<style>` blocks.
/// - If present (and `forceLightMode` is `false`), emits `<meta name="color-scheme" content="light dark">`
///   so WebKit activates the email's own dark styles.
/// - If absent and Dark Mode is active (and `forceLightMode` is `false`), injects non-destructive
///   dark-adaptation CSS that adapts backgrounds, text, links, and borders while preserving images.
/// - Always inserts `<meta>` / `<style>` *after* any `<meta http-equiv="Content-Security-Policy">`
///   so CSP remains the very first element in `<head>`.
public struct DarkModeStyler: Sendable, Equatable {
    /// Base dark background hex color used for injected dark adaptation.
    public let backgroundColor: String
    /// Elevated surface color (e.g. tables, cards, quotes).
    public let surfaceColor: String
    /// Primary legible foreground text color.
    public let textColor: String
    /// Secondary muted text color (e.g. blockquotes).
    public let secondaryTextColor: String
    /// Accessible link accent color on dark surfaces.
    public let linkColor: String
    /// Subtle hairline border color on dark surfaces.
    public let borderColor: String

    public init(
        backgroundColor: String = "#16171a",
        surfaceColor: String = "#1f2126",
        textColor: String = "#e8eaed",
        secondaryTextColor: String = "#a8b0bc",
        linkColor: String = "#7ab8ff",
        borderColor: String = "rgba(255, 255, 255, 0.14)"
    ) {
        self.backgroundColor = backgroundColor
        self.surfaceColor = surfaceColor
        self.textColor = textColor
        self.secondaryTextColor = secondaryTextColor
        self.linkColor = linkColor
        self.borderColor = borderColor
    }

    /// Returns `true` if the HTML contains a `@media` query targeting `prefers-color-scheme: dark`.
    public static func supportsNativeDarkMode(_ html: String) -> Bool {
        let tokens = HTMLTokenizer.tokenize(html)
        for token in tokens {
            if case .rawTextElement(let name, _, let content) = token, name == "style" {
                if cssContainsDarkColorSchemeMediaQuery(content) {
                    return true
                }
            }
        }
        return false
    }

    /// Inspects raw CSS for `@media ... (prefers-color-scheme: dark)`.
    public static func cssContainsDarkColorSchemeMediaQuery(_ css: String) -> Bool {
        guard css.range(of: "prefers-color-scheme", options: .caseInsensitive) != nil else {
            return false
        }
        // Strip CSS comments first so commented-out queries aren't falsely detected.
        let cleaned = stripComments(css)
        let pattern = #"(?i)@media\b[^{]*\(\s*prefers-color-scheme\s*:\s*dark\s*\)"#
        return cleaned.range(of: pattern, options: .regularExpression) != nil
    }

    /// Applies Dark Mode styling to the given HTML document.
    public func apply(
        to html: String,
        isDarkMode: Bool,
        forceLightMode: Bool = false
    ) -> DarkModeStyleResult {
        let hasNativeDark = Self.supportsNativeDarkMode(html)

        if forceLightMode {
            let injected = injectIntoHead(
                html: html,
                colorSchemeContent: "only light",
                additionalStyleCSS: lightOverrideCSS
            )
            return DarkModeStyleResult(
                html: injected,
                supportsNativeDarkMode: hasNativeDark,
                strategy: .forcedLightMode
            )
        }

        if hasNativeDark {
            let injected = injectIntoHead(
                html: html,
                colorSchemeContent: "light dark",
                additionalStyleCSS: nil
            )
            return DarkModeStyleResult(
                html: injected,
                supportsNativeDarkMode: true,
                strategy: .nativeDarkMode
            )
        }

        if isDarkMode {
            let injected = injectIntoHead(
                html: html,
                colorSchemeContent: "dark",
                additionalStyleCSS: nonDestructiveDarkCSS
            )
            return DarkModeStyleResult(
                html: injected,
                supportsNativeDarkMode: false,
                strategy: .injectedDarkAdaptation
            )
        }

        let injected = injectIntoHead(
            html: html,
            colorSchemeContent: "light",
            additionalStyleCSS: nil
        )
        return DarkModeStyleResult(
            html: injected,
            supportsNativeDarkMode: false,
            strategy: .lightMode
        )
    }

    /// Clean, non-destructive dark adaptation stylesheet that avoids inverting images.
    public var nonDestructiveDarkCSS: String {
        """
        :root {
          color-scheme: dark;
          background-color: \(backgroundColor) !important;
          color: \(textColor) !important;
        }
        html, body {
          background-color: \(backgroundColor) !important;
          color: \(textColor) !important;
        }
        body, div, section, article, main, header, footer, table, thead, tbody, tfoot, tr, td, th, p, span, li, ul, ol, h1, h2, h3, h4, h5, h6, font {
          color: \(textColor) !important;
          border-color: \(borderColor) !important;
        }
        body [style*="background-color:#fff"],
        body [style*="background-color: #fff"],
        body [style*="background-color:#ffffff"],
        body [style*="background-color: #ffffff"],
        body [style*="background-color:white"],
        body [style*="background-color: white"],
        body [style*="background:#fff"],
        body [style*="background: #fff"],
        body [style*="background:#ffffff"],
        body [style*="background: #ffffff"],
        body [style*="background:white"],
        body [style*="background: white"],
        body [bgcolor="#fff"],
        body [bgcolor="#ffffff"],
        body [bgcolor="#FFF"],
        body [bgcolor="#FFFFFF"],
        body [bgcolor="white"] {
          background-color: \(surfaceColor) !important;
        }
        a, a:link, a:visited {
          color: \(linkColor) !important;
        }
        blockquote {
          color: \(secondaryTextColor) !important;
          border-left-color: \(borderColor) !important;
        }
        hr {
          border-color: \(borderColor) !important;
        }
        pre, code {
          background-color: \(surfaceColor) !important;
          color: \(textColor) !important;
        }
        img, picture, video, canvas, svg {
          filter: none !important;
          mix-blend-mode: normal !important;
        }
        """
    }

    private var lightOverrideCSS: String {
        """
        :root, html, body {
          color-scheme: only light !important;
          background-color: #ffffff !important;
          color: #1c1e21 !important;
        }
        """
    }

    // MARK: - Head Injection (preserving CSP as first element)

    private func injectIntoHead(
        html: String,
        colorSchemeContent: String,
        additionalStyleCSS: String?
    ) -> String {
        var tokens = HTMLTokenizer.tokenize(html)

        // Remove any existing `<meta name="color-scheme">` or `<style id="fastermail-dark-mode">`
        // so repeated applications remain idempotent.
        tokens.removeAll { token in
            switch token {
            case .startTag(let name, let attrs, _) where name == "meta":
                return attrs.contains { $0.name == "name" && ($0.value?.lowercased() == "color-scheme") }
            case .rawTextElement(let name, let attrs, _) where name == "style":
                return attrs.contains { $0.name == "id" && $0.value == "fastermail-dark-mode" }
            default:
                return false
            }
        }

        var toInsert: [HTMLToken] = [
            .startTag(
                name: "meta",
                attributes: [
                    HTMLAttribute(name: "name", value: "color-scheme"),
                    HTMLAttribute(name: "content", value: colorSchemeContent),
                ],
                selfClosing: false
            )
        ]

        if let css = additionalStyleCSS {
            toInsert.append(
                .rawTextElement(
                    name: "style",
                    attributes: [HTMLAttribute(name: "id", value: "fastermail-dark-mode")],
                    content: css
                )
            )
        }

        // Insert into <head> ONLY when `<head>` appears strictly before any body content:
        // - <meta name="color-scheme"> right after CSP <meta> (if present) or start of <head>
        // - <style id="fastermail-dark-mode"> at the end of <head> so it cascades after author styles
        if let headStart = tokens.firstIndex(where: {
            if case .startTag(let name, _, let selfClosing) = $0 { return name == "head" && !selfClosing }
            return false
        }), tokens[..<headStart].allSatisfy(Self.isValidPreHeadToken) {
            var metaInsertIndex = headStart + 1
            // Skip leading whitespace inside <head> to check if CSP <meta> is the first element.
            var firstNonWhitespace = metaInsertIndex
            while firstNonWhitespace < tokens.count,
                  case .text(let s) = tokens[firstNonWhitespace],
                  s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                firstNonWhitespace += 1
            }
            // Keep CSP <meta http-equiv="Content-Security-Policy"> as the very first element in <head>.
            if firstNonWhitespace < tokens.count, isCSPMeta(tokens[firstNonWhitespace]) {
                metaInsertIndex = firstNonWhitespace + 1
            }
            tokens.insert(toInsert[0], at: metaInsertIndex)

            if toInsert.count > 1 {
                if let headEnd = tokens[headStart...].firstIndex(where: {
                    if case .endTag(let name) = $0 { return name == "head" }
                    return false
                }) {
                    tokens.insert(toInsert[1], at: headEnd)
                } else {
                    tokens.insert(toInsert[1], at: metaInsertIndex + 1)
                }
            }
            return HTMLTokenizer.serialize(tokens)
        }

        // No valid <head> before body content: wrap in a canonical document head preserving DOCTYPE.
        var wrapped: [HTMLToken] = [
            .doctype("<!DOCTYPE html>"),
            .startTag(name: "html", attributes: [], selfClosing: false),
            .startTag(name: "head", attributes: [], selfClosing: false),
        ]
        wrapped.append(contentsOf: toInsert)
        wrapped.append(.endTag(name: "head"))
        wrapped.append(.startTag(name: "body", attributes: [], selfClosing: false))
        for token in tokens {
            switch token {
            case .doctype:
                continue
            case .startTag(let name, _, _) where name == "html" || name == "head" || name == "body":
                continue
            case .endTag(let name) where name == "html" || name == "head" || name == "body":
                continue
            default:
                wrapped.append(token)
            }
        }
        wrapped.append(.endTag(name: "body"))
        wrapped.append(.endTag(name: "html"))
        return HTMLTokenizer.serialize(wrapped)
    }

    private static func isValidPreHeadToken(_ token: HTMLToken) -> Bool {
        switch token {
        case .doctype:
            return true
        case .text(let s):
            return s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        case .startTag(let name, _, let selfClosing):
            return name == "html" && !selfClosing
        default:
            return false
        }
    }

    private func isCSPMeta(_ token: HTMLToken) -> Bool {
        guard case .startTag(let name, let attrs, _) = token, name == "meta" else {
            return false
        }
        return attrs.contains {
            $0.name == "http-equiv" && ($0.value?.lowercased() == "content-security-policy")
        }
    }

    private static func stripComments(_ css: String) -> String {
        guard css.contains("/*") else { return css }
        guard let regex = try? NSRegularExpression(pattern: #"/\*[\s\S]*?\*/"#) else {
            return css
        }
        let range = NSRange(css.startIndex..<css.endIndex, in: css)
        return regex.stringByReplacingMatches(in: css, range: range, withTemplate: "")
    }
}
