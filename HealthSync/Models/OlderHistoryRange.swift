import Foundation

/// The dates a person picks for older history.
enum OlderHistoryChoice: String, CaseIterable, Identifiable {
    case last30Days
    case thisYear
    case ownDates

    var id: String { rawValue }

    var title: String {
        switch self {
        case .last30Days: "Last 30 days"
        case .thisYear: "This year"
        case .ownDates: "Choose dates"
        }
    }
}

enum OlderHistoryRange {
    private static let recentDays = 30

    /// The range to read, or `nil` when the dates run backwards. A range starts at a local
    /// midnight, so that a daily summary always covers its whole day, and never ends after now.
    static func range(
        choice: OlderHistoryChoice, firstDay: Date, lastDay: Date, now: Date,
        calendar: Calendar = .current
    ) -> SyncDateRange? {
        switch choice {
        case .last30Days:
            let start = calendar.date(byAdding: .day, value: -recentDays, to: now) ?? now
            return range(from: start, to: now, now: now, calendar: calendar)
        case .thisYear:
            let year = calendar.dateInterval(of: .year, for: now)
            return range(from: year?.start ?? now, to: now, now: now, calendar: calendar)
        case .ownDates:
            return range(from: firstDay, to: lastDay, now: now, calendar: calendar)
        }
    }

    private static func range(
        from firstDay: Date, to lastDay: Date, now: Date, calendar: Calendar
    ) -> SyncDateRange? {
        let start = calendar.startOfDay(for: firstDay)
        let lastMidnight = calendar.startOfDay(for: lastDay)
        guard let nextMidnight = calendar.date(byAdding: .day, value: 1, to: lastMidnight) else {
            return nil
        }
        let end = min(nextMidnight, now)
        guard end > start else { return nil }
        return SyncDateRange(start: start, end: end)
    }

    /// For example "Jan 1, 2026 to Dec 24, 2026". An end at midnight belongs to the day before.
    static func title(start: Date, end: Date) -> String {
        assert(start < end, "A range has at least one moment in it.")
        let lastMoment = end.addingTimeInterval(-1)
        let first = PlanDates.longDay(start)
        let last = PlanDates.longDay(lastMoment)
        return first == last ? first : "\(first) to \(last)"
    }
}
