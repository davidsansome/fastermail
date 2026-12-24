import Foundation
import Observation
import UIKit

/// How dates are written, and the day they are relative to. Two are equal if they write every date alike.
struct DateDisplay: Equatable, Sendable {
    enum Style: Sendable {
        /// "6:36 PM", "Yesterday", "Dec 24", "Dec 24, 2025"
        case threadList
        /// "6:36 PM", "Dec 24", "Dec 24, 2025"
        case conversation
        /// "6:36 PM", "Dec 24", "12/24/25"
        case search
    }

    let calendar: Calendar
    let locale: Locale
    let today: Range<Date>
    private let yesterday: Range<Date>
    private let year: Range<Date>

    private let time: DateFormatter
    private let monthDay: DateFormatter
    private let monthDayYear: DateFormatter
    private let numeric: DateFormatter
    private let mediumWithTime: DateFormatter
    private let weekday: DateFormatter

    init(now: Date = Date(), calendar: Calendar = .current, timeZone: TimeZone = .current, locale: Locale = .current) {
        // Set outright, as a calendar without a zone or locale of its own follows the device's.
        var calendar = calendar
        calendar.timeZone = timeZone
        calendar.locale = locale
        self.calendar = calendar
        self.locale = locale

        func period(_ component: Calendar.Component, of date: Date) -> Range<Date> {
            guard let interval = calendar.dateInterval(of: component, for: date) else { return date..<date }
            return interval.start..<interval.end
        }
        today = period(.day, of: now)
        yesterday = period(.day, of: today.lowerBound.addingTimeInterval(-1))
        year = period(.year, of: now)

        func formatter(_ configure: (DateFormatter) -> Void) -> DateFormatter {
            let formatter = DateFormatter()
            formatter.locale = locale
            formatter.calendar = calendar
            formatter.timeZone = timeZone
            configure(formatter)
            return formatter
        }
        time = formatter {
            $0.dateStyle = .none
            $0.timeStyle = .short
        }
        monthDay = formatter { $0.setLocalizedDateFormatFromTemplate("MMM d") }
        monthDayYear = formatter { $0.setLocalizedDateFormatFromTemplate("MMM d, yyyy") }
        numeric = formatter {
            $0.dateStyle = .short
            $0.timeStyle = .none
        }
        mediumWithTime = formatter {
            $0.dateStyle = .medium
            $0.timeStyle = .short
        }
        weekday = formatter { $0.dateFormat = "EEE, MMM d 'at' " }
    }

    static func == (lhs: DateDisplay, rhs: DateDisplay) -> Bool {
        lhs.today == rhs.today && lhs.calendar == rhs.calendar && lhs.locale == rhs.locale
    }

    /// As short as `date` allows, seen from today.
    func compact(_ date: Date, _ style: Style) -> String {
        if today.contains(date) {
            return time.string(from: date)
        }
        if style == .threadList, yesterday.contains(date) {
            return "Yesterday"
        }
        if year.contains(date) {
            return monthDay.string(from: date)
        }
        return (style == .search ? numeric : monthDayYear).string(from: date)
    }

    /// A message's date in full.
    func full(_ date: Date) -> String {
        date.formatted(Date.FormatStyle(
            date: .abbreviated, time: .shortened, locale: locale, calendar: calendar, timeZone: calendar.timeZone
        ))
    }

    /// When a message is to be sent.
    func scheduled(_ date: Date) -> String {
        mediumWithTime.string(from: date)
    }

    /// A suggested time to send at: "Fri, Dec 26 at 8:00 AM"
    func suggested(_ date: Date) -> String {
        weekday.string(from: date) + time.string(from: date)
    }
}

/// The one place that knows which day it is, and in which time zone and format dates are shown. Views read
/// `display` as they draw, and are drawn again when it changes, which it does only if dates now read otherwise.
@MainActor
@Observable
final class CurrentDates {
    private(set) var display: DateDisplay

    @ObservationIgnored private let read: () -> DateDisplay
    @ObservationIgnored private let notificationCenter: NotificationCenter
    @ObservationIgnored nonisolated(unsafe) private var observers: [any NSObjectProtocol] = []

    init(
        notificationCenter: NotificationCenter = .default,
        read: @escaping () -> DateDisplay = {
            // Back from suspension, the zone may still be the one from before.
            NSTimeZone.resetSystemTimeZone()
            return DateDisplay()
        }
    ) {
        self.read = read
        self.notificationCenter = notificationCenter
        display = read()
        let names: [Notification.Name] = [
            .NSCalendarDayChanged,
            // The clock being set, too.
            UIApplication.significantTimeChangeNotification,
            .NSSystemTimeZoneDidChange,
            NSLocale.currentLocaleDidChangeNotification,
            // An app that was suspended gets the others late, with no promise of when.
            UIApplication.willEnterForegroundNotification,
        ]
        observers = names.map { name in
            // Some are posted on other threads.
            notificationCenter.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.refresh() }
            }
        }
    }

    deinit {
        observers.forEach(notificationCenter.removeObserver)
    }

    private func refresh() {
        let now = read()
        if now != display {
            display = now
        }
    }
}
