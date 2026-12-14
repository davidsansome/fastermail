import Foundation
import Testing
@testable import MIMEParser

@Suite("Security & List Header Tests")
struct SecurityHeaderTests {
    @Test("Parses List-Unsubscribe + List-Unsubscribe-Post for RFC 8058 One-Click")
    func listUnsubscribeOneClick() throws {
        let raw = """
        From: news@shop.example.com
        To: me@fastermail.test
        Subject: Weekly Sale
        List-Unsubscribe: <mailto:unsub@shop.example.com?subject=unsubscribe>,
         <https://shop.example.com/unsub/abc123> (One-Click URL)
        List-Unsubscribe-Post: List-Unsubscribe=One-Click

        Sale details!
        """

        let email = try MIMEParser().parse(raw)
        let unsub = try #require(email.listUnsubscribe)
        #expect(unsub.httpURLs == [URL(string: "https://shop.example.com/unsub/abc123")!])
        #expect(unsub.mailtoURIs == ["mailto:unsub@shop.example.com?subject=unsubscribe"])
        #expect(unsub.rawEntries.count == 2)
        #expect(unsub.oneClickPostValue == "List-Unsubscribe=One-Click")
        #expect(unsub.supportsOneClickPost == true)
    }

    @Test("Rejects one-click flag when List-Unsubscribe only provides HTTP or mailto")
    func listUnsubscribeNotOneClickWithoutHTTPS() throws {
        let httpOnly = SecurityHeaderParser.parseListUnsubscribe(
            listUnsubscribe: "<http://insecure.example.com/unsub>",
            listUnsubscribePost: "List-Unsubscribe=One-Click"
        )
        #expect(httpOnly?.supportsOneClickPost == false)
        #expect(httpOnly?.httpURLs.count == 1)

        let mailtoOnly = SecurityHeaderParser.parseListUnsubscribe(
            listUnsubscribe: "<mailto:leave@example.com>",
            listUnsubscribePost: "List-Unsubscribe=One-Click"
        )
        #expect(mailtoOnly?.supportsOneClickPost == false)
        #expect(mailtoOnly?.mailtoURIs == ["mailto:leave@example.com"])

        // Parentheses inside `<URL>` must NOT be stripped as RFC 5322 comments;
        // folded linear whitespace inside `<...>` is ignored per RFC 2369.
        let parensAndFolded = SecurityHeaderParser.parseListUnsubscribe(
            listUnsubscribe: "(leading comment) <https://x.test/u?id=(abc)&\r\n token=123> (trailing comment)",
            listUnsubscribePost: "List-Unsubscribe=One-Click"
        )
        #expect(parensAndFolded?.httpURLs == [URL(string: "https://x.test/u?id=(abc)&token=123")!])
        #expect(parensAndFolded?.supportsOneClickPost == true)
    }

    @Test("Parses RFC 8601 Authentication-Results and RFC 6376 DKIM-Signature headers")
    func authenticationResultsAndDKIM() throws {
        let raw = """
        From: billing@example.com
        To: user@fastmail.com
        Subject: Receipt
        Authentication-Results: mx.messagingengine.com;
         dkim=pass (2048-bit rsa key sha256) header.d=example.com header.i=@example.com header.s=s2026;
         spf=pass smtp.mailfrom=bounce@example.com;
         dmarc=pass (p=REJECT) header.from=example.com
        DKIM-Signature: v=1; a=rsa-sha256; c=relaxed/relaxed;
         d=example.com; s=s2026; t=1765711155; x=1766315955;
         h=From:To:Subject:Date:List-Unsubscribe:List-Unsubscribe-Post;
         bh=47DEQpj8HBSa+/TImW+5JCeuQeRkm5NMpJWZG3hSuFU=;
         b=ZmFrZVNpZ25hdHVyZQ==
          Rm9sZGVkU2ln
        List-Unsubscribe: <https://example.com/unsub>
        List-Unsubscribe-Post: List-Unsubscribe=One-Click

        Your receipt is attached.
        """

        let email = try MIMEParser().parse(raw)
        #expect(email.authenticationResults.count == 1)

        let auth = try #require(email.authenticationResults.first)
        #expect(auth.authservID == "mx.messagingengine.com")
        #expect(auth.results.count == 3)

        let dkimAuth = try #require(auth.results.first(where: { $0.method == "dkim" }))
        #expect(dkimAuth.result == "pass")
        #expect(dkimAuth.properties["header.d"] == "example.com")
        #expect(dkimAuth.properties["header.s"] == "s2026")
        #expect(dkimAuth.properties["header.i"] == "@example.com")

        let spfAuth = try #require(auth.results.first(where: { $0.method == "spf" }))
        #expect(spfAuth.result == "pass")
        #expect(spfAuth.properties["smtp.mailfrom"] == "bounce@example.com")

        #expect(email.dkimSignatures.count == 1)
        let dkim = try #require(email.dkimSignatures.first)
        #expect(dkim.version == "1")
        #expect(dkim.algorithm == "rsa-sha256")
        #expect(dkim.domain == "example.com")
        #expect(dkim.selector == "s2026")
        #expect(dkim.canonicalization == "relaxed/relaxed")
        #expect(dkim.timestamp == 1765711155)
        #expect(dkim.expiration == 1766315955)
        #expect(dkim.bodyHash == "47DEQpj8HBSa+/TImW+5JCeuQeRkm5NMpJWZG3hSuFU=")
        #expect(dkim.signature == "ZmFrZVNpZ25hdHVyZQ==Rm9sZGVkU2ln")
        #expect(dkim.signsHeaders(["list-unsubscribe", "list-unsubscribe-post"]))
        #expect(!dkim.signsHeaders(["x-unsigned-header"]))
    }
}
