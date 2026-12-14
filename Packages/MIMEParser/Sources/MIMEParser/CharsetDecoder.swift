import Foundation

/// Decodes raw byte payloads into Swift `String` values for common email charsets
/// with a guaranteed lossless-safe UTF-8 fallback.
public enum CharsetDecoder: Sendable {
    /// Decodes `data` using the given IANA charset name (e.g., `"UTF-8"`, `"ISO-8859-1"`,
    /// `"Windows-1252"`, `"UTF-16"`, `"US-ASCII"`). Falls back gracefully to UTF-8 if
    /// the charset is unknown or decoding fails.
    public static func decode(_ data: Data, charset: String?) -> String {
        guard !data.isEmpty else { return "" }

        let normalized = normalizeCharsetName(charset)

        switch normalized {
        case "", "utf-8", "utf8", "utf_8":
            return decodeUTF8(data)

        case "us-ascii", "ascii", "ansi_x3.4-1968", "iso646-us", "cp367", "ibm367":
            // Real-world mailers frequently emit UTF-8 or Windows-1252 bytes under us-ascii.
            // Prefer strict UTF-8, falling back to Windows-1252 for legacy 8-bit bytes.
            if let strictUTF8 = String(data: data, encoding: .utf8) {
                return strictUTF8
            }
            return decodeWindows1252(data)

        case "iso-8859-1", "iso_8859-1", "iso8859-1", "iso88591", "latin1", "latin-1", "l1", "cp819", "ibm819",
             "windows-1252", "cp1252", "x-cp1252", "win1252", "windows1252", "ms-ansi", "ansi":
            // Per the WHATWG Encoding Standard, ISO-8859-1 is decoded as Windows-1252 so legacy mailers
            // emitting smart quotes / Euro signs (0x80–0x9F) under ISO-8859-1 render cleanly.
            return decodeWindows1252(data)

        case "utf-16", "utf16", "ucs-2", "ucs2":
            return decodeUTF16Auto(data)

        case "utf-16be", "utf16be", "utf-16-be":
            return decodeUTF16(data, bigEndian: true)

        case "utf-16le", "utf16le", "utf-16-le":
            return decodeUTF16(data, bigEndian: false)

        case "utf-32", "utf32":
            if let str = String(data: data, encoding: .utf32) {
                return str
            }
            return decodeUTF8(data)

        case "utf-32be", "utf32be":
            if let str = String(data: data, encoding: .utf32BigEndian) {
                return str
            }
            return decodeUTF8(data)

        case "utf-32le", "utf32le":
            if let str = String(data: data, encoding: .utf32LittleEndian) {
                return str
            }
            return decodeUTF8(data)

        default:
            #if canImport(CoreFoundation)
            if let decoded = decodeViaCoreFoundation(data, charset: normalized) {
                return decoded
            }
            #endif
            return decodeUTF8(data)
        }
    }

    /// Normalizes a charset identifier (lowercasing, stripping quotes and optional RFC 2231 `*lang` suffix).
    static func normalizeCharsetName(_ charset: String?) -> String {
        guard var raw = charset else { return "" }
        raw = raw.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "\"'")))
        if let starIndex = raw.firstIndex(of: "*") {
            raw = String(raw[..<starIndex])
        }
        return raw.lowercased()
    }

    private static func decodeUTF8(_ data: Data) -> String {
        // Strip UTF-8 BOM if present at byte 0.
        if data.count >= 3 {
            let i0 = data.startIndex
            let i1 = data.index(after: i0)
            let i2 = data.index(after: i1)
            if data[i0] == 0xEF && data[i1] == 0xBB && data[i2] == 0xBF {
                return String(decoding: data[data.index(after: i2)...], as: UTF8.self)
            }
        }
        return String(decoding: data, as: UTF8.self)
    }

    /// Windows-1252 mapping for bytes `0x80...0x9F`.
    private static let cp1252UpperTable: [UInt32] = [
        0x20AC, 0x0081, 0x201A, 0x0192, 0x201E, 0x2026, 0x2020, 0x2021, // 0x80..0x87
        0x02C6, 0x2030, 0x0160, 0x2039, 0x0152, 0x008D, 0x017D, 0x008F, // 0x88..0x8F
        0x0090, 0x2018, 0x2019, 0x201C, 0x201D, 0x2022, 0x2013, 0x2014, // 0x90..0x97
        0x02DC, 0x2122, 0x0161, 0x203A, 0x0153, 0x009D, 0x017E, 0x0178, // 0x98..0x9F
    ]

    private static func decodeWindows1252(_ data: Data) -> String {
        var scalars = String.UnicodeScalarView()
        scalars.reserveCapacity(data.count)
        for byte in data {
            if byte >= 0x80 && byte <= 0x9F {
                let cp = cp1252UpperTable[Int(byte - 0x80)]
                if let scalar = UnicodeScalar(cp) {
                    scalars.append(scalar)
                } else {
                    scalars.append(UnicodeScalar(0xFFFD)!)
                }
            } else {
                scalars.append(UnicodeScalar(byte))
            }
        }
        return String(scalars)
    }

    private static func decodeUTF16Auto(_ data: Data) -> String {
        if data.count >= 2 {
            let b0 = data[data.startIndex]
            let b1 = data[data.index(after: data.startIndex)]
            if b0 == 0xFE && b1 == 0xFF {
                return decodeUTF16(data.dropFirst(2), bigEndian: true)
            } else if b0 == 0xFF && b1 == 0xFE {
                return decodeUTF16(data.dropFirst(2), bigEndian: false)
            }
        }
        // RFC 2781: default to big-endian if no BOM is present.
        return decodeUTF16(data, bigEndian: true)
    }

    private static func decodeUTF16(_ data: Data, bigEndian: Bool) -> String {
        let pairCount = data.count / 2
        var units = [UInt16]()
        units.reserveCapacity(pairCount)

        data.withUnsafeBytes { rawBuffer in
            let bytes = rawBuffer.bindMemory(to: UInt8.self)
            var idx = 0
            while idx + 1 < bytes.count {
                let unit: UInt16 = bigEndian
                    ? (UInt16(bytes[idx]) << 8) | UInt16(bytes[idx + 1])
                    : UInt16(bytes[idx]) | (UInt16(bytes[idx + 1]) << 8)
                units.append(unit)
                idx += 2
            }
        }

        // Strip leading BOM if present.
        if units.first == 0xFEFF {
            units.removeFirst()
        }
        return String(decoding: units, as: UTF16.self)
    }

    #if canImport(CoreFoundation)
    private static func decodeViaCoreFoundation(_ data: Data, charset: String) -> String? {
        let cfEncoding = CFStringConvertIANACharSetNameToEncoding(charset as CFString)
        guard cfEncoding != kCFStringEncodingInvalidId else { return nil }
        let nsEncoding = CFStringConvertEncodingToNSStringEncoding(cfEncoding)
        return String(data: data, encoding: String.Encoding(rawValue: nsEncoding))
    }
    #endif
}
