import Foundation
import Testing
@testable import MIMEParser

@Suite("Header, RFC 2047, RFC 2231, Address, Date & Encoding Tests")
struct HeaderAndEncodingTests {
    @Test("RFC 2047 Base64, Q-encoding, adjacent whitespace folding, and split multi-byte UTF-8")
    func rfc2047Decoding() {
        // Basic UTF-8 Base64
        #expect(RFC2047Decoder.decode("=?UTF-8?B?44GT44KT44Gr44Gh44Gv?=") == "こんにちは")

        // ISO-8859-1 Q-encoding with underscores -> spaces
        #expect(RFC2047Decoder.decode("=?ISO-8859-1?Q?Caf=E9_au_lait?=") == "Café au lait")

        // Adjacent encoded-words fold intervening linear whitespace, while preserving space to plain text
        let adjacent = "Re: =?UTF-8?Q?Hello_?=   \t =?UTF-8?Q?World!?= (test)"
        #expect(RFC2047Decoder.decode(adjacent) == "Re: Hello World! (test)")

        // RFC 2231 language tag inside RFC 2047 charset
        #expect(RFC2047Decoder.decode("=?UTF-8*en?Q?Fast_Mail?=") == "Fast Mail")

        // Multi-byte UTF-8 character (rocket emoji U+1F680: F0 9F 9A 80) split across two adjacent words
        let splitUTF8 = "=?UTF-8?Q?=F0=9F?= =?UTF-8?Q?=9A=80?="
        #expect(RFC2047Decoder.decode(splitUTF8) == "🚀")

        // Malformed encoded-word left untouched
        let malformed = "Subject =?UTF-8?Z?invalid?= and =?UTF-8?Q?unterminated"
        #expect(RFC2047Decoder.decode(malformed) == malformed)
    }

    @Test("RFC 5322 address list parsing covers quoted names, comments, RFC 2047, and groups")
    func rfc5322Addresses() {
        let header = #"""
        "O'Connor, \"Pat\"" <pat@example.com>, =?UTF-8?Q?J=C3=BCrgen_M=C3=BCller?= <jurgen@example.de>, bare@example.org (Bare User), <angle-only@example.net>, Engineering: dev1@example.com, "Dev Two" <dev2@example.com>;
        """#

        let list = AddressParser.parseAddressList(header)
        #expect(list.count == 6)
        #expect(list[0] == EmailAddress(name: #"O'Connor, "Pat""#, address: "pat@example.com"))
        #expect(list[1] == EmailAddress(name: "Jürgen Müller", address: "jurgen@example.de"))
        #expect(list[2] == EmailAddress(name: "Bare User", address: "bare@example.org"))
        #expect(list[3] == EmailAddress(name: nil, address: "angle-only@example.net"))
        #expect(list[4] == EmailAddress(name: nil, address: "dev1@example.com"))
        #expect(list[5] == EmailAddress(name: "Dev Two", address: "dev2@example.com"))
    }

    @Test("RFC 5322 date parsing handles offsets, named zones, 2-digit years, and comments")
    func rfc5322Dates() throws {
        let d1 = try #require(RFC5322DateParser.parse("Mon, 14 Dec 2026 11:19:15 +0000"))
        let d2 = try #require(RFC5322DateParser.parse("14 Dec 2026 06:19:15 -0500 (EST)"))
        let d3 = try #require(RFC5322DateParser.parse("14 Dec 26 06:19:15 EST"))

        #expect(abs(d1.timeIntervalSince(d2)) < 1.0)
        #expect(abs(d1.timeIntervalSince(d3)) < 1.0)

        // 2-digit year 98 => 1998 per RFC 5322 §4.3
        let d1998 = try #require(RFC5322DateParser.parse("Fri, 25 Dec 98 12:00 GMT"))
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 0)!
        #expect(cal.component(.year, from: d1998) == 1998)
        #expect(cal.component(.month, from: d1998) == 12)
        #expect(cal.component(.day, from: d1998) == 25)
    }

    @Test("RFC 2231 extended parameters, continuations, and precedence over plain filename")
    func rfc2231Filenames() {
        // Extended parameter overrides plain ASCII fallback
        let disp1 = HeaderParser.parseContentDisposition(
            #"attachment; filename="fallback.pdf"; filename*=UTF-8'en'Q4%20R%C3%A9sum%C3%A9%20%F0%9F%93%84.pdf"#
        )
        #expect(disp1?.isAttachment == true)
        #expect(disp1?.filename == "Q4 Résumé 📄.pdf")

        // Encoded multi-section continuation
        let disp2 = HeaderParser.parseContentDisposition(
            #"attachment; filename*0*=UTF-8''%E6%97%A5%E6%9C%AC%E8%AA%9E_; filename*1*=%E3%83%AC%E3%83%9D%E3%83%BC%E3%83%88; filename*2=".xlsx""#
        )
        #expect(disp2?.filename == "日本語_レポート.xlsx")

        // Plain unencoded continuation
        let disp3 = HeaderParser.parseContentDisposition(
            #"attachment; filename*0="very_long_"; filename*1="report_2026.docx""#
        )
        #expect(disp3?.filename == "very_long_report_2026.docx")

        // Legacy RFC 2047 inside quoted filename
        let disp4 = HeaderParser.parseContentDisposition(
            #"attachment; filename="=?ISO-8859-1?Q?Facture_N=B01.pdf?=""#
        )
        #expect(disp4?.filename == "Facture N°1.pdf")
    }

    @Test("Base64 and Quoted-Printable decoding handle line breaks, soft breaks, and malformed tokens")
    func transferEncodings() {
        // Base64 with whitespace, CRLF, and missing padding
        let b64Input = Data("SGVs\r\nbG8g\tV29y bGQ".utf8) // "Hello World" without '='
        let b64 = ContentTransferDecoder.decodeBase64(b64Input, maxOutputBytes: 1024)
        #expect(!b64.wasTruncated)
        #expect(String(data: b64.data, encoding: .utf8) == "Hello World")

        // Quoted-Printable with CRLF soft break, LF soft break, trailing space before soft break, hex, and literal '='
        let qpInput = Data("Hello =\r\nWorld=21=   \r\n Soft=\nBreak =C3=A9 and literal =ZZ".utf8)
        let qp = ContentTransferDecoder.decodeQuotedPrintable(qpInput, maxOutputBytes: 1024)
        #expect(!qp.wasTruncated)
        #expect(String(data: qp.data, encoding: .utf8) == "Hello World! SoftBreak é and literal =ZZ")
    }

    @Test("Charset decoding supports UTF-8, ISO-8859-1, Windows-1252, UTF-16, ASCII, and graceful UTF-8 fallback")
    func charsetDecoding() {
        // UTF-8 with BOM
        let utf8BOM = Data([0xEF, 0xBB, 0xBF]) + Data("Hello 🌍".utf8)
        #expect(CharsetDecoder.decode(utf8BOM, charset: "UTF-8") == "Hello 🌍")

        // ISO-8859-1 (0xE9 = é, 0xF1 = ñ)
        #expect(CharsetDecoder.decode(Data([0x43, 0x61, 0x66, 0xE9, 0x20, 0xF1]), charset: "ISO-8859-1") == "Café ñ")

        // Windows-1252 (0x80 = €, 0x93/0x94 = “”, 0x97 = —, 0x99 = ™)
        let win1252 = Data([0x80, 0x39, 0x39, 0x20, 0x93, 0x4F, 0x4B, 0x94, 0x97, 0x99])
        #expect(CharsetDecoder.decode(win1252, charset: "Windows-1252") == "€99 “OK”—™")

        // UTF-16LE with BOM
        let utf16LE = Data([0xFF, 0xFE, 0x48, 0x00, 0x69, 0x00])
        #expect(CharsetDecoder.decode(utf16LE, charset: "UTF-16") == "Hi")

        // UTF-16BE without BOM
        let utf16BE = Data([0x00, 0x4F, 0x00, 0x4B])
        #expect(CharsetDecoder.decode(utf16BE, charset: "UTF-16BE") == "OK")

        // ASCII with UTF-8 fallback
        #expect(CharsetDecoder.decode(Data("ASCII + café".utf8), charset: "US-ASCII") == "ASCII + café")

        // Unknown charset falls back to UTF-8 gracefully without crashing
        #expect(CharsetDecoder.decode(Data("Fallback UTF-8".utf8), charset: "x-made-up-charset-999") == "Fallback UTF-8")

        // Invalid UTF-8 bytes produce replacement characters without crashing
        let invalidUTF8 = Data([0x41, 0xFF, 0xFE, 0x42])
        let decodedInvalid = CharsetDecoder.decode(invalidUTF8, charset: "UTF-8")
        #expect(decodedInvalid.hasPrefix("A"))
        #expect(decodedInvalid.hasSuffix("B"))

        // WHATWG ISO-8859-1 maps 0x80–0x9F to Windows-1252 characters (Euro, smart quotes)
        #expect(CharsetDecoder.decode(Data([0x80, 0x93, 0x41, 0x94]), charset: "ISO-8859-1") == "€“A”")
    }

    @Test("Per-line UTF-8/CP1252 headers, IPv6 address literal, and boundary RFC 2047 skip")
    func raw8BitHeaderAndBoundaryPreservation() throws {
        // Mixed raw UTF-8 header (`X-UTF8: 日本語`) + raw CP1252 header (`Subject: Caf\xE9 \x805`)
        var rawBytes = Data("X-UTF8: 日本語\r\nSubject: Caf".utf8)
        rawBytes.append(contentsOf: [0xE9, 0x20, 0x80, 0x35])
        rawBytes.append(Data("\r\nFrom: user@[IPv6:2001:db8::1]\r\nContent-Type: multipart/mixed; boundary=\"=?UTF-8?Q?b?=\"\r\n\r\n--=?UTF-8?Q?b?=\r\nContent-Type: text/plain\r\n\r\nMatched!\r\n--=?UTF-8?Q?b?=--\r\n".utf8))

        let email = try MIMEParser().parse(rawBytes)
        #expect(email.headers["X-UTF8"] == "日本語")
        #expect(email.subject == "Café €5")
        #expect(email.from == [EmailAddress(name: nil, address: "user@[IPv6:2001:db8::1]")])
        #expect(email.textBody == "Matched!")
    }
}
