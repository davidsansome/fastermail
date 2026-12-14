import Foundation
import Testing
@testable import MIMEParser

@Suite("MIMEParser End-to-End Tests")
struct MIMEParserTests {
    @Test("Parses plain text email with unfolded headers and case-insensitive lookup")
    func plainTextEmail() throws {
        let raw = """
        From: Alice Smith <alice@example.com>\r
        To: Bob Jones <bob@example.com>, carol@example.com\r
        Cc: "Dave, Jr." <dave@example.com>\r
        Subject: Hello\r
         folded\r
        \tsubject line\r
        Date: Mon, 14 Dec 2026 11:19:15 +0000\r
        Message-ID: <msg-001@example.com>\r
        In-Reply-To: <msg-000@example.com>\r
        References: <root@example.com> <msg-000@example.com>\r
        Content-Type: text/plain; charset="UTF-8"\r
        \r
        Hello Bob,\r
        This is a plain text message.
        """

        let parser = MIMEParser()
        let email = try parser.parse(raw)

        #expect(email.subject == "Hello folded\tsubject line")
        #expect(email.from == [EmailAddress(name: "Alice Smith", address: "alice@example.com")])
        #expect(email.to.count == 2)
        #expect(email.to[0] == EmailAddress(name: "Bob Jones", address: "bob@example.com"))
        #expect(email.to[1] == EmailAddress(name: nil, address: "carol@example.com"))
        #expect(email.cc == [EmailAddress(name: "Dave, Jr.", address: "dave@example.com")])
        #expect(email.messageID == "<msg-001@example.com>")
        #expect(email.inReplyTo == "<msg-000@example.com>")
        #expect(email.references == ["<root@example.com>", "<msg-000@example.com>"])
        #expect(email.headers["message-id"] == "<msg-001@example.com>")
        #expect(email.headers["MESSAGE-ID"] == "<msg-001@example.com>")
        #expect(email.date != nil)
        #expect(email.textBody == "Hello Bob,\r\nThis is a plain text message.")
        #expect(email.htmlBody == nil)
        #expect(email.attachments.isEmpty)
        #expect(email.inlineParts.isEmpty)
        #expect(!email.isTruncated)
    }

    @Test("Parses multipart/alternative extracting both plain text and HTML bodies")
    func multipartAlternative() throws {
        let raw = """
        From: sender@example.com
        To: user@example.com
        Subject: Alternative Test
        MIME-Version: 1.0
        Content-Type: multipart/alternative; boundary="alt-bound-1"

        Preamble ignored by MIME parsers.
        --alt-bound-1
        Content-Type: text/plain; charset=utf-8
        Content-Transfer-Encoding: quoted-printable

        Hello =E2=80=94 plain text!
        --alt-bound-1
        Content-Type: text/html; charset=utf-8
        Content-Transfer-Encoding: base64

        PGh0bWw+PGJvZHk+PGI+SGVsbG8g4oCUIGh0bWwhPC9iPjwvYm9keT48L2h0bWw+
        --alt-bound-1--
        Epilogue ignored.
        """

        let email = try MIMEParser().parse(raw)
        #expect(email.textBody == "Hello — plain text!")
        #expect(email.htmlBody == "<html><body><b>Hello — html!</b></body></html>")
        #expect(email.attachments.isEmpty)
        #expect(email.inlineParts.isEmpty)
    }

    @Test("Parses HTML + cid: inline images in multipart/related inside multipart/alternative")
    func htmlWithInlineCIDImages() throws {
        let pngBytes = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00, 0x01, 0x02, 0x03])
        let pngBase64 = pngBytes.base64EncodedString()

        let raw = """
        From: newsletter@example.com\r
        To: reader@example.com\r
        Subject: Inline CID Image\r
        Content-Type: multipart/alternative; boundary="outer-alt"\r
        \r
        --outer-alt\r
        Content-Type: text/plain; charset=utf-8\r
        \r
        Fallback plain text.\r
        --outer-alt\r
        Content-Type: multipart/related; boundary="rel-bound"; start="<html-root@example.com>"\r
        \r
        --rel-bound\r
        Content-Type: image/png; name="logo.png"\r
        Content-Transfer-Encoding: base64\r
        Content-ID: <logo-hero@example.com>\r
        Content-Location: https://example.com/logo.png\r
        \r
        \(pngBase64)\r
        --rel-bound\r
        Content-Type: text/html; charset=utf-8\r
        Content-ID: <html-root@example.com>\r
        \r
        <html><body><img src="cid:logo-hero@example.com"/></body></html>\r
        --rel-bound--\r
        --outer-alt--\r
        """

        let email = try MIMEParser().parse(raw)
        #expect(email.textBody == "Fallback plain text.")
        #expect(email.htmlBody == #"<html><body><img src="cid:logo-hero@example.com"/></body></html>"#)
        #expect(email.attachments.isEmpty)
        #expect(email.inlineParts.count == 1)

        let part = try #require(email.inlineParts["logo-hero@example.com"])
        #expect(part.contentID == "logo-hero@example.com")
        #expect(part.mimeType == "image/png")
        #expect(part.filename == "logo.png")
        #expect(part.contentLocation == "https://example.com/logo.png")
        #expect(part.data == pngBytes)
        #expect(part.size == pngBytes.count)

        // Lookup helper handles angle brackets, cid: prefix, and case-insensitivity.
        #expect(email.inlinePart(forContentID: "<logo-hero@example.com>") == part)
        #expect(email.inlinePart(forContentID: "cid:LOGO-HERO@example.com") == part)
    }

    @Test("Parses nested .eml inside .eml containing its own PDF attachment and inline cid: image")
    func nestedEmlWithPDFAndInlineImage() throws {
        let innerPDFBytes = Data("%PDF-1.4\n1 0 obj\n<< /Type /Catalog >>\nendobj\n%%EOF\n".utf8)
        let innerImageBytes = Data([0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10, 0x4A, 0x46, 0x49, 0x46])
        let outerImageBytes = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])

        let innerEML = """
        From: =?UTF-8?B?5bGx55Sw5aSq6YOO?= <taro@example.jp>\r
        To: finance@example.com\r
        Subject: =?UTF-8?Q?Invoice_=E2=82=AC100?=\r
        Date: Sun, 13 Dec 2026 09:30:00 +0900\r
        Content-Type: multipart/mixed; boundary="inner-mixed"\r
        \r
        --inner-mixed\r
        Content-Type: multipart/related; boundary="inner-rel"\r
        \r
        --inner-rel\r
        Content-Type: text/html; charset=utf-8\r
        \r
        <p>Inner HTML with <img src="cid:receipt-thumb@inner"></p>\r
        --inner-rel\r
        Content-Type: image/jpeg; name="thumb.jpg"\r
        Content-Transfer-Encoding: base64\r
        Content-ID: <receipt-thumb@inner>\r
        \r
        \(innerImageBytes.base64EncodedString())\r
        --inner-rel--\r
        --inner-mixed\r
        Content-Type: application/pdf\r
        Content-Disposition: attachment; filename*=UTF-8''invoice%20%E2%84%9642.pdf\r
        Content-Transfer-Encoding: base64\r
        \r
        \(innerPDFBytes.base64EncodedString())\r
        --inner-mixed--\r
        """

        let outerEML = """
        From: Alice <alice@example.com>\r
        To: Bob <bob@example.com>\r
        Subject: Fwd: Invoice\r
        Date: Mon, 14 Dec 2026 10:00:00 +0000\r
        Content-Type: multipart/mixed; boundary="outer-mixed"\r
        \r
        --outer-mixed\r
        Content-Type: multipart/related; boundary="outer-rel"\r
        \r
        --outer-rel\r
        Content-Type: text/html; charset=utf-8\r
        \r
        <p>Please see attached email. <img src="cid:sig@outer"></p>\r
        --outer-rel\r
        Content-Type: image/png\r
        Content-Transfer-Encoding: base64\r
        Content-ID: <sig@outer>\r
        \r
        \(outerImageBytes.base64EncodedString())\r
        --outer-rel--\r
        --outer-mixed\r
        Content-Type: message/rfc822; name="forwarded-invoice.eml"\r
        Content-Disposition: attachment; filename="forwarded-invoice.eml"\r
        \r
        \(innerEML)\r
        --outer-mixed--\r
        """

        let outer = try MIMEParser().parse(outerEML)

        // Outer email assertions
        #expect(outer.subject == "Fwd: Invoice")
        #expect(outer.htmlBody == #"<p>Please see attached email. <img src="cid:sig@outer"></p>"#)
        #expect(outer.inlineParts.count == 1)
        #expect(outer.inlineParts["sig@outer"]?.data == outerImageBytes)
        #expect(outer.inlineParts["receipt-thumb@inner"] == nil) // Strict outer/inner isolation
        #expect(outer.attachments.count == 1)

        let emlAttachment = try #require(outer.attachments.first)
        #expect(emlAttachment.filename == "forwarded-invoice.eml")
        #expect(emlAttachment.mimeType == "message/rfc822")

        // Inner embedded email assertions
        let inner = try #require(emlAttachment.embeddedEmail)
        #expect(outer.embeddedEmails.count == 1)
        #expect(inner.subject == "Invoice €100")
        #expect(inner.from == [EmailAddress(name: "山田太郎", address: "taro@example.jp")])
        #expect(inner.htmlBody == #"<p>Inner HTML with <img src="cid:receipt-thumb@inner"></p>"#)
        #expect(inner.inlineParts.count == 1)
        #expect(inner.inlineParts["receipt-thumb@inner"]?.data == innerImageBytes)
        #expect(inner.inlineParts["sig@outer"] == nil)
        #expect(inner.attachments.count == 1)

        let pdfAttachment = try #require(inner.attachments.first)
        #expect(pdfAttachment.filename == "invoice №42.pdf")
        #expect(pdfAttachment.mimeType == "application/pdf")
        #expect(pdfAttachment.data == innerPDFBytes)
    }

    @Test("Parses multipart/digest defaulting child parts to message/rfc822")
    func multipartDigest() throws {
        let raw = """
        From: list@example.com
        Subject: Weekly Digest
        Content-Type: multipart/digest; boundary="digest-b"

        --digest-b

        From: author1@example.com
        Subject: First Post

        Body of first post.
        --digest-b

        From: author2@example.com
        Subject: Second Post

        Body of second post.
        --digest-b--
        """

        let email = try MIMEParser().parse(raw)
        #expect(email.attachments.count == 2)
        #expect(email.embeddedEmails.count == 2)
        #expect(email.embeddedEmails[0].subject == "First Post")
        #expect(email.embeddedEmails[0].textBody == "Body of first post.")
        #expect(email.attachments[0].filename == "First Post.eml")
        #expect(email.embeddedEmails[1].subject == "Second Post")
        #expect(email.embeddedEmails[1].textBody == "Body of second post.")
    }

    @Test("Parses multipart/signed preserving signed body & real attachments while filtering detached signature")
    func multipartSigned() throws {
        let pdfData = Data("%PDF-1.7\n%%EOF".utf8)
        let raw = """
        From: secure@example.com
        Subject: Signed Document
        Content-Type: multipart/signed; protocol="application/pgp-signature"; micalg=pgp-sha256; boundary="sig-bound"

        --sig-bound
        Content-Type: multipart/mixed; boundary="signed-inner"

        --signed-inner
        Content-Type: text/plain; charset=utf-8

        This content is cryptographically signed.
        --signed-inner
        Content-Type: application/pdf; name="contract.pdf"
        Content-Disposition: attachment; filename="contract.pdf"
        Content-Transfer-Encoding: base64

        \(pdfData.base64EncodedString())
        --signed-inner--
        --sig-bound
        Content-Type: application/pgp-signature; name="signature.asc"

        -----BEGIN PGP SIGNATURE-----
        iQIzBAEBCAAdFiEEFAKE
        -----END PGP SIGNATURE-----
        --sig-bound--
        """

        let email = try MIMEParser().parse(raw)
        #expect(email.textBody == "This content is cryptographically signed.")
        #expect(email.attachments.count == 1)
        #expect(email.attachments.first?.filename == "contract.pdf")
        #expect(email.attachments.first?.data == pdfData)
    }

    @Test("Concurrent parsing via shared Sendable MIMEParser instance")
    func concurrentParsing() async throws {
        let parser = MIMEParser()
        let samples = (0..<20).map { i in
            """
            From: user\(i)@example.com
            Subject: Message #\(i)
            Content-Type: text/plain; charset=utf-8

            Payload number \(i)
            """
        }

        let parsedSubjects = try await withThrowingTaskGroup(of: String?.self) { group in
            for sample in samples {
                group.addTask {
                    try parser.parse(sample).subject
                }
            }
            var results: [String] = []
            for try await subject in group {
                if let subject { results.append(subject) }
            }
            return Set(results)
        }

        #expect(parsedSubjects.count == 20)
        #expect(parsedSubjects.contains("Message #0"))
        #expect(parsedSubjects.contains("Message #19"))
    }

    @Test("Apple Mail inline photo in multipart/mixed, body with Content-ID, and RFC 2392 cid: percent-decoding")
    func appleMailInlinePhotoAndBodyCID() throws {
        let jpegBytes = Data([0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10])
        let raw = """
        From: apple@example.com
        Subject: Photo from iPhone
        Content-Type: multipart/mixed; boundary="apple-mix"

        --apple-mix
        Content-Type: text/plain; charset=utf-8
        Content-Disposition: inline
        Content-ID: <body-part@apple.example>

        Here is the photo!
        --apple-mix
        Content-Type: image/jpeg; name="IMG_0001.jpg"
        Content-Disposition: inline; filename="IMG_0001.jpg"
        Content-Transfer-Encoding: base64
        Content-ID: <photo1@apple.example>

        \(jpegBytes.base64EncodedString())
        --apple-mix--
        """

        let email = try MIMEParser().parse(raw)
        #expect(email.textBody == "Here is the photo!")
        #expect(email.attachments.count == 1)
        #expect(email.attachments.first?.filename == "IMG_0001.jpg")
        #expect(email.attachments.first?.data == jpegBytes)
        // RFC 2392 percent-encoded cid: URL matches normalized Content-ID
        #expect(email.inlinePart(forContentID: "cid:photo1%40apple.example")?.data == jpegBytes)
    }

    @Test("Named text/plain file after HTML body is classified as attachment; duplicate CID is preserved")
    func namedTextAttachmentAndDuplicateCID() throws {
        let img1 = Data([0x01, 0x02, 0x03])
        let img2 = Data([0x04, 0x05, 0x06])
        let raw = """
        From: sender@example.com
        Subject: Mixed Edge Cases
        Content-Type: multipart/mixed; boundary="mix-edge"

        --mix-edge
        Content-Type: multipart/related; boundary="rel-dup"

        --rel-dup
        Content-Type: text/html; charset=utf-8

        <p>Main HTML body</p>
        --rel-dup
        Content-Type: image/png; name="first.png"
        Content-Transfer-Encoding: base64
        Content-ID: <dup@example.com>

        \(img1.base64EncodedString())
        --rel-dup
        Content-Type: image/png; name="second.png"
        Content-Transfer-Encoding: base64
        Content-ID: <dup@example.com>

        \(img2.base64EncodedString())
        --rel-dup--
        --mix-edge
        Content-Type: text/plain; name="notes.txt"

        Attached plain text notes
        --mix-edge--
        """

        let email = try MIMEParser().parse(raw)
        #expect(email.htmlBody == "<p>Main HTML body</p>")
        #expect(email.textBody == nil)
        #expect(email.inlineParts["dup@example.com"]?.data == img1)
        #expect(email.attachments.count == 2)
        #expect(email.attachments.contains(where: { $0.filename == "second.png" && $0.data == img2 }))
        #expect(email.attachments.contains(where: { $0.filename == "notes.txt" && String(data: $0.data, encoding: .utf8) == "Attached plain text notes" }))
    }
}
