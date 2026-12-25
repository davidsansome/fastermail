import CryptoKit
import Foundation
import Testing
#if canImport(WebKit)
import WebKit
#endif
@testable import HTMLRendering

// MARK: - 1. HTMLSanitizer Tests

@Suite("HTMLSanitizer")
struct HTMLSanitizerTests {
    @Test("Strips active elements, form, base, meta refresh, link stylesheet, ping, and on* handlers")
    func stripsDangerousTagsAndAttributes() {
        let sanitizer = HTMLSanitizer(proxyHost: "proxy.fastermail.app")
        let malicious = """
        <!DOCTYPE html>
        <html>
        <head>
          <base href="https://evil.example/">
          <meta http-equiv="refresh" content="0;url=https://evil.example/phish">
          <meta http-equiv="Content-Security-Policy" content="default-src *">
          <link rel="stylesheet" href="https://evil.example/evil.css">
          <title>Hello</title>
        </head>
        <body onload="alert('body')">
          <script>alert('xss')</script>
          <SCRIPT type="text/javascript">steal()</SCRIPT>
          <iframe src="https://evil.example/frame">fallback</iframe>
          <object data="https://evil.example/flash.swf"><param name="a" value="b">inner</object>
          <embed src="https://evil.example/plugin.swf">
          <applet code="Evil.class">applet text</applet>
          <form action="https://evil.example/steal" method="post"><p>Safe text inside form</p></form>
          <a href="https://fastmail.com" ping="https://tracker.example/ping" onclick="evil()" onmouseover=steal()>Visit</a>
          <img src="https://cdn.example.com/pic.png" alt="1 > 0" onerror="alert(1)">
          <svg><foreignObject><body onload="alert(9)">injected</body></foreignObject></svg>
          <!-- [if IE]><script>ieXSS()</script><![endif] -->
        </body>
        </html>
        """

        let result = sanitizer.sanitize(malicious)
        let lower = result.lowercased()

        #expect(!lower.contains("<script"))
        #expect(!lower.contains("alert('xss')"))
        #expect(!lower.contains("steal()"))
        #expect(!lower.contains("<iframe"))
        #expect(!lower.contains("<object"))
        #expect(!lower.contains("<embed"))
        #expect(!lower.contains("<applet"))
        #expect(!lower.contains("<form"))
        #expect(!lower.contains("</form>"))
        #expect(!lower.contains("<base"))
        #expect(!lower.contains("http-equiv=\"refresh\""))
        #expect(!lower.contains("<link"))
        #expect(!lower.contains("ping="))
        #expect(!lower.contains("onload"))
        #expect(!lower.contains("onclick"))
        #expect(!lower.contains("onmouseover"))
        #expect(!lower.contains("onerror"))
        #expect(!lower.contains("foreignobject"))
        #expect(!lower.contains("iexss"))

        // Safe content preserved
        #expect(result.contains("href=\"https://fastmail.com\""))
        #expect(result.contains("Safe text inside form"))
        #expect(result.contains("src=\"https://cdn.example.com/pic.png\""))
        #expect(result.contains("Visit"))
    }

    @Test("Blocks javascript:, vbscript:, entity-encoded, control-char obfuscated, and data:text/html URLs")
    func blocksDangerousURLSchemes() {
        let sanitizer = HTMLSanitizer(proxyHost: "proxy.fastermail.app")
        let html = """
        <a href="javascript:alert(1)">js</a>
        <a href="JaVaScRiPt:alert(2)">js-case</a>
        <a href="java&#x09;script:alert(3)">js-tab</a>
        <a href="&#106;avascript:alert(4)">js-entity</a>
        <a href="&#0000106avascript:alert(5)">js-nosemi</a>
        <a href="vbscript:msgbox(1)">vbs</a>
        <a href="data:text/html,<script>alert(1)</script>">data-html</a>
        <a href="data:image/png;base64,iVBORw0KGgo=">data-img-in-href</a>
        <img src="data:text/html,<script>alert(1)</script>">
        <img src="data:image/svg+xml,<svg onload=alert(1)>">
        <img src="data:image/png;base64,iVBORw0KGgo=">
        <img srcset="javascript:alert(1) 1x, https://cdn.example.com/ok.png 2x">
        <a href="https://safe.example/page">safe</a>
        <a href="mailto:alice@example.com">mail</a>
        """

        let result = sanitizer.sanitize(html)
        let lower = result.lowercased()

        #expect(!lower.contains("javascript:"))
        #expect(!lower.contains("vbscript:"))
        #expect(!lower.contains("data:text/html"))
        #expect(!lower.contains("data:image/svg+xml"))
        // data: blocked on navigation href
        #expect(!result.contains("href=\"data:image/png"))
        // Safe raster data: allowed on <img src>
        #expect(result.contains("src=\"data:image/png;base64,iVBORw0KGgo=\""))
        // Safe srcset candidate kept, unsafe removed
        #expect(result.contains("srcset=\"https://cdn.example.com/ok.png 2x\""))
        // Safe links preserved
        #expect(result.contains("href=\"https://safe.example/page\""))
        #expect(result.contains("href=\"mailto:alice@example.com\""))
    }

    @Test("Strips CSS @import (including comment and hex-escape bypasses), expression(), and dangerous url()")
    func sanitizesCSSInStyleTagsAndAttributes() {
        let sanitizer = HTMLSanitizer(proxyHost: "proxy.fastermail.app")
        let html = """
        <html><head>
        <style>
          @import url("https://evil.example/a.css");
          @import 'https://evil.example/b.css' screen;
          @/**/import url(https://evil.example/c.css);
          @\\69 mport url(https://evil.example/d.css);
          @\\import url(https://evil.example/e.css);
          body { color: #222; background: url(javascript:alert(1)); }
          .x { width: expression(alert(1)); -moz-binding: url(https://evil.example/x.xml); behavior: url(xss.htc); }
          .safe { font-size: 16px; }
        </style>
        </head><body>
          <div style="background: url('data:text/html,<script>1</script>'); color: green;">Hi</div>
        </body></html>
        """

        let result = sanitizer.sanitize(html)
        let lower = result.lowercased()

        #expect(!lower.contains("@import"))
        #expect(!lower.contains("evil.example/a.css"))
        #expect(!lower.contains("evil.example/b.css"))
        #expect(!lower.contains("evil.example/c.css"))
        #expect(!lower.contains("evil.example/d.css"))
        #expect(!lower.contains("evil.example/e.css"))
        #expect(!lower.contains("javascript:"))
        #expect(!lower.contains("expression("))
        #expect(!lower.contains("-moz-binding"))
        #expect(!lower.contains("behavior:"))
        #expect(!lower.contains("data:text/html"))

        // Legitimate CSS rules preserved
        #expect(result.contains("color: #222"))
        #expect(result.contains(".safe { font-size: 16px; }"))
        #expect(result.contains("color: green"))
    }

    @Test("Prepends exact CSP meta as the VERY FIRST element in <head> for documents and fragments")
    func prependsCSPAsFirstHeadElement() {
        let sanitizer = HTMLSanitizer(proxyHost: "proxy.fastermail.app")
        let expectedCSP = "<meta http-equiv=\"Content-Security-Policy\" content=\"default-src 'none'; img-src fastermail-cid: https://proxy.fastermail.app data:; style-src 'unsafe-inline';\">"

        // Full HTML document with existing <head> (<title> dropped as non-<style> rawText element)
        let fullDoc = "<html><head><title>Email</title><style>p{color:black}</style></head><body><p>Hi</p></body></html>"
        let sanitizedFull = sanitizer.sanitize(fullDoc)
        #expect(sanitizedFull.hasPrefix("<!DOCTYPE html><html><head>\(expectedCSP)<style>p{color:black}</style>"))
        #expect(!sanitizedFull.lowercased().contains("<title"))

        // Ensure author-supplied CSP was stripped (only our CSP exists)
        let spoofedDoc = "<html><head><meta http-equiv=\"Content-Security-Policy\" content=\"default-src *\"><title>T</title></head><body>Hi</body></html>"
        let sanitizedSpoofed = sanitizer.sanitize(spoofedDoc)
        #expect(sanitizedSpoofed.hasPrefix("<!DOCTYPE html><html><head>\(expectedCSP)</head>"))
        #expect(!sanitizedSpoofed.contains("default-src *"))

        // Bare HTML fragment without <head>
        let fragment = "<p>Just a paragraph</p>"
        let sanitizedFragment = sanitizer.sanitize(fragment)
        #expect(sanitizedFragment.hasPrefix("<!DOCTYPE html><html><head>\(expectedCSP)</head><body>"))
        #expect(sanitizedFragment.contains("<p>Just a paragraph</p>"))
    }

    @Test("Blocks CSS escape breakout into </style> and neutralizes < / <!-- inside <style> raw text")
    func blocksCSSEscapeBreakout() {
        let sanitizer = HTMLSanitizer(proxyHost: "proxy.fastermail.app")

        // 1. Hex-escaped </style><iframe ...> MUST NEVER be decoded back into <style> raw text.
        let escapeBreakout = #"<style>\3c /style\3e \3c iframe srcdoc="<script>alert(1)</script>"\3e</style><p>Safe</p>"#
        let sanitizedBreakout = sanitizer.sanitize(escapeBreakout)
        #expect(!sanitizedBreakout.lowercased().contains("<iframe"))
        #expect(!sanitizedBreakout.lowercased().contains("srcdoc"))
        #expect(!sanitizedBreakout.lowercased().contains("<script"))
        #expect(sanitizedBreakout.contains("<p>Safe</p>"))

        // Direct sanitizeCSS call must also never emit decoded `<` or `</style>`.
        let directCSS = HTMLSanitizer.sanitizeCSS(#"\3c /style\3e body { color: red; }"#)
        #expect(!directCSS.lowercased().contains("</style"))
        #expect(!directCSS.contains("<"))

        // 2. Escaped @import / url(javascript:) / expression() still stripped while preserving original safe CSS.
        let escapedAttacks = #"@\69 mport url("https://evil.example/x.css"); body { background: u\72 l(j\61 vascript:alert(1)); width: expr\65 ssion(alert(1)); color: #123; }"#
        let sanitizedEscaped = HTMLSanitizer.sanitizeCSS(escapedAttacks)
        #expect(!sanitizedEscaped.lowercased().contains("evil.example"))
        #expect(!sanitizedEscaped.lowercased().contains("javascript"))
        #expect(!sanitizedEscaped.lowercased().contains("expression"))
        #expect(sanitizedEscaped.contains("color: #123"))

        // 3. Literal `<!--` inside <style> drops the <style> block; stray `<` is neutralized to `\3c `.
        let commentBreakout = #"<style>body { content: "<!--"; }</style><p>Ok</p>"#
        let sanitizedComment = sanitizer.sanitize(commentBreakout)
        #expect(!sanitizedComment.contains("<!--"))
        #expect(!sanitizedComment.lowercased().contains("<style"))

        let literalLT = #"<style>body { content: "<"; color: blue; }</style><p>Ok</p>"#
        let sanitizedLT = sanitizer.sanitize(literalLT)
        if let openStyle = sanitizedLT.range(of: "<style>"),
           let closeStyle = sanitizedLT.range(of: "</style>") {
            let styleInner = String(sanitizedLT[openStyle.upperBound..<closeStyle.lowerBound])
            #expect(!styleInner.contains("<"))
            #expect(styleInner.contains("\\3c "))
        }
    }

    @Test("Blocks foreign-content mXSS (<svg>/<math>) and drops non-<style> rawText elements (<title>/<textarea>)")
    func blocksForeignContentMXSSAndRawTextElements() {
        let sanitizer = HTMLSanitizer(proxyHost: "proxy.fastermail.app")

        // Classic DOMPurify foreign-content mXSS: <svg><style><img ... onerror=...><form ...></style></svg>
        let svgMXSS = #"<svg><style><p><img src="https://evil.example/t.gif" onerror="alert(1)"><form action="https://evil.example"></form></style></svg><p>After SVG</p>"#
        let resSVG = sanitizer.sanitize(svgMXSS)
        let lowerSVG = resSVG.lowercased()
        #expect(!lowerSVG.contains("<svg"))
        #expect(!lowerSVG.contains("onerror"))
        #expect(!lowerSVG.contains("<form"))
        #expect(!lowerSVG.contains("evil.example"))
        #expect(resSVG.contains("<p>After SVG</p>"))

        // Unclosed <style> inside <svg> must NOT swallow subsequent markup or bypass sanitization after </svg>.
        let unclosedStyleInSVG = #"<svg><style></svg><img src="https://cdn.example.com/pic.png" onerror="alert(2)"><p>Still visible</p>"#
        let resUnclosed = sanitizer.sanitize(unclosedStyleInSVG)
        #expect(!resUnclosed.lowercased().contains("<svg"))
        #expect(!resUnclosed.lowercased().contains("onerror"))
        #expect(resUnclosed.contains("https://cdn.example.com/pic.png"))
        #expect(resUnclosed.contains("<p>Still visible</p>"))

        // <math> subtree stripped entirely.
        let mathMXSS = #"<math><style><img src=x onerror=alert(3)></style></math><p>After Math</p>"#
        let resMath = sanitizer.sanitize(mathMXSS)
        #expect(!resMath.lowercased().contains("<math"))
        #expect(!resMath.lowercased().contains("onerror"))
        #expect(resMath.contains("<p>After Math</p>"))

        // Non-<style> rawText elements (<title>, <textarea>) dropped.
        let rawTextHTML = #"<title>Spoof</title><textarea><img src=x onerror=alert(4)></textarea><p>Body</p>"#
        let resRaw = sanitizer.sanitize(rawTextHTML)
        #expect(!resRaw.lowercased().contains("<title"))
        #expect(!resRaw.lowercased().contains("<textarea"))
        #expect(!resRaw.lowercased().contains("onerror"))
        #expect(resRaw.contains("<p>Body</p>"))
    }

    @Test("Always emits <!DOCTYPE html> and canonical <head> CSP first even when author puts content before <head>")
    func enforcesCanonicalHeadCSPBeforeBodyContent() throws {
        let sanitizer = HTMLSanitizer(proxyHost: "proxy.fastermail.app")
        let expectedPrefix = "<!DOCTYPE html><html><head>\(sanitizer.cspMetaTag)</head><body>"

        let cases = [
            #"x<head><style>p{color:red}</style></head><img src="https://evil.example/x">"#,
            #"<img src="https://evil.example/x"><head></head>"#,
            #"<body><p>First</p></body><head></head>"#,
            #"<div>Lead</div><html><head><style>p{color:blue}</style></head><body><p>Body</p></body></html>"#,
        ]

        for malicious in cases {
            let result = sanitizer.sanitize(malicious)
            #expect(result.hasPrefix(expectedPrefix))
            let cspRange = try #require(result.range(of: sanitizer.cspMetaTag))
            let bodyRange = try #require(result.range(of: "<body>"))
            #expect(cspRange.upperBound < bodyRange.lowerBound)
        }
    }
}

// MARK: - 2. ContentRuleListBuilder Tests

@Suite("ContentRuleListBuilder")
struct ContentRuleListBuilderTests {
    @Test("Generates default-deny JSON rules allowing only about:, fastermail-cid:, raster data:, and proxy host")
    func generatesStrictDefaultDenyRules() throws {
        let builder = ContentRuleListBuilder(proxyHost: "proxy.fastermail.app")
        let json = try builder.buildJSON(prettyPrinted: true)
        let data = try #require(json.data(using: .utf8))
        let rules = try JSONDecoder().decode([ContentRuleListBuilder.Rule].self, from: data)

        // Rule 0 must be catch-all block
        #expect(rules.first?.trigger.urlFilter == ".*")
        #expect(rules.first?.action.type == "block")

        // Must allow about: document, fastermail-cid:, raster data:image/*, and proxy host images
        #expect(rules.contains { $0.trigger.urlFilter == "^about:" && $0.action.type == "ignore-previous-rules" })
        #expect(rules.contains { $0.trigger.urlFilter == "^fastermail-cid:" && $0.action.type == "ignore-previous-rules" })
        #expect(rules.contains { $0.trigger.urlFilter == "^data:image/png[;,]" && $0.trigger.resourceType == ["image"] })
        #expect(!rules.contains { $0.trigger.urlFilter.contains("svg") })

        let proxyRule = try #require(rules.last)
        #expect(proxyRule.action.type == "ignore-previous-rules")
        #expect(proxyRule.trigger.resourceType == ["image"])
        #expect(proxyRule.trigger.urlFilter == #"^https://proxy\.fastermail\.app/img[/?]"#)
    }

    @Test("Omits proxy host allow rule when allowProxiedImages is false and supports local HTTP proxy")
    func remoteImageToggleAndLocalHTTPProxy() throws {
        let disabledBuilder = ContentRuleListBuilder(
            proxyHost: "proxy.fastermail.app",
            allowProxiedImages: false
        )
        let disabledRules = disabledBuilder.buildRules()
        #expect(!disabledRules.contains { $0.trigger.urlFilter.contains("proxy") })

        let localURL = try #require(URL(string: "http://127.0.0.1:41234"))
        let localBuilder = ContentRuleListBuilder(proxyBaseURL: localURL)
        let localRules = localBuilder.buildRules()
        #expect(localRules.last?.trigger.urlFilter == #"^http://127\.0\.0\.1:41234/img[/?]"#)

        let prefixedURL = try #require(URL(string: "https://proxy.example.com/v1"))
        let prefixedBuilder = ContentRuleListBuilder(proxyBaseURL: prefixedURL)
        #expect(prefixedBuilder.buildRules().last?.trigger.urlFilter == #"^https://proxy\.example\.com/v1/img[/?]"#)
    }

    #if canImport(WebKit)
    @Test("Generated JSON compiles cleanly with WebKit WKContentRuleListStore")
    @MainActor
    func compilesWithRealWebKitStore() async throws {
        let builder = ContentRuleListBuilder(proxyHost: "proxy.fastermail.app")
        let uniqueId = "com.davidsansome.fastermail.test.\(UUID().uuidString)"
        let compiled = try await builder.compile(identifier: uniqueId)
        #expect(compiled.identifier == uniqueId)

        // Clean up compiled test rule list from default store
        if let store = WKContentRuleListStore.default() {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                store.removeContentRuleList(forIdentifier: uniqueId) { _ in
                    continuation.resume()
                }
            }
        }
    }
    #endif
}

// MARK: - 3. TrackerStripper Tests

@Suite("TrackerStripper")
struct TrackerStripperTests {
    @Test("Strips known email tracker domains and reports count and deduplicated domains")
    func stripsKnownTrackerDomains() {
        let stripper = TrackerStripper()
        let html = """
        <body>
          <img src="https://u12345.ct.sendgrid.net/wf/open?upn=abc">
          <img src="https://us10.list-manage.com/track/open.php?u=1">
          <img src="https://t.hubspotemail.net/e3t/Ctc/abc">
          <img src="https://trk.klclick1.com/wf/open?id=2">
          <img src="https://open.s7.exacttarget.com/open.aspx?ffcb=1">
          <img src="https://email.mg.newsletter.example/o/eJw123">
          <img src="https://email.mixmax.com/img/abc">
          <img src="https://r.superhuman.com/abc123">
          <img src="https://t.mailtrack.io/trace/mail/abc.png">
          <img src="https://r20.rs6.net/on.jsp?a=1">
          <img src="https://links.iterable.com/e/o/abc">
          <img src="https://ablink.news.braze.com/wf/open">
          <img src="https://pstmrk.it/open/xyz">
          <img src="https://cmail19.com/t/i-o-abc/l.gif">
          <img src="https://u12345.ct.sendgrid.net/wf/open?upn=dup">
          <img src="https://cdn.example.com/photos/hero.jpg" width="600" height="400">
        </body>
        """

        let result = stripper.strip(html)

        #expect(result.blockedTrackerCount == 15)
        #expect(result.blockedDomains.count == 14) // duplicate sendgrid subdomain deduplicated
        #expect(result.blockedDomains.contains("u12345.ct.sendgrid.net"))
        #expect(result.blockedDomains.contains("r.superhuman.com"))
        #expect(result.blockedDomains.contains("cmail19.com"))
        #expect(!result.html.contains("sendgrid.net"))
        #expect(!result.html.contains("superhuman.com"))
        #expect(!result.html.contains("mailtrack.io"))
        // Legitimate image remains
        #expect(result.html.contains("https://cdn.example.com/photos/hero.jpg"))
    }

    @Test("Strips heuristic 1x1, 2x2, hidden, opacity:0, and /open /pixel /track /beacon spy pixels while preserving safe images")
    func stripsHeuristicSpyPixels() {
        let stripper = TrackerStripper()
        let html = """
        <body>
          <img src="https://a.example.com/img1.gif" width="1" height="1">
          <img src="https://b.example.com/img2.png" style="width: 2px; height: 2px;">
          <img src="https://c.example.com/img3.png" style="display: none !important;">
          <img src="https://d.example.com/img4.png" style="visibility: hidden;">
          <img src="https://e.example.com/img5.png" style="opacity: 0;">
          <img src="https://f.example.com/open.gif" width="100" height="100">
          <img src="https://g.example.com/pixel/abc123">
          <img src="https://h.example.com/v1/track/xyz">
          <img src="https://i.example.com/beacon.png">
          <img src="https://j.example.com/img6.png" hidden>
          <img src="https://cdn.example.com/open-source-logo.png" width="120" height="40">
          <img src="fastermail-cid://inline-spacer" width="1" height="1">
          <img src="data:image/png;base64,iVBORw0KGgo=" width="1" height="1">
        </body>
        """

        let result = stripper.strip(html)

        #expect(result.blockedTrackerCount == 10)
        #expect(result.blockedDomains == [
            "a.example.com", "b.example.com", "c.example.com", "d.example.com", "e.example.com",
            "f.example.com", "g.example.com", "h.example.com", "i.example.com", "j.example.com",
        ])
        // Non-tracker image with "open-source" prefix NOT falsely stripped
        #expect(result.html.contains("https://cdn.example.com/open-source-logo.png"))
        // Local inline CID and data URLs NOT stripped
        #expect(result.html.contains("fastermail-cid://inline-spacer"))
        #expect(result.html.contains("data:image/png;base64,iVBORw0KGgo="))
    }

    @Test("Strips trackers across background, poster, <input src>, mixed <img srcset>, and inbound /img proxy URLs")
    func stripsTrackersAcrossAllAttributesAndInboundProxyURLs() throws {
        let proxyBase = try #require(URL(string: "https://proxy.fastermail.app"))
        let stripper = TrackerStripper(proxyBaseURL: proxyBase)

        let wrappedTrackerU = Base64URL.encode(Data("https://u99.ct.sendgrid.net/wf/open?upn=secret".utf8))
        let attackerProxiedTracker = "https://proxy.fastermail.app/img?did=attacker&u=\(wrappedTrackerU)&exp=9999999999&sig=forged"

        let html = """
        <table background="https://u1.ct.sendgrid.net/wf/open">
          <tr><td>
            <video poster="https://t.mailtrack.io/trace/mail/vid.png"></video>
            <input type="image" src="https://r.superhuman.com/open123">
            <img src="https://cdn.example.com/hero.jpg" srcset="https://cdn.example.com/hero.jpg 1x, https://t.hubspotemail.net/e3t/Ctc/abc 2x">
            <img src="\(attackerProxiedTracker)">
          </td></tr>
        </table>
        """

        let result = stripper.strip(html)
        #expect(result.blockedTrackerCount == 5)
        #expect(!result.html.contains("sendgrid.net"))
        #expect(!result.html.contains("mailtrack.io"))
        #expect(!result.html.contains("superhuman.com"))
        #expect(!result.html.contains("hubspotemail.net"))
        #expect(!result.html.contains("did=attacker"))
        #expect(result.blockedDomains.contains("u99.ct.sendgrid.net"))
        // Safe hero image and safe 1x srcset candidate preserved
        #expect(result.html.contains("src=\"https://cdn.example.com/hero.jpg\""))
        #expect(result.html.contains("srcset=\"https://cdn.example.com/hero.jpg 1x\""))
    }
}

@Suite("Images that must not be mistaken for trackers")
struct TrackerFalsePositiveTests {
    @Test("Keeps pictures hosted by email platforms and in innocently named folders", arguments: [
        "https://cdn.mcauto-images-production.sendgrid.net/abc/def/600x200.png",
        "https://files.constantcontact.com/abc/hero.jpg",
        "https://i1.cmail20.com/ei/j/AB/hero.png",
        "https://img.createsend1.com/ei/logo.jpg",
        "https://store.example.com/pixel/pixel-9.jpg",
        "https://www.example.com/open/banner.webp",
    ])
    func keepsContentImages(url: String) {
        let result = TrackerStripper().strip("<img src=\"\(url)\" width=\"600\">")
        #expect(result.html.contains(url))
        #expect(result.blockedTrackerCount == 0)
    }

    @Test("Still strips trackers served from content hosts", arguments: [
        "<img src=\"https://cdn.example.sendgrid.net/wf/open?u=1\">",
        "<img src=\"https://files.constantcontact.com/a.png\" width=\"1\" height=\"1\">",
        "<img src=\"https://example.com/track/1x1.png\">",
    ])
    func stripsTrackersOnContentHosts(html: String) {
        #expect(TrackerStripper().strip(html).blockedTrackerCount == 1)
    }
}

// MARK: - 4. ImageProxyRewriter Tests

@Suite("ImageProxyRewriter")
struct ImageProxyRewriterTests {
    @Test("Proxies CSS background images and drops CSS trackers")
    func rewritesCSSBackgrounds() throws {
        let rewriter = ImageProxyRewriter(
            proxyBaseURL: try #require(URL(string: "https://proxy.example")),
            deviceId: "d",
            deviceKey: Data(repeating: 1, count: 32)
        )
        let html = """
        <style>.a { background: url(https://cdn.example.com/a.png?x=1&y=2) no-repeat }</style>
        <td style="background-image:url('https://cdn.example.com/b.png')">x</td>
        <td style="background:url(https://u1.ct.sendgrid.net/wf/open)">y</td>
        <td style="background:url(fastermail-cid://logo)">z</td>
        <td style="background:url(https://u1.ct.sendgrid.net/wf/open)no-repeat">w</td>
        """
        let result = rewriter.rewriteHTML(html)
        #expect(result.components(separatedBy: "https://proxy.example/img?").count == 3)
        #expect(!result.contains("cdn.example.com"))
        #expect(!result.contains("sendgrid"))
        #expect(result.contains("none no-repeat"))
        #expect(result.contains("fastermail-cid://logo"))
        #expect(result.contains("u=" + Base64URL.encode(Data("https://cdn.example.com/a.png?x=1&y=2".utf8))))
    }

    @Test("Computes exact HMAC-SHA256 v1|u|exp unpadded base64url signature vector")
    func verifiesHMACVectorAndTamperDetection() throws {
        let proxyBase = try #require(URL(string: "https://proxy.fastermail.app"))
        let keyData = Data("0123456789abcdef0123456789abcdef".utf8)
        let rewriter = ImageProxyRewriter(
            proxyBaseURL: proxyBase,
            deviceId: "dev-42",
            deviceKey: keyData
        )

        let targetURL = try #require(URL(string: "https://cdn.example.com/photos/cat.jpg?w=800"))
        // Fixed timestamp: 2026-12-14T12:00:00Z -> unix 1797249600
        let fixedNow = Date(timeIntervalSince1970: 1_797_249_600)
        let proxied = try #require(rewriter.proxiedURL(for: targetURL, now: fixedNow))

        let components = try #require(URLComponents(url: proxied, resolvingAgainstBaseURL: false))
        #expect(components.scheme == "https")
        #expect(components.host == "proxy.fastermail.app")
        #expect(components.path == "/img")

        let query = Dictionary(uniqueKeysWithValues: (components.queryItems ?? []).map { ($0.name, $0.value ?? "") })
        #expect(query["did"] == "dev-42")

        let expectedU = Base64URL.encode(Data(targetURL.absoluteString.utf8))
        #expect(query["u"] == expectedU)
        #expect(Base64URL.decode(expectedU).flatMap { String(data: $0, encoding: .utf8) } == targetURL.absoluteString)

        let expectedExp = ImageProxyRewriter.nextWeekBucketEnd(for: fixedNow)
        #expect(query["exp"] == String(expectedExp))

        // Independently compute HMAC-SHA256(keyData, "v1|" + u + "|" + exp)
        let expectedMAC = HMAC<SHA256>.authenticationCode(
            for: Data("v1|\(expectedU)|\(expectedExp)".utf8),
            using: SymmetricKey(data: keyData)
        )
        let expectedSig = Base64URL.encode(Data(expectedMAC))
        #expect(expectedSig.count == 43) // 32 bytes unpadded base64url
        #expect(!expectedSig.contains("="))
        #expect(!expectedSig.contains("+"))
        #expect(!expectedSig.contains("/"))
        #expect(query["sig"] == expectedSig)

        // Verification succeeds for exact parameters and fails on any tamper
        #expect(rewriter.verifySignature(expectedSig, encodedURL: expectedU, expires: expectedExp))
        #expect(!rewriter.verifySignature(expectedSig, encodedURL: expectedU, expires: expectedExp + 1))
        #expect(!rewriter.verifySignature(expectedSig, encodedURL: expectedU + "A", expires: expectedExp))
    }

    @Test("Next-week bucket exp stays identical all week and retains >= 7d / <= 14d across rollover")
    func weeklyBucketRolloverStability() throws {
        let week = ImageProxyRewriter.weekBucketSeconds // 604_800
        let bucketStart: Int64 = 2_970 * week // exact UTC weekly boundary
        let day1 = Date(timeIntervalSince1970: TimeInterval(bucketStart + 3_600))
        let day6LastSec = Date(timeIntervalSince1970: TimeInterval(bucketStart + week - 1))
        let nextWeekStart = Date(timeIntervalSince1970: TimeInterval(bucketStart + week))

        let expDay1 = ImageProxyRewriter.nextWeekBucketEnd(for: day1)
        let expDay6 = ImageProxyRewriter.nextWeekBucketEnd(for: day6LastSec)
        let expNextWeek = ImageProxyRewriter.nextWeekBucketEnd(for: nextWeekStart)

        // Stable across the entire week for URLCache hits
        #expect(expDay1 == expDay6)
        #expect(expDay1 == (2_970 + 2) * week)

        // Even 1 second before rollover, URL stays valid for another full week + 1 second
        let remainingAtEndOfWeek = expDay6 - Int64(day6LastSec.timeIntervalSince1970)
        #expect(remainingAtEndOfWeek == week + 1)

        // After rollover, advances by exactly 1 week and stays within Worker's 14-day max TTL
        #expect(expNextWeek == expDay1 + week)
        let ttlAtRollover = expNextWeek - Int64(nextWeekStart.timeIntervalSince1970)
        #expect(ttlAtRollover == 2 * week) // exactly 14 days

        // Full rewritten URL is byte-for-byte identical on day 1 and day 6
        let proxyBase = try #require(URL(string: "https://proxy.fastermail.app"))
        let rewriter = ImageProxyRewriter(proxyBaseURL: proxyBase, deviceId: "d1", deviceKey: Data(repeating: 0xAB, count: 32))
        let target = try #require(URL(string: "https://images.example.com/banner.webp"))
        #expect(rewriter.proxiedURL(for: target, now: day1) == rewriter.proxiedURL(for: target, now: day6LastSec))
        #expect(rewriter.proxiedURL(for: target, now: day6LastSec) != rewriter.proxiedURL(for: target, now: nextWeekStart))
    }

    @Test("Rewrites img src, srcset, source srcset, and background while leaving cid/data/already-proxied untouched")
    func rewritesHTMLAttributes() throws {
        let proxyBase = try #require(URL(string: "https://proxy.fastermail.app"))
        let rewriter = ImageProxyRewriter(proxyBaseURL: proxyBase, deviceId: "dev-1", deviceKey: Data(repeating: 0x42, count: 32))
        let now = Date(timeIntervalSince1970: 1_797_249_600)

        let existingProxied = try #require(rewriter.proxiedURL(for: URL(string: "https://cdn.example.com/already.png")!, now: now))
        let html = """
        <table background="https://cdn.example.com/bg.jpg">
          <tr><td>
            <picture>
              <source srcset="https://cdn.example.com/a.webp 1x, https://cdn.example.com/a@2x.webp 2x">
              <img src="http://cdn.example.com/photo.jpg" srcset="https://cdn.example.com/p1.jpg 400w, https://cdn.example.com/p2.jpg 800w">
            </picture>
            <img src="fastermail-cid://inline-1">
            <img src="data:image/png;base64,iVBORw0KGgo=">
            <img src="\(existingProxied.absoluteString)">
          </td></tr>
        </table>
        """

        let rewritten = rewriter.rewriteHTML(html, now: now)

        #expect(!rewritten.contains("background=\"https://cdn.example.com/bg.jpg\""))
        #expect(!rewritten.contains("src=\"http://cdn.example.com/photo.jpg\""))
        #expect(!rewritten.contains("https://cdn.example.com/a.webp"))
        #expect(!rewritten.contains("https://cdn.example.com/a@2x.webp"))
        #expect(!rewritten.contains("https://cdn.example.com/p1.jpg"))
        #expect(!rewritten.contains("https://cdn.example.com/p2.jpg"))
        #expect(rewritten.contains("https://proxy.fastermail.app/img?did=dev-1"))
        #expect(rewritten.contains(" 1x, "))
        #expect(rewritten.contains(" 2x"))
        #expect(rewritten.contains(" 400w, "))
        #expect(rewritten.contains(" 800w"))
        #expect(rewritten.contains("src=\"fastermail-cid://inline-1\""))
        #expect(rewritten.contains("src=\"data:image/png;base64,iVBORw0KGgo=\""))
        // Not double-proxied
        let existingEscaped = HTMLTokenizer.escapeAttributeValue(existingProxied.absoluteString)
        #expect(rewritten.contains("src=\"\(existingEscaped)\""))
    }

    @Test("Never passes through attacker-signed /img URLs: strips wrapped trackers, re-signs safe images, and skips trackers")
    func hardensInboundProxyURLsAndSkipsTrackers() throws {
        let proxyBase = try #require(URL(string: "https://proxy.fastermail.app"))
        let myRewriter = ImageProxyRewriter(proxyBaseURL: proxyBase, deviceId: "my-device", deviceKey: Data(repeating: 0x11, count: 32))
        let attackerRewriter = ImageProxyRewriter(proxyBaseURL: proxyBase, deviceId: "attacker-dev", deviceKey: Data(repeating: 0x99, count: 32))
        let now = Date(timeIntervalSince1970: 1_797_249_600)

        // 1. Direct tracker URL refused by proxiedURL and stripped in rewriteHTML across all attributes
        let directTracker = try #require(URL(string: "https://u1.ct.sendgrid.net/wf/open"))
        #expect(myRewriter.proxiedURL(for: directTracker, now: now) == nil)

        // 2. Inbound /img URL wrapping a tracker signed by attacker -> refused & stripped
        let wrappedTrackerU = Base64URL.encode(Data("https://u1.ct.sendgrid.net/wf/open".utf8))
        let attackerTrackerURL = try #require(URL(string: "https://proxy.fastermail.app/img?did=attacker-dev&u=\(wrappedTrackerU)&exp=9999999999&sig=abc"))
        #expect(myRewriter.proxiedURL(for: attackerTrackerURL, now: now) == nil)

        // 3. Inbound /img URL wrapping a SAFE image signed by attacker -> decoded and RE-SIGNED with my-device key
        let safeTarget = try #require(URL(string: "https://cdn.example.com/photo.png"))
        let attackerSafeProxy = try #require(attackerRewriter.proxiedURL(for: safeTarget, now: now))
        let resigned = try #require(myRewriter.proxiedURL(for: attackerSafeProxy, now: now))
        #expect(resigned == myRewriter.proxiedURL(for: safeTarget, now: now))
        #expect(resigned.absoluteString.contains("did=my-device"))
        #expect(!resigned.absoluteString.contains("did=attacker-dev"))

        // 4. Malformed inbound /img URL (missing `u` or nested proxy) -> rejected & stripped
        let malformedProxy = try #require(URL(string: "https://proxy.fastermail.app/img?did=attacker-dev&sig=abc"))
        #expect(myRewriter.proxiedURL(for: malformedProxy, now: now) == nil)
        let nestedU = Base64URL.encode(Data(attackerSafeProxy.absoluteString.utf8))
        let nestedProxy = try #require(URL(string: "https://proxy.fastermail.app/img?did=attacker-dev&u=\(nestedU)&exp=1&sig=x"))
        #expect(myRewriter.proxiedURL(for: nestedProxy, now: now) == nil)

        // 5. HTML rewrite strips tracker attributes & attacker proxy-tracker URLs, re-signs safe inbound proxy URL
        let html = """
        <td background="https://t.mailtrack.io/trace/bg.png">
          <img src="\(attackerTrackerURL.absoluteString)">
          <img src="\(attackerSafeProxy.absoluteString)">
          <input type="image" src="https://r.superhuman.com/px">
          <video poster="https://u1.ct.sendgrid.net/wf/open"></video>
        </td>
        """
        let rewritten = myRewriter.rewriteHTML(html, now: now)
        #expect(!rewritten.contains("mailtrack.io"))
        #expect(!rewritten.contains("superhuman.com"))
        #expect(!rewritten.contains("sendgrid.net"))
        #expect(!rewritten.contains("did=attacker-dev"))
        #expect(rewritten.contains("did=my-device"))
    }
}

// MARK: - 5. CIDSchemeHandler & Utility Tests

@Suite("CIDSchemeHandler")
struct CIDSchemeHandlerTests {
    @Test("Round-trips Content-IDs containing @ and rewrites cid: references in HTML and CSS")
    func cidRoundTripAndRewriting() throws {
        let url = try #require(CIDURLUtility.url(forContentID: "<Logo_01@mail.example.com>"))
        #expect(url.scheme == "fastermail-cid")
        #expect(CIDURLUtility.contentID(from: url) == "Logo_01@mail.example.com")

        // Handles WebKit trailing slash normalization
        let withSlash = try #require(URL(string: "fastermail-cid://img1@fastmail.com/"))
        #expect(CIDURLUtility.contentID(from: withSlash) == "img1@fastmail.com")

        let html = """
        <style>.hero { background: url(cid:bg@example.com); }</style>
        <img src="cid:Logo_01@mail.example.com">
        <td background="CID:tile@example.com"></td>
        """
        let rewritten = CIDURLUtility.rewriteCIDReferences(in: html)
        #expect(rewritten.contains("fastermail-cid://Logo_01%40mail.example.com"))
        #expect(rewritten.contains("fastermail-cid://bg%40example.com"))
        #expect(rewritten.contains("fastermail-cid://tile%40example.com"))
    }

    @Test("InMemoryCIDBlobProvider serves blobs and CIDSchemeHandler sanitizes dangerous MIME types")
    func blobProviderAndMIMETypeSanitization() async throws {
        let pngData = Data([0x89, 0x50, 0x4E, 0x47])
        let memProvider = InMemoryCIDBlobProvider(
            ["<Banner@Example.com>": CIDBlob(data: pngData, mimeType: "image/png")]
        )

        let exact = try await memProvider.blob(forContentID: "Banner@Example.com")
        #expect(exact == CIDBlob(data: pngData, mimeType: "image/png"))
        let caseInsensitive = try await memProvider.blob(forContentID: "banner@example.com")
        #expect(caseInsensitive == CIDBlob(data: pngData, mimeType: "image/png"))

        #if canImport(WebKit)
        #expect(CIDSchemeHandler.sanitizedMIMEType("image/png") == "image/png")
        #expect(CIDSchemeHandler.sanitizedMIMEType("text/html; charset=utf-8") == "application/octet-stream")
        #expect(CIDSchemeHandler.sanitizedMIMEType("image/svg+xml") == "application/octet-stream")
        #endif
    }

    #if canImport(WebKit)
    @Test("CIDSchemeHandler preserves in-flight tasks on identical provider identity and fails active tasks on cancelAllTasks")
    @MainActor
    func cidSchemeHandlerIdentityAndCancellation() async throws {
        final class MockURLSchemeTask: NSObject, WKURLSchemeTask {
            let request: URLRequest
            var failedError: Error?
            var finished = false

            init(url: URL) {
                self.request = URLRequest(url: url)
                super.init()
            }

            func didReceive(_ response: URLResponse) {}
            func didReceive(_ data: Data) {}
            func didFinish() { finished = true }
            func didFailWithError(_ error: any Error) { failedError = error }
        }

        final class HangingCIDProvider: CIDBlobProvider, @unchecked Sendable {
            func blob(forContentID contentID: String) async throws -> CIDBlob? {
                try await Task.sleep(for: .seconds(30))
                return nil
            }
        }

        let providerA = HangingCIDProvider()
        let providerB = HangingCIDProvider()
        let handler = CIDSchemeHandler(provider: providerA)
        let dummyWebView = WKWebView(frame: .zero)

        let task1 = MockURLSchemeTask(url: try #require(URL(string: "fastermail-cid://img1@example.com")))
        let task2 = MockURLSchemeTask(url: try #require(URL(string: "fastermail-cid://img2@example.com")))

        handler.webView(dummyWebView, start: task1)
        handler.webView(dummyWebView, start: task2)
        #expect(handler.activeTaskCount == 2)

        // Setting the exact same reference-type provider MUST NOT cancel active tasks.
        handler.setProvider(providerA)
        #expect(handler.activeTaskCount == 2)
        #expect(task1.failedError == nil)
        #expect(task2.failedError == nil)

        // WebKit stopping task2 removes it without calling didFailWithError.
        handler.webView(dummyWebView, stop: task2)
        #expect(handler.activeTaskCount == 1)
        #expect(task2.failedError == nil)

        // Switching to a different provider calls cancelAllTasks(), which MUST fail active task1 with error.
        handler.setProvider(providerB)
        #expect(handler.activeTaskCount == 0)
        #expect(task1.failedError != nil)
        #expect(task2.failedError == nil) // already stopped by WebKit, never double-failed
    }
    #endif
}

// MARK: - 6. DarkModeStyler Tests

@Suite("DarkModeStyler")
struct DarkModeStylerTests {
    @Test("Detects native @media (prefers-color-scheme: dark) and emits color-scheme: light dark")
    func detectsNativeDarkMode() throws {
        let styler = DarkModeStyler()
        let html = """
        <html><head>
          <meta http-equiv="Content-Security-Policy" content="default-src 'none';">
          <style>
            body { background: #fff; color: #111; }
            @media screen and (prefers-color-scheme: dark) {
              body { background: #000; color: #eee; }
            }
          </style>
        </head><body><p>Newsletter</p></body></html>
        """

        let result = styler.apply(to: html, isDarkMode: true, forceLightMode: false)
        #expect(result.supportsNativeDarkMode == true)
        #expect(result.strategy == .nativeDarkMode)
        #expect(result.html.contains("<meta name=\"color-scheme\" content=\"light dark\">"))
        #expect(!result.html.contains("id=\"fastermail-dark-mode\""))
        // CSP stays first element in <head> (before color-scheme meta)
        let cspRange = try #require(result.html.range(of: "http-equiv=\"Content-Security-Policy\""))
        let colorSchemeRange = try #require(result.html.range(of: "name=\"color-scheme\""))
        #expect(cspRange.lowerBound < colorSchemeRange.lowerBound)
    }

    @Test("Injects non-destructive dark adaptation CSS preserving images when native dark CSS is absent")
    func injectsDarkAdaptationCSS() throws {
        let styler = DarkModeStyler()
        let html = """
        <html><head>
          <meta http-equiv="Content-Security-Policy" content="default-src 'none';">
          <style>/* @media (prefers-color-scheme: dark) { body { color: white; } } */ body { color: #222; }</style>
        </head><body><p>Light only</p><img src="fastermail-cid://photo"></body></html>
        """

        let result = styler.apply(to: html, isDarkMode: true, forceLightMode: false)
        #expect(result.supportsNativeDarkMode == false) // commented-out media query ignored!
        #expect(result.strategy == .injectedDarkAdaptation)
        #expect(result.html.contains("<meta name=\"color-scheme\" content=\"dark\">"))
        #expect(result.html.contains("id=\"fastermail-dark-mode\""))
        #expect(result.html.contains("img, picture, video, canvas, svg"))
        #expect(result.html.contains("filter: none !important;"))
        // CSP still strictly first element in <head> (before color-scheme meta)
        let cspRange = try #require(result.html.range(of: "http-equiv=\"Content-Security-Policy\""))
        let colorSchemeRange = try #require(result.html.range(of: "name=\"color-scheme\""))
        #expect(cspRange.lowerBound < colorSchemeRange.lowerBound)
    }

    @Test("Honors per-email forceLightMode override even when Dark Mode is active")
    func honorsForceLightMode() {
        let styler = DarkModeStyler()
        let nativeDarkHTML = """
        <html><head><style>@media (prefers-color-scheme: dark) { body { background: #111; } }</style></head><body>Hi</body></html>
        """
        let lightOnlyHTML = "<html><head></head><body>Hi</body></html>"

        let res1 = styler.apply(to: nativeDarkHTML, isDarkMode: true, forceLightMode: true)
        #expect(res1.strategy == .forcedLightMode)
        #expect(res1.html.contains("<meta name=\"color-scheme\" content=\"only light\">"))

        let res2 = styler.apply(to: lightOnlyHTML, isDarkMode: true, forceLightMode: true)
        #expect(res2.strategy == .forcedLightMode)
        #expect(res2.html.contains("<meta name=\"color-scheme\" content=\"only light\">"))
        #expect(!res2.html.contains("#16171a"))
    }

    @Test("Adapts off-white/pastel surfaces, light borders, and dark text while preserving CTA buttons")
    func adaptsOffWhiteCardsAndPreservesCTAButtons() {
        let styler = DarkModeStyler(
            backgroundColor: "#222933",
            surfaceColor: "#1a1f26",
            textColor: "#f0f3f6",
            secondaryTextColor: "#aab6c3",
            linkColor: "#38b2c8",
            borderColor: "#333d4a"
        )
        let html = """
        <!DOCTYPE html>
        <html>
        <head>
          <style>
            .cta-btn { background-color: #0070c9; color: #ffffff; }
            .light-panel { background-color: #f0f3f7; color: #202124; }
          </style>
        </head>
        <body bgcolor="#ffffff">
          <table bgcolor="#F8F9FA" style="background-color: #F8F9FA; border-bottom: 1px solid #DADCE0;">
            <tr>
              <td style="color: #202124;">Heading <span style="color: #1A73E8;">highlight</span></td>
            </tr>
            <tr>
              <td style="color: #5F6368;">Secondary description copy.</td>
            </tr>
            <tr>
              <td bgcolor="#1A73E8">
                <a href="https://example.com/action" style="background-color: #1A73E8; color: #ffffff;">Primary CTA</a>
              </td>
            </tr>
            <tr>
              <td bgcolor="#1A73E8">
                <a href="https://example.com/implicit">Implicit CTA</a>
              </td>
            </tr>
          </table>
          <div style="background-color: #E8F0FE; color: #111111;">Pastel callout</div>
          <a class="cta-btn" href="https://example.com/class-btn">Class CTA</a>
          <img src="fastermail-cid://logo">
        </body>
        </html>
        """

        let result = styler.apply(to: html, isDarkMode: true, forceLightMode: false)
        #expect(result.strategy == .injectedDarkAdaptation)

        let lower = result.html.lowercased()
        // Off-white #F8F9FA and #F0F3F7 surfaces adapted to dark surface (#1a1f26), never left bright
        #expect(!lower.contains("#f8f9fa"))
        #expect(!lower.contains("#f0f3f7"))
        #expect(lower.contains("bgcolor=\"#1a1f26\""))
        #expect(lower.contains("background-color: #1a1f26"))

        // Light pastel #E8F0FE darkened (not left bright)
        #expect(!lower.contains("#e8f0fe"))

        // Light divider border #DADCE0 adapted to dark border
        #expect(!lower.contains("#dadce0"))
        #expect(lower.contains("border-bottom: 1px solid #333d4a"))

        // Primary (#202124) and secondary (#5F6368) dark text adapted to readable light inks
        #expect(!lower.contains("#202124"))
        #expect(!lower.contains("#5f6368"))
        #expect(lower.contains("color: #f0f3f6"))
        #expect(lower.contains("color: #aab6c3"))

        // Saturated brand CTA buttons (#1A73E8 and #0070C9) preserve background & white text
        #expect(lower.contains("background-color: #1a73e8"))
        #expect(lower.contains("background-color: #0070c9"))
        #expect(lower.contains("color: #ffffff"))
        // Type-only `a` rule (0,0,1) beats baseCSS light link color without overriding class-styled buttons (0,1,0)
        #expect(!lower.contains("a:link, a:visited"))
        // Low-specificity table inheritance rule for legacy/quirks-mode tables
        #expect(lower.contains("table, td, th"))
        #expect(lower.contains("color: inherit;"))
        // Images remain uninverted
        #expect(lower.contains("filter: none !important;"))
    }

    @Test("Handles unterminated CSS blocks, HTML comment preludes in <style>, and unstyled legacy tables")
    func handlesMalformedCSSCommentPreludesAndLegacyTables() {
        let styler = DarkModeStyler(
            backgroundColor: "#222933",
            surfaceColor: "#1a1f26",
            textColor: "#f0f3f6",
            secondaryTextColor: "#aab6c3",
            linkColor: "#38b2c8",
            borderColor: "#333d4a"
        )

        // 1. Unterminated `{` block in <style> must be emitted verbatim without dropping the last character.
        let unterminatedHTML = """
        <!DOCTYPE html>
        <html><head><style>.broken { color: #222222; font-weight: bold</style></head><body><p>Body</p></body></html>
        """
        let unterminatedResult = styler.apply(to: unterminatedHTML, isDarkMode: true, forceLightMode: false)
        #expect(unterminatedResult.html.contains("font-weight: bold</style>"))

        // 2. Legacy HTML comment markers around CSS preludes (e.g. `<!-- body { ... } -->`) still classify `body` as root.
        let commentedCSSHTML = """
        <!DOCTYPE html>
        <html><head><style><!-- body { background-color: #fafafa; color: #111111; } --></style></head><body><table><tr><td>Legacy cell</td></tr></table></body></html>
        """
        let commentedResult = styler.apply(to: commentedCSSHTML, isDarkMode: true, forceLightMode: false)
        let lower = commentedResult.html.lowercased()
        #expect(lower.contains("background-color: #222933"))
        #expect(lower.contains("color: #f0f3f6"))
        #expect(lower.contains("table, td, th {\n  color: inherit;\n}"))
    }

    @Test("Extracts Shadow DOM fragments safely without </template> breakout and strips fastermail-action:// in untrusted HTML")
    func extractsShadowDOMFragmentSafelyAndBlocksActionSpoofing() {
        let pipeline = HTMLRenderingPipeline()
        let malicious = """
        <html><head><style>.x { color: #222; }</style></head>
        <body>
          <p>Hello</p>
          <a href="fastermail-action://menu/em-1">Spoofed Action</a>
          <a href="fasterm&#9;ail-action://nonce/menu/em-1">Obfuscated Action</a>
          <map name="m"><area href="fastermail-action://nonce/reply/em-1" alt="area"></map>
          <svg><a href="fastermail-action://nonce/unsubscribe" xlink:href="fastermail-action://nonce/unsubscribe">svg</a></svg>
          <form action="fastermail-action://nonce/unsubscribe"><button>Go</button></form>
          </template><a href="fastermail-action://unsubscribe">Breakout</a>
          </tem</template>plate><p>Reassembly attempt</p>
        </body><p>Trailing after body</p></html>
        """
        let rendered = pipeline.render(malicious, options: HTMLRenderOptions(isDarkMode: true))
        let shadow = HTMLRenderingPipeline.extractShadowRootFragment(
            from: rendered.html,
            isDarkMode: true,
            forceLightMode: false
        )
        let lower = shadow.lowercased()
        #expect(!lower.contains("fastermail-action:"))
        #expect(!lower.contains("fasterm&#9;ail-action:"))
        #expect(!lower.contains("</template"))
        #expect(lower.contains(":host, .fm-email-root"))
        #expect(lower.contains("<div class=\"fm-email-root\""))
        #expect(lower.contains("<p>hello</p>"))
        #expect(lower.contains("<p>trailing after body</p>"))

        // Verify author `body { ... }` rules and `<body bgcolor=... text=...>` map cleanly onto `.fm-email-root`.
        let styledBody = """
        <html><head><style>body { padding: 8px; font-family: Georgia; }</style></head>
        <body bgcolor="#f4f4f4" text="#222222"><p>Styled newsletter</p></body></html>
        """
        let styledRendered = pipeline.render(styledBody, options: HTMLRenderOptions(isDarkMode: false))
        let styledShadow = HTMLRenderingPipeline.extractShadowRootFragment(
            from: styledRendered.html,
            isDarkMode: false,
            forceLightMode: false
        ).lowercased()
        #expect(styledShadow.contains(".fm-email-root { padding: 8px; font-family: georgia; }"))
        #expect(styledShadow.contains("background-color: #f4f4f4"))
        #expect(styledShadow.contains("color: #222222"))

        // Verify QuotedTextCollapser also returns the extracted quotedHTML / quotedPlainText slice.
        let replyHTML = """
        <div>Sounds good!</div><div class="gmail_quote"><div>On Mon, Alice wrote:</div><blockquote>Prior message</blockquote></div>
        """
        let collapsed = QuotedTextCollapser.collapseHTML(replyHTML, hasReplyHeader: true)
        #expect(collapsed.hasQuotedText == true)
        #expect(collapsed.quotedHTML?.contains("Prior message") == true)
        #expect(collapsed.collapsedHTML?.contains("Sounds good!") == true)
        #expect(collapsed.collapsedHTML?.contains("Prior message") == false)
    }

    @Test("Allows safe direct HTTPS images in CSP and ContentRuleList when proxy is unavailable while still stripping trackers")
    func allowsDirectHTTPSImagesWhenProxyUnavailable() {
        let pipeline = HTMLRenderingPipeline(imageProxyRewriter: nil)
        let html = """
        <html><body>
          <img src="https://cdn.example.com/assets/hero.jpg?t=12345" width="600" height="340" alt="Hero">
          <img src="https://u1.ct.sendgrid.net/wf/open?upn=abc" width="1" height="1">
        </body></html>
        """

        let withRemote = pipeline.render(html, options: HTMLRenderOptions(loadRemoteImages: true))
        #expect(withRemote.contentSecurityPolicy.contains("img-src fastermail-cid: https: data:;"))
        #expect(withRemote.html.contains("https://cdn.example.com/assets/hero.jpg?t=12345"))
        #expect(!withRemote.html.contains("sendgrid.net"))
        #expect(withRemote.blockedTrackerCount == 1)

        let withoutRemote = pipeline.render(html, options: HTMLRenderOptions(loadRemoteImages: false))
        #expect(withoutRemote.contentSecurityPolicy == "default-src 'none'; img-src fastermail-cid: data:; style-src 'unsafe-inline';")

        let directRules = ContentRuleListBuilder(
            proxyBaseURL: nil,
            allowProxiedImages: false,
            allowDirectHTTPSImages: true
        ).buildRules()
        #expect(directRules.contains {
            $0.trigger.urlFilter == "^https://" && $0.trigger.resourceType == ["image"] && $0.action.type == "ignore-previous-rules"
        })
    }
}

// MARK: - 7. WebViewPool Tests

#if canImport(WebKit)
@Suite("WebViewPool")
struct WebViewPoolTests {
    @Test("Pre-warms sandboxed WKWebViews with JS disabled, nonPersistent store, clean recycle, and crash recovery")
    @MainActor
    func poolLifecycleAndSandboxConfiguration() {
        let pool = WebViewPool(maxPoolSize: 4)
        pool.prewarm(count: 6) // should cap at maxPoolSize = 4
        #expect(pool.availableCount == 4)
        #expect(pool.checkedOutCount == 0)

        var instanceTerminated = false
        var poolTerminated = false
        pool.onContentProcessDidTerminate = { _ in poolTerminated = true }

        let first = pool.acquire(onProcessTerminated: { _ in instanceTerminated = true })
        #expect(pool.availableCount == 3)
        #expect(pool.checkedOutCount == 1)

        // Verify sandbox configuration
        #expect(first.webView.configuration.defaultWebpagePreferences.allowsContentJavaScript == false)
        #expect(first.webView.configuration.websiteDataStore.isPersistent == false)
        #expect(first.webView.configuration.urlSchemeHandler(forURLScheme: CIDSchemeHandler.scheme) != nil)

        // Verify webViewWebContentProcessDidTerminate recovery callback fires
        first.navigationProxy.webViewWebContentProcessDidTerminate(first.webView)
        #expect(instanceTerminated == true)
        #expect(poolTerminated == true)

        // Release recycles instance and clears per-message callback; double-release is idempotent
        let firstID = first.id
        pool.release(first)
        pool.release(first)
        #expect(pool.availableCount == 4)
        #expect(pool.checkedOutCount == 0)
        #expect(first.onContentProcessDidTerminate == nil)

        // Re-acquiring returns recycled LIFO instance
        let recycled = pool.acquire()
        #expect(recycled.id == firstID)

        pool.release(recycled)
        pool.drain()
        #expect(pool.availableCount == 0)
    }

    @Test("WebViewPool fails closed when contentRuleList is nil and flushes queued HTML only after rule list installs")
    @MainActor
    func failsClosedWithoutContentRuleList() async throws {
        enum StubCompileError: Error { case compileFailed }

        // 1. Failing compiler keeps hasContentRuleList == false, never renders HTML, and surfaces error.
        let failingPool = WebViewPool(
            maxPoolSize: 2,
            contentRuleList: nil,
            fallbackRuleListCompiler: {
                throw StubCompileError.compileFailed
            }
        )
        var observedError = false
        let pooled = failingPool.acquire()
        pooled.onContentRuleListError = { _ in observedError = true }
        pooled.loadSanitizedHTML("<html><body>Untrusted</body></html>")

        #expect(pooled.hasContentRuleList == false)
        #expect(pooled.pendingHTML == "<html><body>Untrusted</body></html>")

        await #expect(throws: StubCompileError.self) {
            try await failingPool.awaitContentRuleList()
        }
        #expect(pooled.hasContentRuleList == false)
        #expect(observedError == true)

        // 2. Installing a real compiled rule list flips hasContentRuleList -> true and flushes pendingHTML.
        let builder = ContentRuleListBuilder(proxyHost: "proxy.fastermail.app")
        let uniqueId = "com.davidsansome.fastermail.pooltest.\(UUID().uuidString)"
        let compiled = try await builder.compile(identifier: uniqueId)
        defer {
            if let store = WKContentRuleListStore.default() {
                store.removeContentRuleList(forIdentifier: uniqueId) { _ in }
            }
        }

        failingPool.updateContentRuleList(compiled)
        #expect(failingPool.hasContentRuleList == true)
        #expect(pooled.hasContentRuleList == true)
        #expect(pooled.pendingHTML == nil)

        // 3. Releasing resets callbacks, pendingHTML, and superview cleanly.
        pooled.onLinkActivated = { _ in }
        failingPool.release(pooled)
        #expect(pooled.onLinkActivated == nil)
        #expect(pooled.onContentRuleListError == nil)
        #expect(pooled.pendingHTML == nil)
        #expect(pooled.webView.superview == nil)
    }
}
#endif

// MARK: - 8. MarkdownToEmailHTML Tests

@Suite("MarkdownToEmailHTML")
struct MarkdownToEmailHTMLTests {
    @Test("Returns nil HTML for pure plain-text input (including snake_case) so emails stay lightweight")
    func purePlainTextReturnsNilHTML() {
        let compiler = MarkdownToEmailHTML()
        let text = "Hi Alice,\n\nLet's review my_variable_name at 3pm tomorrow.\n\nBest,\nDavid"
        let body = compiler.compile(text)

        #expect(body.html == nil)
        #expect(body.plainText == text)
    }

    @Test("Compiles headings, bold, italic, code, inline links, blockquotes, lists, and quoted replies")
    func compilesFullMarkdownAndQuotedReply() throws {
        let compiler = MarkdownToEmailHTML()
        let md = """
        # Weekly Update

        Here is **bold**, *italic*, and `inlineCode()`.

        Check [Fastmail](https://www.fastmail.com) and ignore [bad](javascript:alert(1)).

        - First item
        - Second **item**

        1. Step one
        2. Step two

        > Quoted note
        > > Nested quote

        ```
        let x = 1 < 2
        ```
        """

        let body = compiler.compile(
            md,
            quotedReply: "Original message\nLine 2",
            quotedAttribution: "On Dec 14, 2026, Alice wrote:"
        )
        let html = try #require(body.html)

        #expect(html.contains("<body>"))
        #expect(!html.contains("style="))
        #expect(html.contains("<h1>Weekly Update</h1>"))
        #expect(html.contains("<p>Here is "))
        #expect(html.contains("<strong>bold</strong>"))
        #expect(html.contains("<em>italic</em>"))
        #expect(html.contains("<code>inlineCode()</code>"))
        #expect(html.contains("<pre><code>let x = 1 &lt; 2</code></pre>"))
        #expect(html.contains("<a href=\"https://www.fastmail.com\">Fastmail</a>"))
        #expect(!html.contains("javascript:"))
        #expect(html.contains("<ul><li>First item</li>"))
        #expect(html.contains("<ol><li>Step one</li>"))
        #expect(html.contains("<blockquote type=\"cite\">"))
        #expect(html.contains("<blockquote type=\"cite\" id=\"qt\">"))
        #expect(html.contains("Nested quote"))
        #expect(html.contains("On Dec 14, 2026, Alice wrote:"))
        #expect(html.contains("Original message<br>Line 2"))

        // Clean plainText fallback
        #expect(body.plainText.contains("Weekly Update"))
        #expect(body.plainText.contains("Fastmail (https://www.fastmail.com)"))
        #expect(body.plainText.contains("> Original message"))
    }

    @Test("Escapes raw HTML tags in Markdown input to prevent script injection")
    func escapesRawHTML() throws {
        let compiler = MarkdownToEmailHTML()
        let body = compiler.compile("**Important:** <script>alert(1)</script>")
        let html = try #require(body.html)

        #expect(!html.contains("<script>"))
        #expect(html.contains("&lt;script&gt;alert(1)&lt;/script&gt;"))
    }
}

// MARK: - 9. DKIMUnsubscribeValidator Tests

@Suite("DKIMUnsubscribeValidator")
struct DKIMUnsubscribeValidatorTests {
    let validator = DKIMUnsubscribeValidator()

    @Test("Allows RFC 8058 one-click POST when Fastmail authserv-id reports dkim=pass and matching DKIM-Signature covers both headers")
    func allowsValidOneClickPost() {
        let decision = validator.validate(
            authenticationResults: [
                "in1-smtp.messagingengine.com; dkim=pass (2048-bit rsa key sha256) header.d=news.example.com header.s=sel1 header.b=\"AbCd1234\"; spf=pass"
            ],
            dkimSignatures: [
                "v=1; a=rsa-sha256; d=news.example.com; s=sel1; h=From:To:Subject:List-Unsubscribe:List-Unsubscribe-Post; b=AbCd1234XYZ=="
            ],
            rawListUnsubscribe: "<https://news.example.com/unsub?id=99>, <mailto:unsub@news.example.com?subject=unsub>",
            listUnsubscribePost: "List-Unsubscribe=One-Click"
        )

        #expect(
            decision == .oneClickPost(
                url: URL(string: "https://news.example.com/unsub?id=99")!,
                fallbackMailto: URL(string: "mailto:unsub@news.example.com?subject=unsub")!,
                verifiedDomain: "news.example.com"
            )
        )
    }

    @Test("Rejects spoofed Authentication-Results from untrusted authserv-id and falls back to mailto:")
    func rejectsUntrustedAuthservID() {
        let decision = validator.validate(
            authenticationResults: [
                "spoofed.attacker.example; dkim=pass header.d=news.example.com header.s=sel1"
            ],
            dkimSignatures: [
                "v=1; a=rsa-sha256; d=news.example.com; s=sel1; h=from:list-unsubscribe:list-unsubscribe-post; b=abc"
            ],
            rawListUnsubscribe: "<https://news.example.com/unsub>, <mailto:unsub@news.example.com>",
            listUnsubscribePost: "List-Unsubscribe=One-Click"
        )

        #expect(
            decision == .mailtoFallback(
                url: URL(string: "mailto:unsub@news.example.com")!,
                webURL: URL(string: "https://news.example.com/unsub")!,
                reason: .missingTrustedDKIMPass
            )
        )
    }

    @Test("Rejects one-click POST when DKIM-Signature does not cover both list-unsubscribe and list-unsubscribe-post")
    func rejectsIncompleteDKIMHeaderCoverage() {
        let decision = validator.validate(
            authenticationResults: [
                "mx1.fastmail.com; dkim=pass header.d=news.example.com header.s=sel1"
            ],
            dkimSignatures: [
                // Covers list-unsubscribe but NOT list-unsubscribe-post
                "v=1; a=rsa-sha256; d=news.example.com; s=sel1; h=from:to:subject:list-unsubscribe; b=abc"
            ],
            rawListUnsubscribe: "<https://news.example.com/unsub>",
            listUnsubscribePost: "List-Unsubscribe=One-Click"
        )

        #expect(
            decision == .webLinkFallback(
                url: URL(string: "https://news.example.com/unsub")!,
                reason: .dkimSignatureMissingUnsubscribeHeaders
            )
        )
    }

    @Test("Rejects mismatched passing DKIM signature vs covering DKIM signature (cross-signature spoofing)")
    func rejectsCrossSignatureSpoofing() {
        let decision = validator.validate(
            authenticationResults: [
                "in1-smtp.messagingengine.com; dkim=pass header.d=legit.example.com header.s=s1; dkim=fail header.d=evil.example.com header.s=s2"
            ],
            dkimSignatures: [
                "v=1; a=rsa-sha256; d=legit.example.com; s=s1; h=from:subject; b=aaa",
                "v=1; a=rsa-sha256; d=evil.example.com; s=s2; h=from:list-unsubscribe:list-unsubscribe-post; b=bbb",
            ],
            rawListUnsubscribe: "<https://evil.example.com/unsub>, <mailto:leave@legit.example.com>",
            listUnsubscribePost: "List-Unsubscribe=One-Click"
        )

        #expect(
            decision == .mailtoFallback(
                url: URL(string: "mailto:leave@legit.example.com")!,
                webURL: URL(string: "https://evil.example.com/unsub")!,
                reason: .dkimSignatureMissingUnsubscribeHeaders
            )
        )
    }

    @Test("Requires HTTPS URL and List-Unsubscribe=One-Click header; returns unavailable when empty")
    func enforcesHTTPSAndOneClickHeader() {
        let missingPost = validator.validate(
            authenticationResults: ["mx.messagingengine.com; dkim=pass header.d=a.com"],
            dkimSignatures: ["v=1; d=a.com; h=list-unsubscribe:list-unsubscribe-post; b=1"],
            listUnsubscribeURLs: ["https://a.com/unsub"],
            listUnsubscribePost: nil
        )
        #expect(missingPost == .webLinkFallback(url: URL(string: "https://a.com/unsub")!, reason: .missingOneClickPostHeader))

        let plainHTTP = validator.validate(
            authenticationResults: ["mx.messagingengine.com; dkim=pass header.d=a.com"],
            dkimSignatures: ["v=1; d=a.com; h=list-unsubscribe:list-unsubscribe-post; b=1"],
            listUnsubscribeURLs: ["http://a.com/unsub"],
            listUnsubscribePost: "List-Unsubscribe=One-Click"
        )
        #expect(plainHTTP == .webLinkFallback(url: URL(string: "http://a.com/unsub")!, reason: .missingHTTPSUnsubscribeURL))

        let none = validator.validate(
            authenticationResults: [],
            dkimSignatures: [],
            listUnsubscribeURLs: [],
            listUnsubscribePost: nil
        )
        #expect(none == .unavailable)
    }

    @Test("Rejects forged DKIM-Signature prefix collision (ambiguity across ALL signatures)")
    func rejectsForgedSignaturePrefixCollision() {
        // Real passing signature does NOT cover List-Unsubscribe; attacker injects a forged signature
        // with the exact same d=, s=, and 8-char b= prefix that DOES cover List-Unsubscribe.
        let decision = validator.validate(
            authenticationResults: [
                "in1-smtp.messagingengine.com; dkim=pass header.d=news.example.com header.s=sel1 header.b=AbCd1234"
            ],
            dkimSignatures: [
                "v=1; a=rsa-sha256; d=news.example.com; s=sel1; h=from:to:subject; b=AbCd1234REALSignature==",
                "v=1; a=rsa-sha256; d=news.example.com; s=sel1; h=from:list-unsubscribe:list-unsubscribe-post; b=AbCd1234FORGEDSignature==",
            ],
            rawListUnsubscribe: "<https://attacker.example/unsub>, <mailto:unsub@news.example.com>",
            listUnsubscribePost: "List-Unsubscribe=One-Click"
        )

        #expect(
            decision == .mailtoFallback(
                url: URL(string: "mailto:unsub@news.example.com")!,
                webURL: URL(string: "https://attacker.example/unsub")!,
                reason: .dkimSignatureMissingUnsubscribeHeaders
            )
        )
    }

    @Test("Requires header.d and non-empty header.b or header.s, and trusts ONLY topmost Fastmail Authentication-Results")
    func requiresIdentifiersAndTopmostAuthResults() {
        // Missing header.b AND header.s must be rejected
        let missingSelectors = validator.validate(
            authenticationResults: [
                "in1-smtp.messagingengine.com; dkim=pass header.d=news.example.com"
            ],
            dkimSignatures: [
                "v=1; a=rsa-sha256; d=news.example.com; s=sel1; h=from:list-unsubscribe:list-unsubscribe-post; b=AbCd1234=="
            ],
            rawListUnsubscribe: "<https://news.example.com/unsub>",
            listUnsubscribePost: "List-Unsubscribe=One-Click"
        )
        #expect(
            missingSelectors == .webLinkFallback(
                url: URL(string: "https://news.example.com/unsub")!,
                reason: .dkimSignatureMissingUnsubscribeHeaders
            )
        )

        // Spoofed lower Authentication-Results claiming Fastmail authserv-id MUST be ignored
        let spoofedLower = validator.validate(
            authenticationResults: [
                "in1-smtp.messagingengine.com; dkim=fail header.d=news.example.com header.s=sel1 header.b=AbCd1234",
                "mx1.fastmail.com; dkim=pass header.d=news.example.com header.s=sel1 header.b=AbCd1234",
            ],
            dkimSignatures: [
                "v=1; a=rsa-sha256; d=news.example.com; s=sel1; h=from:list-unsubscribe:list-unsubscribe-post; b=AbCd1234=="
            ],
            rawListUnsubscribe: "<https://news.example.com/unsub>",
            listUnsubscribePost: "List-Unsubscribe=One-Click"
        )
        #expect(
            spoofedLower == .webLinkFallback(
                url: URL(string: "https://news.example.com/unsub")!,
                reason: .missingTrustedDKIMPass
            )
        )

        // Organizational domain alignment check for verifiedDomain
        let aligned = validator.validate(
            authenticationResults: [
                "in1-smtp.messagingengine.com; dkim=pass header.d=mail.bank.co.uk header.s=s1 header.b=AbCd1234"
            ],
            dkimSignatures: [
                "v=1; a=rsa-sha256; d=mail.bank.co.uk; s=s1; h=from:list-unsubscribe:list-unsubscribe-post; b=AbCd1234=="
            ],
            rawListUnsubscribe: "<https://bank.co.uk/unsub>",
            listUnsubscribePost: "List-Unsubscribe=One-Click",
            fromDomain: "bank.co.uk"
        )
        #expect(
            aligned == .oneClickPost(
                url: URL(string: "https://bank.co.uk/unsub")!,
                fallbackMailto: nil,
                verifiedDomain: "mail.bank.co.uk"
            )
        )

        let unaligned = validator.validate(
            authenticationResults: [
                "in1-smtp.messagingengine.com; dkim=pass header.d=evil.example header.s=s1 header.b=AbCd1234"
            ],
            dkimSignatures: [
                "v=1; a=rsa-sha256; d=evil.example; s=s1; h=from:list-unsubscribe:list-unsubscribe-post; b=AbCd1234=="
            ],
            rawListUnsubscribe: "<https://evil.example/unsub>",
            listUnsubscribePost: "List-Unsubscribe=One-Click",
            fromDomain: "bank.com"
        )
        #expect(
            unaligned == .oneClickPost(
                url: URL(string: "https://evil.example/unsub")!,
                fallbackMailto: nil,
                verifiedDomain: nil
            )
        )

        // Public suffix eTLD+1 boundary checks
        #expect(DKIMUnsubscribeValidator.areOrganizationallyAligned("mail.bank.co.uk", "bank.co.uk") == true)
        #expect(DKIMUnsubscribeValidator.areOrganizationallyAligned("co.uk", "evil.co.uk") == false)
        #expect(DKIMUnsubscribeValidator.areOrganizationallyAligned("alice.github.io", "evil.github.io") == false)
        #expect(DKIMUnsubscribeValidator.areOrganizationallyAligned("sub.alice.github.io", "alice.github.io") == true)
    }
}

// MARK: - 10. End-to-End HTMLRenderingPipeline Tests

@Suite("HTMLRenderingPipeline")
struct HTMLRenderingPipelineTests {
    @Test("Runs full defense-in-depth pipeline with CSP first in head, CID rewrite, tracker strip, proxy HMAC, and Dark Mode")
    func endToEndPipeline() throws {
        let proxyBase = try #require(URL(string: "https://proxy.fastermail.app"))
        let rewriter = ImageProxyRewriter(
            proxyBaseURL: proxyBase,
            deviceId: "iphone-1",
            deviceKey: Data(repeating: 0x5A, count: 32)
        )
        let pipeline = HTMLRenderingPipeline(imageProxyRewriter: rewriter)

        let rawEmail = """
        <html>
        <head>
          <style>@import url("https://evil.example/track.css"); body { color: #333; }</style>
          <title>Promo</title>
        </head>
        <body>
          <script>stealCookies()</script>
          <img src="cid:header-logo@company.com">
          <img src="https://u123.ct.sendgrid.net/wf/open?upn=abc">
          <img src="https://analytics.company.com/px.gif" width="1" height="1">
          <img src="https://cdn.company.com/product.jpg" width="600" height="400">
          <a href="https://company.com/deal" ping="https://track.company.com/click" onclick="evil()">Shop</a>
        </body>
        </html>
        """

        let fixedNow = Date(timeIntervalSince1970: 1_797_249_600)
        let rendered = pipeline.render(
            rawEmail,
            options: HTMLRenderOptions(isDarkMode: true, forceLightMode: false, loadRemoteImages: true, now: fixedNow)
        )

        // 1. CSP is strictly the VERY FIRST element in <head>
        let expectedCSP = "<meta http-equiv=\"Content-Security-Policy\" content=\"default-src 'none'; img-src fastermail-cid: https://proxy.fastermail.app data:; style-src 'unsafe-inline';\">"
        #expect(rendered.html.contains("<head>\(expectedCSP)"))

        // 2. XSS / @import / ping / onclick stripped
        #expect(!rendered.html.contains("<script"))
        #expect(!rendered.html.contains("@import"))
        #expect(!rendered.html.contains("ping="))
        #expect(!rendered.html.contains("onclick"))

        // 3. Inline CID rewritten (percent-encoding @ so WebKit doesn't treat it as user@host)
        #expect(rendered.html.contains("fastermail-cid://header-logo%40company.com"))

        // 4. Trackers stripped and reported
        #expect(rendered.blockedTrackerCount == 2)
        #expect(rendered.blockedDomains == ["u123.ct.sendgrid.net", "analytics.company.com"])

        // 5. Safe remote image proxied with HMAC
        #expect(rendered.hasRemoteImages == true)
        #expect(!rendered.html.contains("https://cdn.company.com/product.jpg"))
        #expect(rendered.html.contains("https://proxy.fastermail.app/img?did=iphone-1"))

        // 6. Dark adaptation injected (since email lacked native dark media query)
        #expect(rendered.supportsNativeDarkMode == false)
        #expect(rendered.darkModeStrategy == .injectedDarkAdaptation)
        #expect(rendered.html.contains("id=\"fastermail-dark-mode\""))

        // 7. When loadRemoteImages == false, CSP excludes proxy host and remote URLs are not rewritten
        let blockedRemote = pipeline.render(
            rawEmail,
            options: HTMLRenderOptions(isDarkMode: false, loadRemoteImages: false, now: fixedNow)
        )
        #expect(blockedRemote.contentSecurityPolicy == "default-src 'none'; img-src fastermail-cid: data:; style-src 'unsafe-inline';")
        #expect(blockedRemote.hasRemoteImages == true)
        #expect(!blockedRemote.html.contains("https://proxy.fastermail.app/img"))
    }
}

@Suite("Holding back remote images")
struct HoldingBackRemoteImagesTests {
    @Test("Every remote reference goes, escaped and image-set forms included, and local ones stay")
    func removesOnlyRemote() {
        let html = """
        <style>a { background: image-set("https://s.example/1.png" 1x) } b { background: u\\72l(https://s.example/2.png) }</style>
        <img src=" HTTPS://s.example/3.png"><image src="//s.example/4.png"><video poster="https://s.example/5.png"></video>
        <img srcset="data:image/png;base64,AA== 1x, https://s.example/6.png 2x" src="data:image/png;base64,AA==">
        <img src="fastermail-cid://logo"><a href="https://s.example/link">link</a>
        """
        let result = HTMLSanitizer.holdingBackRemoteImages(in: html)

        #expect(result.held)
        for index in 1...6 {
            #expect(!result.html.lowercased().contains("s.example/\(index).png"))
        }
        #expect(result.html.contains("data:image/png;base64,AA=="))
        #expect(result.html.contains("fastermail-cid://logo"))
        #expect(result.html.contains("https://s.example/link"))
        #expect(!HTMLSanitizer.holdingBackRemoteImages(in: "<img src=\"cid:x\">").held)
    }

    @Test("A message whose only remote image is in CSS still reports remote images")
    func cssOnlyImagesAreReported() {
        let rendered = HTMLRenderingPipeline().render(
            "<div style=\"background-image:url(https://s.example/bg.png)\">x</div>",
            options: HTMLRenderOptions(loadRemoteImages: false)
        )
        #expect(rendered.hasRemoteImages)
        #expect(!rendered.html.contains("s.example"))
    }
}

@Suite("CSS in held-back messages")
struct HeldBackCSSTests {
    private func held(_ style: String) -> String {
        HTMLSanitizer.holdingBackRemoteImages(in: "<style>\(style)</style>").html
    }

    @Test("A declaration that could fetch and isn't plain goes", arguments: [
        #"a { b: url("data:image/png;base64,\""); c: url("https://s.example/x.png") }"#,
        #"a { b: u\72l(https://s.example/x.png) }"#,
        #"a { b: url(\68ttps://s.example/x.png) }"#,
        #"a { b: url("\68ttps://s.example/x.png") }"#,
        #"a { b: url(a'); c: url(https://s.example/x.png); d: ')' }"#,
        #"a { b: url(https://s.example/x.png"#,
        #"a { content: "x; b: url(https://s.example/x.png) }"#,
        #"a { b: image-set("https://s.example/x.png" 1x) }"#,
        #"a { b: image-set(var(--u) 1x) }"#,
        #"a { b: url(/*)*/https://s.example/x.png) }"#,
    ])
    func dropped(css: String) {
        let out = held(css)
        #expect(!out.contains("s.example"))
        #expect(!out.contains("var("))
    }

    @Test("Strings and declarations that can't fetch are left alone")
    func kept() {
        let css = #"a { font-family: "Helvetica Neue"; content: "\201C https://s.example" }"#
        #expect(held(css).contains(css))

        let mixed = #"a { font-family: "Gill \"Sans"; b: url(https://s.example/x.png); c: url("data:image/png;base64,AA==") }"#
        let out = held(mixed)
        #expect(out.contains(#"font-family: "Gill \"Sans";"#))
        #expect(out.contains("data:image/png;base64,AA=="))
        #expect(!out.contains("s.example"))
    }

    @Test("An escaped quote doesn't hide the URL after it from the sanitizer")
    func sanitizerReadsEscapedQuotes() {
        let css = HTMLSanitizer.sanitizeCSS(
            #"a { b: url("data:image/png;base64,\""); c: url("javascript:alert(1)") }"#
        )
        #expect(!css.contains("javascript:"))
    }
}

/// The sanitizer's output has to mean to WebKit what it meant to the sanitizer.
@Suite("Unambiguous output")
struct UnambiguousOutputTests {
    private func sanitized(_ html: String) -> String {
        HTMLSanitizer(allowDirectRemoteImages: true).sanitize(html)
    }

    @Test("A slash doesn't close <style>, so its CSS is still checked")
    func selfClosedStyle() {
        let html = #"<style/>@import "https://s.example/a.css"; b { c: url(https://s.example/b.png) }</style><p>Hi</p>"#
        let out = sanitized(html)
        #expect(!out.contains("@import"))
        #expect(!HTMLSanitizer.holdingBackRemoteImages(in: out).html.contains("s.example"))
        #expect(out.contains("<p>Hi</p>"))
        #expect(!sanitized("<svg></p><object><svg></object><style>x</style>").contains("<style"))
    }

    @Test("srcset is read as HTML reads it and written from what was read")
    func srcset() {
        let parsed = HTMLSanitizer.parseSrcset("data:image/png;base64,, https://s.example/a.png 2x,b,c.png 100w, d.png nonsense")
        #expect(parsed.map(\.url) == ["data:image/png;base64", "https://s.example/a.png", "b,c.png"])
        #expect(parsed.map(\.descriptor) == [nil, "2x", "100w"])

        let held = HTMLSanitizer.holdingBackRemoteImages(in: #"<img srcset="data:image/png;base64, https://s.example/a.png 2x">"#)
        #expect(held.held)
        #expect(!held.html.contains("s.example"))
    }

    @Test("Text and attributes can't become markup")
    func escaping() {
        #expect(!sanitized(#"<<!---->img src="https://s.example/a.png">"#).contains("<img"))
        #expect(!sanitized(#"<<script></script>img src=x>"#).contains("<img"))
        // A quote followed by a combining mark is one `Character`.
        let attribute = sanitized("<div title=\"a&#34;&#769;b\">x</div>")
        #expect(attribute.contains("a&quot;\u{301}b"))
    }

    @Test("Only foreign roots are written with a closing slash")
    func selfClosing() {
        let out = sanitized("<div/>a<p />b<br/><a href=https://example.com/>link</a>")
        #expect(!out.contains("/>"))
        #expect(out.contains(#"href="https://example.com/""#))
        #expect(sanitized("<head><title/></head><body><p>Shown</p></body>").contains("<p>Shown</p>"))
    }
}
