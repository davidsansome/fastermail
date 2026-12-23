import Foundation
import Testing
@testable import HTMLRendering

/// The same inputs on every run (SplitMix64).
private struct SeededGenerator: RandomNumberGenerator {
    var state: UInt64

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

private let fragments = [
    "<div>", "</div>", "<p ", "<a href=\"", "\"", "'", "=", "<", ">", "/", " ", "\n", "&", "&amp;", "&lt", "&#106", "&#x41;",
    "<script>", "</script >", "<style>", "</STYLE>", "</ſtyle>", "<title/>", "<textarea>", "<noscript>", "<svg>", "</svg>",
    "<math>", "<template>", "</template", "<!--", "-->", "--!>", "<!DOCTYPE", "<?x", "</ ", "<object>", "</x>",
    "<img src=x onerror=alert(1)>", "javascript:", "java&#09;script:", "data:text/html,", "cid:a@b", "url(", ")", ";",
    "url('cid:é')", "\\3c ", "\\75rl(", "@import ", "/*", "*/", "expression(", "eXpreſſion(", "-moz-binding:", "behavior:",
    " style=\"", " onload=", " srcset=\"a.png 1x,", "<body ", "<head>", "http://t.example.com/open.gif", "é", "e\u{301}",
    "\u{301}", "\u{0}", "\u{FEFF}", "\u{FFFD}", "🎉", "İ", "text",
]

private func fuzzedInput(_ generator: inout SeededGenerator) -> String {
    var bytes: [UInt8] = []
    for _ in 0..<Int.random(in: 1...40, using: &generator) {
        bytes += fragments.randomElement(using: &generator)!.utf8
    }
    // Cut characters apart, as a mislabelled charset would.
    for _ in 0..<Int.random(in: 0...2, using: &generator) where !bytes.isEmpty {
        bytes.remove(at: Int.random(in: 0..<bytes.count, using: &generator))
    }
    return String(decoding: bytes, as: UTF8.self)
}

/// A `template` tag as HTML reads one: the name ends at whitespace, `/` or `>`.
private let templateTag = try! NSRegularExpression(pattern: #"</?template[\t\n\f\r />]"#, options: .caseInsensitive)

@Suite("HTML pipeline on hostile input")
struct HTMLPipelineFuzzTests {
    @Test("Fuzzed input leaves nothing active in the finished document")
    func fuzzedInputStaysInert() {
        var generator = SeededGenerator(state: 30)
        for iteration in 0..<600 {
            let input = fuzzedInput(&generator)
            let rendered = HTMLRenderingPipeline().render(
                input,
                options: HTMLRenderOptions(isDarkMode: iteration % 2 == 0, loadRemoteImages: iteration % 3 != 0)
            )
            // The fragment goes inside a `<template>`, which nothing in the message may open or close.
            let fragment = HTMLRenderingPipeline.extractShadowRootFragment(
                from: rendered.html, isDarkMode: iteration % 2 == 0, forceLightMode: false)
            #expect(!fragment.hasMatch(of: templateTag), "\(input.debugDescription)")
            for token in HTMLTokenizer.tokenize(rendered.html) {
                switch token {
                case .startTag(let name, let attributes, _):
                    #expect(!["script", "style", "iframe", "object", "svg", "math"].contains(name), "\(input.debugDescription)")
                    for attribute in attributes {
                        #expect(!attribute.name.hasPrefix("on"), "\(input.debugDescription)")
                        if ["href", "src"].contains(attribute.name), let value = attribute.value {
                            #expect(HTMLSanitizer.isAllowedURL(value, allowRasterData: true), "\(input.debugDescription)")
                        }
                    }
                case .rawTextElement(let name, _, _):
                    #expect(name == "style", "\(input.debugDescription)")
                default:
                    break
                }
            }
        }
    }

    @Test("CSS shortcuts still see escapes, any case and letters that fold to ASCII")
    func cssShortcuts() {
        for css in ["a:EXPRESSION(1)", "a:eXpreſſion(1)", "a:\\65xpression(1)"] {
            #expect(!HTMLSanitizer.sanitizeCSS(css).contains("(1)"), "\(css)")
        }
        #expect(HTMLSanitizer.sanitizeCSS("a:URL(javascript:x)") == "a:none")
        #expect(HTMLSanitizer.sanitizeCSS("a:\\75rl(javascript:x)") == "a:none")
        #expect(HTMLSanitizer.sanitizeCSS("\\40import 'x';a:b") == "a:b")
        #expect(HTMLSanitizer.sanitizeCSS("-MOZ-BINDING:x;a:b") == "a:b")
    }

    @Test("Repeated constructs take time in proportion to their number", .serialized, arguments: [
        // Each took from several seconds to minutes when every repetition looked back or ahead over the rest.
        String(repeating: "<title/>", count: 20_000),
        String(repeating: "<svg>", count: 40_000) + String(repeating: "</math>", count: 40_000),
        String(repeating: "<object>", count: 20_000) + String(repeating: "</x>", count: 20_000),
        String(repeating: "<div>", count: 20_000) + String(repeating: "</p>", count: 20_000),
        "<div style=\"" + String(repeating: "a:url(cid:x);", count: 120_000) + "\">",
    ])
    func repetitionIsNotQuadratic(input: String) {
        let elapsed = ContinuousClock().measure {
            _ = HTMLRenderingPipeline().render(input, options: HTMLRenderOptions(isDarkMode: true))
        }
        #expect(elapsed < .seconds(8))
    }

    @Test("Spaces after `<` don't make the template check backtrack")
    func templateSpaces() {
        let html = "<" + String(repeating: " ", count: 100_000) + "x template"
        let elapsed = ContinuousClock().measure {
            _ = HTMLRenderingPipeline.extractShadowRootFragment(from: "<p title=\"\(html)\">", isDarkMode: false, forceLightMode: false)
            _ = HTMLRenderingPipeline.extractShadowRootFragment(from: "<style>\(html)</style>", isDarkMode: false, forceLightMode: false)
        }
        #expect(elapsed < .seconds(8))
    }
}
