import Foundation

/// Hardened byte-level RFC 2046 multipart boundary scanner.
///
/// Operates directly on raw `Data` bytes so binary parts (images, PDFs, UTF-16, raw 8bit/binary)
/// are never corrupted by premature String conversion.
public enum MultipartSplitter: Sendable {
    public struct SplitResult: Sendable {
        public let parts: [Data]
        public let foundAnyDelimiter: Bool
        public let foundClosingDelimiter: Bool
        public let hitPartLimit: Bool
    }

    /// Splits `body` on `--<boundary>` delimiters per RFC 2046 §5.1.1.
    ///
    /// - Parameters:
    ///   - body: Raw multipart body bytes.
    ///   - boundary: Boundary string from `Content-Type` (without leading `--`).
    ///   - maxParts: Maximum number of parts to extract before stopping cleanly.
    public static func split(
        _ body: Data,
        boundary: String,
        maxParts: Int = 200
    ) -> SplitResult {
        let trimmedBoundary = boundary.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedBoundary.isEmpty, !body.isEmpty, maxParts > 0 else {
            return SplitResult(parts: [], foundAnyDelimiter: false, foundClosingDelimiter: false, hitPartLimit: false)
        }

        let dashBoundary = Array(("--" + trimmedBoundary).utf8)
        let dashBoundaryCount = dashBoundary.count

        var partRanges: [Range<Int>] = []
        var foundAny = false
        var foundClosing = false
        var hitLimit = false

        body.withUnsafeBytes { rawBuffer in
            let bytes = rawBuffer.bindMemory(to: UInt8.self)
            let count = bytes.count

            var currentPartStart: Int?
            var pos = 0

            while pos < count {
                // Locate the end of the current line and its newline length (\r\n or \n).
                var lineEnd = pos
                while lineEnd < count && bytes[lineEnd] != 0x0A && bytes[lineEnd] != 0x0D {
                    lineEnd += 1
                }

                let nextPos: Int
                if lineEnd < count {
                    if bytes[lineEnd] == 0x0D && lineEnd + 1 < count && bytes[lineEnd + 1] == 0x0A {
                        nextPos = lineEnd + 2
                    } else {
                        nextPos = lineEnd + 1
                    }
                } else {
                    nextPos = count
                }

                // Check if this line is `--<boundary>[--][linear-whitespace]`.
                if let match = matchBoundaryLine(
                    bytes: bytes,
                    lineStart: pos,
                    lineEnd: lineEnd,
                    dashBoundary: dashBoundary,
                    dashBoundaryCount: dashBoundaryCount
                ) {
                    foundAny = true
                    if let partStart = currentPartStart {
                        // RFC 2046 §5.1.1: the single CRLF/LF immediately preceding the boundary
                        // belongs to the delimiter, not to the preceding part body.
                        let partEnd = stripPrecedingLineEnding(bytes: bytes, before: pos, minIndex: partStart)
                        if partRanges.count >= maxParts {
                            hitLimit = true
                            return
                        }
                        partRanges.append(partStart..<partEnd)
                    }

                    if match.isClosing {
                        foundClosing = true
                        currentPartStart = nil
                        return
                    }

                    // Next part starts right after this boundary line's newline.
                    currentPartStart = nextPos
                }

                pos = nextPos
            }

            // Handle truncated multipart missing the closing `--boundary--` delimiter.
            if let partStart = currentPartStart, partStart <= count {
                if partRanges.count >= maxParts {
                    hitLimit = true
                } else if partStart < count {
                    partRanges.append(partStart..<count)
                }
            }
        }

        let baseIndex = body.startIndex
        // Return zero-copy Data slices over `body` to avoid O(depth * size) memory amplification.
        let parts = partRanges.map { range in
            body[(baseIndex + range.lowerBound)..<(baseIndex + range.upperBound)]
        }

        return SplitResult(
            parts: parts,
            foundAnyDelimiter: foundAny,
            foundClosingDelimiter: foundClosing,
            hitPartLimit: hitLimit
        )
    }

    private struct BoundaryMatch {
        let isClosing: Bool
    }

    /// Matches a line equal to `--<boundary>` or `--<boundary>--` followed only by optional WSP (` ` or `\t`).
    private static func matchBoundaryLine(
        bytes: UnsafeBufferPointer<UInt8>,
        lineStart: Int,
        lineEnd: Int,
        dashBoundary: [UInt8],
        dashBoundaryCount: Int
    ) -> BoundaryMatch? {
        let lineLength = lineEnd - lineStart
        guard lineLength >= dashBoundaryCount else { return nil }

        // Compare `--<boundary>` byte-for-byte.
        for i in 0..<dashBoundaryCount {
            if bytes[lineStart + i] != dashBoundary[i] {
                return nil
            }
        }

        var cursor = lineStart + dashBoundaryCount
        var isClosing = false

        if cursor + 1 < lineEnd && bytes[cursor] == 0x2D && bytes[cursor + 1] == 0x2D {
            isClosing = true
            cursor += 2
        }

        // Only trailing horizontal whitespace (SP / HTAB) is permitted on a boundary line.
        while cursor < lineEnd {
            let b = bytes[cursor]
            if b != 0x20 && b != 0x09 {
                return nil
            }
            cursor += 1
        }

        return BoundaryMatch(isClosing: isClosing)
    }

    private static func stripPrecedingLineEnding(
        bytes: UnsafeBufferPointer<UInt8>,
        before boundaryStart: Int,
        minIndex: Int
    ) -> Int {
        guard boundaryStart > minIndex else { return minIndex }
        if bytes[boundaryStart - 1] == 0x0A {
            if boundaryStart - 2 >= minIndex && bytes[boundaryStart - 2] == 0x0D {
                return boundaryStart - 2
            }
            return boundaryStart - 1
        } else if bytes[boundaryStart - 1] == 0x0D {
            return boundaryStart - 1
        }
        return boundaryStart
    }
}
