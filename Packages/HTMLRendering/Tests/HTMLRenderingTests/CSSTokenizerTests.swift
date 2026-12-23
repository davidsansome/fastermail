import Foundation
import Testing
@testable import HTMLRendering

/// Kind and value of every token.
private func read(_ css: String) -> [String] {
    CSSTokenizer.tokenize(css).map { token in
        if case .delim(let c) = token.kind { return String(c) }
        return token.value.isEmpty ? "\(token.kind)" : "\(token.kind) \(token.value)"
    }
}

@Suite("CSS tokenizer (CSS Syntax 3 §4.3)")
struct CSSTokenizerTests {
    @Test("Comments, strings and escapes")
    func strings() {
        #expect(read("a/*b*/c/*") == ["ident a", "comment", "ident c", "comment"])
        #expect(read("\"a'/*b*/\"'c") == ["string a'/*b*/", "string c"])
        // A newline, however written, ends a bad string and isn't part of it.
        for newline in ["\n", "\r", "\u{0C}"] {
            #expect(read("\"a\(newline)b") == ["badString", "whitespace", "ident b"], "\(newline.debugDescription)")
        }
        // Escaped, it continues the string, and after a hex escape one is taken up.
        for newline in ["\n", "\r", "\u{0C}", "\r\n"] {
            #expect(read("\"a\\\(newline)b\"") == ["string ab"], "\(newline.debugDescription)")
            #expect(read("\"\\41\(newline)b\"") == ["string Ab"], "\(newline.debugDescription)")
        }
        #expect(read("\\75\\52 L \\0 \\110000x") == ["ident uRL", "whitespace", "ident \u{FFFD}\u{FFFD}x"])
        #expect(read("a\\\nb") == ["ident a", "\\", "whitespace", "ident b"])
    }

    @Test("URLs and bad URLs")
    func urls() {
        #expect(read("url(a/*b*/)") == ["url a/*b*/"])
        #expect(read("URL(  a  )x") == ["url a", "ident x"])
        #expect(read("u\\72l(\\29 b)") == ["url )b"])
        #expect(read("url(a") == ["url a"])
        #expect(read("url( 'a')") == ["function url", "whitespace", "string a", ")"])
        for bad in ["url(a b)", "url(a\"b)", "url(a(b)", "url(a\\\n)", "url(a\u{01})", "url(a b\\)c)"] {
            #expect(read(bad + "x") == ["badURL", "ident x"], "\(bad.debugDescription)")
        }
        // Not `url(`: a space, or another token's name.
        #expect(read("url (a)") == ["ident url", "whitespace", "(", "ident a", ")"])
        #expect(read("#url(") == ["hash", "("])
        #expect(read("@url(") == ["atKeyword url", "("])
        #expect(read("1url(") == ["number", "("])
        #expect(read("-1.5e+3url(") == ["number", "("])
        #expect(read("<!--url(a)-->") == ["htmlComment", "url a", "htmlComment"])
    }

    @Test("Tokens cover the source")
    func ranges() {
        var generator = SplitMix(state: 7)
        for _ in 0..<2_000 {
            let css = fuzzedCSS(&generator)
            var end = 0
            for token in CSSTokenizer.tokenize(css) {
                #expect(token.range.lowerBound == end && !token.range.isEmpty, "\(css.debugDescription)")
                end = token.range.upperBound
            }
            #expect(end == css.utf8.count, "\(css.debugDescription)")
        }
    }
}

private struct SplitMix: RandomNumberGenerator {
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
    "a", "{", "}", "(", ")", "[", "]", ":", ";", " ", "\n", "\r", "\u{0C}", "\t", "\"", "'", "\\", "/", "*", "/*", "*/", "@", "#", "<", "<!--", "-->", "!",
    "url", "url(", "URL(", "u\\72l(", "\\75", "image-set(", "-webkit-image-set(", "image(", "src(", "var(--x)", "@import ", "\\40", "import",
    "behavior", "-moz-binding", "expression(", "\u{2028}", "\u{A0}", "41", "0", ".", "%", "+", "-", "\u{301}", "\u{600}", "é", "\0",
    "javascript:x", "data:text/html,x", "file:///x", "https://r.example/x", "//r.example/x", "cid:a@b", "style", "</style",
]

private func fuzzedCSS(_ generator: inout SplitMix) -> String {
    (0..<Int.random(in: 1...24, using: &generator)).map { _ in fragments.randomElement(using: &generator)! }.joined()
}

/// Every address a browser could load from `css`, and whether an `@import` is left.
private func addresses(in css: String) -> (all: [String], hasImport: Bool) {
    let tokens = CSSTokenizer.tokenize(css)
    var all: [String] = []
    var functions: [String] = []
    for token in tokens {
        switch token.kind {
        case .url: all.append(token.value)
        case .function: functions.append(token.name)
        case .delim("("): functions.append("")
        case .delim(")"): _ = functions.popLast()
        case .string:
            if let function = functions.last, ["url", "image", "src"].contains(function) || function.hasSuffix("image-set") {
                all.append(token.value)
            }
        default: break
        }
    }
    return (all, tokens.contains { $0.kind == .atKeyword && $0.name == "import" })
}

@Suite("Finished CSS")
struct CSSInvariantTests {
    @Test("Sanitized CSS has no address that isn't allowed, and no @import")
    func sanitized() {
        var generator = SplitMix(state: 3)
        for _ in 0..<1_000 {
            let css = fuzzedCSS(&generator)
            let dark = HTMLRenderingPipeline().render("<style>\(css)</style>", options: HTMLRenderOptions(isDarkMode: true)).html
            for finished in [HTMLSanitizer.sanitizeCSS(css), styleContent(HTMLSanitizer().sanitize("<style>\(css)</style>")), styleContent(dark)] {
                let found = addresses(in: finished)
                for address in found.all {
                    #expect(HTMLSanitizer.isAllowedURL(address, allowRasterData: true),
                            "\(css.debugDescription) -> \(finished.debugDescription)")
                }
                #expect(!found.hasImport, "\(css.debugDescription) -> \(finished.debugDescription)")
            }
        }
    }

    @Test("CSS in a held-back message has only local addresses")
    func heldBack() {
        var generator = SplitMix(state: 4)
        for _ in 0..<3_000 {
            let css = fuzzedCSS(&generator)
            let html = HTMLSanitizer().sanitize("<style>\(css)</style>")
            let finished = styleContent(HTMLSanitizer.holdingBackRemoteImages(in: html).html)
            for address in addresses(in: finished).all {
                let url = address.filter { !$0.isWhitespace }.lowercased()
                #expect(!url.hasPrefix("http:") && !url.hasPrefix("https:") && !url.hasPrefix("//"),
                        "\(css.debugDescription) -> \(finished.debugDescription)")
            }
        }
    }

    private func styleContent(_ html: String) -> String {
        HTMLTokenizer.tokenize(html).compactMap {
            if case .rawTextElement("style", _, let content) = $0 { content } else { nil }
        }.joined()
    }

    @Test("Steps that scanned CSS their own way now read it as CSS does")
    func disagreements() {
        for css in [
            // `url(` in a string, which the scan ran on from, past the real one.
            "a: \"url(https://ok.example/\"; b: url(javascript:alert(1)); c: \")\"",
            // A bad string ended by `\r` or `\f`, likewise.
            "a: url(\"https://ok.example/a\u{0C}); b: url(javascript:alert(1));\")",
            "a: url(\"https://ok.example/a\r); b: url(javascript:alert(1));\")",
        ] {
            #expect(!addresses(in: HTMLSanitizer.sanitizeCSS(css)).all.contains { $0.hasPrefix("javascript") }, "\(css.debugDescription)")
        }
        // `url (` is no URL, so what follows is still read.
        #expect(HTMLSanitizer.sanitizeCSS("a: url (https://ok.example/ url(javascript:1))") == "a: url (https://ok.example/ none)")
        // A hex escape takes up the newline after it, so the string goes on and the comment is one.
        for newline in ["\n", "\r", "\u{0C}", "\r\n"] {
            #expect(HTMLSanitizer.sanitizeCSS("a: \"\\41\(newline)\"; behavior/**/:url(x);b:c") == "a: \"\\41\(newline)\"; b:c")
            #expect(HTMLSanitizer.sanitizeCSS("content: \"\\41\(newline)/*x*/\"") == "content: \"\\41\(newline)/*x*/\"")
        }
        #expect(HTMLSanitizer.sanitizeCSS("a:image-set(\"file:///x\" 1x)") == "a:none")
        // What `var()` puts in isn't known, and could be any address.
        #expect(HTMLSanitizer.sanitizeCSS("--a:\"file:///x\";a:image-set(var(--a) 1x)") == "--a:\"file:///x\";a:none")
        #expect(HTMLSanitizer.sanitizeCSS("a:rgb(var(--a)) url(a.png)") == "a:rgb(var(--a)) url(a.png)")
        #expect(HTMLSanitizer.sanitizeCSS("a:\\75/**/rl(javascript:1)") == "a:\\75/**/rl(javascript:1)")
        #expect(HTMLSanitizer.sanitizeCSS("u@import x;rl(javascript:1)") == "u/**/rl(javascript:1)")
        #expect(HTMLSanitizer.sanitizeCSS("a{scroll-behavior:smooth}") == "a{scroll-behavior:smooth}")
    }

    @Test("Dark mode rewriting a declaration doesn't make a URL out of a name")
    func darkModeRewriting() {
        for html in [
            "<style>p{a\\:url(javascript:1)}</style>", "<p style=\"a\\:url(javascript:1)\">",
            "<p style=\"a:\u{2028}url(javascript:1)\">", "<style>p{a:\u{A0}url(javascript:1)}</style>",
        ] {
            let rendered = HTMLRenderingPipeline().render(html, options: HTMLRenderOptions(isDarkMode: true)).html
            let tokens = HTMLTokenizer.tokenize(rendered).flatMap { token -> [CSSToken] in
                switch token {
                case .rawTextElement("style", _, let css): CSSTokenizer.tokenize(css)
                case .startTag(_, let attributes, _):
                    attributes.filter { $0.name == "style" }.flatMap { CSSTokenizer.tokenize($0.value ?? "") }
                default: []
                }
            }
            #expect(!tokens.contains { $0.kind == .url && $0.value.hasPrefix("javascript") }, "\(html.debugDescription)")
        }
    }

    @Test("Deeply nested group rules are adapted in one pass")
    func nestedGroupRules() {
        let css = String(repeating: "@media screen{", count: 20_000) + "p{color:#000000}" + String(repeating: "}", count: 20_000)
        var out = ""
        let elapsed = ContinuousClock().measure {
            out = HTMLRenderingPipeline().render("<style>\(css)</style><p>a</p>", options: HTMLRenderOptions(isDarkMode: true)).html
        }
        #expect(elapsed < .seconds(8))
        #expect(!out.contains("color:#000000"))
    }
}
