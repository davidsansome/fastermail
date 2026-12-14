import Foundation

/// Hardened MIME `Content-Transfer-Encoding` decoder with strict memory-budget enforcement.
public enum ContentTransferDecoder: Sendable {
    public struct DecodeResult: Sendable, Hashable {
        public let data: Data
        public let wasTruncated: Bool

        public init(data: Data, wasTruncated: Bool) {
            self.data = data
            self.wasTruncated = wasTruncated
        }
    }

    /// Decodes a part body according to its `Content-Transfer-Encoding` header value,
    /// never allocating or returning more than `maxOutputBytes`.
    public static func decode(
        _ input: Data,
        encoding: String?,
        maxOutputBytes: Int
    ) -> DecodeResult {
        let budget = max(0, maxOutputBytes)
        let normalized = (encoding ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()

        switch normalized {
        case "base64":
            return decodeBase64(input, maxOutputBytes: budget)
        case "quoted-printable":
            return decodeQuotedPrintable(input, maxOutputBytes: budget)
        case "", "7bit", "8bit", "binary":
            return decodeIdentity(input, maxOutputBytes: budget)
        default:
            // Unknown transfer encodings are passed through safely rather than failing.
            return decodeIdentity(input, maxOutputBytes: budget)
        }
    }

    /// Pass-through decoder for `7bit`, `8bit`, and `binary` with budget clamping.
    /// Materializes a compact `Data` copy for leaf payloads so slices do not pin large parent message buffers.
    public static func decodeIdentity(_ input: Data, maxOutputBytes: Int) -> DecodeResult {
        let budget = max(0, maxOutputBytes)
        if input.count > budget {
            return DecodeResult(data: Data(input.prefix(budget)), wasTruncated: true)
        }
        return DecodeResult(data: Data(input), wasTruncated: false)
    }

    /// Tolerant RFC 2045 Base64 decoder:
    /// - Ignores whitespace/line breaks and stray invalid characters.
    /// - Handles missing padding or truncated trailing quanta safely.
    /// - Enforces `maxOutputBytes` incrementally without over-allocating.
    public static func decodeBase64(_ input: Data, maxOutputBytes: Int) -> DecodeResult {
        let budget = max(0, maxOutputBytes)
        guard !input.isEmpty else {
            return DecodeResult(data: Data(), wasTruncated: false)
        }
        if budget == 0 {
            // Check if there is any non-whitespace base64 payload that would emit bytes.
            let hasPayload = input.contains { base64Table[Int($0)] < 64 }
            return DecodeResult(data: Data(), wasTruncated: hasPayload)
        }

        let estimated = min(budget, (input.count / 4) * 3 + 3)
        var output = Data()
        output.reserveCapacity(estimated)

        var quantum: UInt32 = 0
        var sextetCount = 0
        var truncated = false

        input.withUnsafeBytes { rawBuffer in
            let bytes = rawBuffer.bindMemory(to: UInt8.self)
            for i in 0..<bytes.count {
                let b = bytes[i]
                if b == 0x3D { // '=' padding terminates the current stream
                    break
                }
                let val = base64Table[Int(b)]
                if val == 0xFF {
                    // Ignore whitespace and stray malformed bytes cleanly.
                    continue
                }
                quantum = (quantum << 6) | UInt32(val)
                sextetCount += 1

                if sextetCount == 4 {
                    if output.count + 3 > budget {
                        let remaining = budget - output.count
                        if remaining >= 1 { output.append(UInt8((quantum >> 16) & 0xFF)) }
                        if remaining >= 2 { output.append(UInt8((quantum >> 8) & 0xFF)) }
                        truncated = true
                        sextetCount = 0
                        return
                    }
                    output.append(UInt8((quantum >> 16) & 0xFF))
                    output.append(UInt8((quantum >> 8) & 0xFF))
                    output.append(UInt8(quantum & 0xFF))
                    quantum = 0
                    sextetCount = 0
                }
            }
        }

        if !truncated {
            if sextetCount == 2 {
                if output.count + 1 <= budget {
                    output.append(UInt8((quantum >> 4) & 0xFF))
                } else {
                    truncated = true
                }
            } else if sextetCount == 3 {
                let b0 = UInt8((quantum >> 10) & 0xFF)
                let b1 = UInt8((quantum >> 2) & 0xFF)
                if output.count + 2 <= budget {
                    output.append(b0)
                    output.append(b1)
                } else {
                    if output.count + 1 <= budget {
                        output.append(b0)
                    }
                    truncated = true
                }
            }
        }

        return DecodeResult(data: output, wasTruncated: truncated)
    }

    /// Hardened RFC 2045 §6.7 Quoted-Printable decoder:
    /// - Strips soft line breaks (`=\r\n`, `=\n`, and `=[ \t]+\r?\n`).
    /// - Decodes `=XX` hex escapes (case-insensitive).
    /// - Preserves malformed `=` sequences literally instead of crashing.
    /// - Enforces `maxOutputBytes` incrementally.
    public static func decodeQuotedPrintable(_ input: Data, maxOutputBytes: Int) -> DecodeResult {
        let budget = max(0, maxOutputBytes)
        guard !input.isEmpty else {
            return DecodeResult(data: Data(), wasTruncated: false)
        }

        var output = Data()
        output.reserveCapacity(min(budget, input.count))
        var truncated = false

        input.withUnsafeBytes { rawBuffer in
            let bytes = rawBuffer.bindMemory(to: UInt8.self)
            let count = bytes.count
            var i = 0

            while i < count {
                let b = bytes[i]
                if b == 0x3D { // '='
                    if i + 1 < count {
                        let next = bytes[i + 1]
                        // Soft line break: =\r\n or =\n
                        if next == 0x0A { // \n
                            i += 2
                            continue
                        }
                        if next == 0x0D { // \r
                            if i + 2 < count && bytes[i + 2] == 0x0A {
                                i += 3
                            } else {
                                i += 2
                            }
                            continue
                        }
                        // Transport padding before soft line break: =[ \t]+\r?\n
                        if next == 0x20 || next == 0x09 {
                            var j = i + 1
                            while j < count && (bytes[j] == 0x20 || bytes[j] == 0x09) {
                                j += 1
                            }
                            if j < count && bytes[j] == 0x0D {
                                j += 1
                                if j < count && bytes[j] == 0x0A {
                                    j += 1
                                }
                                i = j
                                continue
                            } else if j < count && bytes[j] == 0x0A {
                                i = j + 1
                                continue
                            }
                        }
                        // Hex escape: =XX
                        if i + 2 < count,
                           let hi = hexNibble(bytes[i + 1]),
                           let lo = hexNibble(bytes[i + 2]) {
                            if output.count >= budget {
                                truncated = true
                                return
                            }
                            output.append((hi << 4) | lo)
                            i += 3
                            continue
                        }
                    }
                    // Malformed '=': emit literally.
                    if output.count >= budget {
                        truncated = true
                        return
                    }
                    output.append(0x3D)
                    i += 1
                } else {
                    if output.count >= budget {
                        truncated = true
                        return
                    }
                    output.append(b)
                    i += 1
                }
            }
        }

        return DecodeResult(data: output, wasTruncated: truncated)
    }

    @inline(__always)
    static func hexNibble(_ byte: UInt8) -> UInt8? {
        switch byte {
        case 0x30...0x39: return byte - 0x30        // '0'...'9'
        case 0x41...0x46: return byte - 0x41 + 10   // 'A'...'F'
        case 0x61...0x66: return byte - 0x61 + 10   // 'a'...'f'
        default: return nil
        }
    }

    /// 256-entry Base64 lookup table (`0...63` for valid alphabet, `0xFF` for ignored/invalid).
    private static let base64Table: [UInt8] = {
        var table = [UInt8](repeating: 0xFF, count: 256)
        for i in 0..<26 {
            table[Int(UInt8(ascii: "A")) + i] = UInt8(i)
            table[Int(UInt8(ascii: "a")) + i] = UInt8(i + 26)
        }
        for i in 0..<10 {
            table[Int(UInt8(ascii: "0")) + i] = UInt8(i + 52)
        }
        table[Int(UInt8(ascii: "+"))] = 62
        table[Int(UInt8(ascii: "/"))] = 63
        return table
    }()
}
