import Foundation
import Testing
@testable import MIMEParser

@Suite("Adversarial, Hardening & Fuzz Tests")
struct AdversarialAndFuzzTests {
    @Test("Default MIMEParserLimits match hardened specification (depth 10, parts 200, bytes 50MB)")
    func defaultLimits() {
        let limits = MIMEParserLimits.default
        #expect(limits.maxNestingDepth == 10)
        #expect(limits.maxPartCount == 200)
        #expect(limits.maxTotalDecodedBytes == 50 * 1024 * 1024)
    }

    @Test("Empty input throws MIMEParserError.emptyInput")
    func emptyInputThrows() {
        #expect(throws: MIMEParserError.emptyInput) {
            try MIMEParser().parse(Data())
        }
    }

    @Test("Deeply nested multipart (> 10 levels) is safely halted without stack overflow")
    func deepMultipartNestingProtection() throws {
        var message = "Content-Type: text/plain\r\n\r\nDeep leaf"
        for level in stride(from: 20, through: 1, by: -1) {
            let b = "bound-\(level)"
            message = """
            Content-Type: multipart/mixed; boundary="\(b)"\r
            \r
            --\(b)\r
            \(message)\r
            --\(b)--\r
            """
        }

        // Lenient mode truncates safely and reports warning
        let lenientEmail = try MIMEParser().parse(message)
        #expect(lenientEmail.isTruncated)
        #expect(lenientEmail.warnings.contains(.maxNestingDepthExceeded(limit: 10)))

        // Strict mode throws structured MIMEParserError
        let strictParser = MIMEParser(limits: MIMEParserLimits(strictLimits: true))
        #expect(throws: MIMEParserError.maxNestingDepthExceeded(limit: 10)) {
            try strictParser.parse(message)
        }
    }

    @Test("Deeply nested .eml-in-.eml (> 10 levels) is safely halted")
    func deepRecursiveEMLProtection() throws {
        var message = "Subject: Leaf\r\n\r\nLeaf body"
        for level in stride(from: 16, through: 1, by: -1) {
            let b = "eml-b-\(level)"
            message = """
            Subject: Level \(level)\r
            Content-Type: multipart/mixed; boundary="\(b)"\r
            \r
            --\(b)\r
            Content-Type: message/rfc822\r
            \r
            \(message)\r
            --\(b)--\r
            """
        }

        let lenientEmail = try MIMEParser().parse(message)
        #expect(lenientEmail.isTruncated)
        #expect(lenientEmail.warnings.contains(.maxNestingDepthExceeded(limit: 10)))

        let strictParser = MIMEParser(limits: MIMEParserLimits(strictLimits: true))
        #expect(throws: MIMEParserError.maxNestingDepthExceeded(limit: 10)) {
            try strictParser.parse(message)
        }
    }

    @Test("Excessive part count (> 200 parts) is safely capped")
    func excessivePartCountProtection() throws {
        var parts = ""
        for i in 0..<260 {
            parts += "--many\r\nContent-Type: application/octet-stream; name=\"f\(i).bin\"\r\nContent-Disposition: attachment; filename=\"f\(i).bin\"\r\n\r\nX\r\n"
        }
        let raw = "Subject: Many Parts\r\nContent-Type: multipart/mixed; boundary=\"many\"\r\n\r\n\(parts)--many--\r\n"

        let lenientEmail = try MIMEParser().parse(raw)
        #expect(lenientEmail.isTruncated)
        #expect(lenientEmail.warnings.contains(.maxPartCountExceeded(limit: 200)))
        #expect(lenientEmail.attachments.count <= 200)

        let strictParser = MIMEParser(limits: MIMEParserLimits(strictLimits: true))
        #expect(throws: MIMEParserError.maxPartCountExceeded(limit: 200)) {
            try strictParser.parse(raw)
        }
    }

    @Test("Giant parts exceeding maxTotalDecodedBytes are truncated/rejected without OOM")
    func giantDecodedPayloadProtection() throws {
        // 128 KB raw payload base64-encoded (~171 KB text), parsed with 4 KB limit.
        let giantRaw = Data(repeating: 0x41, count: 128 * 1024)
        let giantBase64 = giantRaw.base64EncodedString()
        let raw = """
        Subject: Giant Attachment\r
        Content-Type: application/octet-stream; name="giant.bin"\r
        Content-Disposition: attachment; filename="giant.bin"\r
        Content-Transfer-Encoding: base64\r
        \r
        \(giantBase64)
        """

        let lenientLimits = MIMEParserLimits(maxTotalDecodedBytes: 4096, strictLimits: false)
        let email = try MIMEParser(limits: lenientLimits).parse(raw)
        #expect(email.isTruncated)
        #expect(email.warnings.contains(.maxDecodedBytesExceeded(limit: 4096)))
        #expect((email.attachments.first?.data.count ?? 0) <= 4096)

        let strictLimits = MIMEParserLimits(maxTotalDecodedBytes: 4096, strictLimits: true)
        #expect(throws: MIMEParserError.maxDecodedBytesExceeded(limit: 4096)) {
            try MIMEParser(limits: strictLimits).parse(raw)
        }
    }

    @Test("Malformed boundaries, missing closing delimiters, and prefix-colliding boundaries")
    func malformedAndPrefixCollidingBoundaries() throws {
        // 1. Missing boundary parameter falls back to plain text body with warning
        let missingBoundary = """
        Subject: No Boundary
        Content-Type: multipart/mixed

        --anything
        Hello
        """
        let email1 = try MIMEParser().parse(missingBoundary)
        #expect(!email1.warnings.isEmpty)
        #expect(email1.textBody?.contains("Hello") == true)

        // 1b. Non-matching boundary falls back to plain text body with warning even when strictLimits is true
        let unmatchedBoundary = """
        Subject: Unmatched Boundary
        Content-Type: multipart/mixed; boundary="never-appears"

        Fallback plain body text
        """
        let strictParser = MIMEParser(limits: MIMEParserLimits(strictLimits: true))
        let email1b = try strictParser.parse(unmatchedBoundary)
        #expect(!email1b.warnings.isEmpty)
        #expect(email1b.textBody == "Fallback plain body text")

        // 1c. Opening delimiter with empty/no parts does not emit raw delimiter line as textBody
        let delimiterOnly = "Subject: Empty Multipart\r\nContent-Type: multipart/mixed; boundary=\"x\"\r\n\r\n--x\r\n"
        let email1c = try MIMEParser().parse(delimiterOnly)
        #expect(email1c.textBody == nil)

        // 2. Missing closing `--bound--` delimiter still yields truncated part cleanly
        let missingClose = """
        Subject: Truncated Multipart
        Content-Type: multipart/mixed; boundary="open-bound"

        --open-bound
        Content-Type: text/plain

        Recovered text despite missing closing boundary
        """
        let email2 = try MIMEParser().parse(missingClose)
        #expect(email2.textBody == "Recovered text despite missing closing boundary")

        // 3. Inner boundary starts with outer boundary prefix (`b` vs `b_inner`)
        let prefixCollision = """
        Subject: Prefix Collision
        Content-Type: multipart/mixed; boundary="b"

        --b
        Content-Type: multipart/alternative; boundary="b_inner"

        --b_inner
        Content-Type: text/plain

        Plain inside prefix-colliding inner boundary
        --b_inner
        Content-Type: text/html

        <b>HTML inside prefix-colliding inner boundary</b>
        --b_inner--
        --b--
        """
        let email3 = try MIMEParser().parse(prefixCollision)
        #expect(email3.textBody == "Plain inside prefix-colliding inner boundary")
        #expect(email3.htmlBody == "<b>HTML inside prefix-colliding inner boundary</b>")
    }

    @Test("Truncated base64, invalid UTF-8, and garbage binary bytes never crash")
    func garbageAndTruncatedInputs() throws {
        // Truncated base64 with stray punctuation
        let truncatedB64 = """
        Subject: Broken Base64
        Content-Type: text/plain; charset=utf-8
        Content-Transfer-Encoding: base64

        SGVsbG8h!!!@@@###%%%^
        """
        let email = try MIMEParser().parse(truncatedB64)
        #expect(email.textBody == "Hello!")

        // Pure random / invalid UTF-8 / null bytes
        let garbage = Data([0x00, 0xFF, 0xFE, 0x80, 0xC0, 0xAF, 0x0A, 0x0A, 0x00, 0xED, 0xA0, 0x80, 0xFF])
        let parsedGarbage = try MIMEParser().parse(garbage)
        #expect(parsedGarbage.textBody != nil)
    }

    @Test("200k colons in To: header runs in O(n) without stack overflow on a 512 KB stack thread")
    func addressGroupColonStormDoesNotStackOverflow() throws {
        let colonStorm = String(repeating: ":", count: 200_000) + " <victim@example.com>;"
        let raw = Data("To: \(colonStorm)\r\nSubject: Colon Storm\r\n\r\nBody".utf8)

        let semaphore = DispatchSemaphore(value: 0)
        final class Box: @unchecked Sendable {
            var subject: String?
            var error: Error?
        }
        let box = Box()

        let worker = Thread {
            do {
                let email = try MIMEParser().parse(raw)
                box.subject = email.subject
            } catch {
                box.error = error
            }
            semaphore.signal()
        }
        worker.stackSize = 512 * 1024
        worker.start()

        let waitResult = semaphore.wait(timeout: .now() + .seconds(10))
        #expect(waitResult == .success)
        #expect(box.error == nil)
        #expect(box.subject == "Colon Storm")
    }

    @Test("Raw input exceeding maxInputBytes and excessive header count report distinct errors")
    func inputSizeAndHeaderCountLimits() throws {
        let bigData = Data(repeating: 0x41, count: 2048)
        let smallInputParser = MIMEParser(limits: MIMEParserLimits(maxInputBytes: 1024))
        #expect(throws: MIMEParserError.inputTooLarge(limit: 1024)) {
            try smallInputParser.parse(bigData)
        }

        var manyHeaders = ""
        for i in 0..<50 {
            manyHeaders += "X-Test-\(i): val\r\n"
        }
        manyHeaders += "\r\nBody"
        let strictHeaderParser = MIMEParser(limits: MIMEParserLimits(maxHeaderCount: 10, strictLimits: true))
        #expect(throws: MIMEParserError.tooManyHeaders(limit: 10)) {
            try strictHeaderParser.parse(manyHeaders)
        }
    }

    @Test("Deterministic fuzzing across 400 mutated inputs produces zero crashes")
    func deterministicFuzzing() throws {
        var rng = SplitMix64(seed: 0xFA57_EA11_2026)
        let parser = MIMEParser(limits: MIMEParserLimits(
            maxNestingDepth: 8,
            maxPartCount: 50,
            maxTotalDecodedBytes: 64 * 1024,
            maxHeaderBytes: 8 * 1024,
            maxHeaderCount: 100,
            strictLimits: false
        ))

        let templates: [String] = [
            "Content-Type: multipart/mixed; boundary=\"x\"\r\n\r\n--x\r\n",
            "Subject: =?UTF-8?Q?=FF=FE?=\r\nFrom: \"a\" <b@c>, ((\r\n\r\nbody",
            "Content-Transfer-Encoding: base64\r\n\r\n====AAAA===",
            "Content-Transfer-Encoding: quoted-printable\r\n\r\n===0\r\n=\n=",
            "Content-Type: message/rfc822\r\nContent-Disposition: attachment; filename*=UTF-8''%GG%20\r\n\r\n",
        ]

        for i in 0..<400 {
            var blob: Data
            if i < 200 {
                // Pure random bytes (length 1...512)
                let len = Int(rng.next() % 512) + 1
                var bytes = [UInt8](repeating: 0, count: len)
                for j in 0..<len {
                    bytes[j] = UInt8(rng.next() & 0xFF)
                }
                blob = Data(bytes)
            } else {
                // Mutated MIME template
                let base = templates[i % templates.count]
                var bytes = Array(base.utf8)
                let mutations = Int(rng.next() % 16) + 1
                for _ in 0..<mutations where !bytes.isEmpty {
                    let pos = Int(rng.next() % UInt64(bytes.count))
                    bytes[pos] = UInt8(rng.next() & 0xFF)
                }
                blob = Data(bytes)
            }

            _ = try parser.parse(blob)
        }
    }
}

/// Deterministic PRNG for reproducible fuzz testing.
private struct SplitMix64 {
    private var state: UInt64

    init(seed: UInt64) {
        self.state = seed
    }

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}
