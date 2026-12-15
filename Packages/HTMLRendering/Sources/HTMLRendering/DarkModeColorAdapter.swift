import Foundation

/// Pure-Swift CSS color parser and WCAG/HSL dark-mode color adapter used by ``DarkModeStyler``.
internal struct CSSColor: Equatable, Sendable {
    let r: Double // 0...255
    let g: Double // 0...255
    let b: Double // 0...255
    let a: Double // 0...1

    init(r: Double, g: Double, b: Double, a: Double = 1.0) {
        self.r = min(max(r, 0), 255)
        self.g = min(max(g, 0), 255)
        self.b = min(max(b, 0), 255)
        self.a = min(max(a, 0), 1)
    }

    /// WCAG 2.1 relative luminance in `0...1`.
    var relativeLuminance: Double {
        func linearize(_ channel: Double) -> Double {
            let v = channel / 255.0
            return v <= 0.03928 ? (v / 12.92) : pow((v + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * linearize(r) + 0.7152 * linearize(g) + 0.0722 * linearize(b)
    }

    /// Converts RGB to HSL (`h` in `0..<360`, `s` and `l` in `0...1`).
    var hsl: (h: Double, s: Double, l: Double) {
        let rn = r / 255.0
        let gn = g / 255.0
        let bn = b / 255.0
        let maxC = max(rn, gn, bn)
        let minC = min(rn, gn, bn)
        let delta = maxC - minC
        let l = (maxC + minC) / 2.0
        guard delta > 0.0001 else {
            return (0, 0, l)
        }
        let s = l > 0.5 ? delta / (2.0 - maxC - minC) : delta / (maxC + minC)
        var h: Double
        if maxC == rn {
            h = ((gn - bn) / delta).truncatingRemainder(dividingBy: 6.0)
        } else if maxC == gn {
            h = ((bn - rn) / delta) + 2.0
        } else {
            h = ((rn - gn) / delta) + 4.0
        }
        h *= 60.0
        if h < 0 { h += 360.0 }
        return (h, min(max(s, 0), 1), min(max(l, 0), 1))
    }

    init(h: Double, s: Double, l: Double, a: Double = 1.0) {
        let hue = ((h.truncatingRemainder(dividingBy: 360.0)) + 360.0).truncatingRemainder(dividingBy: 360.0)
        let sat = min(max(s, 0), 1)
        let light = min(max(l, 0), 1)
        let c = (1.0 - abs(2.0 * light - 1.0)) * sat
        let x = c * (1.0 - abs((hue / 60.0).truncatingRemainder(dividingBy: 2.0) - 1.0))
        let m = light - c / 2.0
        let (r1, g1, b1): (Double, Double, Double)
        switch hue {
        case 0..<60: (r1, g1, b1) = (c, x, 0)
        case 60..<120: (r1, g1, b1) = (x, c, 0)
        case 120..<180: (r1, g1, b1) = (0, c, x)
        case 180..<240: (r1, g1, b1) = (0, x, c)
        case 240..<300: (r1, g1, b1) = (x, 0, c)
        default: (r1, g1, b1) = (c, 0, x)
        }
        self.init(r: (r1 + m) * 255.0, g: (g1 + m) * 255.0, b: (b1 + m) * 255.0, a: a)
    }

    /// Alpha-composites `self` over an opaque `background`.
    func blended(over background: CSSColor) -> CSSColor {
        guard a < 0.999 else { return self }
        return CSSColor(
            r: r * a + background.r * (1.0 - a),
            g: g * a + background.g * (1.0 - a),
            b: b * a + background.b * (1.0 - a),
            a: 1.0
        )
    }

    /// WCAG 2.1 contrast ratio (`1.0...21.0`) against `background`.
    func contrastRatio(against background: CSSColor) -> Double {
        let fg = a < 0.999 ? blended(over: background) : self
        let l1 = fg.relativeLuminance
        let l2 = background.relativeLuminance
        return (max(l1, l2) + 0.05) / (min(l1, l2) + 0.05)
    }

    /// Formats as `#rrggbb` when opaque or `rgba(r, g, b, a)` when translucent.
    var cssString: String {
        let ri = Int(r.rounded())
        let gi = Int(g.rounded())
        let bi = Int(b.rounded())
        if a >= 0.995 {
            return String(format: "#%02x%02x%02x", ri, gi, bi)
        }
        let alphaStr = String(format: "%.2f", a)
        return "rgba(\(ri), \(gi), \(bi), \(alphaStr))"
    }

    /// Parses `#rgb`, `#rgba`, `#rrggbb`, `#rrggbbaa`, `rgb(...)`, `rgba(...)`, `hsl(...)`, `hsla(...)`,
    /// or standard CSS named colors. Returns `nil` for keywords like `transparent`/`inherit`/`none`.
    static func parse(_ raw: String) -> CSSColor? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !trimmed.isEmpty else { return nil }

        if trimmed.hasPrefix("#") {
            return parseHex(String(trimmed.dropFirst()))
        }
        if trimmed.hasPrefix("rgba(") && trimmed.hasSuffix(")") {
            return parseRGB(String(trimmed.dropFirst(5).dropLast()))
        }
        if trimmed.hasPrefix("rgb(") && trimmed.hasSuffix(")") {
            return parseRGB(String(trimmed.dropFirst(4).dropLast()))
        }
        if trimmed.hasPrefix("hsla(") && trimmed.hasSuffix(")") {
            return parseHSL(String(trimmed.dropFirst(5).dropLast()))
        }
        if trimmed.hasPrefix("hsl(") && trimmed.hasSuffix(")") {
            return parseHSL(String(trimmed.dropFirst(4).dropLast()))
        }
        if let hex = namedColors[trimmed] {
            return parseHex(hex)
        }
        return nil
    }

    private static func parseHex(_ hex: String) -> CSSColor? {
        let chars = Array(hex)
        func hexVal(_ s: String) -> Double? {
            guard let v = UInt8(s, radix: 16) else { return nil }
            return Double(v)
        }
        switch chars.count {
        case 3:
            guard let r = hexVal("\(chars[0])\(chars[0])"),
                  let g = hexVal("\(chars[1])\(chars[1])"),
                  let b = hexVal("\(chars[2])\(chars[2])") else { return nil }
            return CSSColor(r: r, g: g, b: b, a: 1.0)
        case 4:
            guard let r = hexVal("\(chars[0])\(chars[0])"),
                  let g = hexVal("\(chars[1])\(chars[1])"),
                  let b = hexVal("\(chars[2])\(chars[2])"),
                  let a = hexVal("\(chars[3])\(chars[3])") else { return nil }
            return CSSColor(r: r, g: g, b: b, a: a / 255.0)
        case 6:
            guard let r = hexVal(String(chars[0..<2])),
                  let g = hexVal(String(chars[2..<4])),
                  let b = hexVal(String(chars[4..<6])) else { return nil }
            return CSSColor(r: r, g: g, b: b, a: 1.0)
        case 8:
            guard let r = hexVal(String(chars[0..<2])),
                  let g = hexVal(String(chars[2..<4])),
                  let b = hexVal(String(chars[4..<6])),
                  let a = hexVal(String(chars[6..<8])) else { return nil }
            return CSSColor(r: r, g: g, b: b, a: a / 255.0)
        default:
            return nil
        }
    }

    private static func parseRGB(_ inner: String) -> CSSColor? {
        let normalized = inner.replacingOccurrences(of: "/", with: ",")
        let parts: [String]
        if normalized.contains(",") {
            parts = normalized.split(separator: ",").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        } else {
            parts = normalized.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        }
        guard parts.count == 3 || parts.count == 4 else { return nil }

        func parseChannel(_ s: String) -> Double? {
            if s.hasSuffix("%"), let pct = Double(s.dropLast()) {
                return pct * 2.55
            }
            return Double(s)
        }
        func parseAlpha(_ s: String) -> Double? {
            if s.hasSuffix("%"), let pct = Double(s.dropLast()) {
                return pct / 100.0
            }
            return Double(s)
        }

        guard let r = parseChannel(parts[0]),
              let g = parseChannel(parts[1]),
              let b = parseChannel(parts[2]) else { return nil }
        let a: Double
        if parts.count == 4 {
            guard let parsedA = parseAlpha(parts[3]) else { return nil }
            a = parsedA
        } else {
            a = 1.0
        }
        return CSSColor(r: r, g: g, b: b, a: a)
    }

    private static func parseHSL(_ inner: String) -> CSSColor? {
        let normalized = inner.replacingOccurrences(of: "/", with: ",")
        let parts: [String]
        if normalized.contains(",") {
            parts = normalized.split(separator: ",").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        } else {
            parts = normalized.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        }
        guard parts.count == 3 || parts.count == 4 else { return nil }

        let hStr = parts[0].replacingOccurrences(of: "deg", with: "")
        guard let h = Double(hStr),
              parts[1].hasSuffix("%"), let s = Double(parts[1].dropLast()),
              parts[2].hasSuffix("%"), let l = Double(parts[2].dropLast()) else { return nil }
        let a: Double
        if parts.count == 4 {
            if parts[3].hasSuffix("%"), let pct = Double(parts[3].dropLast()) {
                a = pct / 100.0
            } else if let val = Double(parts[3]) {
                a = val
            } else {
                return nil
            }
        } else {
            a = 1.0
        }
        return CSSColor(h: h, s: s / 100.0, l: l / 100.0, a: a)
    }

    private static let namedColors: [String: String] = [
        "aliceblue": "f0f8ff", "antiquewhite": "faebd7", "aqua": "00ffff", "aquamarine": "7fffd4",
        "azure": "f0ffff", "beige": "f5f5dc", "bisque": "ffe4c4", "black": "000000",
        "blanchedalmond": "ffebcd", "blue": "0000ff", "blueviolet": "8a2be2", "brown": "a52a2a",
        "burlywood": "deb887", "cadetblue": "5f9ea0", "chartreuse": "7fff00", "chocolate": "d2691e",
        "coral": "ff7f50", "cornflowerblue": "6495ed", "cornsilk": "fff8dc", "crimson": "dc143c",
        "cyan": "00ffff", "darkblue": "00008b", "darkcyan": "008b8b", "darkgoldenrod": "b8860b",
        "darkgray": "a9a9a9", "darkgreen": "006400", "darkgrey": "a9a9a9", "darkkhaki": "bdb76b",
        "darkmagenta": "8b008b", "darkolivegreen": "556b2f", "darkorange": "ff8c00", "darkorchid": "9932cc",
        "darkred": "8b0000", "darksalmon": "e9967a", "darkseagreen": "8fbc8f", "darkslateblue": "483d8b",
        "darkslategray": "2f4f4f", "darkslategrey": "2f4f4f", "darkturquoise": "00ced1", "darkviolet": "9400d3",
        "deeppink": "ff1493", "deepskyblue": "00bfff", "dimgray": "696969", "dimgrey": "696969",
        "dodgerblue": "1e90ff", "firebrick": "b22222", "floralwhite": "fffaf0", "forestgreen": "228b22",
        "fuchsia": "ff00ff", "gainsboro": "dcdcdc", "ghostwhite": "f8f8ff", "gold": "ffd700",
        "goldenrod": "daa520", "gray": "808080", "green": "008000", "greenyellow": "adff2f",
        "grey": "808080", "honeydew": "f0fff0", "hotpink": "ff69b4", "indianred": "cd5c5c",
        "indigo": "4b0082", "ivory": "fffff0", "khaki": "f0e68c", "lavender": "e6e6fa",
        "lavenderblush": "fff0f5", "lawngreen": "7cfc00", "lemonchiffon": "fffacd", "lightblue": "add8e6",
        "lightcoral": "f08080", "lightcyan": "e0ffff", "lightgoldenrodyellow": "fafad2", "lightgray": "d3d3d3",
        "lightgreen": "90ee90", "lightgrey": "d3d3d3", "lightpink": "ffb6c1", "lightsalmon": "ffa07a",
        "lightseagreen": "20b2aa", "lightskyblue": "87cefa", "lightslategray": "778899", "lightslategrey": "778899",
        "lightsteelblue": "b0c4de", "lightyellow": "ffffe0", "lime": "00ff00", "limegreen": "32cd32",
        "linen": "faf0e6", "magenta": "ff00ff", "maroon": "800000", "mediumaquamarine": "66cdaa",
        "mediumblue": "0000cd", "mediumorchid": "ba55d3", "mediumpurple": "9370db", "mediumseagreen": "3cb371",
        "mediumslateblue": "7b68ee", "mediumspringgreen": "00fa9a", "mediumturquoise": "48d1cc",
        "mediumvioletred": "c71585", "midnightblue": "191970", "mintcream": "f5fffa", "mistyrose": "ffe4e1",
        "moccasin": "ffe4b5", "navajowhite": "ffdead", "navy": "000080", "oldlace": "fdf5e6",
        "olive": "808000", "olivedrab": "6b8e23", "orange": "ffa500", "orangered": "ff4500",
        "orchid": "da70d6", "palegoldenrod": "eee8aa", "palegreen": "98fb98", "paleturquoise": "afeeee",
        "palevioletred": "db7093", "papayawhip": "ffefd5", "peachpuff": "ffdab9", "peru": "cd853f",
        "pink": "ffc0cb", "plum": "dda0dd", "powderblue": "b0e0e6", "purple": "800080",
        "rebeccapurple": "663399", "red": "ff0000", "rosybrown": "bc8f8f", "royalblue": "4169e1",
        "saddlebrown": "8b4513", "salmon": "fa8072", "sandybrown": "f4a460", "seagreen": "2e8b57",
        "seashell": "fff5ee", "sienna": "a0522d", "silver": "c0c0c0", "skyblue": "87ceeb",
        "slateblue": "6a5acd", "slategray": "708090", "slategrey": "708090", "snow": "fffafa",
        "springgreen": "00ff7f", "steelblue": "4682b4", "tan": "d2b48c", "teal": "008080",
        "thistle": "d8bfd8", "tomato": "ff6347", "turquoise": "40e0d0", "violet": "ee82ee",
        "wheat": "f5deb3", "white": "ffffff", "whitesmoke": "f5f5f5", "yellow": "ffff00",
        "yellowgreen": "9acd32",
    ]
}

/// Adapts HTML tokens (inline styles, `bgcolor`, `<font color>`, and `<style>` blocks)
/// to WCAG-accessible Dark Mode colors while preserving brand buttons, dark surfaces, and images.
internal struct DarkModeColorAdapter: Sendable {
    let background: CSSColor
    let surface: CSSColor
    let text: CSSColor
    let secondaryText: CSSColor
    let link: CSSColor
    let border: CSSColor

    private static let voidTags: Set<String> = [
        "area", "base", "br", "col", "embed", "hr", "img", "input",
        "link", "meta", "param", "source", "track", "wbr",
    ]

    init(
        backgroundColor: String,
        surfaceColor: String,
        textColor: String,
        secondaryTextColor: String,
        linkColor: String,
        borderColor: String
    ) {
        self.background = CSSColor.parse(backgroundColor) ?? CSSColor(r: 22, g: 23, b: 26)
        self.surface = CSSColor.parse(surfaceColor) ?? CSSColor(r: 31, g: 33, b: 38)
        self.text = CSSColor.parse(textColor) ?? CSSColor(r: 232, g: 234, b: 237)
        self.secondaryText = CSSColor.parse(secondaryTextColor) ?? CSSColor(r: 168, g: 176, b: 188)
        self.link = CSSColor.parse(linkColor) ?? CSSColor(r: 122, g: 184, b: 255)
        self.border = CSSColor.parse(borderColor) ?? CSSColor(r: 255, g: 255, b: 255, a: 0.14)
    }

    // MARK: - Color Mapping

    func adaptBackground(_ color: CSSColor, isRoot: Bool) -> CSSColor {
        guard color.a >= 0.05 else { return color }
        let eff = color.a < 0.995 ? color.blended(over: CSSColor(r: 255, g: 255, b: 255)) : color
        let lum = eff.relativeLuminance
        let (h, s, _) = eff.hsl
        let chroma = (max(eff.r, eff.g, eff.b) - min(eff.r, eff.g, eff.b)) / 255.0

        if isRoot {
            return lum > 0.45 ? background : color
        }

        // Pure white / near-pure white wrappers blend into the base dark canvas.
        if lum >= 0.96 && (s < 0.10 || chroma < 0.02) {
            return CSSColor(r: background.r, g: background.g, b: background.b, a: color.a)
        }

        // Off-white / light neutral cards & footers (e.g. #F8F9FA, #F1F3F4, #F5F5F5, #E5E5E5)
        // and light pastel callouts (e.g. #E8F0FE, #FEF7E0, #E7F8ED, #D5F5FD).
        if lum > 0.70 {
            if s < 0.14 || chroma < 0.045 {
                return CSSColor(r: surface.r, g: surface.g, b: surface.b, a: color.a)
            }
            return CSSColor(h: h, s: min(s, 0.36), l: 0.16, a: color.a)
        }

        // Medium-light grays and bright mid-tone boxes (e.g. #CCCCCC, #3BD671, #FFD700).
        if lum > 0.46 {
            if s < 0.15 {
                return CSSColor(h: background.hsl.h, s: background.hsl.s, l: 0.20, a: color.a)
            }
            return CSSColor(h: h, s: min(s, 0.52), l: 0.22, a: color.a)
        }

        // Already dark or rich saturated brand color (e.g. #1A73E8, #0B57D0, #DF484A, #31313D).
        return color
    }

    func adaptForeground(_ color: CSSColor, on bg: CSSColor) -> CSSColor {
        guard color.a >= 0.05 else { return color }
        let opaqueBg = bg.a < 0.995 ? bg.blended(over: background) : bg
        if color.contrastRatio(against: opaqueBg) >= 4.5 {
            return color
        }

        let (h, s, l) = color.hsl
        let bgLum = opaqueBg.relativeLuminance

        if bgLum < 0.35 {
            // Neutral black/gray text: preserve primary vs secondary hierarchy.
            if s < 0.18 {
                if color.relativeLuminance < 0.06 {
                    return CSSColor(r: text.r, g: text.g, b: text.b, a: color.a)
                }
                if secondaryText.contrastRatio(against: opaqueBg) >= 4.5 {
                    return CSSColor(r: secondaryText.r, g: secondaryText.g, b: secondaryText.b, a: color.a)
                }
                return CSSColor(r: text.r, g: text.g, b: text.b, a: color.a)
            }

            // Saturated accent color (e.g. Google blue #1A73E8): preserve hue, lift lightness until >= 5.0:1.
            var newL = max(l, 0.52)
            let cappedS = min(s, 0.85)
            while newL <= 0.94 {
                let candidate = CSSColor(h: h, s: cappedS, l: newL, a: color.a)
                if candidate.contrastRatio(against: opaqueBg) >= 5.0 {
                    return candidate
                }
                newL += 0.03
            }
            return CSSColor(r: text.r, g: text.g, b: text.b, a: color.a)
        } else {
            var newL = min(l, 0.45)
            while newL >= 0.06 {
                let candidate = CSSColor(h: h, s: min(s, 0.85), l: newL, a: color.a)
                if candidate.contrastRatio(against: opaqueBg) >= 5.0 {
                    return candidate
                }
                newL -= 0.03
            }
            return CSSColor(r: 22, g: 27, b: 34, a: color.a)
        }
    }

    func adaptBorder(_ color: CSSColor) -> CSSColor {
        guard color.a >= 0.05 else { return color }
        let lum = color.relativeLuminance
        if lum > 0.40 && color.hsl.s < 0.25 {
            return border
        }
        return color
    }

    // MARK: - Token Stream Adaptation

    func adaptTokens(_ tokens: [HTMLToken]) -> [HTMLToken] {
        var result: [HTMLToken] = []
        result.reserveCapacity(tokens.count)

        struct BgFrame {
            let tag: String
            let bg: CSSColor
            let isNonDefault: Bool
        }
        var bgStack: [BgFrame] = []

        for token in tokens {
            switch token {
            case .rawTextElement(let name, let attrs, let content) where name == "style":
                let isFastermailBase = attrs.contains {
                    $0.name == "id" && ($0.value == "fastermail-base-layout" || $0.value == "fastermail-dark-mode")
                }
                if isFastermailBase {
                    result.append(token)
                } else {
                    let adaptedCSS = adaptStylesheet(content)
                    result.append(.rawTextElement(name: name, attributes: attrs, content: adaptedCSS))
                }

            case .startTag(let name, let attrs, let selfClosing):
                let parentFrame = bgStack.last
                let parentBg = parentFrame?.bg ?? background
                let parentNonDefault = parentFrame?.isNonDefault ?? false
                let isRoot = (name == "html" || name == "body")

                let (adaptedAttrs, resolvedBg, hasNonDefaultBg) = adaptElementAttributes(
                    tagName: name,
                    attributes: attrs,
                    parentBg: parentBg,
                    parentHasNonDefaultBg: parentNonDefault,
                    isRoot: isRoot
                )
                result.append(.startTag(name: name, attributes: adaptedAttrs, selfClosing: selfClosing))

                if !selfClosing && !Self.voidTags.contains(name) {
                    bgStack.append(BgFrame(tag: name, bg: resolvedBg, isNonDefault: hasNonDefaultBg))
                }

            case .endTag(let name):
                if let idx = bgStack.lastIndex(where: { $0.tag == name }) {
                    bgStack.removeSubrange(idx...)
                }
                result.append(token)

            default:
                result.append(token)
            }
        }

        return result
    }

    private func adaptElementAttributes(
        tagName: String,
        attributes: [HTMLAttribute],
        parentBg: CSSColor,
        parentHasNonDefaultBg: Bool,
        isRoot: Bool
    ) -> ([HTMLAttribute], CSSColor, Bool) {
        var attrs = attributes
        var ownBg: CSSColor? = nil

        // Pass 1: inspect & adapt `bgcolor` attribute first so we know the element's background.
        for i in attrs.indices where attrs[i].name == "bgcolor" {
            if let rawVal = attrs[i].value, let parsed = CSSColor.parse(rawVal) {
                let adapted = adaptBackground(parsed, isRoot: isRoot)
                attrs[i] = HTMLAttribute(name: "bgcolor", value: adapted.cssString)
                if adapted.a >= 0.3 {
                    ownBg = adapted.blended(over: parentBg)
                }
            }
        }

        // Pass 2: inspect inline `style` for `background`/`background-color` (which overrides `bgcolor`).
        var styleIndex: Int? = nil
        var parsedDecls: [(prop: String, val: String, important: Bool)] = []
        for i in attrs.indices where attrs[i].name == "style" {
            styleIndex = i
            if let rawStyle = attrs[i].value {
                parsedDecls = parseDeclarations(rawStyle)
                for decl in parsedDecls {
                    let p = decl.prop.lowercased()
                    if p == "background-color" {
                        if let c = CSSColor.parse(decl.val) {
                            let adapted = adaptBackground(c, isRoot: isRoot)
                            if adapted.a >= 0.3 {
                                ownBg = adapted.blended(over: parentBg)
                            }
                        }
                    } else if p == "background", !decl.val.lowercased().contains("gradient(") {
                        if let c = extractFirstColor(from: decl.val) {
                            let adapted = adaptBackground(c, isRoot: isRoot)
                            if adapted.a >= 0.3 {
                                ownBg = adapted.blended(over: parentBg)
                            }
                        }
                    }
                }
            }
        }

        let effectiveBg = ownBg ?? parentBg
        let isNonDefaultBg: Bool
        if let own = ownBg {
            isNonDefaultBg = (own != background && own != surface)
        } else {
            isNonDefaultBg = parentHasNonDefaultBg
        }

        // Pass 3: rewrite inline `style` declarations using `effectiveBg`.
        var hasExplicitColor = false
        if let sIdx = styleIndex {
            var rewritten: [String] = []
            rewritten.reserveCapacity(parsedDecls.count)
            for decl in parsedDecls {
                let p = decl.prop.lowercased()
                if p == "color" {
                    hasExplicitColor = true
                }
                let newVal = adaptDeclarationValue(
                    property: p,
                    value: decl.val,
                    effectiveBg: effectiveBg,
                    isRoot: isRoot
                )
                let suffix = decl.important ? " !important" : ""
                rewritten.append("\(decl.prop): \(newVal)\(suffix)")
            }
            // If an `<a>` sits on a colored button/banner (e.g. #1A73E8) without its own `color`,
            // ensure its text contrasts cleanly instead of inheriting teal/blue `linkColor`.
            if tagName == "a" && !hasExplicitColor && isNonDefaultBg {
                if link.contrastRatio(against: effectiveBg) < 4.5 {
                    let fallback = effectiveBg.relativeLuminance < 0.35 ? "#ffffff" : "#161b22"
                    rewritten.append("color: \(fallback)")
                }
            }
            attrs[sIdx] = HTMLAttribute(name: "style", value: rewritten.joined(separator: "; "))
        } else if tagName == "a" && isNonDefaultBg && link.contrastRatio(against: effectiveBg) < 4.5 {
            let fallback = effectiveBg.relativeLuminance < 0.35 ? "#ffffff" : "#161b22"
            attrs.append(HTMLAttribute(name: "style", value: "color: \(fallback)"))
        }

        // Pass 4: legacy HTML color attributes (`<font color="...">`, `<body text="..." link="...">`).
        for i in attrs.indices {
            let attrName = attrs[i].name
            if (tagName == "font" && attrName == "color")
                || (tagName == "body" && (attrName == "text" || attrName == "link" || attrName == "vlink" || attrName == "alink")) {
                if let rawVal = attrs[i].value, let parsed = CSSColor.parse(rawVal) {
                    let adapted = adaptForeground(parsed, on: effectiveBg)
                    attrs[i] = HTMLAttribute(name: attrName, value: adapted.cssString)
                }
            }
        }

        return (attrs, effectiveBg, isNonDefaultBg)
    }

    // MARK: - Stylesheet Adaptation

    func adaptStylesheet(_ css: String) -> String {
        let chars = Array(css)
        let count = chars.count
        var out = String()
        out.reserveCapacity(count)
        var i = 0
        var selectorStart = 0

        func stripHTMLCommentMarkers(_ s: String) -> String {
            s.replacingOccurrences(of: "<!--", with: "")
                .replacingOccurrences(of: "-->", with: "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }

        func adaptBlock(selector: String, body: String) -> String {
            let selLower = stripHTMLCommentMarkers(selector).lowercased()
            let isRoot = selLower == "html" || selLower == "body" || selLower == ":root"
                || selLower.hasPrefix("html,") || selLower.hasPrefix("body,")
                || selLower.hasSuffix(", body") || selLower.hasSuffix(", html")
            let decls = parseDeclarations(body)
            var blockBg = background
            for decl in decls {
                let p = decl.prop.lowercased()
                if p == "background-color", let c = CSSColor.parse(decl.val) {
                    let adapted = adaptBackground(c, isRoot: isRoot)
                    if adapted.a >= 0.3 { blockBg = adapted.blended(over: background) }
                } else if p == "background", !decl.val.lowercased().contains("gradient("),
                          let c = extractFirstColor(from: decl.val) {
                    let adapted = adaptBackground(c, isRoot: isRoot)
                    if adapted.a >= 0.3 { blockBg = adapted.blended(over: background) }
                }
            }
            var parts: [String] = []
            parts.reserveCapacity(decls.count)
            for decl in decls {
                let newVal = adaptDeclarationValue(
                    property: decl.prop.lowercased(),
                    value: decl.val,
                    effectiveBg: blockBg,
                    isRoot: isRoot
                )
                let suffix = decl.important ? " !important" : ""
                parts.append("\(decl.prop): \(newVal)\(suffix)")
            }
            return parts.joined(separator: "; ")
        }

        var inQuote: Character? = nil
        while i < count {
            let c = chars[i]
            if let q = inQuote {
                if c == "\\" && i + 1 < count {
                    i += 2
                    continue
                }
                if c == q { inQuote = nil }
                i += 1
                continue
            }
            if c == "\"" || c == "'" {
                inQuote = c
                i += 1
                continue
            }
            if c == "/" && i + 1 < count && chars[i + 1] == "*" {
                i += 2
                while i + 1 < count && !(chars[i] == "*" && chars[i + 1] == "/") { i += 1 }
                i = min(i + 2, count)
                continue
            }

            if c == "{" {
                let prelude = String(chars[selectorStart..<i])
                let trimmedPrelude = stripHTMLCommentMarkers(prelude).lowercased()
                // Find matching `}`
                var depth = 1
                var j = i + 1
                var q2: Character? = nil
                while j < count && depth > 0 {
                    let ch = chars[j]
                    if let qq = q2 {
                        if ch == "\\" && j + 1 < count { j += 2; continue }
                        if ch == qq { q2 = nil }
                    } else if ch == "\"" || ch == "'" {
                        q2 = ch
                    } else if ch == "{" {
                        depth += 1
                    } else if ch == "}" {
                        depth -= 1
                    }
                    j += 1
                }
                if depth > 0 {
                    // Unterminated `{` block: emit the remainder verbatim without dropping any characters.
                    out.append(String(chars[selectorStart..<count]))
                    selectorStart = count
                    break
                }
                let blockContentEnd = max(i + 1, j - 1)
                let inner = String(chars[(i + 1)..<blockContentEnd])
                out.append(prelude)
                out.append("{")
                if trimmedPrelude.hasPrefix("@media") || trimmedPrelude.hasPrefix("@supports") || trimmedPrelude.hasPrefix("@layer") {
                    out.append(adaptStylesheet(inner))
                } else if trimmedPrelude.hasPrefix("@") {
                    // Leave @font-face, @keyframes, @page, etc. untouched.
                    out.append(inner)
                } else {
                    out.append(adaptBlock(selector: prelude, body: inner))
                }
                out.append("}")
                i = j
                selectorStart = j
                continue
            }
            i += 1
        }

        if selectorStart < count {
            out.append(String(chars[selectorStart..<count]))
        }
        return out
    }

    // MARK: - CSS Declaration Parsing & Rewriting

    private func parseDeclarations(_ raw: String) -> [(prop: String, val: String, important: Bool)] {
        var result: [(prop: String, val: String, important: Bool)] = []
        let segments = splitCSS(raw, separator: ";")
        for seg in segments {
            let trimmed = seg.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, let colon = trimmed.firstIndex(of: ":") else { continue }
            let prop = String(trimmed[..<colon]).trimmingCharacters(in: .whitespacesAndNewlines)
            var val = String(trimmed[trimmed.index(after: colon)...]).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !prop.isEmpty, !val.isEmpty else { continue }
            var important = false
            if let range = val.range(of: #"\s*!\s*important\s*$"#, options: [.regularExpression, .caseInsensitive]) {
                important = true
                val.removeSubrange(range)
                val = val.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            result.append((prop: prop, val: val, important: important))
        }
        return result
    }

    private func adaptDeclarationValue(
        property: String,
        value: String,
        effectiveBg: CSSColor,
        isRoot: Bool
    ) -> String {
        switch property {
        case "background-color":
            if let c = CSSColor.parse(value) {
                return adaptBackground(c, isRoot: isRoot).cssString
            }
            return value

        case "background":
            if value.lowercased().contains("gradient(") {
                return value
            }
            return replaceColorTokens(in: value) { adaptBackground($0, isRoot: isRoot) }

        case "color":
            if let c = CSSColor.parse(value) {
                return adaptForeground(c, on: effectiveBg).cssString
            }
            return value

        case "border-color", "border-top-color", "border-right-color", "border-bottom-color", "border-left-color",
             "outline-color", "border", "border-top", "border-right", "border-bottom", "border-left", "outline":
            return replaceColorTokens(in: value) { adaptBorder($0) }

        default:
            return value
        }
    }

    private func extractFirstColor(from shorthand: String) -> CSSColor? {
        for token in tokenizeCSSValue(shorthand) {
            if let c = CSSColor.parse(token) {
                return c
            }
        }
        return nil
    }

    private func replaceColorTokens(in value: String, transform: (CSSColor) -> CSSColor) -> String {
        let tokens = tokenizeCSSValue(value)
        var changed = false
        let mapped = tokens.map { token -> String in
            if let c = CSSColor.parse(token) {
                let adapted = transform(c)
                if adapted != c {
                    changed = true
                    return adapted.cssString
                }
            }
            return token
        }
        return changed ? mapped.joined(separator: " ") : value
    }

    /// Splits a CSS value into space-separated tokens while keeping `rgb(...)`, `url(...)`, and quotes intact.
    private func tokenizeCSSValue(_ value: String) -> [String] {
        var tokens: [String] = []
        var current = ""
        var parenDepth = 0
        var quote: Character? = nil

        for ch in value {
            if let q = quote {
                current.append(ch)
                if ch == q { quote = nil }
                continue
            }
            if ch == "\"" || ch == "'" {
                quote = ch
                current.append(ch)
                continue
            }
            if ch == "(" {
                parenDepth += 1
                current.append(ch)
                continue
            }
            if ch == ")" {
                parenDepth = max(0, parenDepth - 1)
                current.append(ch)
                continue
            }
            if ch.isWhitespace && parenDepth == 0 {
                if !current.isEmpty {
                    tokens.append(current)
                    current = ""
                }
                continue
            }
            current.append(ch)
        }
        if !current.isEmpty {
            tokens.append(current)
        }
        return tokens
    }

    private func splitCSS(_ raw: String, separator: Character) -> [String] {
        var parts: [String] = []
        var current = ""
        var parenDepth = 0
        var quote: Character? = nil

        for ch in raw {
            if let q = quote {
                current.append(ch)
                if ch == q { quote = nil }
                continue
            }
            if ch == "\"" || ch == "'" {
                quote = ch
                current.append(ch)
                continue
            }
            if ch == "(" {
                parenDepth += 1
                current.append(ch)
                continue
            }
            if ch == ")" {
                parenDepth = max(0, parenDepth - 1)
                current.append(ch)
                continue
            }
            if ch == separator && parenDepth == 0 {
                parts.append(current)
                current = ""
                continue
            }
            current.append(ch)
        }
        if !current.isEmpty {
            parts.append(current)
        }
        return parts
    }
}
