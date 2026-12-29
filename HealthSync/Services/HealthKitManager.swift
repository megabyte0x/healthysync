import Foundation
import HealthKit
import CoreLocation
import UIKit

private func healthKitObserverAppStateAtEntry() -> SyncDiagnosticAppState {
    func capture() -> SyncDiagnosticAppState {
        MainActor.assumeIsolated {
            switch UIApplication.shared.applicationState {
            case .active: .foreground
            case .background: .background
            case .inactive: .inactive
            @unknown default: .inactive
            }
        }
    }

    return Thread.isMainThread ? capture() : DispatchQueue.main.sync(execute: capture)
}

struct HealthKitFetchResult: Equatable {
    var quantitySamples: [HealthQuantitySampleDTO]
    var categorySamples: [HealthCategorySampleDTO]
    var sleepSamples: [HealthSleepSampleDTO]
    var workoutSamples: [HealthWorkoutSampleDTO]
    var workoutRoutes: [HealthWorkoutRoute] = []
    var workoutRouteWarnings: [String] = []

    static let empty = HealthKitFetchResult(
        quantitySamples: [], categorySamples: [], sleepSamples: [], workoutSamples: [],
        workoutRoutes: [], workoutRouteWarnings: []
    )

    // Warnings alone do not make a result non-empty: callers decide whether to report them.
    var isEmpty: Bool {
        quantitySamples.isEmpty && categorySamples.isEmpty && sleepSamples.isEmpty
            && workoutSamples.isEmpty && workoutRoutes.isEmpty
    }
}

struct HealthKitIncrementalResult: Equatable {
    let fetchResult: HealthKitFetchResult
    let anchors: [HealthDataType: String]
    let deletions: [HealthRecordDeletion]
    var routeAnchor: String? = nil
    var deletedRouteIDs: [String] = []
}

struct HealthKitHistoryPage {
    let fetchResult: HealthKitFetchResult
    let deletions: [HealthRecordDeletion]
    let anchors: [HealthDataType: String]
    let completedTypes: Set<HealthDataType>
}

enum BackfillQuantityAggregationStrategy: String {
    case dailySum = "daily_sum"
    case dailyAverage = "daily_average"

    var statisticsOptions: HKStatisticsOptions {
        switch self {
        case .dailySum:
            .cumulativeSum
        case .dailyAverage:
            .discreteAverage
        }
    }

    func value(from statistics: HKStatistics, unit: HKUnit) -> Double? {
        switch self {
        case .dailySum:
            statistics.sumQuantity()?.doubleValue(for: unit)
        case .dailyAverage:
            statistics.averageQuantity()?.doubleValue(for: unit)
        }
    }
}

enum HealthKitManagerError: LocalizedError {
    case healthDataUnavailable
    case authorizationNotDetermined
    case unsupportedType(HealthDataType)
    case statisticsUnavailable(HealthDataType)
    case missingAnchor
    case noDataTypesSelected
    case workoutRoutePointLimitExceeded
    case pageLimitExceeded(HealthDataType)

    var errorDescription: String? {
        switch self {
        case .healthDataUnavailable:
            "Health data is not available on this device."
        case .authorizationNotDetermined:
            "Health permissions are not set up yet. "
                + "Tap Continue and review the requested read permissions."
        case let .unsupportedType(type):
            "HealthKit type is not available: \(type.label)."
        case let .statisticsUnavailable(type):
            "HealthKit statistics are not available: \(type.label)."
        case .missingAnchor:
            "HealthKit did not return an incremental sync anchor."
        case .noDataTypesSelected:
            "Select at least one Health data type first."
        case .workoutRoutePointLimitExceeded:
            "A workout route exceeds the \(WorkoutRouteLimits.maximumPointsPerExport)"
                + "-point export limit."
        case let .pageLimitExceeded(type):
            "HealthKit returned more than \(HealthKitManager.typePageCountMax) pages "
                + "for \(type.label)."
        }
    }

    static func map(_ error: Error) -> Error {
        guard let healthKitError = error as? HKError else { return error }
        if healthKitError.code == .errorAuthorizationNotDetermined {
            return HealthKitManagerError.authorizationNotDetermined
        }
        return error
    }
}

enum HealthKitReadErrorPolicy {
    static func shouldSkipType(_ error: Error) -> Bool {
        if let managerError = error as? HealthKitManagerError,
           case .authorizationNotDetermined = managerError {
            return true
        }
        if let healthKitError = error as? HKError,
           healthKitError.code == .errorAuthorizationNotDetermined {
            return true
        }
        return false
    }
}

protocol HealthKitSyncReading {
    func fetchSamples(
        types: Set<HealthDataType>, start: Date, end: Date
    ) async throws -> HealthKitFetchResult
    func fetchIncremental(
        types: Set<HealthDataType>, anchors: [HealthDataType: String]
    ) async throws -> HealthKitIncrementalResult
    func fetchSamples(
        types: Set<HealthDataType>, start: Date, end: Date, includeWorkoutRoutes: Bool
    ) async throws -> HealthKitFetchResult
    func fetchIncremental(
        types: Set<HealthDataType>, anchors: [HealthDataType: String], routeAnchor: String?,
        includeWorkoutRoutes: Bool
    ) async throws -> HealthKitIncrementalResult
    func forEachIncrementalPage(
        types: Set<HealthDataType>, anchors: [HealthDataType: String],
        consume: (HealthKitHistoryPage) async throws -> Void
    ) async throws
}

extension HealthKitSyncReading {
    func fetchSamples(
        types: Set<HealthDataType>, start: Date, end: Date, includeWorkoutRoutes: Bool
    ) async throws -> HealthKitFetchResult {
        try await fetchSamples(types: types, start: start, end: end)
    }

    func fetchIncremental(
        types: Set<HealthDataType>, anchors: [HealthDataType: String], routeAnchor: String?,
        includeWorkoutRoutes: Bool
    ) async throws -> HealthKitIncrementalResult {
        try await fetchIncremental(types: types, anchors: anchors)
    }

    func forEachIncrementalPage(
        types: Set<HealthDataType>, anchors: [HealthDataType: String],
        consume: (HealthKitHistoryPage) async throws -> Void
    ) async throws {
        guard types.allSatisfy({ anchors[$0] != nil }) else {
            throw HealthKitManagerError.missingAnchor
        }
        let result = try await fetchIncremental(types: types, anchors: anchors)
        try await consume(HealthKitHistoryPage(
            fetchResult: result.fetchResult,
            deletions: result.deletions,
            anchors: result.anchors,
            completedTypes: types
        ))
    }
}

final class HealthKitManager: HealthKitSyncReading {
    /// An anchored page holds at most this many samples and deletions together, so that the
    /// consumer persists one bounded page before HealthKit is asked for the next one.
    static let pageObjectCountMax = 100
    /// The pages of one type are bounded as well. At 100 objects a page this allows 100 million
    /// objects, far more than a phone stores, so reaching it is an operating error that stops
    /// the read instead of a loop without end.
    static let typePageCountMax = 1_000_000

    struct BackfillPage {
        let samples: [HKSample]
        let deletedCount: Int
        let anchor: HKQueryAnchor?
        let deletedObjects: [HKDeletedObject]

        init(
            samples: [HKSample], deletedCount: Int, anchor: HKQueryAnchor?,
            deletedObjects: [HKDeletedObject] = []
        ) {
            self.samples = samples
            self.deletedCount = deletedCount
            self.anchor = anchor
            self.deletedObjects = deletedObjects
        }
    }
    typealias BackfillPageReader = (
        HKSampleType, NSPredicate?, HKQueryAnchor?, Int
    ) async throws -> BackfillPage
    typealias SampleReader = (HKSampleType, NSPredicate?) async throws -> [HKSample]
    typealias WorkoutStatisticsReader = (
        HKWorkout, HKQuantityType, HKStatisticsOptions
    ) -> HKQuantity?
    typealias BackfillAggregateReader = (
        HealthDataType, Date, Date, BackfillQuantityAggregationStrategy, Calendar
    ) async throws -> [HealthQuantitySampleDTO]

    /// The routes read for a set of workouts, the route samples that matched, and the warnings
    /// for routes that were skipped.
    private typealias WorkoutRouteRead = (
        routes: [HealthWorkoutRoute], matchedRouteIDs: Set<UUID>, warnings: [String]
    )

    /// One type's share of an incremental read: its new cursor, its records and its deletions.
    private struct IncrementalTypeRead {
        let cursor: String
        let fetchResult: HealthKitFetchResult
        let deletions: [HealthRecordDeletion]
    }

    private let healthStore: HKHealthStore
    private let sampleReader: SampleReader?
    private let backfillPageReader: BackfillPageReader?
    private let backfillAggregateReader: BackfillAggregateReader?
    private let workoutStatisticsReader: WorkoutStatisticsReader?
    // These two arrays grow and shrink together: one sample type for each running query.
    private var observerQueries: [HKObserverQuery] = []
    private var observerSampleTypes: [HKSampleType] = []

    private final class RouteLocationBuffer: @unchecked Sendable {
        /// A route above the export limit is skipped, so one location more than the limit is
        /// enough to detect it. The buffer stops there instead of growing with the route.
        static let locationsMax = WorkoutRouteLimits.maximumPointsPerExport + 1

        private let lock = NSLock()
        private var values: [CLLocation] = []
        private var finished = false
        private var cancelled = false
        private var continuation: CheckedContinuation<[CLLocation], Error>?
        private var query: HKWorkoutRouteQuery?
        private var store: HKHealthStore?

        func append(_ locations: [CLLocation]) {
            lock.lock()
            if !finished {
                let capacityRemaining = max(0, RouteLocationBuffer.locationsMax - values.count)
                values.append(contentsOf: locations.prefix(capacityRemaining))
            }
            assert(values.count <= RouteLocationBuffer.locationsMax, "Route buffer overflowed.")
            lock.unlock()
        }

        func locations() -> [CLLocation] {
            lock.lock()
            defer { lock.unlock() }
            return values
        }

        func start(
            query: HKWorkoutRouteQuery,
            store: HKHealthStore,
            continuation: CheckedContinuation<[CLLocation], Error>
        ) -> Bool {
            lock.lock()
            guard !finished else {
                lock.unlock()
                continuation.resume(throwing: CancellationError())
                return false
            }
            assert(self.continuation == nil, "A route buffer serves exactly one query.")
            self.query = query
            self.store = store
            self.continuation = continuation
            lock.unlock()
            return true
        }

        func finish(_ result: Result<[CLLocation], Error>) {
            lock.lock()
            guard !finished else {
                lock.unlock()
                return
            }
            finished = true
            let continuation = self.continuation
            self.continuation = nil
            query = nil
            store = nil
            lock.unlock()
            continuation?.resume(with: result)
        }

        func cancel() {
            lock.lock()
            guard !finished else {
                lock.unlock()
                return
            }
            finished = true
            cancelled = true
            let query = self.query
            let store = self.store
            let continuation = self.continuation
            self.query = nil
            self.store = nil
            self.continuation = nil
            lock.unlock()
            if let query, let store { store.stop(query) }
            continuation?.resume(throwing: CancellationError())
        }

        var wasCancelled: Bool {
            lock.lock()
            defer { lock.unlock() }
            return cancelled
        }
    }

    init(
        healthStore: HKHealthStore = HKHealthStore(), sampleReader: SampleReader? = nil,
        workoutStatisticsReader: WorkoutStatisticsReader? = nil,
        backfillPageReader: BackfillPageReader? = nil,
        backfillAggregateReader: BackfillAggregateReader? = nil
    ) {
        self.healthStore = healthStore
        self.sampleReader = sampleReader
        self.backfillPageReader = backfillPageReader
        self.backfillAggregateReader = backfillAggregateReader
        self.workoutStatisticsReader = workoutStatisticsReader
    }

    var isHealthDataAvailable: Bool {
        HKHealthStore.isHealthDataAvailable()
    }

    func requestReadPermissions(
        for selectedTypes: Set<HealthDataType>, includeWorkoutRoutes: Bool = false
    ) async throws {
        let readTypes = HealthKitTypeRegistry.readTypes(
            for: selectedTypes, includeWorkoutRoutes: includeWorkoutRoutes
        )
        // HealthKit raises an uncatchable NSInvalidArgumentException for an empty request.
        guard !readTypes.isEmpty else {
            throw HealthKitManagerError.noDataTypesSelected
        }
        guard isHealthDataAvailable else {
            throw HealthKitManagerError.healthDataUnavailable
        }
        try await withCheckedThrowingContinuation {
            (continuation: CheckedContinuation<Void, Error>) in
            healthStore.requestAuthorization(toShare: [], read: readTypes) { success, error in
                if let error {
                    continuation.resume(throwing: error)
                } else if success {
                    continuation.resume()
                } else {
                    continuation.resume(throwing: HealthKitManagerError.healthDataUnavailable)
                }
            }
        }
    }

    func fetchSamples(
        types: Set<HealthDataType>, start: Date, end: Date
    ) async throws -> HealthKitFetchResult {
        try await fetchSamples(types: types, start: start, end: end, includeWorkoutRoutes: false)
    }

    func fetchSamples(
        types: Set<HealthDataType>, start: Date, end: Date, includeWorkoutRoutes: Bool
    ) async throws -> HealthKitFetchResult {
        guard isHealthDataAvailable else {
            throw HealthKitManagerError.healthDataUnavailable
        }
        var result = HealthKitFetchResult.empty
        for type in types {
            try Task.checkCancellation()
            guard HealthKitTypeRegistry.objectType(for: type) != nil else { continue }
            do {
                switch type {
                case .sleepAnalysis:
                    result.sleepSamples += try await sleepSamples(start: start, end: end)
                case .workouts:
                    let workouts = try await workoutObjects(start: start, end: end)
                    let converted = try await convert(samples: workouts, as: .workouts)
                    result.workoutSamples += converted.workoutSamples
                    if includeWorkoutRoutes {
                        let routeRead = try await workoutRoutesOrWarning(for: workouts)
                        result.workoutRoutes += routeRead.routes
                        result.workoutRouteWarnings += routeRead.warnings
                    }
                default:
                    if type.kind == .category {
                        result.categorySamples += try await categorySamples(
                            for: type, start: start, end: end
                        )
                    } else {
                        result.quantitySamples += try await quantitySamples(
                            for: type, start: start, end: end
                        )
                    }
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                try Task.checkCancellation()
                guard HealthKitReadErrorPolicy.shouldSkipType(error) else { throw error }
            }
        }
        return result
    }

    // The consumer must finish persisting/uploading a page before the next read.
    // Anchors are local to this range, not the ordinary incremental-sync cursor.
    func forEachBackfillBatch(
        types: Set<HealthDataType>, start: Date, end: Date, mode: BackfillDataMode,
        includeWorkoutRoutes: Bool = false,
        onTypesCompleted: (@MainActor @Sendable (Int) -> Void)? = nil,
        consume: (HealthKitFetchResult) async throws -> Void
    ) async throws {
        guard isHealthDataAvailable else { throw HealthKitManagerError.healthDataUnavailable }
        let sortedTypes = types.sorted(by: { $0.rawValue < $1.rawValue })
        for (index, type) in sortedTypes.enumerated() {
            if index > 0 { await onTypesCompleted?(index) }
            try Task.checkCancellation()
            guard let sampleType = HealthKitTypeRegistry.sampleType(for: type) else { continue }
            if Self.backfillReadsRawSamples(type: type, mode: mode) {
                try await forEachBackfillBatchRawPage(
                    type: type, sampleType: sampleType, start: start, end: end, consume: consume
                )
                continue
            }

            let result: HealthKitFetchResult
            do {
                result = try await backfillBatch(
                    type: type, start: start, end: end, mode: mode,
                    includeWorkoutRoutes: includeWorkoutRoutes
                )
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                try Task.checkCancellation()
                guard HealthKitReadErrorPolicy.shouldSkipType(error) else { throw error }
                continue
            }
            if !result.isEmpty || !result.workoutRouteWarnings.isEmpty { try await consume(result) }
        }
        await onTypesCompleted?(types.count)
    }

    /// Pages through one raw-sample type, handing each non-empty page to the consumer before
    /// the next read, so that memory holds at most one page of samples.
    private func forEachBackfillBatchRawPage(
        type: HealthDataType, sampleType: HKSampleType, start: Date, end: Date,
        consume: (HealthKitFetchResult) async throws -> Void
    ) async throws {
        assert(Self.backfillReadsRawSamples(type: type, mode: .rawSamples), "Raw type expected.")
        let predicate = HKQuery.predicateForSamples(
            withStart: start, end: end, options: [.strictStartDate]
        )
        var anchor: HKQueryAnchor?
        for _ in 0..<Self.typePageCountMax {
            try Task.checkCancellation()
            guard let page = try await backfillPageUnlessSkipped(
                type: sampleType, predicate: predicate, anchor: anchor
            ) else {
                return
            }
            if !page.samples.isEmpty {
                // Consumer errors must propagate; never treat an upload failure
                // as a skippable HealthKit permission error.
                try await consume(convert(samples: page.samples, as: type))
            }
            if Self.backfillPageIsLast(page) { return }
            guard let nextAnchor = page.anchor else { throw HealthKitManagerError.missingAnchor }
            guard !nextAnchor.isEqual(anchor) else { throw HealthKitManagerError.missingAnchor }
            anchor = nextAnchor
        }
        throw HealthKitManagerError.pageLimitExceeded(type)
    }

    /// Reads one type's whole range as a single batch. Raw-sample types page instead.
    private func backfillBatch(
        type: HealthDataType, start: Date, end: Date, mode: BackfillDataMode,
        includeWorkoutRoutes: Bool
    ) async throws -> HealthKitFetchResult {
        assert(!Self.backfillReadsRawSamples(type: type, mode: mode), "Raw types page instead.")
        var batch = HealthKitFetchResult.empty
        // Keep summary-mode predicates unchanged; raw-mode boundaries select
        // records by start time, including workouts/categories that end later.
        let options: HKQueryOptions = mode == .rawSamples
            ? [.strictStartDate]
            : [.strictStartDate, .strictEndDate]
        switch type {
        case .sleepAnalysis:
            batch.sleepSamples = try await sleepSamples(start: start, end: end)
        case .workouts:
            let workouts = try await workoutObjects(start: start, end: end, options: options)
            batch.workoutSamples = try await convert(samples: workouts, as: .workouts)
                .workoutSamples
            if includeWorkoutRoutes {
                let routeRead = try await workoutRoutesOrWarning(for: workouts)
                batch.workoutRoutes = routeRead.routes
                batch.workoutRouteWarnings += routeRead.warnings
            }
        default:
            if type.kind == .category {
                batch.categorySamples = try await categorySamples(
                    for: type, start: start, end: end, options: options
                )
            } else if let strategy = backfillAggregationStrategy(for: type, mode: mode) {
                batch.quantitySamples = try await aggregatedQuantitySamples(
                    for: type, start: start, end: end, strategy: strategy
                )
            }
        }
        return batch
    }

    func forEachBackfillPage(
        types: Set<HealthDataType>, start: Date, end: Date, mode: BackfillDataMode,
        includeWorkoutRoutes: Bool = false,
        calendar: Calendar = .current, requestedRange: SyncDateRange? = nil,
        startingAnchors: [HealthDataType: String], completedTypes: Set<HealthDataType> = [],
        consume: (HealthKitHistoryPage) async throws -> Void
    ) async throws {
        guard isHealthDataAvailable else { throw HealthKitManagerError.healthDataUnavailable }
        let chunk = SyncDateRange(start: start, end: end)
        let requestedRange = requestedRange ?? chunk
        let sortedTypes = types.sorted(by: { $0.rawValue < $1.rawValue })
        for type in sortedTypes where !completedTypes.contains(type) {
            try Task.checkCancellation()
            guard let sampleType = HealthKitTypeRegistry.sampleType(for: type) else {
                try await consume(Self.skippedTypePage(type: type, anchors: startingAnchors))
                continue
            }

            if let strategy = backfillAggregationStrategy(for: type, mode: mode) {
                let page = try await backfillAggregatePage(
                    type: type, start: start, end: end, strategy: strategy,
                    calendar: calendar, requestedRange: requestedRange
                )
                try await consume(page)
                continue
            }

            let predicate = Self.backfillSamplePredicate(
                type: type, mode: mode, chunk: chunk, requestedRange: requestedRange
            )
            try await forEachBackfillPageAnchored(
                type: type, sampleType: sampleType, predicate: predicate,
                startingAnchors: startingAnchors, includeWorkoutRoutes: includeWorkoutRoutes,
                consume: consume
            )
        }
    }

    /// Reads one summarized type as a single completed page. A type whose authorization is not
    /// determined completes empty, so that the rest of the backfill goes on.
    private func backfillAggregatePage(
        type: HealthDataType, start: Date, end: Date,
        strategy: BackfillQuantityAggregationStrategy,
        calendar: Calendar, requestedRange: SyncDateRange
    ) async throws -> HealthKitHistoryPage {
        var result = HealthKitFetchResult.empty
        do {
            result.quantitySamples = try await aggregatedQuantitySamples(
                for: type, start: start, end: end, strategy: strategy,
                calendar: calendar, requestedRange: requestedRange
            )
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            try Task.checkCancellation()
            guard HealthKitReadErrorPolicy.shouldSkipType(error) else { throw error }
        }
        assert(result.categorySamples.isEmpty, "A summary page holds quantities only.")
        return HealthKitHistoryPage(
            fetchResult: result,
            deletions: [],
            anchors: [:],
            completedTypes: [type]
        )
    }

    /// Pages through one type of a backfill range from its saved anchor. Every page carries
    /// the anchor that resumes after it, and the last page marks the type completed.
    private func forEachBackfillPageAnchored(
        type: HealthDataType, sampleType: HKSampleType, predicate: NSPredicate,
        startingAnchors: [HealthDataType: String], includeWorkoutRoutes: Bool,
        consume: (HealthKitHistoryPage) async throws -> Void
    ) async throws {
        var anchor = try startingAnchors[type].flatMap(decodeAnchor)
        for _ in 0..<Self.typePageCountMax {
            try Task.checkCancellation()
            guard let page = try await backfillPageUnlessSkipped(
                type: sampleType, predicate: predicate, anchor: anchor
            ) else {
                try await consume(Self.skippedTypePage(type: type, anchors: startingAnchors))
                return
            }

            guard let nextAnchor = page.anchor else { throw HealthKitManagerError.missingAnchor }
            let complete = Self.backfillPageIsLast(page)
            if !complete {
                // A full page that does not move the anchor would repeat forever.
                guard !nextAnchor.isEqual(anchor) else {
                    throw HealthKitManagerError.missingAnchor
                }
            }
            var result = try await convert(samples: page.samples, as: type)
            if type == .workouts, includeWorkoutRoutes {
                let routeRead = try await workoutRoutesOrWarning(for: page.samples)
                result.workoutRoutes = routeRead.routes
                result.workoutRouteWarnings += routeRead.warnings
            }
            let cursor = try encodeAnchor(nextAnchor)
            try await consume(HealthKitHistoryPage(
                fetchResult: result,
                deletions: Self.deletions(from: page, type: type),
                anchors: [type: cursor],
                completedTypes: complete ? [type] : []
            ))
            if complete { return }
            anchor = nextAnchor
        }
        throw HealthKitManagerError.pageLimitExceeded(type)
    }

    /// Reads one anchored page, or returns nil when HealthKit has not determined authorization
    /// for the type, which every caller treats as a type to skip.
    private func backfillPageUnlessSkipped(
        type: HKSampleType, predicate: NSPredicate?, anchor: HKQueryAnchor?
    ) async throws -> BackfillPage? {
        do {
            return try await backfillPage(
                type: type, predicate: predicate, anchor: anchor, limit: Self.pageObjectCountMax
            )
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            try Task.checkCancellation()
            guard HealthKitReadErrorPolicy.shouldSkipType(error) else { throw error }
            return nil
        }
    }

    private func backfillPage(
        type: HKSampleType, predicate: NSPredicate?, anchor: HKQueryAnchor?, limit: Int
    ) async throws -> BackfillPage {
        precondition(limit > 0, "A page must be able to hold an object.")
        precondition(limit <= Self.pageObjectCountMax, "A page must stay within its bound.")
        if let backfillPageReader {
            return try await backfillPageReader(type, predicate, anchor, limit)
        }
        return try await withCheckedThrowingContinuation { continuation in
            let query = HKAnchoredObjectQuery(
                type: type, predicate: predicate, anchor: anchor, limit: limit
            ) { _, samples, deleted, nextAnchor, error in
                if let error { continuation.resume(throwing: HealthKitManagerError.map(error)) }
                else {
                    let deletedObjects = deleted ?? []
                    continuation.resume(returning: BackfillPage(
                        samples: samples ?? [], deletedCount: deletedObjects.count,
                        anchor: nextAnchor, deletedObjects: deletedObjects
                    ))
                }
            }
            healthStore.execute(query)
        }
    }

    /// A page with fewer objects than the page bound is the last one of its type.
    private static func backfillPageIsLast(_ page: BackfillPage) -> Bool {
        assert(page.deletedCount >= 0, "A deletion count is never negative.")
        return page.samples.count + page.deletedCount < pageObjectCountMax
    }

    /// Only blood oxygen and HRV keep their individual samples in a raw backfill.
    private static func backfillReadsRawSamples(
        type: HealthDataType, mode: BackfillDataMode
    ) -> Bool {
        if mode == .rawSamples {
            return type == .oxygenSaturation || type == .hrvSDNN
        } else {
            return false
        }
    }

    /// The page for a type that is skipped completes it and keeps its saved anchor, if any.
    private static func skippedTypePage(
        type: HealthDataType, anchors: [HealthDataType: String]
    ) -> HealthKitHistoryPage {
        HealthKitHistoryPage(
            fetchResult: .empty,
            deletions: [],
            anchors: anchors[type].map { [type: $0] } ?? [:],
            completedTypes: [type]
        )
    }

    private static func deletions(
        from page: BackfillPage, type: HealthDataType
    ) -> [HealthRecordDeletion] {
        let deletions = page.deletedObjects.map {
            HealthRecordDeletion.healthKit(uuid: $0.uuid, type: type)
        }
        assert(deletions.count == page.deletedObjects.count, "One deletion for each object.")
        return deletions
    }

    func fetchIncremental(
        types: Set<HealthDataType>, anchors: [HealthDataType: String]
    ) async throws -> HealthKitIncrementalResult {
        try await fetchIncremental(
            types: types, anchors: anchors, routeAnchor: nil, includeWorkoutRoutes: false
        )
    }

    func fetchIncremental(
        types: Set<HealthDataType>, anchors: [HealthDataType: String], routeAnchor: String?,
        includeWorkoutRoutes: Bool
    ) async throws -> HealthKitIncrementalResult {
        guard isHealthDataAvailable else {
            throw HealthKitManagerError.healthDataUnavailable
        }
        var fetchResult = HealthKitFetchResult.empty
        var updatedAnchors: [HealthDataType: String] = [:]
        var deletions: Set<HealthRecordDeletion> = []

        for type in types {
            try Task.checkCancellation()
            guard let sampleType = HealthKitTypeRegistry.sampleType(for: type) else {
                continue
            }
            guard let read = try await fetchIncrementalType(
                type: type, sampleType: sampleType, anchors: anchors
            ) else {
                continue
            }
            updatedAnchors[type] = read.cursor
            fetchResult.quantitySamples += read.fetchResult.quantitySamples
            fetchResult.categorySamples += read.fetchResult.categorySamples
            fetchResult.sleepSamples += read.fetchResult.sleepSamples
            fetchResult.workoutSamples += read.fetchResult.workoutSamples
            deletions.formUnion(read.deletions)
        }
        assert(updatedAnchors.count <= types.count, "At most one anchor for each type.")

        var updatedRouteAnchor: String?
        var deletedRouteIDs: [String] = []
        if includeWorkoutRoutes, types.contains(.workouts) {
            let routeResult = try await fetchIncrementalRoutes(
                routeAnchor: routeAnchor, fetchResult: &fetchResult
            )
            updatedRouteAnchor = routeResult.routeAnchor
            deletedRouteIDs = routeResult.deletedRouteIDs
        }

        return HealthKitIncrementalResult(
            fetchResult: fetchResult,
            anchors: updatedAnchors,
            deletions: deletions.sorted { ($0.kind.rawValue, $0.id) < ($1.kind.rawValue, $1.id) },
            routeAnchor: updatedRouteAnchor,
            deletedRouteIDs: deletedRouteIDs
        )
    }

    /// Reads every change to one type since its anchor, or returns nil when HealthKit has not
    /// determined authorization for the type, which the caller skips.
    private func fetchIncrementalType(
        type: HealthDataType, sampleType: HKSampleType, anchors: [HealthDataType: String]
    ) async throws -> IncrementalTypeRead? {
        let anchor = try anchors[type].flatMap(decodeAnchor)
        let samples: [HKSample]
        let deletedObjects: [HKDeletedObject]
        let newAnchor: HKQueryAnchor?
        do {
            (samples, deletedObjects, newAnchor) = try await anchoredSamples(
                type: sampleType, anchor: anchor
            )
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            try Task.checkCancellation()
            guard HealthKitReadErrorPolicy.shouldSkipType(error) else { throw error }
            return nil
        }
        guard let newAnchor else {
            throw HealthKitManagerError.missingAnchor
        }
        let cursor = try encodeAnchor(newAnchor)
        let converted = try await convert(samples: samples, as: type)
        let deletions = deletedObjects.map {
            HealthRecordDeletion.healthKit(uuid: $0.uuid, type: type)
        }
        return IncrementalTypeRead(cursor: cursor, fetchResult: converted, deletions: deletions)
    }

    /// Query failures preserve the old cursor. Per-route failures travel with the next
    /// cursor as pending IDs, so readable siblings can be queued independently.
    private func fetchIncrementalRoutes(
        routeAnchor: String?, fetchResult: inout HealthKitFetchResult
    ) async throws -> (routeAnchor: String?, deletedRouteIDs: [String]) {
        var updatedRouteAnchor: String?
        var deletedRouteIDs: [String] = []
        do {
            let state = try RouteDiscoveryCursor.load(routeAnchor)
            let currentRouteAnchor = try state.anchor.flatMap(decodeAnchor)
            let (routeSamples, routeDeletions, newRouteAnchor) = try await anchoredSamples(
                type: HKSeriesType.workoutRoute(), anchor: currentRouteAnchor
            )
            guard let newRouteAnchor else { throw HealthKitManagerError.missingAnchor }
            let changedRouteIDs = Set(routeSamples.map(\.uuid))
            let deletedIDs = Set(routeDeletions.map(\.uuid))
            let now = Date()
            let due = state.due(changed: changedRouteIDs, deleted: deletedIDs, now: now)
            let routeRead = try await fetchIncrementalRouteRead(routeIDs: due)
            try Task.checkCancellation()
            fetchResult.workoutRouteWarnings += routeRead.warnings
            if !due.isSubset(of: routeRead.matchedRouteIDs) {
                fetchResult.workoutRouteWarnings.append(
                    "Some workout routes could not be read and remain pending for retry."
                )
            }
            updatedRouteAnchor = try state.advanced(
                anchor: try encodeAnchor(newRouteAnchor), changed: changedRouteIDs,
                deleted: deletedIDs, extracted: routeRead.matchedRouteIDs, now: now
            )
            fetchResult.workoutRoutes += routeRead.routes
            deletedRouteIDs = deletedIDs.map { "healthkit:\($0.uuidString)" }.sorted()
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            try Task.checkCancellation()
            fetchResult.workoutRouteWarnings.append(workoutRouteWarning(error))
        }
        return (updatedRouteAnchor, deletedRouteIDs)
    }

    /// Even on first discovery, restrict extraction to the anchored snapshot.
    /// A later association query may still see a withdrawn or newly added route.
    private func fetchIncrementalRouteRead(routeIDs: Set<UUID>) async throws -> WorkoutRouteRead {
        guard !routeIDs.isEmpty else { return ([], [], []) }
        let allWorkouts = try await samples(sampleType: HKObjectType.workoutType(), predicate: nil)
            .compactMap { $0 as? HKWorkout }
        return try await workoutRoutes(for: allWorkouts, routeIDs: routeIDs)
    }

    func forEachIncrementalPage(
        types: Set<HealthDataType>, anchors: [HealthDataType: String],
        consume: (HealthKitHistoryPage) async throws -> Void
    ) async throws {
        guard isHealthDataAvailable else { throw HealthKitManagerError.healthDataUnavailable }
        for type in types.sorted(by: { $0.rawValue < $1.rawValue }) {
            try Task.checkCancellation()
            guard let sampleType = HealthKitTypeRegistry.sampleType(for: type) else {
                try await consume(Self.skippedTypePage(type: type, anchors: anchors))
                continue
            }
            try await forEachIncrementalPageAnchored(
                type: type, sampleType: sampleType, anchors: anchors, consume: consume
            )
        }
    }

    /// Pages through every change to one type since its anchor. Every page carries the anchor
    /// that resumes after it, and the last page marks the type completed.
    private func forEachIncrementalPageAnchored(
        type: HealthDataType, sampleType: HKSampleType, anchors: [HealthDataType: String],
        consume: (HealthKitHistoryPage) async throws -> Void
    ) async throws {
        var anchor = try anchors[type].flatMap(decodeAnchor)
        for _ in 0..<Self.typePageCountMax {
            try Task.checkCancellation()
            guard let page = try await backfillPageUnlessSkipped(
                type: sampleType, predicate: nil, anchor: anchor
            ) else {
                try await consume(Self.skippedTypePage(type: type, anchors: anchors))
                return
            }

            guard let nextAnchor = page.anchor else { throw HealthKitManagerError.missingAnchor }
            let complete = Self.backfillPageIsLast(page)
            if !complete {
                // A full page that does not move the anchor would repeat forever.
                guard !nextAnchor.isEqual(anchor) else {
                    throw HealthKitManagerError.missingAnchor
                }
            }
            let cursor = try encodeAnchor(nextAnchor)
            let converted = try await convert(samples: page.samples, as: type)
            try await consume(HealthKitHistoryPage(
                fetchResult: converted,
                deletions: Self.deletions(from: page, type: type),
                anchors: [type: cursor],
                completedTypes: complete ? [type] : []
            ))
            if complete { return }
            anchor = nextAnchor
        }
        throw HealthKitManagerError.pageLimitExceeded(type)
    }

    func startObserverQueries(
        types: Set<HealthDataType>,
        frequency: SyncFrequency,
        includeWorkoutRoutes: Bool = false,
        onUpdate: @escaping @Sendable (
            HealthDataType, Date, SyncDiagnosticAppState, Bool
        ) async -> Void
    ) async throws -> Bool {
        guard isHealthDataAvailable else {
            throw HealthKitManagerError.healthDataUnavailable
        }
        await stopObserverQueries(disabling: Set(HealthDataType.allCases))
        guard let updateFrequency = healthKitUpdateFrequency(for: frequency) else { return false }

        var observedTypes = types.compactMap { type in
            HealthKitTypeRegistry.sampleType(for: type).map { (type, $0) }
        }
        if includeWorkoutRoutes, types.contains(.workouts) {
            observedTypes.append((.workouts, HKSeriesType.workoutRoute()))
        }
        var skippedSetupType = false
        for (type, sampleType) in observedTypes {
            let query = HKObserverQuery(
                sampleType: sampleType, predicate: nil
            ) { _, completionHandler, error in
                let callbackAt = Date()
                let callbackAppState = healthKitObserverAppStateAtEntry()
                let callbackFailed = error != nil
                Task {
                    defer { completionHandler() }
                    await onUpdate(type, callbackAt, callbackAppState, callbackFailed)
                }
            }
            healthStore.execute(query)
            do {
                try await enableBackgroundDelivery(for: sampleType, frequency: updateFrequency)
                observerQueries.append(query)
                observerSampleTypes.append(sampleType)
            } catch {
                healthStore.stop(query)
                if HealthKitReadErrorPolicy.shouldSkipType(error) {
                    skippedSetupType = true
                    continue
                }
                await stopObserverQueries(disabling: types)
                throw error
            }
        }
        return skippedSetupType
    }

    func stopObserverQueries(disabling types: Set<HealthDataType> = []) async {
        for query in observerQueries {
            healthStore.stop(query)
        }
        observerQueries.removeAll()
        var backgroundTypes = observerSampleTypes
        for type in types {
            guard let sampleType = HealthKitTypeRegistry.sampleType(for: type) else { continue }
            if !backgroundTypes.contains(sampleType) {
                backgroundTypes.append(sampleType)
            }
        }
        for sampleType in backgroundTypes {
            await disableBackgroundDelivery(for: sampleType)
        }
        observerSampleTypes.removeAll()
    }

    private func quantitySamples(
        for type: HealthDataType, start: Date, end: Date
    ) async throws -> [HealthQuantitySampleDTO] {
        guard
            let quantityType = HealthKitTypeRegistry.sampleType(for: type) as? HKQuantityType,
            let unit = HealthKitTypeRegistry.preferredQuantityUnit(for: type)
        else {
            throw HealthKitManagerError.unsupportedType(type)
        }
        let predicate = HKQuery.predicateForSamples(
            withStart: start, end: end, options: [.strictStartDate, .strictEndDate]
        )
        let samples = try await samples(sampleType: quantityType, predicate: predicate)
        return samples.compactMap { $0 as? HKQuantitySample }.map { quantitySample in
            quantitySampleDTO(
                from: quantitySample, type: type, hkUnit: unit.hkUnit, sampleUnit: unit.sampleUnit
            )
        }
    }

    func dailyStatistics(
        types: Set<HealthDataType>, start: Date, end: Date, calendar: Calendar, dataThrough: Date
    ) async throws -> [HealthQuantitySampleDTO] {
        // DailyHealthStatisticsExport.read validates the period before it queries HealthKit.
        precondition(start < end, "The statistics period must not be empty.")
        precondition(start < dataThrough, "A period that has not started reads nothing.")
        precondition(dataThrough <= end, "Statistics never read past the period.")
        guard isHealthDataAvailable else { throw HealthKitManagerError.healthDataUnavailable }
        let predicate = Self.dailyStatisticsPredicate(
            start: start, end: end, dataThrough: dataThrough
        )
        let anchor = Self.dailyStatisticsAnchor(start: start, calendar: calendar)
        var result: [HealthQuantitySampleDTO] = []
        for type in types.sorted(by: { $0.rawValue < $1.rawValue }) {
            try Task.checkCancellation()
            guard [.stepCount, .activeEnergy, .basalEnergy].contains(type) else {
                throw HealthKitManagerError.unsupportedType(type)
            }
            result += try await aggregatedQuantitySamples(
                for: type, start: start, end: end, strategy: .dailySum,
                calendar: calendar, queryPredicate: predicate, queryAnchor: anchor
            )
        }
        try Task.checkCancellation()
        return result
    }

    static func dailyStatisticsAnchor(start: Date, calendar: Calendar) -> Date {
        let midnight = DateComponents(hour: 0, minute: 0, second: 0)
        if calendar.date(start, matchesComponents: midnight) { return start }
        // A skipped midnight must not shift every bucket to 01:00.
        let anchor = calendar.nextDate(after: start, matching: midnight, matchingPolicy: .strict)
            ?? start
        assert(anchor >= start, "The anchor is the first midnight at or after the start.")
        return anchor
    }

    static func dailyStatisticsPredicate(start: Date, end: Date, dataThrough: Date) -> NSPredicate {
        assert(start < end, "The statistics period must not be empty.")
        let overlapsPeriod = HKQuery.predicateForSamples(
            withStart: start, end: min(end, dataThrough), options: []
        )
        guard dataThrough < end else { return overlapsPeriod }
        let recordedByCutoff = HKQuery.predicateForSamples(
            withStart: nil, end: dataThrough, options: [.strictEndDate]
        )
        return NSCompoundPredicate(
            andPredicateWithSubpredicates: [overlapsPeriod, recordedByCutoff]
        )
    }

    private func aggregatedQuantitySamples(
        for type: HealthDataType,
        start: Date,
        end: Date,
        strategy: BackfillQuantityAggregationStrategy,
        calendar: Calendar = .current,
        requestedRange: SyncDateRange? = nil,
        queryPredicate: NSPredicate? = nil,
        queryAnchor: Date? = nil
    ) async throws -> [HealthQuantitySampleDTO] {
        if queryPredicate == nil, let backfillAggregateReader {
            return try await backfillAggregateReader(type, start, end, strategy, calendar)
        }
        guard
            let quantityType = HealthKitTypeRegistry.sampleType(for: type) as? HKQuantityType,
            let unit = HealthKitTypeRegistry.preferredQuantityUnit(for: type)
        else {
            throw HealthKitManagerError.unsupportedType(type)
        }

        let anchor = queryAnchor ?? calendar.startOfDay(for: start)
        let chunk = SyncDateRange(start: start, end: end)
        let predicate = queryPredicate ?? Self.backfillAggregatePredicate(
            chunk: chunk, requestedRange: requestedRange ?? chunk
        )
        let collection = try await statisticsCollection(
            for: type,
            quantityType: quantityType,
            predicate: predicate,
            options: strategy.statisticsOptions,
            anchorDate: anchor,
            intervalComponents: DateComponents(
                calendar: calendar, timeZone: calendar.timeZone, day: 1
            )
        )

        var samples: [HealthQuantitySampleDTO] = []
        collection.enumerateStatistics(from: start, to: end) { statistics, _ in
            guard statistics.startDate < end, statistics.endDate > start else { return }
            guard let value = strategy.value(from: statistics, unit: unit.hkUnit) else { return }
            samples.append(Self.aggregateSample(
                type: type, statistics: statistics, value: value, sampleUnit: unit.sampleUnit,
                start: start, end: end, strategy: strategy, calendar: calendar
            ))
        }
        return samples
    }

    /// One day's statistic, clipped to the requested range. Its ID names the local day, so that
    /// reading the same day again replaces the record instead of adding another.
    private static func aggregateSample(
        type: HealthDataType, statistics: HKStatistics, value: Double,
        sampleUnit: HealthSampleUnit, start: Date, end: Date,
        strategy: BackfillQuantityAggregationStrategy, calendar: Calendar
    ) -> HealthQuantitySampleDTO {
        let aggregateStart = max(statistics.startDate, start)
        let aggregateEnd = min(statistics.endDate, end)
        let metadata = [
            "aggregation": strategy.rawValue,
            "aggregation_period": "day",
            "aggregation_start": isoString(from: aggregateStart),
            "aggregation_end": isoString(from: aggregateEnd)
        ]
        return HealthQuantitySampleDTO(
            uuid: UUID(),
            type: type,
            value: value,
            unit: sampleUnit,
            startAt: aggregateStart,
            endAt: aggregateEnd,
            sourceName: "Apple Health",
            sourceBundleIdentifier: nil,
            metadata: metadata,
            stableIDOverride: aggregateRecordID(
                type: type, day: statistics.startDate, calendar: calendar
            )
        )
    }

    static func sleepPredicate(start: Date, end: Date) -> NSPredicate {
        HKQuery.predicateForSamples(withStart: start, end: end, options: [])
    }

    static func backfillSamplePredicate(
        type: HealthDataType, mode: BackfillDataMode, chunk: SyncDateRange,
        requestedRange: SyncDateRange
    ) -> NSPredicate {
        if type == .sleepAnalysis, chunk.start == requestedRange.start {
            return sleepPredicate(start: chunk.start, end: chunk.end)
        }
        let startsInChunk = HKQuery.predicateForSamples(
            withStart: chunk.start, end: chunk.end, options: [.strictStartDate]
        )
        if type == .sleepAnalysis {
            return startsInChunk
        }
        if mode == .rawSamples {
            return startsInChunk
        }
        let endsInRange = HKQuery.predicateForSamples(
            withStart: nil, end: requestedRange.end, options: [.strictEndDate]
        )
        return NSCompoundPredicate(andPredicateWithSubpredicates: [startsInChunk, endsInRange])
    }

    static func backfillAggregatePredicate(
        chunk: SyncDateRange, requestedRange: SyncDateRange
    ) -> NSPredicate {
        let inRange = HKQuery.predicateForSamples(
            withStart: requestedRange.start, end: requestedRange.end,
            options: [.strictStartDate, .strictEndDate]
        )
        let overlapsChunk = HKQuery.predicateForSamples(
            withStart: chunk.start, end: chunk.end, options: []
        )
        return NSCompoundPredicate(andPredicateWithSubpredicates: [inRange, overlapsChunk])
    }

    private func sleepSamples(start: Date, end: Date) async throws -> [HealthSleepSampleDTO] {
        let sampleType = HealthKitTypeRegistry.sampleType(for: .sleepAnalysis)
        guard let categoryType = sampleType as? HKCategoryType else {
            throw HealthKitManagerError.unsupportedType(.sleepAnalysis)
        }
        let predicate = Self.sleepPredicate(start: start, end: end)
        let samples = try await samples(sampleType: categoryType, predicate: predicate)
        return samples.compactMap { $0 as? HKCategorySample }.map { categorySample in
            sleepSampleDTO(from: categorySample)
        }
    }

    private func categorySamples(
        for type: HealthDataType, start: Date, end: Date,
        options: HKQueryOptions = [.strictStartDate, .strictEndDate]
    ) async throws -> [HealthCategorySampleDTO] {
        guard let categoryType = HealthKitTypeRegistry.sampleType(for: type) as? HKCategoryType
        else {
            throw HealthKitManagerError.unsupportedType(type)
        }
        let predicate = HKQuery.predicateForSamples(withStart: start, end: end, options: options)
        let samples = try await samples(sampleType: categoryType, predicate: predicate)
        return samples.compactMap { $0 as? HKCategorySample }.map { categorySample in
            categorySampleDTO(from: categorySample, type: type)
        }
    }

    private func workoutObjects(
        start: Date, end: Date, options: HKQueryOptions = [.strictStartDate, .strictEndDate]
    ) async throws -> [HKSample] {
        let predicate = HKQuery.predicateForSamples(withStart: start, end: end, options: options)
        return try await samples(sampleType: HKObjectType.workoutType(), predicate: predicate)
    }

    /// Reads the routes of these workouts. A failed read becomes a warning, so that one
    /// unreadable route never blocks the workouts themselves.
    private func workoutRoutesOrWarning(
        for samples: [HKSample]
    ) async throws -> (routes: [HealthWorkoutRoute], warnings: [String]) {
        do {
            let routeRead = try await workoutRoutes(for: samples.compactMap { $0 as? HKWorkout })
            return (routeRead.routes, routeRead.warnings)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            try Task.checkCancellation()
            return ([], [workoutRouteWarning(error)])
        }
    }

    private func workoutRoutes(
        for workouts: [HKWorkout], routeIDs: Set<UUID>? = nil
    ) async throws -> WorkoutRouteRead {
        var routes: [HealthWorkoutRoute] = []
        var matchedRouteIDs = Set<UUID>()
        var warnings: [String] = []
        for workout in workouts {
            try Task.checkCancellation()
            let predicate = HKQuery.predicateForObjects(from: workout)
            let routeSamples: [HKSample]
            do {
                routeSamples = try await samples(
                    sampleType: HKSeriesType.workoutRoute(), predicate: predicate
                )
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                try Task.checkCancellation()
                warnings.append(workoutRouteWarning(error))
                continue
            }
            try Task.checkCancellation()
            for route in routeSamples.compactMap({ $0 as? HKWorkoutRoute }) {
                if let routeIDs {
                    guard routeIDs.contains(route.uuid) else { continue }
                }
                let locations: [CLLocation]
                do {
                    locations = try await workoutRouteLocations(route)
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    try Task.checkCancellation()
                    warnings.append(workoutRouteWarning(error))
                    continue
                }
                try Task.checkCancellation()
                guard locations.count <= WorkoutRouteLimits.maximumPointsPerExport else {
                    let limitError = HealthKitManagerError.workoutRoutePointLimitExceeded
                    warnings.append("Workout route skipped: \(limitError.localizedDescription)")
                    continue
                }
                let points = Self.workoutRoutePoints(from: locations)
                guard !points.isEmpty else {
                    warnings.append("Workout route has no readable locations yet.")
                    continue
                }
                routes.append(HealthWorkoutRoute(
                    routeID: "healthkit:\(route.uuid.uuidString)",
                    workoutID: "healthkit:\(workout.uuid.uuidString)",
                    startAt: route.startDate,
                    endAt: route.endDate,
                    sourceName: route.sourceRevision.source.name,
                    points: points
                ))
                matchedRouteIDs.insert(route.uuid)
            }
        }
        return (routes, matchedRouteIDs, warnings)
    }

    /// Orders route locations by time. HealthKit reports a negative accuracy, speed or course
    /// when the value is unknown, so those become nil instead of a misleading number.
    private static func workoutRoutePoints(
        from locations: [CLLocation]
    ) -> [HealthWorkoutRoutePoint] {
        assert(locations.count <= WorkoutRouteLimits.maximumPointsPerExport, "Route over limit.")
        let points = locations.sorted { $0.timestamp < $1.timestamp }.map { location in
            HealthWorkoutRoutePoint(
                t: location.timestamp,
                lat: location.coordinate.latitude,
                lon: location.coordinate.longitude,
                alt: location.altitude,
                hAcc: location.horizontalAccuracy >= 0 ? location.horizontalAccuracy : nil,
                vAcc: location.verticalAccuracy >= 0 ? location.verticalAccuracy : nil,
                speed: location.speed >= 0 ? location.speed : nil,
                course: location.course >= 0 ? location.course : nil
            )
        }
        assert(points.count == locations.count, "One point for each location.")
        return points
    }

    private func workoutRouteWarning(_ error: Error) -> String {
        "Workout route read failed: \(error.localizedDescription)"
    }

    private func workoutRouteLocations(_ route: HKWorkoutRoute) async throws -> [CLLocation] {
        let buffer = RouteLocationBuffer()
        let store = healthStore
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation {
                (continuation: CheckedContinuation<[CLLocation], Error>) in
                let query = HKWorkoutRouteQuery(route: route) { query, locations, done, error in
                    if let locations { buffer.append(locations) }
                    if let error {
                        store.stop(query)
                        buffer.finish(.failure(HealthKitManagerError.map(error)))
                    } else if done {
                        buffer.finish(.success(buffer.locations()))
                    }
                }
                guard buffer.start(query: query, store: store, continuation: continuation) else {
                    return
                }
                store.execute(query)
                if buffer.wasCancelled { store.stop(query) }
            }
        } onCancel: {
            buffer.cancel()
        }
    }

    private func samples(
        sampleType: HKSampleType, predicate: NSPredicate?
    ) async throws -> [HKSample] {
        if let sampleReader { return try await sampleReader(sampleType, predicate) }
        return try await withCheckedThrowingContinuation { continuation in
            let query = HKSampleQuery(
                sampleType: sampleType,
                predicate: predicate,
                limit: HKObjectQueryNoLimit,
                sortDescriptors: nil
            ) { _, samples, error in
                if let error {
                    continuation.resume(throwing: HealthKitManagerError.map(error))
                } else {
                    continuation.resume(returning: samples ?? [])
                }
            }
            healthStore.execute(query)
        }
    }

    private func anchoredSamples(
        type: HKSampleType,
        anchor: HKQueryAnchor?
    ) async throws -> ([HKSample], [HKDeletedObject], HKQueryAnchor?) {
        try await withCheckedThrowingContinuation { continuation in
            let query = HKAnchoredObjectQuery(
                type: type,
                predicate: nil,
                anchor: anchor,
                limit: HKObjectQueryNoLimit
            ) { _, samples, deletedObjects, newAnchor, error in
                if let error {
                    continuation.resume(throwing: HealthKitManagerError.map(error))
                } else {
                    continuation.resume(returning: (samples ?? [], deletedObjects ?? [], newAnchor))
                }
            }
            healthStore.execute(query)
        }
    }

    private func healthKitUpdateFrequency(for frequency: SyncFrequency) -> HKUpdateFrequency? {
        switch frequency {
        case .manualOnly:
            nil
        case .hourlyBestEffort:
            .hourly
        case .dailyBestEffort:
            .daily
        }
    }

    private func enableBackgroundDelivery(
        for sampleType: HKSampleType,
        frequency: HKUpdateFrequency
    ) async throws {
        try await withCheckedThrowingContinuation {
            (continuation: CheckedContinuation<Void, Error>) in
            healthStore.enableBackgroundDelivery(
                for: sampleType, frequency: frequency
            ) { success, error in
                if let error {
                    continuation.resume(throwing: error)
                } else if success {
                    continuation.resume()
                } else {
                    continuation.resume(throwing: HealthKitManagerError.healthDataUnavailable)
                }
            }
        }
    }

    private func disableBackgroundDelivery(for sampleType: HKSampleType) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            // The result is deliberately ignored: stopping is best effort, and no later step
            // depends on whether HealthKit disabled delivery for this type.
            healthStore.disableBackgroundDelivery(for: sampleType) { _, _ in
                continuation.resume()
            }
        }
    }

    private func statisticsCollection(
        for type: HealthDataType,
        quantityType: HKQuantityType,
        predicate: NSPredicate?,
        options: HKStatisticsOptions,
        anchorDate: Date,
        intervalComponents: DateComponents
    ) async throws -> HKStatisticsCollection {
        try await withCheckedThrowingContinuation { continuation in
            let query = HKStatisticsCollectionQuery(
                quantityType: quantityType,
                quantitySamplePredicate: predicate,
                options: options,
                anchorDate: anchorDate,
                intervalComponents: intervalComponents
            )
            query.initialResultsHandler = { _, collection, error in
                if let error {
                    continuation.resume(throwing: HealthKitManagerError.map(error))
                } else if let collection {
                    continuation.resume(returning: collection)
                } else {
                    continuation.resume(throwing: HealthKitManagerError.statisticsUnavailable(type))
                }
            }
            healthStore.execute(query)
        }
    }

    func convert(
        samples: [HKSample], as type: HealthDataType
    ) async throws -> HealthKitFetchResult {
        switch type {
        case .sleepAnalysis:
            let sleep = samples.compactMap { $0 as? HKCategorySample }.map { categorySample in
                sleepSampleDTO(from: categorySample)
            }
            assert(sleep.count <= samples.count, "Conversion never adds samples.")
            return HealthKitFetchResult(
                quantitySamples: [], categorySamples: [], sleepSamples: sleep, workoutSamples: []
            )
        case .workouts:
            var workouts: [HealthWorkoutSampleDTO] = []
            for case let workout as HKWorkout in samples {
                try Task.checkCancellation()
                let effortMetadata = try await workoutEffortMetadata(for: workout)
                workouts.append(workoutSample(from: workout, effortMetadata: effortMetadata))
            }
            assert(workouts.count <= samples.count, "Conversion never adds samples.")
            return HealthKitFetchResult(
                quantitySamples: [], categorySamples: [], sleepSamples: [], workoutSamples: workouts
            )
        default:
            if type.kind == .category {
                let categories = samples.compactMap { $0 as? HKCategorySample }
                    .map { categorySample in categorySampleDTO(from: categorySample, type: type) }
                assert(categories.count <= samples.count, "Conversion never adds samples.")
                return HealthKitFetchResult(
                    quantitySamples: [], categorySamples: categories, sleepSamples: [],
                    workoutSamples: []
                )
            }

            guard let unit = HealthKitTypeRegistry.preferredQuantityUnit(for: type) else {
                throw HealthKitManagerError.unsupportedType(type)
            }
            let quantities = samples.compactMap { $0 as? HKQuantitySample }.map { quantitySample in
                quantitySampleDTO(
                    from: quantitySample, type: type,
                    hkUnit: unit.hkUnit, sampleUnit: unit.sampleUnit
                )
            }
            assert(quantities.count <= samples.count, "Conversion never adds samples.")
            return HealthKitFetchResult(
                quantitySamples: quantities, categorySamples: [], sleepSamples: [],
                workoutSamples: []
            )
        }
    }

    private func sleepSampleDTO(from categorySample: HKCategorySample) -> HealthSleepSampleDTO {
        HealthSleepSampleDTO(
            uuid: categorySample.uuid,
            startAt: categorySample.startDate,
            endAt: categorySample.endDate,
            sourceName: categorySample.sourceRevision.source.name,
            sourceBundleIdentifier: categorySample.sourceRevision.source.bundleIdentifier,
            stage: sleepStageName(categorySample.value),
            metadata: metadata(from: categorySample)
        )
    }

    private func categorySampleDTO(
        from categorySample: HKCategorySample, type: HealthDataType
    ) -> HealthCategorySampleDTO {
        assert(type.kind == .category, "Only category types hold category samples.")
        return HealthCategorySampleDTO(
            uuid: categorySample.uuid,
            type: type,
            value: categorySample.value,
            valueLabel: categoryValueLabel(for: type, value: categorySample.value),
            startAt: categorySample.startDate,
            endAt: categorySample.endDate,
            sourceName: categorySample.sourceRevision.source.name,
            sourceBundleIdentifier: categorySample.sourceRevision.source.bundleIdentifier,
            metadata: metadata(from: categorySample)
        )
    }

    private func quantitySampleDTO(
        from quantitySample: HKQuantitySample, type: HealthDataType,
        hkUnit: HKUnit, sampleUnit: HealthSampleUnit
    ) -> HealthQuantitySampleDTO {
        assert(type.kind == .quantity, "Only quantity types hold quantity samples.")
        assert(type.preferredSampleUnit == sampleUnit, "Samples use the type's preferred unit.")
        return HealthQuantitySampleDTO(
            uuid: quantitySample.uuid,
            type: type,
            value: quantitySample.quantity.doubleValue(for: hkUnit),
            unit: sampleUnit,
            startAt: quantitySample.startDate,
            endAt: quantitySample.endDate,
            sourceName: quantitySample.sourceRevision.source.name,
            sourceBundleIdentifier: quantitySample.sourceRevision.source.bundleIdentifier,
            metadata: metadata(from: quantitySample)
        )
    }

    private func encodeAnchor(_ anchor: HKQueryAnchor) throws -> String {
        let data = try NSKeyedArchiver.archivedData(
            withRootObject: anchor, requiringSecureCoding: true
        )
        let cursor = data.base64EncodedString()
        assert(!cursor.isEmpty, "An archived anchor is never empty.")
        return cursor
    }

    private func decodeAnchor(_ value: String) throws -> HKQueryAnchor? {
        guard let data = Data(base64Encoded: value),
              let anchor = try NSKeyedUnarchiver.unarchivedObject(
                  ofClass: HKQueryAnchor.self, from: data
              ) else {
            throw HealthKitManagerError.missingAnchor
        }
        return anchor
    }

    private func metadata(from sample: HKSample) -> [String: String] {
        let filtered: [String: String] = sample.metadata?.reduce(into: [:]) { result, item in
            // Only HealthSync's statistics path writes aggregate provenance.
            guard item.key != "aggregation", !item.key.hasPrefix("aggregation_") else { return }
            result[item.key] = String(describing: item.value)
        } ?? [:]
        // Paired with aggregateSample, the one writer of this key.
        assert(filtered["aggregation"] == nil, "Sample metadata never claims to be an aggregate.")
        return filtered
    }

    func backfillAggregationStrategy(
        for type: HealthDataType, mode: BackfillDataMode
    ) -> BackfillQuantityAggregationStrategy? {
        guard type.kind == .quantity else { return nil }
        // Only these discrete measurements bypass aggregation. In particular,
        // cumulative types must retain HealthKit's device-overlap handling.
        if Self.backfillReadsRawSamples(type: type, mode: mode) { return nil }
        switch type {
        case .activeEnergy, .appleExerciseTime, .appleMoveTime, .appleStandTime, .basalEnergy,
             .distanceCrossCountrySkiing, .distanceCycling, .distanceDownhillSnowSports,
             .distancePaddleSports, .distanceRowing, .distanceSkatingSports, .distanceSwimming,
             .distanceWalkingRunning, .distanceWheelchair, .flightsClimbed, .nikeFuel, .pushCount,
             .stepCount, .swimmingStrokeCount,
             .dietaryBiotin, .dietaryCaffeine, .dietaryCalcium, .dietaryCarbohydrates,
             .dietaryChloride, .dietaryCholesterol, .dietaryChromium, .dietaryCopper,
             .dietaryEnergy, .dietaryFatMonounsaturated, .dietaryFatPolyunsaturated,
             .dietaryFatSaturated, .dietaryFat, .dietaryFiber, .dietaryFolate, .dietaryIodine,
             .dietaryIron, .dietaryMagnesium, .dietaryManganese, .dietaryMolybdenum,
             .dietaryNiacin, .dietaryPantothenicAcid, .dietaryPhosphorus, .dietaryPotassium,
             .dietaryProtein, .dietaryRiboflavin, .dietarySelenium, .dietarySodium,
             .dietarySugar, .dietaryThiamin, .dietaryVitaminA, .dietaryVitaminB12,
             .dietaryVitaminB6, .dietaryVitaminC, .dietaryVitaminD, .dietaryVitaminE,
             .dietaryVitaminK, .water, .dietaryZinc, .insulinDelivery,
             .numberOfAlcoholicBeverages, .numberOfTimesFallen, .timeInDaylight, .inhalerUsage:
            return .dailySum
        default:
            return .dailyAverage
        }
    }

    private func categoryValueLabel(for type: HealthDataType, value: Int) -> String {
        switch type {
        case .sleepAnalysis:
            sleepStageName(value)
        case .mindfulSession, .handwashingEvent, .toothbrushingEvent, .highHeartRateEvent,
             .irregularHeartRhythmEvent, .lowHeartRateEvent, .intermenstrualBleeding, .lactation,
             .pregnancy, .sexualActivity, .sleepApneaEvent:
            value == 0 ? "not_applicable" : String(value)
        default:
            String(value)
        }
    }

    static func aggregateRecordID(type: HealthDataType, day: Date, calendar: Calendar) -> String {
        "healthkit:aggregate:\(type.rawValue):\(localDayKey(for: day, calendar: calendar))"
    }

    private static func localDayKey(for date: Date, calendar: Calendar) -> String {
        let components = calendar.dateComponents([.year, .month, .day], from: date)
        let year = components.year ?? 0
        let month = components.month ?? 0
        let day = components.day ?? 0
        return String(format: "%04d-%02d-%02d", year, month, day)
    }

    private static func isoString(from date: Date) -> String {
        ISO8601DateFormatter().string(from: date)
    }

    private func sleepStageName(_ value: Int) -> String {
        switch HKCategoryValueSleepAnalysis(rawValue: value) {
        case .inBed:
            "in_bed"
        case .asleepUnspecified:
            "asleep_unspecified"
        case .asleepCore:
            "asleep_core"
        case .asleepDeep:
            "asleep_deep"
        case .asleepREM:
            "asleep_rem"
        case .awake:
            "awake"
        default:
            "unknown"
        }
    }

    private func workoutEffortMetadata(for workout: HKWorkout) async throws -> [String: String] {
        guard #available(iOS 18.0, *) else { return [:] }
        var result: [String: String] = [:]
        let predicate = HKQuery.predicateForWorkoutEffortSamplesRelated(
            workout: workout, activity: nil
        )
        for type: HealthDataType in [.workoutEffortScore, .estimatedWorkoutEffortScore] {
            let sampleType = HealthKitTypeRegistry.sampleType(for: type)
            guard let quantityType = sampleType as? HKQuantityType else { continue }
            do {
                try Task.checkCancellation()
                let effortSamples = try await samples(
                    sampleType: quantityType, predicate: predicate
                )
                let latest = effortSamples.compactMap { $0 as? HKQuantitySample }.max {
                    ($0.endDate, $0.startDate, $0.uuid.uuidString)
                        < ($1.endDate, $1.startDate, $1.uuid.uuidString)
                }
                result[type.rawValue] = latest.map {
                    String($0.quantity.doubleValue(for: .appleEffortScore()))
                }
            } catch {
                // A score the user has not shared is left out; the workout still syncs.
                if HealthKitReadErrorPolicy.shouldSkipType(error) { continue }
                if let error = error as? HKError, error.code == .errorAuthorizationDenied {
                    continue
                }
                throw error
            }
        }
        assert(result.count <= 2, "At most one value for each effort score type.")
        return result
    }

    func workoutSample(
        from workout: HKWorkout, effortMetadata: [String: String] = [:]
    ) -> HealthWorkoutSampleDTO {
        workoutSample(from: workout, effortMetadata: effortMetadata) { type, option in
            guard
                let quantityType = HealthKitTypeRegistry.sampleType(for: type) as? HKQuantityType,
                let unit = HealthKitTypeRegistry.preferredQuantityUnit(for: type)?.hkUnit
            else {
                return nil
            }
            let quantity: HKQuantity?
            if let workoutStatisticsReader {
                quantity = workoutStatisticsReader(workout, quantityType, option)
            } else {
                guard let statistics = workout.statistics(for: quantityType) else { return nil }
                switch option {
                case .cumulativeSum: quantity = statistics.sumQuantity()
                case .discreteAverage: quantity = statistics.averageQuantity()
                case .discreteMax: quantity = statistics.maximumQuantity()
                default: quantity = nil
                }
            }
            return quantity?.doubleValue(for: unit)
        }
    }

    func workoutSample(
        from workout: HKWorkout,
        effortMetadata: [String: String] = [:],
        quantityValue: (HealthDataType, HKStatisticsOptions) -> Double?
    ) -> HealthWorkoutSampleDTO {
        var workoutMetadata = metadata(from: workout)
        workoutMetadata["hk_workout_activity_type"] = String(workout.workoutActivityType.rawValue)
        let activeEnergy = quantityValue(.activeEnergy, .cumulativeSum)
            ?? workout.totalEnergyBurned?.doubleValue(for: .kilocalorie())
        let basalEnergy = quantityValue(.basalEnergy, .cumulativeSum)
        let totalEnergy = activeEnergy.flatMap { active in basalEnergy.map { active + $0 } }
        workoutMetadata["average_heart_rate_bpm"] = quantityValue(.heartRate, .discreteAverage)
            .map { String($0) }
        workoutMetadata["max_heart_rate_bpm"] = quantityValue(.heartRate, .discreteMax)
            .map { String($0) }
        let metsUnit = HKUnit(from: "kcal/kg*hr")
        let averageMETs = (workout.metadata?[HKMetadataKeyAverageMETs] as? HKQuantity)
            .flatMap { $0.is(compatibleWith: metsUnit) ? $0.doubleValue(for: metsUnit) : nil }
            ?? quantityValue(.physicalEffort, .discreteAverage)
        workoutMetadata["average_mets"] = averageMETs.map { String($0) }
        for type: HealthDataType in [.workoutEffortScore, .estimatedWorkoutEffortScore] {
            workoutMetadata[type.rawValue] = effortMetadata[type.rawValue]
                ?? quantityValue(type, .discreteAverage).map { String($0) }
        }
        var distance = workout.totalDistance?.doubleValue(for: .meter())
        if distance == nil {
            let distances: [HealthDataType] = [
                .distanceWalkingRunning, .distanceCycling, .distanceSwimming, .distanceWheelchair,
                .distanceCrossCountrySkiing, .distanceDownhillSnowSports, .distancePaddleSports,
                .distanceRowing, .distanceSkatingSports
            ]
            let values = distances.compactMap { quantityValue($0, .cumulativeSum) }
            if !values.isEmpty { distance = values.reduce(0, +) }
        }
        assert(workoutMetadata["hk_workout_activity_type"] != nil, "The raw type is always kept.")
        return HealthWorkoutSampleDTO(
            uuid: workout.uuid,
            activityType: activityName(workout.workoutActivityType),
            startAt: workout.startDate,
            endAt: workout.endDate,
            durationSeconds: workout.duration,
            totalEnergyKcal: totalEnergy,
            activeEnergyKcal: activeEnergy,
            distanceMeters: distance,
            sourceName: workout.sourceRevision.source.name,
            sourceBundleIdentifier: workout.sourceRevision.source.bundleIdentifier,
            metadata: workoutMetadata
        )
    }

    /// The backend's name for a workout activity. A type that HealthSync does not name yet keeps
    /// its raw value, so that a new activity still syncs without losing what it was.
    func activityName(_ type: HKWorkoutActivityType) -> String {
        if let name = Self.activityNameSinceIOS8(type) { return name }
        if let name = Self.activityNameSinceIOS10(type) { return name }
        return "hk_\(type.rawValue)"
    }

    private static func activityNameSinceIOS8(_ type: HKWorkoutActivityType) -> String? {
        switch type {
        case .americanFootball: return "americanFootball"
        case .archery: return "archery"
        case .australianFootball: return "australianFootball"
        case .badminton: return "badminton"
        case .baseball: return "baseball"
        case .basketball: return "basketball"
        case .bowling: return "bowling"
        case .boxing: return "boxing"
        case .climbing: return "climbing"
        case .cricket: return "cricket"
        case .crossTraining: return "crossTraining"
        case .curling: return "curling"
        case .cycling: return "cycling"
        case .dance: return "dance"
        case .danceInspiredTraining: return "danceInspiredTraining"
        case .elliptical: return "elliptical"
        case .equestrianSports: return "equestrianSports"
        case .fencing: return "fencing"
        case .fishing: return "fishing"
        case .functionalStrengthTraining: return "functionalStrengthTraining"
        case .golf: return "golf"
        case .gymnastics: return "gymnastics"
        case .handball: return "handball"
        case .hiking: return "hiking"
        case .hockey: return "hockey"
        case .hunting: return "hunting"
        case .lacrosse: return "lacrosse"
        case .martialArts: return "martialArts"
        case .mindAndBody: return "mindAndBody"
        case .mixedMetabolicCardioTraining: return "mixedMetabolicCardioTraining"
        case .paddleSports: return "paddleSports"
        case .play: return "play"
        case .preparationAndRecovery: return "preparationAndRecovery"
        case .racquetball: return "racquetball"
        case .rowing: return "rowing"
        case .rugby: return "rugby"
        case .running: return "running"
        case .sailing: return "sailing"
        case .skatingSports: return "skatingSports"
        case .snowSports: return "snowSports"
        case .soccer: return "soccer"
        case .softball: return "softball"
        case .squash: return "squash"
        case .stairClimbing: return "stairClimbing"
        case .surfingSports: return "surfingSports"
        case .swimming: return "swimming"
        case .tableTennis: return "tableTennis"
        case .tennis: return "tennis"
        case .trackAndField: return "trackAndField"
        case .traditionalStrengthTraining: return "traditionalStrengthTraining"
        case .volleyball: return "volleyball"
        case .walking: return "walking"
        case .waterFitness: return "waterFitness"
        case .waterPolo: return "waterPolo"
        case .waterSports: return "waterSports"
        case .wrestling: return "wrestling"
        case .yoga: return "yoga"
        case .other: return "other"
        default: return nil
        }
    }

    private static func activityNameSinceIOS10(_ type: HKWorkoutActivityType) -> String? {
        switch type {
        case .barre: return "barre"
        case .coreTraining: return "coreTraining"
        case .crossCountrySkiing: return "crossCountrySkiing"
        case .downhillSkiing: return "downhillSkiing"
        case .flexibility: return "flexibility"
        case .highIntensityIntervalTraining: return "highIntensityIntervalTraining"
        case .jumpRope: return "jumpRope"
        case .kickboxing: return "kickboxing"
        case .pilates: return "pilates"
        case .snowboarding: return "snowboarding"
        case .stairs: return "stairs"
        case .stepTraining: return "stepTraining"
        case .wheelchairWalkPace: return "wheelchairWalkPace"
        case .wheelchairRunPace: return "wheelchairRunPace"
        case .taiChi: return "taiChi"
        case .mixedCardio: return "mixedCardio"
        case .handCycling: return "handCycling"
        case .discSports: return "discSports"
        case .fitnessGaming: return "fitnessGaming"
        case .cardioDance: return "cardioDance"
        case .socialDance: return "socialDance"
        case .pickleball: return "pickleball"
        case .cooldown: return "cooldown"
        case .swimBikeRun: return "swimBikeRun"
        case .transition: return "transition"
        case .underwaterDiving: return "underwaterDiving"
        default: return nil
        }
    }
}
