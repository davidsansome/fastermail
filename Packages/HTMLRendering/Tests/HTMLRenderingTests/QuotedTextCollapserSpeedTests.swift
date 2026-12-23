import Foundation
import Testing
@testable import HTMLRendering

private let attribution = "On Mon, 1 Jan 2024, A &lt;a@b.example&gt; wrote:"

private func lines(_ line: String, _ count: Int) -> String {
    String(repeating: line, count: count)
}

private let longQuotedMail: [String] = [
    "<div>Reply</div><div class=\"gmail_quote\">" + lines("quoted line<br>", 33_000) + "</div>",
    "<div>Reply</div><blockquote type=\"cite\">" + lines("<b>q</b> <i>r</i> line<br>", 12_000) + "</blockquote>",
    "<div>Reply</div>" + lines("<br>", 5_000) + "<blockquote type=\"cite\">q</blockquote>",
    "Reply<br>" + attribution + "<br>" + lines("&gt; quoted line<br>", 33_000),
    "Reply<br>" + attribution + "<br>" + lines("quoted line<br>", 33_000),
]

@Suite("QuotedTextCollapser on repetitive input")
struct QuotedTextCollapserSpeedTests {
    @Test("Lines that could each start a quote don't make it quadratic", arguments: [
        // Each took from 10 seconds to minutes when every line searched all the others.
        String(repeating: "\(attribution)<br>", count: 10_000),
        String(repeating: "-----Original Message-----<br>", count: 3_000),
    ])
    func html(input: String) {
        var result: QuotedTextCollapseResult?
        let elapsed = ContinuousClock().measure {
            result = QuotedTextCollapser.collapseHTML(input, subject: "Re: x", hasReplyHeader: true)
        }
        #expect(elapsed < .seconds(8))
        #expect(result?.hasQuotedText == false)
    }

    @Test("Repeated header lines in plain text don't make it quadratic")
    func plainText() {
        let input = String(repeating: "From: a@b.example\nSent: Monday\n", count: 10_000)
        let elapsed = ContinuousClock().measure {
            _ = QuotedTextCollapser.collapsePlainText(input, subject: "Re: x", hasReplyHeader: true)
        }
        #expect(elapsed < .seconds(8))
    }

    @Test("A long reply still collapses")
    func longReply() {
        let reply = String(repeating: "A line of the reply.<br>", count: 5_000)
        let quoted = String(repeating: "A line of the quote.<br>", count: 5_000)
        let html = "<div>\(reply)</div><div>\(attribution)</div><blockquote>\(quoted)</blockquote>"
        let result = QuotedTextCollapser.collapseHTML(html, subject: "Re: x", hasReplyHeader: true)
        #expect(result.hasQuotedText)
        #expect(result.collapsedHTML?.contains("A line of the quote.") == false)
    }

    @Test("Long quoted mail keeps the cut that was found", arguments: longQuotedMail)
    func longQuotes(html: String) {
        #expect(QuotedTextCollapser.collapseHTML(html, subject: "Re: x", hasReplyHeader: true).hasQuotedText)
    }

    @Test("A thread match that runs out doesn't lose the cut already found")
    func budgetSpentAfterTheCut() {
        // Each line is in an earlier message, searching back from it goes over all those before, and the
        // reply after them rules every one out.
        let line = "Subject: notes from the quarterly planning meeting"
        let html = "<div>Reply</div>" + lines("<div>\(line)</div>", 3_000) + "<div>And the rest of my reply.</div><blockquote type=\"cite\">q</blockquote>"
        let prior = [PriorThreadMessage(id: "p", htmlBody: "<p>\(line)</p>")]
        let result = QuotedTextCollapser.collapseHTML(html, subject: "Re: x", hasReplyHeader: true, priorMessages: prior)
        #expect(result.strategy == .clientContainer)
    }

    @Test("A thread match that runs out doesn't hide the reply below the quote")
    func budgetSpentInPlainText() {
        let line = "Please review the updated Q4 budget spreadsheet before Friday"
        let reply = "I reviewed it and found two errors we must fix before sending."
        let text = "Hi team,\n" + lines("> \(line)\n", 2_000) + reply
        let prior = [PriorThreadMessage(id: "p", textBody: line)]
        let result = QuotedTextCollapser.collapsePlainText(text, subject: "Re: x", hasReplyHeader: true, priorMessages: prior)
        #expect(result.collapsedPlainText?.contains(reply) == true)
    }

    @Test("Reading what follows each of many quotes is charged")
    func proseAfterQuotes() {
        let quote = "<blockquote>\(attribution)<br>&gt; q</blockquote>"
        let html = "<body>" + lines(quote, 750) + "<div>" + lines("a<br>", 25_000) + "</div></body>"
        let elapsed = ContinuousClock().measure {
            _ = QuotedTextCollapser.collapseHTML(html, subject: "Re: x", hasReplyHeader: true)
        }
        #expect(elapsed < .seconds(8))
    }

    @Test("A header search that runs out keeps the client's quote")
    func budgetSpentOnHeaders() {
        let quote = "<blockquote>\(attribution)<br>&gt; q</blockquote>"
        let html = "<div>Reply</div>" + lines(quote, 2_000) + "<p>More of it</p><div class=\"gmail_quote\">q</div>"
        let result = QuotedTextCollapser.collapseHTML(html, subject: "Re: x", hasReplyHeader: true)
        #expect(result.strategy == .clientContainer)
        #expect(result.collapsedHTML?.contains("More of it") == true)
    }

    @Test("One long line is charged for its length")
    func longLine() {
        // It is read again for each quote before it.
        let quotes = lines("<blockquote>\(attribution)<br>&gt; q</blockquote>", 300)
        let html = quotes + "<div>" + lines("word ", 60_000) + "<br></div>"
        let elapsed = ContinuousClock().measure {
            _ = QuotedTextCollapser.collapseHTML(html, subject: "Re: x", hasReplyHeader: true)
        }
        #expect(elapsed < .seconds(8))
    }
}
