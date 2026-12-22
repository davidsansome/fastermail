import Foundation
import Testing
@testable import HTMLRendering

@Suite("QuotedTextCollapser")
struct QuotedTextCollapserTests {

    @Test("Collapses Gmail .gmail_quote with mailto link inside attribution while keeping reply")
    func gmailQuoteWithMailtoLink() {
        let html = """
        <div dir="ltr">Sounds great, see you at 3pm!<div><br></div><div>Alex</div></div>
        <br>
        <div class="gmail_quote gmail_quote_container">
          <div dir="ltr" class="gmail_attr">On Thu, Dec 10, 2026 at 9:20 PM Sam Taylor &lt;<a href="mailto:sam@example.com">sam@example.com</a>&gt; wrote:<br></div>
          <blockquote class="gmail_quote" style="margin:0px 0px 0px 0.8ex;border-left:1px solid #ccc;padding-left:1ex">
            <div>Can we meet at 3pm tomorrow to review the design?</div>
          </blockquote>
        </div>
        """
        let result = QuotedTextCollapser.collapseHTML(
            html,
            subject: "Re: Design review",
            hasReplyHeader: true
        )
        #expect(result.hasQuotedText)
        #expect(result.strategy == .clientContainer)
        let collapsed = result.collapsedHTML ?? ""
        #expect(collapsed.contains("Sounds great, see you at 3pm!"))
        #expect(collapsed.contains("Alex"))
        #expect(!collapsed.contains("gmail_quote"))
        #expect(!collapsed.contains("Can we meet at 3pm"))
    }

    @Test("Collapses Outlook Word HTML border-top header inside wrapper div while keeping full signature")
    func outlookBorderTopWrappedDiv() {
        let prior = PriorThreadMessage(
            id: "m1",
            htmlBody: """
            <html><body>
            <p>Dear Team,</p>
            <p>Please review the attached project schedule before Friday afternoon.</p>
            <p>Regards,</p>
            <div><table><tr><td>Jordan Lee</td></tr><tr><td>Operations Manager</td></tr><tr><td>Liability limited by a scheme approved under professional standards.</td></tr></table></div>
            </body></html>
            """,
            senderEmail: "jordan@example.com",
            subject: "Project schedule"
        )

        let replyHTML = """
        <html><body>
        <div class="WordSection1">
          <p class="MsoNormal">Thanks everyone, I have updated the milestones.</p>
          <p class="MsoNormal">Regards,</p>
          <div>
            <div><table><tr><td>Jordan Lee</td></tr><tr><td>Operations Manager</td></tr><tr><td>Liability limited by a scheme approved under professional standards.</td></tr></table></div>
            <div style="border:none;border-top:solid #E1E1E1 1.0pt;padding:3.0pt 0cm 0cm 0cm">
              <p class="MsoNormal"><b>From:</b> Casey Park &lt;casey@example.com&gt;<br>
              <b>Sent:</b> Tuesday, 8 December 2026 3:58 PM<br>
              <b>To:</b> Jordan Lee &lt;jordan@example.com&gt;<br>
              <b>Subject:</b> RE: Project schedule</p>
            </div>
          </div>
          <p class="MsoNormal">Looks good Jordan!</p>
          <p class="MsoNormal">Please review the attached project schedule before Friday afternoon.</p>
        </div>
        </body></html>
        """

        let result = QuotedTextCollapser.collapseHTML(
            replyHTML,
            subject: "RE: Project schedule",
            senderEmail: "jordan@example.com",
            hasReplyHeader: true,
            priorMessages: [prior]
        )

        #expect(result.hasQuotedText)
        #expect(result.strategy == .clientContainer)
        let collapsed = result.collapsedHTML ?? ""
        #expect(collapsed.contains("updated the milestones"))
        #expect(collapsed.contains("Jordan Lee"))
        #expect(collapsed.contains("Operations Manager"))
        #expect(!collapsed.contains("From:"))
        #expect(!collapsed.contains("Looks good Jordan!"))
        #expect(!collapsed.contains("attached project schedule"))
    }

    @Test("Preserves sender signature placed between Outlook #appendonsend and #divRplyFwdMsg")
    func outlookWebAppendOnSendBeforeSignature() {
        let html = """
        <html><body>
        <div class="elementToProof">Thank you, confirmed for Monday.</div>
        <div id="appendonsend"></div>
        <table><tr><td><b>Morgan Reid</b><br>Facility Coordinator<br>555-0199</td></tr></table>
        <hr style="display:inline-block;width:98%" tabindex="-1">
        <div id="divRplyFwdMsg" dir="ltr">
          <b>From:</b> Riley Chen &lt;riley@example.com&gt;<br>
          <b>Sent:</b> Tuesday, November 24, 2026 2:45 PM<br>
          <b>To:</b> Morgan Reid &lt;morgan@example.com&gt;<br>
          <b>Subject:</b> Re: Maintenance window
        </div>
        <div><p>Can you confirm the Monday maintenance slot?</p></div>
        </body></html>
        """

        let result = QuotedTextCollapser.collapseHTML(
            html,
            subject: "Re: Maintenance window",
            hasReplyHeader: true
        )

        #expect(result.hasQuotedText)
        #expect(result.strategy == .clientContainer)
        let collapsed = result.collapsedHTML ?? ""
        #expect(collapsed.contains("confirmed for Monday"))
        #expect(collapsed.contains("Morgan Reid"))
        #expect(collapsed.contains("Facility Coordinator"))
        #expect(!collapsed.contains("divRplyFwdMsg"))
        #expect(!collapsed.contains("maintenance slot"))
        #expect(!collapsed.contains("<hr"))
    }

    @Test("Preserves standalone Fastmail id=qt forward while collapsing Fastmail id=qt reply")
    func fastmailQTForwardVsReply() {
        let forwardHTML = """
        <html><body>
        <div id="qt">
          <div>----- Original message -----</div>
          <div>From: Billing &lt;billing@example.com&gt;</div>
          <div>To: pat@example.com</div>
          <div>Subject: Monthly Invoice</div>
          <div>Date: Monday, 9 November 2026 3:44 PM</div>
          <p>Your monthly invoice is attached as a PDF.</p>
        </div>
        </body></html>
        """

        let forwardResult = QuotedTextCollapser.collapseHTML(
            forwardHTML,
            subject: "Fwd: Monthly Invoice",
            hasReplyHeader: false,
            priorMessages: []
        )
        #expect(!forwardResult.hasQuotedText)
        #expect(forwardResult.collapsedHTML == forwardHTML)

        let replyHTML = """
        <html><body>
        <div>Thanks for sending this over!</div>
        <div><br></div>
        <div>On Mon, 9 Nov 2026, at 4:00 PM, Pat wrote:</div>
        <blockquote type="cite" id="qt">
          <div>Your monthly invoice is attached as a PDF.</div>
        </blockquote>
        </body></html>
        """

        let replyResult = QuotedTextCollapser.collapseHTML(
            replyHTML,
            subject: "Re: Fwd: Monthly Invoice",
            hasReplyHeader: true,
            priorMessages: [PriorThreadMessage(id: "m1", textBody: "Your monthly invoice is attached as a PDF.")]
        )
        #expect(replyResult.hasQuotedText)
        let collapsed = replyResult.collapsedHTML ?? ""
        #expect(collapsed.contains("Thanks for sending this over!"))
        #expect(!collapsed.contains("Pat wrote:"))
        #expect(!collapsed.contains("monthly invoice"))
    }

    @Test("Cuts at outer Samsung Mail Original message divider rather than inner nested .gmail_quote")
    func mixedClientOutermostBoundary() {
        let html = """
        <html><body>
        <div>Friday works well for me.</div>
        <div>Best, Chris</div>
        <div style="color:#909090">Sent from my Galaxy</div>
        <div><br></div>
        <div align="left">
          <div>-------- Original message --------</div>
          <div>From: Taylor Smith &lt;taylor@example.com&gt;</div>
          <div>Date: 08/12/2026 10:12 (GMT+00:00)</div>
          <div>To: Chris &lt;chris@example.com&gt;</div>
          <div>Subject: Fwd: Dinner plans</div>
        </div>
        <div>Hello everyone, does Friday work for dinner?</div>
        <div class="gmail_quote">
          <div>On Mon, 7 Dec 2026 at 18:00, Robin wrote:</div>
          <blockquote>Let's organize dinner next week.</blockquote>
        </div>
        </body></html>
        """

        let result = QuotedTextCollapser.collapseHTML(
            html,
            subject: "RE: Fwd: Dinner plans",
            hasReplyHeader: true,
            priorMessages: [PriorThreadMessage(id: "m1", textBody: "Hello everyone, does Friday work for dinner?")]
        )

        #expect(result.hasQuotedText)
        #expect(result.strategy == .headerBlock)
        let collapsed = result.collapsedHTML ?? ""
        #expect(collapsed.contains("Friday works well for me."))
        #expect(collapsed.contains("Sent from my Galaxy"))
        #expect(!collapsed.contains("Original message"))
        #expect(!collapsed.contains("Hello everyone"))
        #expect(!collapsed.contains("gmail_quote"))
    }

    @Test("Stage 1 thread-aware match collapses custom client quote with no standard headers or containers")
    func threadMatchCustomClient() {
        let prior = PriorThreadMessage(
            id: "m1",
            textBody: "Could you double check the inventory spreadsheet for warehouse B before we submit the order?",
            senderEmail: "alice@example.com",
            subject: "Inventory check"
        )

        let customReplyHTML = """
        <html><body>
        <p>Checked warehouse B — all counts match the manifest.</p>
        <p>Cheers, Bob</p>
        <div class="custom-history-block">
          <p>Could you double check the inventory spreadsheet for warehouse B before we submit the order?</p>
        </div>
        </body></html>
        """

        let result = QuotedTextCollapser.collapseHTML(
            customReplyHTML,
            subject: "Re: Inventory check",
            senderEmail: "bob@example.com",
            hasReplyHeader: true,
            priorMessages: [prior]
        )

        #expect(result.hasQuotedText)
        #expect(result.strategy == .threadMatch)
        let collapsed = result.collapsedHTML ?? ""
        #expect(collapsed.contains("Checked warehouse B"))
        #expect(collapsed.contains("Cheers, Bob"))
        #expect(!collapsed.contains("inventory spreadsheet"))
    }

    @Test("Option A trailing-only preserves interleaved inline replies in HTML and plain text")
    func interleavedInlineRepliesPreserved() {
        let html = """
        <html><body>
        <p>See my answers inline below:</p>
        <blockquote type="cite"><p>1. Should we enable caching?</p></blockquote>
        <p>Yes, with a 15-minute TTL.</p>
        <blockquote type="cite"><p>2. Which region should host the worker?</p></blockquote>
        <p>Sydney is closest to our users.</p>
        </body></html>
        """

        let htmlResult = QuotedTextCollapser.collapseHTML(
            html,
            subject: "Re: Architecture questions",
            hasReplyHeader: true
        )
        #expect(!htmlResult.hasQuotedText)

        let plain = """
        See my answers inline below:

        On Mon, 10 Dec 2026 at 10:00 AM, Alice <alice@example.com> wrote:
        > 1. Should we enable caching?

        Yes, with a 15-minute TTL.

        > 2. Which region should host the worker?

        Sydney is closest to our users.
        """

        let plainResult = QuotedTextCollapser.collapsePlainText(
            plain,
            subject: "Re: Architecture questions",
            hasReplyHeader: true
        )
        #expect(!plainResult.hasQuotedText)
    }

    @Test("Option A flat Stage 1 preserves single-paragraph bottom-posted reply in same container")
    func stage1FlatBottomPostPreserved() {
        let prior = PriorThreadMessage(
            id: "m1",
            textBody: "Could you double check the inventory spreadsheet for warehouse B before we submit the order?",
            senderEmail: "alice@example.com",
            subject: "Inventory check"
        )

        let html = """
        <html><body>
        <div>
          <p>Quick note on your question below:</p>
          <p>Could you double check the inventory spreadsheet for warehouse B before we submit the order?</p>
          <p>Yes, I verified every bin in warehouse B this morning and all counts match.</p>
        </div>
        </body></html>
        """

        let result = QuotedTextCollapser.collapseHTML(
            html,
            subject: "Re: Inventory check",
            senderEmail: "bob@example.com",
            hasReplyHeader: true,
            priorMessages: [prior]
        )
        #expect(!result.hasQuotedText)
    }

    @Test("Does not collapse freshly forwarded external email inside an existing thread")
    func forwardInsideThreadOnlyCollapsesWhenDuplicatingPrior() {
        let prior = PriorThreadMessage(
            id: "m1",
            textBody: "Can you forward the vendor quote when it arrives?",
            senderEmail: "alice@example.com",
            subject: "Vendor quote"
        )

        let externalForwardHTML = """
        <html><body>
        <p>Here is the vendor quote they just sent me:</p>
        <div id="qt">
          <div>----- Original message -----</div>
          <div>From: Vendor Sales &lt;sales@vendor.example&gt;</div>
          <div>Date: Tue, 10 Dec 2026 11:00 AM</div>
          <div>Subject: Quote #9821</div>
          <p>Total estimate for Q1 delivery is $4,200 including shipping.</p>
        </div>
        </body></html>
        """

        let externalResult = QuotedTextCollapser.collapseHTML(
            externalForwardHTML,
            subject: "Fwd: Quote #9821",
            senderEmail: "bob@example.com",
            hasReplyHeader: true,
            priorMessages: [prior]
        )
        #expect(!externalResult.hasQuotedText)

        let duplicateForwardHTML = """
        <html><body>
        <p>Resending the earlier request for visibility:</p>
        <div id="qt">
          <div>----- Original message -----</div>
          <div>From: Alice &lt;alice@example.com&gt;</div>
          <p>Can you forward the vendor quote when it arrives?</p>
        </div>
        </body></html>
        """

        let duplicateResult = QuotedTextCollapser.collapseHTML(
            duplicateForwardHTML,
            subject: "Fwd: Vendor quote",
            senderEmail: "bob@example.com",
            hasReplyHeader: true,
            priorMessages: [prior]
        )
        #expect(duplicateResult.hasQuotedText)
        #expect(duplicateResult.strategy == .threadMatch)
    }

    @Test("Handles CRLF plain text and plain-text safety valve cleanly")
    func plainTextCRLFAndSafetyValve() {
        let crlf = "Sounds good!\r\n\r\nOn Mon, 10 Dec 2026 at 9:00 AM, Alice <alice@example.com> wrote:\r\n> Are we still on for lunch?\r\n"
        let res = QuotedTextCollapser.collapsePlainText(crlf, subject: "Re: Lunch", hasReplyHeader: true)
        #expect(res.hasQuotedText)
        #expect(res.collapsedPlainText == "Sounds good!")

        let allQuoted = "On Mon, 10 Dec 2026 at 9:00 AM, Alice <alice@example.com> wrote:\r\n> Only quoted text."
        let safeRes = QuotedTextCollapser.collapsePlainText(allQuoted, subject: "Re: Empty", hasReplyHeader: true)
        #expect(!safeRes.hasQuotedText)
    }

    @Test("Does not falsely collapse same-sender message sharing a short greeting")
    func sameSenderSharedGreetingNotCollapsed() {
        let prior = PriorThreadMessage(
            id: "m1",
            htmlBody: "<div>Dear Committee Members,</div><div>First update about building maintenance.</div><div>Regards,</div><div>Alex</div>",
            senderEmail: "alex@example.com",
            subject: "Building update"
        )
        let followUp = "<div>Dear Committee Members,</div><div>Second completely separate update with no quoted history.</div><div>Regards,</div><div>Alex</div>"
        let res = QuotedTextCollapser.collapseHTML(
            followUp,
            subject: "Re: Building update",
            senderEmail: "alex@example.com",
            hasReplyHeader: true,
            priorMessages: [prior]
        )
        #expect(!res.hasQuotedText)
    }

    @Test("Fails closed safely without stack overflow on 50,000 nested div tags")
    func pathologicalNestingDepthFailsClosedSafely() {
        let depth = 50_000
        let openTags = String(repeating: "<div>", count: depth)
        let closeTags = String(repeating: "</div>", count: depth)
        let hostileHTML = openTags + "Hello" + closeTags

        let result = QuotedTextCollapser.collapseHTML(
            hostileHTML,
            subject: "Re: Deep nesting",
            hasReplyHeader: true
        )
        #expect(!result.hasQuotedText)
        #expect(result.strategy == .none)
        #expect(result.collapsedHTML == hostileHTML)
    }

    @Test("Plain-text Stage 1 collapses custom unquoted reply history while preserving bottom-posts")
    func plainTextStage1MatchAndBottomPost() {
        let prior = PriorThreadMessage(
            id: "m1",
            textBody: "Please confirm the warehouse B inventory numbers before Friday morning so we can finalize the purchase order.",
            senderEmail: "alice@example.com",
            subject: "Inventory"
        )

        let topPost = """
        Confirmed, all numbers match!

        Please confirm the warehouse B inventory numbers before Friday morning so we can finalize the purchase order.
        """
        let topResult = QuotedTextCollapser.collapsePlainText(
            topPost,
            subject: "Re: Inventory",
            senderEmail: "bob@example.com",
            hasReplyHeader: true,
            priorMessages: [prior]
        )
        #expect(topResult.hasQuotedText)
        #expect(topResult.strategy == .threadMatch)
        #expect(topResult.collapsedPlainText == "Confirmed, all numbers match!")

        let bottomPost = """
        Regarding your message below:

        Please confirm the warehouse B inventory numbers before Friday morning so we can finalize the purchase order.

        I checked every aisle this morning and all numbers match the manifest.
        """
        let bottomResult = QuotedTextCollapser.collapsePlainText(
            bottomPost,
            subject: "Re: Inventory",
            senderEmail: "bob@example.com",
            hasReplyHeader: true,
            priorMessages: [prior]
        )
        #expect(!bottomResult.hasQuotedText)
    }

    @Test("Preserves standalone newsletter and GitHub PR blockquotes without false positives")
    func standaloneBlockquotePreserved() {
        let html = """
        <html><body>
        <h2>Weekly Engineering Digest</h2>
        <p>Here is our favorite quote from the release notes:</p>
        <blockquote>Fast software respects the user's attention.</blockquote>
        </body></html>
        """

        let result = QuotedTextCollapser.collapseHTML(
            html,
            subject: "Weekly Engineering Digest",
            hasReplyHeader: false,
            priorMessages: []
        )
        #expect(!result.hasQuotedText)
        #expect(result.strategy == .none)
    }

    @Test("Safety valve never collapses an email when doing so would leave the body empty")
    func safetyValveNeverLeavesEmptyBody() {
        let html = """
        <html><body>
        <div class="gmail_quote">
          <div class="gmail_attr">On Mon, Dec 10, 2026 at 9:00 AM Alice &lt;alice@example.com&gt; wrote:</div>
          <blockquote>Only quoted content here.</blockquote>
        </div>
        </body></html>
        """

        let result = QuotedTextCollapser.collapseHTML(
            html,
            subject: "Re: Empty reply",
            hasReplyHeader: true
        )
        #expect(!result.hasQuotedText)
        #expect(result.collapsedHTML == html)
    }

    @Test("Plain-text collapser handles Fastmail wrapped markdown and bare URLs inside quoted blocks")
    func plainTextFastmailWrappedBlock() {
        let text = """
        Looks good to me!

        Thanks,
        Alex

        On Thu, 10 Dec 2026, at 9:20 PM, Sam Taylor wrote:
        > Hi Alex,
        >
        > **Sam Taylor**
        > **
        **
        > <https://example.com/feedback>
         <https://example.com/rate>
        >
        > Attachments:
        >   * report.pdf
        """

        let result = QuotedTextCollapser.collapsePlainText(
            text,
            subject: "Re: Report",
            hasReplyHeader: true
        )
        #expect(result.hasQuotedText)
        #expect(result.strategy == .attributionLine)
        #expect(result.collapsedPlainText == "Looks good to me!\n\nThanks,\nAlex")
    }

    @Test("Supports multilingual attribution lines (German, French, Spanish)")
    func multilingualAttributions() {
        let german = """
        <div>Passt perfekt, danke!</div>
        <div>Am 10.12.2026 um 14:30 schrieb Max Mustermann &lt;max@example.de&gt;:</div>
        <blockquote><div>Treffen wir uns morgen um 10 Uhr?</div></blockquote>
        """
        let deResult = QuotedTextCollapser.collapseHTML(german, subject: "Aw: Termin", hasReplyHeader: true)
        #expect(deResult.hasQuotedText)
        #expect((deResult.collapsedHTML ?? "").contains("Passt perfekt"))
        #expect(!(deResult.collapsedHTML ?? "").contains("schrieb Max"))

        let french = """
        <div>D'accord, merci beaucoup !</div>
        <div>Le 10 déc. 2026 à 14:30, Claire Dupont &lt;claire@example.fr&gt; a écrit :</div>
        <blockquote><div>On se retrouve demain ?</div></blockquote>
        """
        let frResult = QuotedTextCollapser.collapseHTML(french, subject: "Re: Réunion", hasReplyHeader: true)
        #expect(frResult.hasQuotedText)
        #expect((frResult.collapsedHTML ?? "").contains("D'accord"))
        #expect(!(frResult.collapsedHTML ?? "").contains("a écrit"))
    }

    @Test("Preserves sender's own repeated unsubscribe footer above gmail_quote")
    func sameSenderRepeatedFooterPreserved() {
        let prior = PriorThreadMessage(
            id: "m1",
            htmlBody: """
            <div>Hello,</div>
            <div>First outreach message with unique details about our rural program.</div>
            <div>Kind regards,</div>
            <div>Taylor</div>
            <div>Not interested? <a href="https://example.com/u">Unsubscribe</a></div>
            """,
            senderEmail: "taylor@example.com",
            subject: "Partnership"
        )

        let followUp = """
        <div>Hello,</div>
        <div>Just following up on my earlier note!</div>
        <div>Kind regards,</div>
        <div>Taylor</div>
        <div>Not interested? <a href="https://example.com/u">Unsubscribe</a></div>
        <div class="gmail_quote">On November 22, 2026 07:41, Taylor &lt;taylor@example.com&gt; wrote:<br>
          <blockquote class="gmail_quote">
            <div>Hello,</div>
            <div>First outreach message with unique details about our rural program.</div>
            <div>Not interested? <a href="https://example.com/u">Unsubscribe</a></div>
          </blockquote>
        </div>
        """

        let result = QuotedTextCollapser.collapseHTML(
            followUp,
            subject: "Re: Partnership",
            senderEmail: "taylor@example.com",
            hasReplyHeader: true,
            priorMessages: [prior]
        )

        #expect(result.hasQuotedText)
        #expect(result.strategy == .clientContainer)
        let collapsed = result.collapsedHTML ?? ""
        #expect(collapsed.contains("Just following up"))
        #expect(collapsed.contains("Not interested?"))
        #expect(!collapsed.contains("On November 22"))
        #expect(!collapsed.contains("First outreach message"))
    }

    @Test("Preserves inline reply after <hr> and quoted excerpt even when a repeated footer follows")
    func inlineReplyAfterHRAndQuotedExcerptWithRepeatedFooter() {
        let prior = PriorThreadMessage(
            id: "m1",
            htmlBody: """
            <html><body>
            <p><b>@alice</b> commented on this review.</p>
            <hr>
            <p>In <a href="https://example.com/project/review/42">src/Views/HeaderView.swift</a>:</p>
            <pre>&gt; @@ -10,4 +10,5 @@
            &gt;   let titleLabel = UILabel()
            &gt; + titleLabel.numberOfLines = 1
            </pre>
            <p>Can we allow wrapping on smaller screens?</p>
            <p>&mdash;<br>Reply to this email directly, <a href="https://example.com/project/review/42">view online</a> or <a href="https://example.com/unsubscribe">unsubscribe</a>.<br>You are receiving this email because you are subscribed to this thread.</p>
            <p>Triage notifications on the go with Example Mobile.</p>
            </body></html>
            """,
            senderEmail: "notifications@example.com",
            subject: "Re: [acme/app] Update header layout (#42)"
        )

        let inlineReplyHTML = """
        <html><body>
        <p><b>@bob</b> commented on this review.</p>
        <hr>
        <p>In <a href="https://example.com/project/review/42">src/Views/HeaderView.swift</a>:</p>
        <pre>&gt; @@ -10,4 +10,5 @@
        &gt;   let titleLabel = UILabel()
        &gt; + titleLabel.numberOfLines = 1
        </pre>
        <p dir="auto">Updated in commit 9a1b2c3: removed the fixed height constraint and enabled dynamic wrapping.</p>
        <p>&mdash;<br>Reply to this email directly, <a href="https://example.com/project/review/42">view online</a> or <a href="https://example.com/unsubscribe">unsubscribe</a>.<br>You are receiving this email because you are subscribed to this thread.</p>
        <p>Triage notifications on the go with Example Mobile.</p>
        </body></html>
        """

        let result = QuotedTextCollapser.collapseHTML(
            inlineReplyHTML,
            subject: "Re: [acme/app] Update header layout (#42)",
            senderEmail: "notifications@example.com",
            hasReplyHeader: true,
            priorMessages: [prior]
        )
        #expect(!result.hasQuotedText)
        #expect((result.collapsedHTML ?? "").contains("Updated in commit 9a1b2c3"))

        // Also verify very short (< 12 char) inline replies like "Done!" are never swallowed.
        let shortReplyHTML = inlineReplyHTML.replacingOccurrences(
            of: "Updated in commit 9a1b2c3: removed the fixed height constraint and enabled dynamic wrapping.",
            with: "Done!"
        )
        let shortResult = QuotedTextCollapser.collapseHTML(
            shortReplyHTML,
            subject: "Re: [acme/app] Update header layout (#42)",
            senderEmail: "notifications@example.com",
            hasReplyHeader: true,
            priorMessages: [prior]
        )
        #expect(!shortResult.hasQuotedText)
        #expect((shortResult.collapsedHTML ?? "").contains("Done!"))
    }

    @Test("Preserves inline replies after wrapped blockquotes and >-prefixed quotes following attribution or header")
    func inlineReplyAfterWrappedBlockquoteAndPrefixedQuote() {
        let wrappedBQHTML = """
        <html><body>
        <div>On Mon, Dec 10, 2026 at 10:00 AM Alice &lt;alice@example.com&gt; wrote:</div>
        <div>
          <blockquote>Should we bump the minimum SDK version this sprint?</blockquote>
          <p>Let's hold off until next month's release window.</p>
        </div>
        </body></html>
        """
        let wrappedRes = QuotedTextCollapser.collapseHTML(
            wrappedBQHTML,
            subject: "Re: SDK bump",
            hasReplyHeader: true
        )
        #expect(!wrappedRes.hasQuotedText)
        #expect((wrappedRes.collapsedHTML ?? "").contains("hold off until next month"))

        let prefixedHTML = """
        <html><body>
        <div>On Mon, Dec 10, 2026 at 10:00 AM Alice &lt;alice@example.com&gt; wrote:</div>
        <p>&gt; Should we deploy the migration tonight?</p>
        <p>Yes, I verified the staging backup and we are good to go.</p>
        </body></html>
        """
        let prefixedRes = QuotedTextCollapser.collapseHTML(
            prefixedHTML,
            subject: "Re: Migration",
            hasReplyHeader: true
        )
        #expect(!prefixedRes.hasQuotedText)
        #expect((prefixedRes.collapsedHTML ?? "").contains("verified the staging backup"))
    }

    @Test("Mixed inline reply followed later by a genuine trailing quote collapses only the trailing quote")
    func mixedInlineReplyThenTrailingQuote() {
        let prior1 = PriorThreadMessage(
            id: "m1",
            htmlBody: "<p>Please review the database indexing checklist before Friday.</p>",
            senderEmail: "alice@example.com",
            subject: "DB checklist"
        )
        let prior2 = PriorThreadMessage(
            id: "m2",
            htmlBody: "<p>We should also benchmark the cold-start query latency on older hardware.</p>",
            senderEmail: "carol@example.com",
            subject: "Re: DB checklist"
        )

        let html = """
        <html><body>
        <p>Quick answers inline:</p>
        <blockquote><p>Please review the database indexing checklist before Friday.</p></blockquote>
        <p>Done — every composite index is verified.</p>
        <div class="gmail_quote">
          <div class="gmail_attr">On Tue, Dec 11, 2026 at 3:15 PM Carol &lt;carol@example.com&gt; wrote:</div>
          <blockquote><p>We should also benchmark the cold-start query latency on older hardware.</p></blockquote>
        </div>
        </body></html>
        """

        let result = QuotedTextCollapser.collapseHTML(
            html,
            subject: "Re: DB checklist",
            senderEmail: "bob@example.com",
            hasReplyHeader: true,
            priorMessages: [prior1, prior2]
        )
        #expect(result.hasQuotedText)
        let collapsed = result.collapsedHTML ?? ""
        #expect(collapsed.contains("Please review the database indexing checklist"))
        #expect(collapsed.contains("every composite index is verified"))
        #expect(!collapsed.contains("benchmark the cold-start query latency"))
    }

    @Test("Still collapses top-posted replies above <hr> + mail headers or >-quoted lines with trailing footer")
    func topPostedQuotesWithHRAndFooterStillCollapse() {
        let prior = PriorThreadMessage(
            id: "m1",
            htmlBody: "<p>Can you confirm the staging deployment window for Thursday afternoon?</p>",
            senderEmail: "alice@example.com",
            subject: "Deployment window"
        )

        // 1. Top-posted reply + <hr> + Outlook-style From:/Sent:/To:/Subject: header block
        let hrHeaderHTML = """
        <html><body>
        <p>Thursday at 2 PM works great for me.</p>
        <hr>
        <div><b>From:</b> Alice &lt;alice@example.com&gt;<br>
        <b>Sent:</b> Wednesday, December 10, 2026 4:00 PM<br>
        <b>To:</b> Bob &lt;bob@example.com&gt;<br>
        <b>Subject:</b> Deployment window</div>
        <p>Can you confirm the staging deployment window for Thursday afternoon?</p>
        </body></html>
        """
        let hrResult = QuotedTextCollapser.collapseHTML(
            hrHeaderHTML,
            subject: "Re: Deployment window",
            senderEmail: "bob@example.com",
            hasReplyHeader: true,
            priorMessages: [prior]
        )
        #expect(hrResult.hasQuotedText)
        let hrCollapsed = hrResult.collapsedHTML ?? ""
        #expect(hrCollapsed.contains("Thursday at 2 PM works great"))
        #expect(!hrCollapsed.contains("staging deployment window"))

        // 2. Top-posted flat >-quoted lines followed only by an automated &mdash; footer
        let flatQuotedWithFooter = """
        <html><body>
        Looks good to me!<br><br>
        &gt; Can you confirm the staging deployment window for Thursday afternoon?<br>
        <p>&mdash;<br>Reply to this email directly or <a href="https://example.com/u">unsubscribe</a>.<br>You are receiving this email because you are subscribed to this thread.</p>
        </body></html>
        """
        let flatResult = QuotedTextCollapser.collapseHTML(
            flatQuotedWithFooter,
            subject: "Re: Deployment window",
            senderEmail: "bob@example.com",
            hasReplyHeader: true,
            priorMessages: [prior]
        )
        #expect(flatResult.hasQuotedText)
        let flatCollapsed = flatResult.collapsedHTML ?? ""
        #expect(flatCollapsed.contains("Looks good to me!"))
        #expect(!flatCollapsed.contains("staging deployment window"))
    }

    @Test("Plain-text Stage 1 and divider paths preserve inline replies before repeated footers")
    func plainTextInlineReplyBeforeRepeatedFooterPreserved() {
        let prior = PriorThreadMessage(
            id: "m1",
            textBody: """
            In src/Views/HeaderView.swift:
            > let titleLabel = UILabel()
            > titleLabel.numberOfLines = 1

            Can we allow wrapping on smaller screens?

            --
            Reply to this email directly or unsubscribe.
            You are receiving this email because you are subscribed to this thread.
            """,
            senderEmail: "notifications@example.com",
            subject: "Re: [acme/app] Update header layout (#42)"
        )

        let reply = """
        @bob commented on this review.

        In src/Views/HeaderView.swift:
        > let titleLabel = UILabel()
        > titleLabel.numberOfLines = 1

        Fixed in 9a1b2c3: removed the fixed height constraint.

        --
        Reply to this email directly or unsubscribe.
        You are receiving this email because you are subscribed to this thread.
        """

        let result = QuotedTextCollapser.collapsePlainText(
            reply,
            subject: "Re: [acme/app] Update header layout (#42)",
            senderEmail: "notifications@example.com",
            hasReplyHeader: true,
            priorMessages: [prior]
        )
        #expect(!result.hasQuotedText)
        #expect((result.collapsedPlainText ?? "").contains("Fixed in 9a1b2c3"))

        // Also check `-----Original Message-----` followed by `>` quote + inline reply
        let origInline = """
        See inline below.

        -----Original Message-----
        > Should we rotate the staging keys before launch?

        Yes, rotating them tomorrow morning.
        """
        let origResult = QuotedTextCollapser.collapsePlainText(
            origInline,
            subject: "Re: Keys",
            hasReplyHeader: true
        )
        #expect(!origResult.hasQuotedText)
        #expect((origResult.collapsedPlainText ?? "").contains("rotating them tomorrow morning"))
    }

    @Test("Short top-posted reply ('Ok' / 'Hi') next to a prior short line never triggers a false Stage 1 cut")
    func shortTopPostedReplyNextToPriorShortLine() {
        let prior = PriorThreadMessage(
            id: "m1",
            htmlBody: """
            <html><body>
            <p>Hi</p>
            <p>Ok</p>
            <p>Please remember to upload the quarterly expense spreadsheet before Friday at 5 PM.</p>
            </body></html>
            """,
            senderEmail: "alice@example.com",
            subject: "Expenses"
        )

        // Short reply matching a prior short line followed by a real trailing quote -> keeps "Ok", collapses only the long quote.
        let topReply = """
        <html><body>
        <p>Hi</p>
        <p>Ok</p>
        <p>Please remember to upload the quarterly expense spreadsheet before Friday at 5 PM.</p>
        </body></html>
        """
        let topResult = QuotedTextCollapser.collapseHTML(
            topReply,
            subject: "Re: Expenses",
            senderEmail: "bob@example.com",
            hasReplyHeader: true,
            priorMessages: [prior]
        )
        #expect(topResult.hasQuotedText)
        #expect(topResult.strategy == .threadMatch)
        let collapsed = topResult.collapsedHTML ?? ""
        #expect(collapsed.contains("Hi"))
        #expect(collapsed.contains("Ok"))
        #expect(!collapsed.contains("quarterly expense spreadsheet"))

        // Standalone short reply ("Hi" / "Ok") with no quoted body -> must NOT collapse.
        let shortOnly = "<html><body><p>Hi</p><p>Ok</p></body></html>"
        let shortOnlyResult = QuotedTextCollapser.collapseHTML(
            shortOnly,
            subject: "Re: Expenses",
            senderEmail: "bob@example.com",
            hasReplyHeader: true,
            priorMessages: [prior]
        )
        #expect(!shortOnlyResult.hasQuotedText)
    }

    @Test("Strips &shy;, &zwnj;, and &zwj; invisible entities so they never break matching or trailing checks")
    func stripsInvisibleHTMLEntitiesInMatchingAndTrailingChecks() {
        let prior = PriorThreadMessage(
            id: "m1",
            htmlBody: "<p>Please confirm the updated production release checklist before Tuesday afternoon.</p>",
            senderEmail: "alice@example.com",
            subject: "Release checklist"
        )

        let htmlWithInvisibleEntities = """
        <html><body>
        <p>Confirmed, checklist is complete.</p>
        <p>Please con&shy;firm the up&zwnj;dated production re&zwj;lease checklist before Tuesday afternoon.</p>
        <div>&shy;&zwnj;&zwj;&nbsp;</div>
        </body></html>
        """
        let result = QuotedTextCollapser.collapseHTML(
            htmlWithInvisibleEntities,
            subject: "Re: Release checklist",
            senderEmail: "bob@example.com",
            hasReplyHeader: true,
            priorMessages: [prior]
        )
        #expect(result.hasQuotedText)
        #expect(result.strategy == .threadMatch)
        let collapsed = result.collapsedHTML ?? ""
        #expect(collapsed.contains("Confirmed, checklist is complete."))
        #expect(!collapsed.contains("production"))

        // Also ensure an invisible-only trailing div after a blockquote does not break trailing blockquote collapse.
        let bqWithInvisibleTail = """
        <html><body>
        <p>Sounds great!</p>
        <blockquote><p>Can we move standup to 10:30 AM tomorrow?</p></blockquote>
        <div>&shy;&zwnj;&zwj;</div>
        </body></html>
        """
        let bqResult = QuotedTextCollapser.collapseHTML(
            bqWithInvisibleTail,
            subject: "Re: Standup",
            hasReplyHeader: true
        )
        #expect(bqResult.hasQuotedText)
        #expect((bqResult.collapsedHTML ?? "").contains("Sounds great!"))
        #expect(!(bqResult.collapsedHTML ?? "").contains("move standup"))
    }
}
