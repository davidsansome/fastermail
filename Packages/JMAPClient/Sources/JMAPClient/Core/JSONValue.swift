import Foundation

/// A type-safe, `Sendable`, `Codable`, `Equatable` representation of arbitrary JSON values.
public enum JSONValue: Sendable, Hashable {
    case null
    case bool(Bool)
    case int(Int64)
    case double(Double)
    case string(String)
    case array([JSONValue])
    case object([String: JSONValue])

    public var stringValue: String? {
        if case .string(let value) = self { return value }
        return nil
    }

    public var boolValue: Bool? {
        if case .bool(let value) = self { return value }
        return nil
    }

    public var intValue: Int? {
        switch self {
        case .int(let value): return Int(exactly: value)
        case .double(let value): return Int(exactly: value)
        default: return nil
        }
    }

    public var int64Value: Int64? {
        switch self {
        case .int(let value): return value
        case .double(let value): return Int64(exactly: value)
        default: return nil
        }
    }

    public var doubleValue: Double? {
        switch self {
        case .double(let value): return value
        case .int(let value): return Double(value)
        default: return nil
        }
    }

    public var arrayValue: [JSONValue]? {
        if case .array(let value) = self { return value }
        return nil
    }

    public var objectValue: [String: JSONValue]? {
        if case .object(let value) = self { return value }
        return nil
    }

    public var isNull: Bool {
        if case .null = self { return true }
        return false
    }

    public subscript(key: String) -> JSONValue? {
        guard case .object(let dict) = self else { return nil }
        return dict[key]
    }

    public subscript(index: Int) -> JSONValue? {
        guard case .array(let arr) = self, arr.indices.contains(index) else { return nil }
        return arr[index]
    }

    /// Converts any `Encodable` value into a `JSONValue` using the provided `JSONEncoder`.
    public static func from<T: Encodable>(_ value: T, encoder: JSONEncoder = JMAPCoding.makeEncoder()) throws -> JSONValue {
        if let json = value as? JSONValue {
            return json
        }
        let data = try encoder.encode(value)
        return try JMAPCoding.makeDecoder().decode(JSONValue.self, from: data)
    }

    /// Decodes this `JSONValue` into a strongly-typed `Decodable` value.
    public func decode<T: Decodable>(_ type: T.Type = T.self, decoder: JSONDecoder = JMAPCoding.makeDecoder()) throws -> T {
        if T.self == JSONValue.self, let cast = self as? T {
            return cast
        }
        let data = try JMAPCoding.makeEncoder().encode(self)
        return try decoder.decode(T.self, from: data)
    }
}

extension JSONValue: Codable {
    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let bool = try? container.decode(Bool.self) {
            self = .bool(bool)
        } else if let int = try? container.decode(Int64.self) {
            self = .int(int)
        } else if let double = try? container.decode(Double.self) {
            self = .double(double)
        } else if let string = try? container.decode(String.self) {
            self = .string(string)
        } else if let array = try? container.decode([JSONValue].self) {
            self = .array(array)
        } else if let object = try? container.decode([String: JSONValue].self) {
            self = .object(object)
        } else {
            throw DecodingError.dataCorruptedError(
                in: container,
                debugDescription: "Unable to decode JSONValue"
            )
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null:
            try container.encodeNil()
        case .bool(let value):
            try container.encode(value)
        case .int(let value):
            try container.encode(value)
        case .double(let value):
            try container.encode(value)
        case .string(let value):
            try container.encode(value)
        case .array(let value):
            try container.encode(value)
        case .object(let value):
            try container.encode(value)
        }
    }
}

extension JSONValue: ExpressibleByNilLiteral {
    public init(nilLiteral: ()) { self = .null }
}

extension JSONValue: ExpressibleByBooleanLiteral {
    public init(booleanLiteral value: Bool) { self = .bool(value) }
}

extension JSONValue: ExpressibleByIntegerLiteral {
    public init(integerLiteral value: Int64) { self = .int(value) }
}

extension JSONValue: ExpressibleByFloatLiteral {
    public init(floatLiteral value: Double) { self = .double(value) }
}

extension JSONValue: ExpressibleByStringLiteral {
    public init(stringLiteral value: String) { self = .string(value) }
}

extension JSONValue: ExpressibleByArrayLiteral {
    public init(arrayLiteral elements: JSONValue...) { self = .array(elements) }
}

extension JSONValue: ExpressibleByDictionaryLiteral {
    public init(dictionaryLiteral elements: (String, JSONValue)...) {
        self = .object(Dictionary(uniqueKeysWithValues: elements))
    }
}

/// Shared JSON encoder/decoder factory with RFC 3339 / ISO 8601 date support.
public enum JMAPCoding: Sendable {
    public static func makeEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .custom { date, encoder in
            var container = encoder.singleValueContainer()
            try container.encode(formatUTCDate(date))
        }
        return encoder
    }

    public static func makeDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let container = try decoder.singleValueContainer()
            let string = try container.decode(String.self)
            guard let date = parseRFC3339Date(string) else {
                throw DecodingError.dataCorruptedError(
                    in: container,
                    debugDescription: "Invalid RFC 3339 date string: \(string)"
                )
            }
            return date
        }
        return decoder
    }

    /// Formats a `Date` as an RFC 3339 UTC timestamp (`2026-05-01T12:34:56Z`).
    public static func formatUTCDate(_ date: Date) -> String {
        date.formatted(.iso8601.year().month().day().time(includingFractionalSeconds: false).timeZone(separator: .omitted))
    }

    /// Formats a `Date` as an RFC 3339 timestamp with explicit timezone offset (`2026-12-17T17:33:40+11:00`),
    /// suitable for RFC 8621 §4.1.1 `Date` properties such as `Email.sentAt` (`Date:` header).
    public static func formatLocalDate(_ date: Date, timeZone: TimeZone = .current) -> String {
        let style = Date.ISO8601FormatStyle(timeZone: timeZone)
            .year()
            .month()
            .day()
            .time(includingFractionalSeconds: false)
            .timeZone(separator: .colon)
        return date.formatted(style)
    }

    /// Parses RFC 3339 / ISO 8601 timestamps with `Z` or numeric offsets (`+02:00`, `-0500`), with or without fractional seconds.
    public static func parseRFC3339Date(_ string: String) -> Date? {
        if let date = try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(string) {
            return date
        }
        if let date = try? Date.ISO8601FormatStyle(includingFractionalSeconds: false).parse(string) {
            return date
        }
        // Fallback for non-colon timezone offsets (e.g. -0500)
        let formatters: [Date.ISO8601FormatStyle] = [
            Date.ISO8601FormatStyle(includingFractionalSeconds: true).timeZone(separator: .omitted),
            Date.ISO8601FormatStyle(includingFractionalSeconds: false).timeZone(separator: .omitted),
        ]
        for style in formatters {
            if let date = try? style.parse(string) {
                return date
            }
        }
        return nil
    }
}

/// RFC 6901 JSON Pointer helpers for JMAP `PatchObject` paths (RFC 8620 §5.3).
public enum JSONPointer: Sendable {
    /// Escapes a single JSON Pointer reference token (`~` -> `~0`, `/` -> `~1`).
    public static func escape(_ token: String) -> String {
        token
            .replacingOccurrences(of: "~", with: "~0")
            .replacingOccurrences(of: "/", with: "~1")
    }

    /// Builds a JMAP `PatchObject` path (no leading `/`, tokens separated by `/`).
    public static func patchPath(_ tokens: String...) -> String {
        tokens.map(escape).joined(separator: "/")
    }

    /// Builds a JMAP `PatchObject` path from an array of tokens.
    public static func patchPath(_ tokens: [String]) -> String {
        tokens.map(escape).joined(separator: "/")
    }

    /// Builds an RFC 6901 JSON Pointer (leading `/`, used in `ResultReference.path`).
    public static func pointer(_ tokens: String...) -> String {
        "/" + tokens.map(escape).joined(separator: "/")
    }
}

/// A JMAP `PatchObject` mapping RFC 8620 §5.3 slash-delimited JSON Pointer paths to new values (or `.null` to delete).
public struct PatchObject: Sendable, Hashable, Codable, ExpressibleByDictionaryLiteral {
    public var patches: [String: JSONValue]

    public init(_ patches: [String: JSONValue] = [:]) {
        self.patches = patches
    }

    public init(dictionaryLiteral elements: (String, JSONValue)...) {
        self.patches = Dictionary(uniqueKeysWithValues: elements)
    }

    public var isEmpty: Bool {
        patches.isEmpty
    }

    /// Sets a top-level property or raw patch path.
    public mutating func set(_ path: String, to value: JSONValue) {
        patches[path] = value
    }

    /// Sets a nested path with automatic RFC 6901 escaping of each token.
    public mutating func set(path tokens: String..., to value: JSONValue) {
        patches[JSONPointer.patchPath(tokens)] = value
    }

    /// Deletes a property or nested key by assigning `null`.
    public mutating func remove(path tokens: String...) {
        patches[JSONPointer.patchPath(tokens)] = .null
    }

    public subscript(path: String) -> JSONValue? {
        get { patches[path] }
        set { patches[path] = newValue }
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        self.patches = try container.decode([String: JSONValue].self)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(patches)
    }
}
