import Foundation
import Testing
@testable import HTMLRendering

private struct Random: RandomNumberGenerator {
    var state: UInt64
    mutating func next() -> UInt64 {
        state &+= 0x9E3779B97F4A7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
        z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
        return z ^ (z >> 31)
    }
}

/// HTML whose CSS is put together from tokens and escapes, aimed at what CSS reads differently from how
/// it looks: hex escapes with the whitespace they take up, bad strings, and something removable between
/// the halves of a word that fetches.
private struct Generator {
    var random: Random

    mutating func pick(_ values: [String]) -> String { values.randomElement(using: &random)! }
    mutating func chance(_ n: Int) -> Bool { Int.random(in: 0..<n, using: &random) == 0 }

    static let newlines = ["\n", "\r", "\u{0C}", "\r\n"]
    static let gaps = ["/*x*/", "/**/", "@import x;", "/*x*//*y*/", "@import 'a';", "expression(1)", "behavior:x;", "url(javascript:1)", "\\\n", "\n", " "]
    static let addresses = [
        "https://evil.example/t.png", "http://evil.example/t", "//evil.example/y", "a.png", "cid:a", "https:evil.example/z",
        "data:image/svg+xml,<svg xmlns=http://www.w3.org/2000/svg/>", "javascript:alert(1)", "data:image/png;base64,AA==",
    ]

    mutating func word() -> String {
        let word = pick(["url", "url", "url", "src", "image", "image-set", "-webkit-image-set", "@import", "expression"])
        let cut = chance(2) ? Int.random(in: 0...word.count, using: &random) : -1
        var out = ""
        for (index, character) in word.enumerated() {
            if index == cut { out += pick(Self.gaps) }
            if chance(5) {
                out += "\\" + String(character.unicodeScalars.first!.value, radix: 16) + pick(["", " ", "\t"] + Self.newlines)
            } else {
                out.append(character)
            }
        }
        if cut == word.count { out += pick(Self.gaps) }
        return out
    }

    mutating func quoted(_ text: String) -> String {
        let quote = pick(["\"", "'"])
        return quote + text + (chance(12) ? "" : quote)
    }

    mutating func call() -> String {
        let word = word()
        var argument = pick(Self.addresses)
        if chance(2) { argument = quoted(argument) }
        if word.hasPrefix("@") || chance(8) { return word + " " + argument + ";" }
        return word + "(" + argument + (chance(10) ? "" : ")")
    }

    mutating func piece() -> String {
        switch Int.random(in: 0..<12, using: &random) {
        case 0, 1, 2: return call()
        case 3: return pick(["background:", "b:", "color:red;", "background-color:#fff;", "content:", "x", "a", "p", "@media screen", "body", "html"])
        case 4: return pick(["{", "}", ";", ":", "(", ")", "\"", "'", ",", " ", "\\", "!important", "\\:", "\\;", "\\ "])
        case 5: return pick(Self.newlines)
        case 6: return pick(Self.gaps)
        case 7:
            // A bad string, and what a second quote would then hold.
            let quote = pick(["\"", "'"])
            return quote + pick(["a:", "a", ":", "x;y:"]) + pick(Self.newlines) + quote + pick([";", "", ":"])
                + pick(["background:", "b:", ""]) + call() + pick([";", ""]) + quote
        case 8: return quoted(pick(Self.addresses))
        case 9: return "\\" + pick(["75", "72", "6c", "22", "27", "28", "29", "3b", "3a", "2f", "40"]) + pick(["", " ", "\t"] + Self.newlines)
        case 10: return pick(["\u{2028}", "\u{A0}", "\u{301}", "<", "/", "*", "-->", "<!--", "#"])
        default: return pick(["background:", "p{", "color:", "list-style:"]) + call()
        }
    }

    mutating func css() -> String {
        (0..<Int.random(in: 1...6, using: &random)).map { _ in piece() }.joined()
    }

    mutating func attribute() -> String { escaped(css()) }

    /// What hid style sheets from browsers that had none, and Outlook's conditions.
    mutating func marker() -> String {
        pick(["<!--", "<!--", "-->", "-->", "--!>", "<!-->", "<!--->", "<!--[if mso]>", "<![endif]-->", "<!--<![endif]-->", "<!--[if !mso]><!-->", "/*<![CDATA[*/", "/*]]>*/", "]]>", "\\3c !--", "<", "<!", "--", ">", "}", ";", ""])
    }

    func escaped(_ value: String) -> String {
        value.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "\"", with: "&quot;")
    }

    // Raw text, void, foreign and unknown elements too, and `image`, which HTML reads as `img`.
    static let elements = [
        "p", "a", "area", "body", "html", "head", "table", "td", "div", "img", "image", "picture", "input", "video", "audio",
        "source", "track", "style", "script", "title", "textarea", "noscript", "iframe", "object", "embed", "link", "base", "meta",
        "svg", "use", "feimage", "math", "template", "select", "hr", "x-y",
    ]
    static let attributes = [
        "src", "srcset", "poster", "background", "style", "style", "href", "xlink:href", "data", "manifest", "icon", "content",
        "imagesrcset", "lowsrc", "dynsrc", "fill", "filter", "mask", "bgcolor", "text", "cite", "unheard-of", "title", "data-x", "onload",
    ]

    /// What does load, so that enough of what comes out has something at stake.
    mutating func live() -> String {
        let address = pick(["https://evil.example/t.png", "http://evil.example/t", "https:evil.example/z", "ht\ttps://evil.example/t"])
        let css = "display:block;background:" + pick(["url(\(address.filter { $0 != "\t" }))", "u\\72 l('\(chance(2) ? address : "ht\\\ntps:evil.example/t")')", "image-set('\(address)' 1x)"])
        return pick([
            "<img src=\"\(address)\">", "<image src=\"\(address)\">", "<img srcset=\"cid:a 1x, \(address.filter { $0 != "\t" }) 2x\">",
            "<table background=\"\(address)\"><td>hi</table>", "<video poster=\"\(address)\"></video>", "<input type=\"image\" src=\"\(address)\">",
            "<p style=\"\(css)\">hi</p>", "<p>hi</p><style style=\"\(css)\">p{color:red}</style>", "<style>p{\(css)}</style><p>hi</p>",
            "<picture><source srcset=\"\(address.filter { $0 != "\t" })\"><img></picture>",
            "<style>\(self.css())}p{\(css)}</style><p>hi</p>", "<p style=\"\(attribute());\(css)\">hi</p>",
        ])
    }

    /// Any attribute on any element, holding an address, perhaps with whitespace in it, or CSS.
    mutating func element() -> String {
        let name = pick(Self.elements)
        var out = "<" + name
        if name == "input" { out += " type=\"image\"" }
        if name == "link" { out += " rel=\"stylesheet\"" }
        for _ in 0..<Int.random(in: 1...3, using: &random) {
            let attribute = pick(Self.attributes)
            var value = attribute == "style" || chance(4) ? (chance(2) ? "display:block;background:" + call() : css()) : pick(Self.addresses)
            if chance(5) { value.insert(contentsOf: pick(Self.newlines + ["\t"]), at: value.index(value.startIndex, offsetBy: min(2, value.count))) }
            if attribute == "srcset" { value += pick(["", " 1x", " 2x, " + pick(Self.addresses) + " 1x"]) }
            out += " \(attribute)=\"\(escaped(value))\""
        }
        out += pick([">", ">", "/>"])
        return out + (name == "style" ? "p{color:red}" : "hi") + (chance(5) ? "" : "</\(name)>")
    }

    mutating func document() -> String {
        (0..<Int.random(in: 1...2, using: &random)).map { _ in
            switch Int.random(in: 0..<11, using: &random) {
            case 5...8: element()
            case 9, 10: live()
            case 0, 1: "<p style=\"\(attribute())\">hi</p>"
            case 2: "<style>\(css())</style><p>hi</p>"
            case 3: "<style>\(marker())\(css())\(marker())p{\(css())}\(marker())p{background:\(call())}\(marker())</style><p>hi</p>"
            default: "<body bgcolor=\"\(attribute())\" text=\"\(attribute())\" style=\"\(attribute())\">hi</body>"
            }
        }.joined()
    }
}

private func isRemote(_ address: String) -> Bool {
    let url = String(address.unicodeScalars.filter { $0.value > 0x20 }).lowercased()
    return url.hasPrefix("http:") || url.hasPrefix("https:") || url.hasPrefix("//") || url.hasPrefix("\\")
}

/// Whether there is a remote address anywhere in an attribute.
private func namesRemote(_ value: String) -> Bool {
    let text = String(value.unicodeScalars.filter { $0.value > 0x20 }).lowercased()
        .replacingOccurrences(of: "fastermail-cid://", with: "")
    return ["http:", "https:", "//"].contains { text.range(of: $0, options: .literal) != nil }
}

/// What in a finished document breaks the policy, going by its attributes and the tokens of its styles. With
/// `loadRemoteImages` off, that includes any remote address.
private func violation(in html: String, loadRemoteImages: Bool) -> String? {
    for token in HTMLTokenizer.tokenize(html) {
        var styles: [String] = []
        var attributes: [HTMLAttribute] = []
        switch token {
        case .doctype, .endTag, .text: continue
        case .comment: return "a comment"
        case .startTag(let name, let its, _):
            if ["script", "style", "iframe", "object", "embed", "link", "base", "svg", "math"].contains(name) { return "<\(name)>" }
            attributes = its.filter { !(name == "a" || name == "area") || $0.name != "href" }
        case .rawTextElement(let name, let its, let css):
            if name != "style" { return "<\(name)>" }
            if css.unicodeScalars.contains("<") { return "`<` in \(css.debugDescription)" }
            styles = [css]
            attributes = its
        }
        styles += attributes.filter { $0.name == "style" }.compactMap(\.value)
        for attribute in attributes where !["style", "title", "cite", "content", "data-x"].contains(attribute.name) {
            let value = attribute.value ?? ""
            let isBroken = switch attribute.name {
            case "src", "background", "poster": !loadRemoteImages && isRemote(value)
            case "srcset": !loadRemoteImages && value.split(whereSeparator: \.isWhitespace).contains { isRemote(String($0)) }
            // What isn't an image may never be remote.
            default: namesRemote(value)
            }
            if isBroken {
                return "remote \(attribute.name)=\((attribute.value ?? "").debugDescription)"
            }
        }
        for css in styles {
            var functions: [String] = []
            var addresses: [String] = []
            for token in CSSTokenizer.tokenize(css) {
                switch token.kind {
                case .url: addresses.append(token.value)
                case .function:
                    functions.append(token.name)
                    if token.name == "expression" { return "expression in \(css.debugDescription)" }
                case .delim("("): functions.append("")
                case .delim(")"): _ = functions.popLast()
                case .string:
                    if let name = functions.last, ["url", "image", "src"].contains(name) || name.hasSuffix("image-set") {
                        addresses.append(token.value)
                    }
                case .atKeyword where token.name == "import": return "@import in \(css.debugDescription)"
                default: break
                }
            }
            for address in addresses
            where !HTMLSanitizer.isAllowedURL(address, allowRasterData: true) || (!loadRemoteImages && isRemote(address)) {
                return "\(address.debugDescription) in \(css.debugDescription)"
            }
        }
    }
    return nil
}

private let proxy = ImageProxyRewriter(
    proxyBaseURL: URL(string: "https://proxy.fastermail.app")!, deviceId: "d", deviceKey: Data(repeating: 1, count: 32))

/// The first way, over every setting, that `html` comes out of the pipeline breaking the policy.
private func violation(rendering html: String) -> String? {
    for isDarkMode in [false, true] {
        for loadRemoteImages in [false, true] {
            for rewriter in [nil, proxy] {
                let rendered = HTMLRenderingPipeline(imageProxyRewriter: rewriter).render(
                    html, options: HTMLRenderOptions(isDarkMode: isDarkMode, loadRemoteImages: loadRemoteImages))
                let fragment = HTMLRenderingPipeline.extractShadowRootFragment(
                    from: rendered.html, isDarkMode: isDarkMode, forceLightMode: false, loadRemoteImages: loadRemoteImages)
                if let found = violation(in: rendered.html, loadRemoteImages: loadRemoteImages)
                    ?? violation(in: fragment, loadRemoteImages: loadRemoteImages) {
                    return "dark \(isDarkMode), images \(loadRemoteImages), proxy \(rewriter != nil): \(found)"
                }
                // Whatever would have loaded must be offered.
                if loadRemoteImages, rewriter == nil, let remote = violation(in: rendered.html, loadRemoteImages: false),
                   !HTMLRenderingPipeline().render(
                    html, options: HTMLRenderOptions(isDarkMode: isDarkMode, loadRemoteImages: false)).hasRemoteImages {
                    return "dark \(isDarkMode): not offered to load \(remote)"
                }
            }
        }
    }
    return nil
}

@Suite("Finished documents keep the policy")
struct FinishedDocumentTests {
    @Test("Whatever the CSS is made of, in every setting")
    func fuzz() {
        var generator = Generator(random: Random(state: 11))
        for _ in 0..<400 {
            let html = generator.document()
            let found = violation(rendering: html)
            #expect(found == nil, "\(html.debugDescription): \(found ?? "")")
            if found != nil { break }
        }
    }

    @Test("Removing something after an escape doesn't join what stood around it", arguments: [" ", "\t", "\n", "\r", "\u{0C}", "\r\n"])
    func joinsAfterEscapes(space: String) {
        for gap in ["/*x*/", "@import x;"] {
            for css in [
                "background:\\75\(space)\(gap)rl(\"data:image/svg+xml,<svg xmlns=http://www.w3.org/2000/svg/>\")",
                "@\\69\(space)\(gap)mport \"https://evil.example/x.css\";",
                "background:u\\72\\6c\(space)\(gap)(\"data:image/svg+xml,<svg xmlns=http://www.w3.org/2000/svg/>\")",
            ] {
                let attribute = css.replacingOccurrences(of: "\"", with: "&quot;")
                for html in ["<div style=\"\(attribute)\">hi</div>", "<style>\(css)</style>"] {
                    let found = violation(rendering: html)
                    #expect(found == nil, "\(html.debugDescription): \(found ?? "")")
                }
            }
        }
    }

    @Test("An address without slashes is offered to load too")
    func remoteWithoutSlashes() {
        for css in ["background:image-set(https:evil.example/t.png 1x),var(--a)", "background:url(https:evil.example/t.png)"] {
            let rendered = HTMLRenderingPipeline().render(
                "<p style=\"\(css)\">hi</p>", options: HTMLRenderOptions(isDarkMode: true, loadRemoteImages: false))
            #expect(rendered.hasRemoteImages, "\(css)")
        }
    }

    @Test("An address split up in a string is offered to load", arguments: [
        "background:url(\"ht\\\ntps:/\\\n/evil.example/t.png\")", "background:url(\"ht&#9;tps:evil.example/t.png\")",
        "background:url(&#9;h\\74 tps:evil.example/t.png)", "background:var(--a) url(\"ht\\\ntps:evil.example/t.png\")",
    ])
    func splitAddress(css: String) {
        // Either may be the one to take it away.
        let html = "<p style='\(css)'>hi</p>"
        for (result, held) in [
            HTMLSanitizer.holdingBackRemoteImages(in: html), HTMLSanitizer.enforcingPolicy(in: html, holdingImages: true),
        ] {
            #expect(!result.contains("example"))
            #expect(held)
        }
    }

    @Test("A style element's own attributes are held to the policy", arguments: [false, true])
    func styleElementAttributes(isDarkMode: Bool) {
        let html = """
            <style type="text/css" media="screen" src="https://evil.example/a" style="display:block;background:url(https://evil.example/t.png)">p{color:red}</style>
            """
        let found = violation(rendering: html)
        #expect(found == nil, "\(found ?? "")")
        let rendered = HTMLRenderingPipeline().render(html, options: HTMLRenderOptions(isDarkMode: isDarkMode, loadRemoteImages: false))
        #expect(rendered.html.contains("<style type=\"text/css\" media=\"screen\">"))
        // By themselves too, should an element ever get past the sanitizer with some.
        let held = HTMLSanitizer.holdingBackRemoteImages(in: "<style background=\"https://evil.example/t\"></style>")
        #expect(!held.html.contains("evil"))
        let checked = HTMLSanitizer.enforcingPolicy(in: "<style background=\"https://evil.example/t\"></style>", holdingImages: true)
        #expect(!checked.html.contains("evil"))
    }

    @Test("Only attributes that load nothing may name a remote address", arguments: [
        "<html manifest=\"https://evil.example/m\">", "<td unheard-of=\"https://evil.example/m\">", "<td fill=\"url(//evil.example/m)\">",
        "<td mask=\"url(h\\74 tps:evil.example)\">", "<td href=\"https://evil.example\">", "<td xlink:href=\"https://evil.example\">",
    ])
    func unknownAttributes(html: String) {
        for loadRemoteImages in [false, true] {
            let rendered = HTMLRenderingPipeline().render(html, options: HTMLRenderOptions(loadRemoteImages: loadRemoteImages))
            #expect(!rendered.html.contains("evil.example"))
            #expect(!rendered.hasRemoteImages)
        }
    }

    @Test("Harmless attributes keep their addresses, and offer nothing to load")
    func harmlessAttributes() {
        let html = """
            <html xmlns="http://www.w3.org/1999/xhtml" xmlns:v="urn:schemas-microsoft-com:vml"><body>\
            <a href="https://a.example/" title="https://a.example/" data-u="https://a.example/" originalsrc="https://a.example/">a</a></body></html>
            """
        let rendered = HTMLRenderingPipeline().render(html, options: HTMLRenderOptions(loadRemoteImages: false))
        #expect(rendered.html.contains("xmlns=\"http://www.w3.org/1999/xhtml\""))
        #expect(rendered.html.contains("<a href=\"https://a.example/\" title=\"https://a.example/\" data-u=\"https://a.example/\" originalsrc=\"https://a.example/\">"))
        #expect(!rendered.hasRemoteImages)
    }

    /// CSS as mail tools really write it.
    static let quirks = [
        "@media (max-width:600px){.c{width:100%}} p{color:#333333/*override*/!important;font-size:16px}",
        "p{color:/*a*/#333333/*b*/;/*c*/background:/*d*/#ffffff/*e*/url(a.png)/*f*/no-repeat/*g*/!important/*h*/}/*i*/",
        "p{color:#333333 ! important;margin:0!/*x*/important;border:1px/**/solid/**/rgba(0,0,0,0.1)/**/!important}",
        "/* Font Definitions */ @font-face{font-family:\"Cambria Math\";panose-1:2 4 5 3 5 4 6 3 2 4;mso-font-charset:0;} p.MsoNormal,li.MsoNormal{mso-style-unhide:no;margin:0in;font-size:11.0pt;mso-bidi-font-family:\"Times New Roman\";mso-ansi-language:EN-US} @page WordSection1{size:8.5in 11.0in;margin:1.0in 1.0in 1.0in 1.0in;} div.WordSection1{page:WordSection1;}",
        "@list l0:level1{mso-level-number-format:bullet;mso-level-text:\\F0B7;font-family:Symbol} a:link,span.MsoHyperlink{mso-style-priority:99;color:#0563C1}",
        "p{*zoom:1;_height:1%;filter:progid:DXImageTransform.Microsoft.gradient(startColorstr='#80000000',endColorstr='#80000000',GradientType=0);-ms-filter:\"progid:DXImageTransform.Microsoft.Alpha(Opacity=50)\";color:#111/*x*/}",
        "p{width:100px\\9;color:#222222\\9;voice-family:\"\\\"}\\\"\";voice-family:inherit}",
        "@charset \"utf-8\"; .a>.b{background:#ffffff url( 'data:image/png;base64,AA==' ) no-repeat;content:'\\201C'}",
        "@media only screen and (max-width:480px){table[class=\"w320\"]{width:320px!important}.x{color:#444444/*y*/!important}",
        "p{color:#333333;background-image:linear-gradient(to right,#ffffff,#eeeeee)",
        "p{color:#333333;;;}; } .b{color:rgba(0,0,0,.5)/*z*/!important}",
        "@supports (display:grid){p{width:calc(100% - (2*10px));color:var(--c,#333)}} .body{color:#000} BODY{background:#FFF}",
        "@import url('https://fonts.example/css?family=A'); @font-face{font-family:A;src:local('A'),url(data:font/woff;base64,AA==) format('woff')} p{color:#333}",
        "@media yahoo{*{overflow:visible!important}.y-overflow-hidden{overflow:hidden!important}} #outlook a{padding:0} .ExternalClass *{line-height:100%} u+#body a{color:inherit!important}",
        "<!--\n/* Font Definitions */\n@font-face\n\t{font-family:Calibri;\n\tpanose-1:2 15 5 2 2 2 4 3 2 4;}\np.MsoNormal, li.MsoNormal\n\t{margin:0in;\n\tfont-size:11.0pt;\n\tcolor:#333333;}\n@page WordSection1\n\t{size:8.5in 11.0in;}\ndiv.WordSection1\n\t{page:WordSection1;}\n-->",
        "<!--[if mso]> .a{color:#333333} <![endif]--> .b{color:#333333} <!--[if !mso]><!--> .c{background:#ffffff url(a.png)} <!--<![endif]--> .d{color:#333333}",
        "/*<![CDATA[*/ <!-- p{color:#333333/*x*/!important} --> /*]]>*/ @media screen{ <!-- p{color:rgb(1,2,3)} --> .b{color:#333333} }",
        "/* a */ @media /* b */ screen /* c */ and (min-width:1px) /* d */ { /* e */ p /* f */ { /* g */ color /* h */ : /* i */ #333 /* j */ ! /* k */ important /* l */ ; } }",
    ]

    @Test("The last check takes nothing from ordinary mail", arguments: quirks)
    func ordinaryQuirks(css: String) {
        // As a style element, one with a comment for Outlook around it, and declarations by themselves.
        let declarations = css.split(separator: "{").dropFirst().map { $0.prefix { $0 != "}" }.replacingOccurrences(of: "\"", with: "&quot;") }
        let html = "<!--[if mso]><style>p{color:red}</style><![endif]--><![if !mso]><style type=\"text/css\">\(css)</style><![endif]>"
            + declarations.map { "<p style=\"\($0)\">Hello</p>" }.joined()
        for loadRemoteImages in [false, true] {
            for isDarkMode in [false, true] {
                var before = HTMLSanitizer(allowDirectRemoteImages: loadRemoteImages).sanitize(html)
                if !loadRemoteImages { before = HTMLSanitizer.holdingBackRemoteImages(in: before).html }
                before = DarkModeStyler().apply(to: before, isDarkMode: isDarkMode).html
                let after = HTMLSanitizer.enforcingPolicy(in: before, holdingImages: !loadRemoteImages)
                #expect(after.html == before)
                #expect(!after.held)
                let fragment = HTMLRenderingPipeline.extractShadowRootFragment(
                    from: after.html, isDarkMode: isDarkMode, forceLightMode: false, loadRemoteImages: loadRemoteImages)
                #expect(fragment.components(separatedBy: "<style").count == before.components(separatedBy: "<style").count)
                #expect(fragment.components(separatedBy: " style=").count == before.components(separatedBy: " style=").count)
            }
        }
    }

    /// A style element's content, after sanitizing and with each run of whitespace as one space.
    private func sanitized(sheet: String) -> String? {
        for token in HTMLTokenizer.tokenize(HTMLSanitizer().sanitize("<style>\(sheet)</style>")) {
            if case .rawTextElement("style", _, let css) = token {
                return css.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            }
        }
        return nil
    }

    @Test("Comment markers around the rules of a style sheet go, and the rules stay", arguments: [
        ("<!-- p{color:red} -->", "p{color:red}"),
        ("<!--p{color:red}--><!--b{color:red}-->", "p{color:red}b{color:red}"),
        ("<!-- p{color:red}", "p{color:red}"),
        ("p{color:red} -->", "p{color:red}"),
        ("/*<![CDATA[*/<!-- p{color:red} -->/*]]>*/", "p{color:red}"),
        ("<!-- @import url(https://evil.example/a); --> p{color:red}", "p{color:red}"),
        ("@charset \"a\"; <!-- @media screen{p{color:red}} -->", "@charset \"a\"; @media screen{p{color:red}}"),
        ("p{content:\"-->\"}", "p{content:\"-->\"}"),
    ])
    func markersBetweenRules(css: String, expected: String) {
        #expect(sanitized(sheet: css) == expected)
    }

    // Taking the marker away would make a rule valid that isn't, and one Outlook alone is to see is one.
    @Test("A comment marker inside a rule still makes it invalid", arguments: [
        ("p --> b{color:red} i{color:red}", "p --> b{color:red} i{color:red}"),
        ("p <!-- b{color:red} i{color:red}", "p --> b{color:red} i{color:red}"),
        ("@media screen{<!-- p{color:red} -->}", "@media screen{--> p{color:red} -->}"),
        ("<!--[if mso]> p{color:red} <![endif]--> b{color:red} i{color:red}", "[if mso]> p{color:red} \\3c ![endif]--> b{color:red} i{color:red}"),
        ("<!--> p{color:red} i{color:red}", "> p{color:red} i{color:red}"),
        ("p<!--b{color:red} i{color:red}", "p/**/-->b{color:red} i{color:red}"),
        ("--!> p{color:red} i{color:red}", "--!> p{color:red} i{color:red}"),
    ])
    func markersInsideRules(css: String, expected: String) {
        let once = sanitized(sheet: css)
        #expect(once == expected)
        #expect(once.flatMap { sanitized(sheet: $0) } == once)
    }

    @Test("No comment marker opens in a finished document, whatever hides it", arguments: [
        "p{content:\"<!--\"}", "p{background:url(<!--)}", "p{content:\"\\3c !--\"}", "\\<!-- p{}", "<!<!---- p{}", "<!-- </sty\\6c e> -->", "p{a:<!--}",
    ])
    func hiddenMarkers(css: String) {
        for isDarkMode in [false, true] {
            let html = HTMLRenderingPipeline().render("<style>\(css)</style><p>hi</p>", options: HTMLRenderOptions(isDarkMode: isDarkMode)).html
            #expect(!html.contains("<!--"))
            #expect(html.contains("<p>hi</p>"))
        }
    }

    @Test("Word's and Outlook's styles apply, and adapt to dark mode")
    func outlookMessage() {
        let html = """
            <html><head><!--[if gte mso 9]><xml><o:x/></xml><![endif]--><!--[if !mso]><style>v\\:* {behavior:url(#default#VML);}</style><![endif]--><style><!--
            /* Style Definitions */
            p.MsoNormal {margin:0in; color:#333333;}
            --></style></head><body><!--[if mso]><table><tr><td>Outlook only</td></tr></table><![endif]-->\
            <!--[if !mso]><!--><p class="MsoNormal">All others</p><!--<![endif]--></body></html>
            """
        let light = HTMLRenderingPipeline().render(html).html
        #expect(light.contains("p.MsoNormal {margin:0in; color:#333333;}"))
        #expect(light.contains("All others") && !light.contains("Outlook only"))
        let dark = HTMLRenderingPipeline().render(html, options: HTMLRenderOptions(isDarkMode: true)).html
        #expect(dark.contains("p.MsoNormal {margin: 0in; color: #"))
        #expect(!dark.contains("#333333"))
        #expect(HTMLRenderingPipeline.extractShadowRootFragment(from: dark, isDarkMode: true, forceLightMode: false).contains("p.MsoNormal {margin: 0in"))
    }

    @Test("A comment before !important doesn't keep dark mode from the colour", arguments: [
        "#333333/*x*/!important", "#333333 /*x*/ ! /*y*/ important /*z*/", "/*x*/#333333/*y*/",
    ])
    func darkColourBeforeComment(value: String) {
        let html = "<style>@media (max-width:600px){.c{width:100%}} p{color:\(value);font-size:16px}</style><p style=\"color:\(value);border:1px solid rgba(0,0,0,0.1)\">hi</p>"
        let rendered = HTMLRenderingPipeline().render(html, options: HTMLRenderOptions(isDarkMode: true)).html
        #expect(rendered.contains(";border: 1px") || rendered.contains("; border: 1px"))
        #expect(rendered.contains("font-size: 16px"))
        #expect(!rendered.contains("#333333"))
    }

    @Test("Dark mode can't bring back an image that was held back", arguments: [
        "<p style='\"a:\n\";background:url(https://evil.example/tracker.png);\"'>hi</p>",
        "<style>p{\"a:\n\";background:url(https://evil.example/tracker.png);\"\nx}</style><p>hi</p>",
    ])
    func darkModeAfterHoldingBack(html: String) {
        let found = violation(rendering: html)
        #expect(found == nil, "\(found ?? "")")
    }

    @Test("Attributes made into the shadow root's style are held to the policy")
    func bodyAttributes() {
        let html = "<body text=\"&quot;a\" style=\"x:&quot;;background:url(javascript:1)\">hi</body>"
        let found = violation(rendering: html)
        #expect(found == nil, "\(found ?? "")")
    }

    // One at a time: all at once they starve the other timed tests.
    @Test("Deeply nested functions and brackets take linear time", .serialized, arguments: [
        "src(", "image(", "image-set(", "-webkit-image-set(", "url(\"a\" ", "expression(", "var(", "rgb(", "calc(", "(", "[", "{",
    ])
    func nesting(open: String) {
        // Quadratic, each takes minutes.
        let css = String(repeating: open, count: 10_000)
        let elapsed = ContinuousClock().measure {
            for html in ["<style>\(css)</style>", "<p style='\(css)'>hi</p>"] {
                _ = HTMLRenderingPipeline().render(html, options: HTMLRenderOptions(isDarkMode: true, loadRemoteImages: false))
            }
        }
        #expect(elapsed < .seconds(8))
    }
}
