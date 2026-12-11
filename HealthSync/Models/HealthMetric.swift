import Foundation

struct HealthMetric: Codable, Identifiable, Equatable {
    let id: String
    let type: String
    let value: Double
    let unit: String
    let startAt: Date
    let endAt: Date
    let sourceName: String
    let sourceBundleID: String?
    let metadata: [String: String]

    enum CodingKeys: String, CodingKey {
        case id
        case type
        case value
        case unit
        case startAt = "start_at"
        case endAt = "end_at"
        case sourceName = "source_name"
        case sourceBundleID = "source_bundle_id"
        case metadata
    }
}

struct SyncDateRange: Codable, Equatable {
    let start: Date
    let end: Date
}

struct HealthRecordDeletion: Codable, Equatable, Hashable {
    enum Kind: String, Codable {
        case metric
        case workout
    }

    let id: String
    let kind: Kind

    static func healthKit(uuid: UUID, type: HealthDataType) -> HealthRecordDeletion {
        HealthRecordDeletion(
            id: "healthkit:\(uuid.uuidString)",
            kind: type == .workouts ? .workout : .metric
        )
    }
}

struct SyncPayload: Codable, Equatable {
    let deviceID: String
    let exportID: UUID
    let generatedAt: Date
    let timezone: String
    let source: String
    let schemaVersion: Int
    let dateRange: SyncDateRange
    let metrics: [HealthMetric]
    let workouts: [HealthWorkout]
    let deletions: [HealthRecordDeletion]

    var isEmpty: Bool {
        metrics.isEmpty && workouts.isEmpty && deletions.isEmpty
    }

    /// The number of records the payload carries: samples, workouts and deletions together.
    private var recordCountTotal: Int {
        metrics.count + workouts.count + deletions.count
    }

    func retainingSelectedTypes(_ types: Set<HealthDataType>) -> SyncPayload {
        let allowed = Set(types.map(\.rawValue))
        let retainedMetrics = metrics.filter { allowed.contains($0.type) }
        let retainedWorkouts = types.contains(.workouts) ? workouts : []
        let metricsUnchanged = retainedMetrics.count == metrics.count
        let workoutsUnchanged = retainedWorkouts.count == workouts.count
        if metricsUnchanged {
            if workoutsUnchanged {
                return self
            }
        }
        // Deletions remove data previously sent to this destination; they carry no sample values.
        let retained = copy(
            metrics: retainedMetrics, workouts: retainedWorkouts, deletions: deletions
        )
        assert(retained.recordCountTotal < recordCountTotal, "Filtering only removes records")
        return retained
    }

    func excludingRecords(metricIDs: Set<String>, workoutIDs: Set<String>) -> SyncPayload {
        let retainedMetrics = metrics.filter { !metricIDs.contains($0.id) }
        let retainedWorkouts = workouts.filter { !workoutIDs.contains($0.id) }
        let retainedDeletions = deletions.filter { deletion in
            switch deletion.kind {
            case .metric:
                return !metricIDs.contains(deletion.id)
            case .workout:
                return !workoutIDs.contains(deletion.id)
            }
        }
        let retainedCount = retainedMetrics.count + retainedWorkouts.count
            + retainedDeletions.count
        assert(retainedCount <= recordCountTotal, "Excluding records never adds any")
        // Each filter only removes records, so equal totals mean nothing was removed.
        if retainedCount == recordCountTotal {
            return self
        }
        return copy(
            metrics: retainedMetrics, workouts: retainedWorkouts, deletions: retainedDeletions
        )
    }

    /// Splits the payload into payloads of at most `maxRecords` records each, where each chunk
    /// holds one kind of record. A limit below one is treated as one.
    func chunked(maxRecords: Int) -> [SyncPayload] {
        let recordLimit = max(1, maxRecords)
        guard recordCountTotal > recordLimit else { return [self] }

        var chunks: [SyncPayload] = []
        for slice in Self.slices(of: metrics, countMax: recordLimit) {
            chunks.append(copy(metrics: slice, workouts: [], deletions: []))
        }
        for slice in Self.slices(of: workouts, countMax: recordLimit) {
            chunks.append(copy(metrics: [], workouts: slice, deletions: []))
        }
        for slice in Self.slices(of: deletions, countMax: recordLimit) {
            chunks.append(copy(metrics: [], workouts: [], deletions: slice))
        }

        assert(chunks.count > 1, "An oversized payload splits into several chunks")
        assert(
            chunks.allSatisfy { $0.recordCountTotal <= recordLimit },
            "Every chunk is within the record limit"
        )
        assert(
            chunks.reduce(0) { $0 + $1.recordCountTotal } == recordCountTotal,
            "Chunking keeps every record exactly once"
        )
        return chunks
    }

    /// Splits `elements` into consecutive slices of at most `countMax` elements, in order.
    private static func slices<Element>(of elements: [Element], countMax: Int) -> [[Element]] {
        precondition(countMax > 0, "A slice holds at least one element")
        var sliced: [[Element]] = []
        var startIndex = elements.startIndex
        // Each pass advances by at least one element, so the loop runs at most `count` times.
        while startIndex < elements.endIndex {
            let endIndex = elements.index(
                startIndex, offsetBy: countMax, limitedBy: elements.endIndex
            ) ?? elements.endIndex
            assert(endIndex > startIndex, "Every slice holds at least one element")
            sliced.append(Array(elements[startIndex..<endIndex]))
            startIndex = endIndex
        }
        assert(sliced.count <= elements.count, "There are never more slices than elements")
        return sliced
    }

    private func copy(
        metrics: [HealthMetric],
        workouts: [HealthWorkout],
        deletions: [HealthRecordDeletion]
    ) -> SyncPayload {
        SyncPayload(
            deviceID: deviceID,
            exportID: UUID(),
            generatedAt: generatedAt,
            timezone: timezone,
            source: source,
            schemaVersion: schemaVersion,
            dateRange: dateRange,
            metrics: metrics,
            workouts: workouts,
            deletions: deletions
        )
    }

    enum CodingKeys: String, CodingKey {
        case deviceID = "device_id"
        case exportID = "export_id"
        case generatedAt = "generated_at"
        case timezone
        case source
        case schemaVersion = "schema_version"
        case dateRange = "date_range"
        case metrics
        case workouts
        case deletions
    }

    init(
        deviceID: String,
        exportID: UUID,
        generatedAt: Date,
        timezone: String,
        source: String,
        schemaVersion: Int,
        dateRange: SyncDateRange,
        metrics: [HealthMetric],
        workouts: [HealthWorkout],
        deletions: [HealthRecordDeletion] = []
    ) {
        self.deviceID = deviceID
        self.exportID = exportID
        self.generatedAt = generatedAt
        self.timezone = timezone
        self.source = source
        self.schemaVersion = schemaVersion
        self.dateRange = dateRange
        self.metrics = metrics
        self.workouts = workouts
        self.deletions = deletions
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        deviceID = try container.decode(String.self, forKey: .deviceID)
        exportID = try container.decode(UUID.self, forKey: .exportID)
        generatedAt = try container.decode(Date.self, forKey: .generatedAt)
        timezone = try container.decode(String.self, forKey: .timezone)
        source = try container.decode(String.self, forKey: .source)
        schemaVersion = try container.decode(Int.self, forKey: .schemaVersion)
        dateRange = try container.decode(SyncDateRange.self, forKey: .dateRange)
        metrics = try container.decode([HealthMetric].self, forKey: .metrics)
        workouts = try container.decode([HealthWorkout].self, forKey: .workouts)
        // Payloads from before deletions existed have no deletions key.
        deletions = try container.decodeIfPresent(
            [HealthRecordDeletion].self, forKey: .deletions
        ) ?? []
    }

    static func empty(deviceID: String, dateRange: SyncDateRange, timezone: String) -> SyncPayload {
        SyncPayload(
            deviceID: deviceID,
            exportID: UUID(),
            generatedAt: Date(),
            timezone: timezone,
            source: "ios-healthkit",
            schemaVersion: 1,
            dateRange: dateRange,
            metrics: [],
            workouts: [],
            deletions: []
        )
    }
}

/// The JSON format of upload payloads, shared by the upload client and the local queue. Dates
/// are ISO 8601 with fractional seconds, and keys are sorted so that equal payloads encode to
/// equal bytes. The other strategies are Foundation's defaults, spelled out so that a change of
/// defaults cannot change the wire format.
enum PayloadJSON {
    static var encoder: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .custom { date, encoder in
            var container = encoder.singleValueContainer()
            try container.encode(PayloadDateFormatter.string(from: date))
        }
        encoder.dataEncodingStrategy = .base64
        encoder.keyEncodingStrategy = .useDefaultKeys
        encoder.nonConformingFloatEncodingStrategy = .throw
        return encoder
    }

    static var decoder: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let container = try decoder.singleValueContainer()
            let value = try container.decode(String.self)
            if let date = PayloadDateFormatter.date(from: value) {
                return date
            }
            throw DecodingError.dataCorruptedError(
                in: container, debugDescription: "Invalid ISO-8601 date: \(value)"
            )
        }
        decoder.dataDecodingStrategy = .base64
        decoder.keyDecodingStrategy = .useDefaultKeys
        decoder.nonConformingFloatDecodingStrategy = .throw
        return decoder
    }
}

private enum PayloadDateFormatter {
    private static let formatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()

    /// Reads dates written without fractional seconds, such as those of older app versions.
    /// Its options are `ISO8601DateFormatter`'s defaults, spelled out.
    private static let wholeSecondsFormatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter
    }()

    static func string(from date: Date) -> String {
        formatter.string(from: date)
    }

    static func date(from string: String) -> Date? {
        if let date = formatter.date(from: string) {
            return date
        }
        return wholeSecondsFormatter.date(from: string)
    }
}
