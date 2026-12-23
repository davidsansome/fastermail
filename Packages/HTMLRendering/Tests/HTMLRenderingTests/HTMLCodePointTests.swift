import Foundation
import Testing
@testable import HTMLRendering

/// `String` compares whole characters and canonical equivalents, WebKit reads code points. These
/// join the character next to them: a combining mark, a variation selector and ZWJ the one before,
/// U+0600 (Prepend) the one after.
private let joiners = ["\u{301}", "\u{FE0F}", "\u{200D}"]
private let prepend = "\u{600}"

@Suite("HTML checks read code points, not characters")
struct HTMLCodePointTests {
    @Test("A character joined to a delimiter doesn't hide a CSS comment", arguments: joiners + [prepend])
    func cssComments(mark: String) {
        for css in ["a{b:c;/*\(mark)x*/d:e}", "a{b:c;\(mark)/*x*/d:e}", "a{b:c;/*x\(mark)*/d:e}", "a{b:c;/*x*/\(mark)d:e}"] {
            #expect(!HTMLSanitizer.sanitizeCSS(css).unicodeScalars.contains("x"), "\(css.debugDescription)")
        }
        #expect(HTMLSanitizer.sanitizeCSS("behavior/*\(mark)*/:x;a:b") == "a:b")
        #expect(HTMLSanitizer.sanitizeCSS("-moz-binding/*\(mark)*/:x;a:b") == "a:b")
    }

    @Test("CSS comments are only removed where CSS has comments", arguments: joiners)
    func cssCommentContexts(mark: String) {
        // The quote closes although a mark is joined to it, so the comment after it is one.
        #expect(HTMLSanitizer.sanitizeCSS("a:'x'\(mark)/*y*/;b:c") == "a:'x'\(mark);b:c")
        // A newline ends an unclosed string.
        #expect(HTMLSanitizer.sanitizeCSS("a:'x\n;/*y*/b:c") == "a:'x\n;b:c")
        // Text, not comments: in a string, after an escape, and in a `url()` with no quote.
        for css in ["a:'/*\(mark)*/'", "a\\/*{b:c}", "a{b:url(/*\(mark));c:d}", "a{b:\\55Rl( /*x*/);c:d}", "<!--url(/*y*/)"] {
            #expect(HTMLSanitizer.sanitizeCSS(css) == css, "\(css.debugDescription)")
        }
        // Not `url(` tokens, so these hold comments.
        for css in ["a:#url(/*y*/)", "a:1url(/*y*/)", "a:eurl(/*y*/)", "a:url(\"\"/*y*/)"] {
            #expect(!HTMLSanitizer.sanitizeCSS(css).unicodeScalars.contains("y"), "\(css.debugDescription)")
        }
        // Removing a comment must not make another out of what was on either side of it.
        #expect(HTMLSanitizer.sanitizeCSS("//**/*x*/b:url(javascript:1)") == "//**/*x*/b:none")
    }

    @Test("A joined character hides neither a URL scheme nor a remote URL", arguments: joiners)
    func urls(mark: String) {
        for url in ["javascript:\(mark)alert(1)", "vbscript:\(mark)x", "data:\(mark)text/html,x", "javascript\(prepend):x", "file:\(mark)///x"] {
            #expect(!HTMLSanitizer.isAllowedURL(url, allowRasterData: true), "\(url.debugDescription)")
        }
        for html in [
            "<img src=\"//\(mark)a.example/x\">",
            "<img src=\"https:\(mark)//a.example/x\">",
            "<div style=\"a:url(//\(mark)a.example/x)\\\"></div>",
        ] {
            #expect(HTMLSanitizer.holdingBackRemoteImages(in: html).held, "\(html.debugDescription)")
        }
    }

    @Test("A joined character hides neither a tag, an entity, a type nor a style", arguments: joiners)
    func otherDelimiters(mark: String) {
        let style = HTMLSanitizer().sanitize("<style>a:'</style\(mark)'</style>")
        #expect(!style.contains("</style\(mark)'"))
        for html in ["\(prepend)</template><p>", "<p>\(prepend)<template>", "<\(mark)</template ><p>"] {
            let fragment = HTMLRenderingPipeline.extractShadowRootFragment(from: html, isDarkMode: false, forceLightMode: false)
            #expect(!fragment.containsBytes("</template", ignoringASCIICase: true)
                && !fragment.containsBytes("<template", ignoringASCIICase: true), "\(html.debugDescription)")
        }
        #expect(HTMLTokenizer.decodeHTMLEntities("\(prepend)&amp;") == "\(prepend)&")
        #expect(CIDSchemeHandler.sanitizedMIMEType("text/html;\(mark)") == "application/octet-stream")

        let stripped = TrackerStripper().strip("<img src=\"https://a.example/x.png\" style=\"a:b\(prepend);display:none\">")
        #expect(stripped.blockedTrackerCount == 1)
    }

    @Test("Dark mode reads a quote that has a character joined to it", arguments: joiners)
    func darkModeStylesheet(mark: String) {
        let html = "<style>p{font-family:'x'\(mark)} p{color:#000000}</style><p>a</p>"
        let rendered = HTMLRenderingPipeline().render(html, options: HTMLRenderOptions(isDarkMode: true))
        #expect(!rendered.html.contains("color:#000000"))
    }
}
