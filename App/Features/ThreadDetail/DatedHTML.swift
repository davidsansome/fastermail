import Foundation

/// HTML with places for dates, which are written only when the page is shown. So a page rendered on another
/// day or in another time zone needs no rendering again.
///
/// Made by interpolation: `"<span>\(date: receivedAt, .compact)</span>"`. An element holding a date, and
/// nothing else, has the attribute `data-fm-date`, by which `updateDatesJS` finds it.
struct DatedHTML: Equatable, Sendable, ExpressibleByStringInterpolation {
    enum Style: Sendable {
        case compact
        case full
    }

    private struct Slot: Equatable, Sendable {
        /// In UTF-8 bytes.
        let offset: Int
        let date: Date
        let style: Style

        func text(_ dates: DateDisplay) -> String {
            switch style {
            case .compact: dates.compact(date, .conversation)
            case .full: dates.full(date)
            }
        }
    }

    /// The HTML with nothing where the dates go.
    private(set) var undated: String
    private var slots: [Slot] = []

    init(stringLiteral value: String) {
        undated = value
    }

    init(stringInterpolation: StringInterpolation) {
        self = stringInterpolation.html
    }

    struct StringInterpolation: StringInterpolationProtocol {
        fileprivate var html: DatedHTML = ""

        init(literalCapacity: Int, interpolationCount: Int) {
            html.undated.reserveCapacity(literalCapacity)
        }

        mutating func appendLiteral(_ literal: String) {
            html.undated += literal
        }

        mutating func appendInterpolation(_ string: String) {
            html.undated += string
        }

        mutating func appendInterpolation(_ other: DatedHTML) {
            let start = html.undated.utf8.count
            html.undated += other.undated
            html.slots += other.slots.map { Slot(offset: start + $0.offset, date: $0.date, style: $0.style) }
        }

        mutating func appendInterpolation(lines: [DatedHTML]) {
            for line in lines {
                appendInterpolation(line)
                appendLiteral("\n")
            }
        }

        mutating func appendInterpolation(date epochSeconds: Double, _ style: Style) {
            html.slots.append(Slot(
                offset: html.undated.utf8.count, date: Date(timeIntervalSince1970: epochSeconds), style: style
            ))
        }
    }

    /// The page to show. Little more than a copy, however long it is.
    func dated(_ dates: DateDisplay) -> String {
        var result = ""
        result.reserveCapacity(undated.utf8.count + slots.count * 32)
        var copied = undated.startIndex
        for slot in slots {
            let place = undated.utf8.index(undated.startIndex, offsetBy: slot.offset)
            result += undated[copied..<place]
            result += ThreadHTMLDocumentBuilder.escapeHTML(slot.text(dates))
            copied = place
        }
        result += undated[copied...]
        return result
    }

    /// What the page's `data-fm-date` elements are to say, in order.
    func dateTexts(_ dates: DateDisplay) -> [String] {
        slots.map { $0.text(dates) }
    }
}
