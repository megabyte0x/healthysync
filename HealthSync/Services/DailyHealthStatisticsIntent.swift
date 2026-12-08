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
        case .invalidPeriod: "Choose complete local days, with an exclusive end date after the start."
        case .invalidTimeZone: "Enter a valid time zone identifier."
        case .noMetricsSelected: "Select at least one daily health metric."
        case .unexpectedStatistics: "HealthKit returned statistics outside the requested daily intervals."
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
        query: (Set<HealthDataType>, Date, Date, Calendar, Date) async throws -> [HealthQuantitySampleDTO]
    ) async throws -> Self {
        guard let zone = TimeZone(identifier: timezone) else { throw DailyHealthStatisticsError.invalidTimeZone }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        guard start < end, calendar.startOfDay(for: start) == start, calendar.startOfDay(for: end) == end else {
            throw DailyHealthStatisticsError.invalidPeriod
        }
        let selected = Set(metrics.map(\.healthType))
        guard !selected.isEmpty else { throw DailyHealthStatisticsError.noMetricsSelected }
        let captured = now()
        let dataThrough = min(end, captured)
        let samples: [HealthQuantitySampleDTO] = if start < dataThrough {
            try await query(selected, start, end, calendar, dataThrough)
        } else {
            []
        }
        try Task.checkCancellation()
        var seen = Set<String>()
        for sample in samples {
            guard selected.contains(sample.type), sample.value.isFinite, sample.value >= 0,
                  sample.startAt >= start, sample.startAt < dataThrough, sample.endAt <= end,
                  let day = calendar.dateInterval(of: .day, for: sample.startAt),
                  day.start == sample.startAt, day.end == sample.endAt,
                  sample.metadata["aggregation"] == "daily_sum",
                  seen.insert("\(sample.type.rawValue):\(sample.startAt.timeIntervalSince1970)").inserted else {
                throw DailyHealthStatisticsError.unexpectedStatistics
            }
        }
        return Self(capturedAt: captured, readCompletedAt: now(), dataThrough: dataThrough, timezone: timezone,
                    period: Period(from: start, to: end),
                    metrics: selected.sorted { $0.rawValue < $1.rawValue }.map { type in
            Metric(metric: type.rawValue, samples: samples.filter { $0.type == type }
                .sorted { $0.startAt < $1.startAt }.map {
                    Sample(value: $0.value, unit: $0.unit.backendUnit, startAt: $0.startAt, endAt: $0.endAt)
                })
        })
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
        return String(decoding: try encoder.encode(self), as: UTF8.self)
    }
}

struct ExportDailyHealthStatisticsIntent: AppIntent {
    static var title: LocalizedStringResource = "Get Daily Health Statistics"
    static var description = IntentDescription(
        "Reads fresh HealthKit totals by local day and returns JSON. The end date is exclusive. Today's totals cover only elapsed time. Existing Health permissions are required. Empty results do not prove that no data exists."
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
            try await manager.dailyStatistics(types: types, start: start, end: end, calendar: calendar, dataThrough: dataThrough)
        }
        return .result(value: try result.json())
    }
}
