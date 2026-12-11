import AppIntents
import Foundation

enum DailyHealthMetric: String, AppEnum, CaseIterable {
    case steps = "step_count"
    case activeEnergy = "active_energy"
    case restingEnergy = "basal_energy"

    static var typeDisplayRepresentation: TypeDisplayRepresentation = "Daily Health Metric"
    static var caseDisplayRepresentations: [DailyHealthMetric: DisplayRepresentation] = [
        .steps: "Steps", .activeEnergy: "Active Energy", .restingEnergy: "Resting Energy"
    ]

    var healthType: HealthDataType {
        switch self {
        case .steps: .stepCount
        case .activeEnergy: .activeEnergy
        case .restingEnergy: .basalEnergy
        }
    }
}

enum DailyHealthStatisticsError: LocalizedError {
    case invalidPeriod
    case invalidTimeZone
    case noMetricsSelected
    case unexpectedStatistics

    var errorDescription: String? {
        switch self {
        case .invalidPeriod:
            "Choose complete local days, with an exclusive end date after the start."
        case .invalidTimeZone:
            "Enter a valid time zone identifier."
        case .noMetricsSelected:
            "Select at least one daily health metric."
        case .unexpectedStatistics:
            "HealthKit returned statistics outside the requested daily intervals."
        }
    }
}

struct DailyHealthStatisticsExport: Encodable {
    struct Period: Encodable { let from: Date; let to: Date }
    struct Sample: Encodable {
        let value: Double
        let unit: String
        let source = "Apple Health"
        let startAt: Date
        let endAt: Date
    }
    struct Metric: Encodable {
        let metric: String
        let aggregation = "healthkit_cumulative_sum"
        let samples: [Sample]
    }

    let format = "healthysync.daily-statistics.v1"
    let capturedAt: Date
    let readCompletedAt: Date
    let dataThrough: Date
    let timezone: String
    let period: Period
    let metrics: [Metric]

    // This operation reads statistics only: no queue, anchors, configuration,
    // network destination, or Keychain credentials are used or modified.
    static func read(
        metrics: [DailyHealthMetric], start: Date, end: Date, timezone: String,
        now: () -> Date = Date.init,
        query: (
            Set<HealthDataType>, Date, Date, Calendar, Date
        ) async throws -> [HealthQuantitySampleDTO]
    ) async throws -> Self {
        let calendar = try readCalendar(start: start, end: end, timezone: timezone)
        let selected = Set(metrics.map(\.healthType))
        guard !selected.isEmpty else { throw DailyHealthStatisticsError.noMetricsSelected }
        let captured = now()
        // Today's totals stop at the moment of the read, never at a future end of day.
        let dataThrough = min(end, captured)
        assert(dataThrough <= end, "Statistics never read past the period.")
        let samples: [HealthQuantitySampleDTO] = if start < dataThrough {
            try await query(selected, start, end, calendar, dataThrough)
        } else {
            []
        }
        try Task.checkCancellation()
        try readValidate(
            samples: samples, selected: selected, start: start, end: end,
            dataThrough: dataThrough, calendar: calendar
        )
        let export = Self(
            capturedAt: captured, readCompletedAt: now(), dataThrough: dataThrough,
            timezone: timezone, period: Period(from: start, to: end),
            metrics: readMetrics(selected: selected, samples: samples)
        )
        assert(export.metrics.count == selected.count, "One metric for each selected type.")
        return export
    }

    /// The calendar whose local days the period must cover exactly, in the requested zone.
    private static func readCalendar(start: Date, end: Date, timezone: String) throws -> Calendar {
        guard let zone = TimeZone(identifier: timezone) else {
            throw DailyHealthStatisticsError.invalidTimeZone
        }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        guard start < end else { throw DailyHealthStatisticsError.invalidPeriod }
        guard calendar.startOfDay(for: start) == start else {
            throw DailyHealthStatisticsError.invalidPeriod
        }
        guard calendar.startOfDay(for: end) == end else {
            throw DailyHealthStatisticsError.invalidPeriod
        }
        return calendar
    }

    /// HealthKit's statistics are external data, so they are checked rather than asserted.
    /// Each must be one whole local day of a selected metric, read once, or the export would
    /// present a partial or duplicated total as a daily total.
    private static func readValidate(
        samples: [HealthQuantitySampleDTO], selected: Set<HealthDataType>,
        start: Date, end: Date, dataThrough: Date, calendar: Calendar
    ) throws {
        var seen = Set<String>()
        for sample in samples {
            let wholeDay = readIsWholeDay(
                sample: sample, selected: selected, start: start, end: end,
                dataThrough: dataThrough, calendar: calendar
            )
            guard wholeDay else { throw DailyHealthStatisticsError.unexpectedStatistics }
            let key = "\(sample.type.rawValue):\(sample.startAt.timeIntervalSince1970)"
            guard seen.insert(key).inserted else {
                throw DailyHealthStatisticsError.unexpectedStatistics
            }
        }
        assert(seen.count == samples.count, "Every sample was checked once.")
    }

    private static func readIsWholeDay(
        sample: HealthQuantitySampleDTO, selected: Set<HealthDataType>,
        start: Date, end: Date, dataThrough: Date, calendar: Calendar
    ) -> Bool {
        guard selected.contains(sample.type) else { return false }
        guard sample.value.isFinite else { return false }
        guard sample.value >= 0 else { return false }
        guard sample.startAt >= start else { return false }
        guard sample.startAt < dataThrough else { return false }
        guard sample.endAt <= end else { return false }
        guard let day = calendar.dateInterval(of: .day, for: sample.startAt) else { return false }
        guard day.start == sample.startAt else { return false }
        guard day.end == sample.endAt else { return false }
        return sample.metadata["aggregation"] == "daily_sum"
    }

    /// Every selected metric appears, in name order, even when HealthKit had no samples for it,
    /// and each metric's days are in time order.
    private static func readMetrics(
        selected: Set<HealthDataType>, samples: [HealthQuantitySampleDTO]
    ) -> [Metric] {
        let sortedTypes = selected.sorted { $0.rawValue < $1.rawValue }
        let metrics: [Metric] = sortedTypes.map { type in
            let typeSamples = samples.filter { $0.type == type }.sorted { $0.startAt < $1.startAt }
            let exported: [Sample] = typeSamples.map { sample in
                Sample(
                    value: sample.value, unit: sample.unit.backendUnit,
                    startAt: sample.startAt, endAt: sample.endAt
                )
            }
            return Metric(metric: type.rawValue, samples: exported)
        }
        assert(metrics.count == selected.count, "One metric for each selected type.")
        return metrics
    }

    func json() throws -> String {
        let encoder = JSONEncoder()
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        encoder.dateEncodingStrategy = .custom { date, encoder in
            var container = encoder.singleValueContainer()
            try container.encode(formatter.string(from: date))
        }
        encoder.keyEncodingStrategy = .convertToSnakeCase
        // These are the defaults, stated so that a change of defaults cannot change the output.
        encoder.outputFormatting = []
        encoder.nonConformingFloatEncodingStrategy = .throw
        return String(decoding: try encoder.encode(self), as: UTF8.self)
    }
}

struct ExportDailyHealthStatisticsIntent: AppIntent {
    static var title: LocalizedStringResource = "Get Daily Health Statistics"
    // The line continuations keep this one literal, so the localization key does not change.
    static var description = IntentDescription(
        """
        Reads fresh HealthKit totals by local day and returns JSON. The end date is exclusive. \
        Today's totals cover only elapsed time. Existing Health permissions are required. \
        Empty results do not prove that no data exists.
        """
    )
    static var openAppWhenRun = false

    @Parameter(title: "Metrics") var metrics: [DailyHealthMetric]
    @Parameter(title: "Start Date") var start: Date
    @Parameter(title: "End Date (Exclusive)") var end: Date
    @Parameter(title: "Time Zone", default: "") var timezone: String

    func perform() async throws -> some IntentResult & ReturnsValue<String> {
        let manager = HealthKitManager()
        let result = try await DailyHealthStatisticsExport.read(
            metrics: metrics, start: start, end: end,
            timezone: timezone.isEmpty ? TimeZone.current.identifier : timezone
        ) { types, start, end, calendar, dataThrough in
            try await manager.dailyStatistics(
                types: types, start: start, end: end, calendar: calendar, dataThrough: dataThrough
            )
        }
        return .result(value: try result.json())
    }
}
