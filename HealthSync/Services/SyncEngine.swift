import Foundation

// The sync engine moves queued health batches to the user's chosen destination. HealthKit reads
// produce batches, the store queues them durably in SQLite, and the engine uploads whole batches
// at its own pace. Uploads never leave a batch's destination, and every failure stays queued.

protocol BatchPersisting {
    func enqueueBatch(_ batch: SyncBatch) async throws
    func pendingBatches() async throws -> [SyncBatch]
    func markBatchUploaded(id: UUID, result: UploadResult) async throws
    func markBatchFailed(id: UUID, errorMessage: String, attemptedAt: Date) async throws
    func appendLog(_ log: SyncLogEntry) async throws
    func recordSyncAttempt(at date: Date) async throws
    func recordSyncSuccess(at date: Date) async throws
}

enum HistoryImportScope {
    /// Builds a key that changes whenever any input that shapes a history import changes, so a
    /// checkpoint saved for one import can never resume a different one.
    static func key(
        destination: String, types: Set<HealthDataType>, start: Date? = nil, end: Date? = nil,
        mode: String, includeWorkoutRoutes: Bool = false
    ) -> String {
        assert(!mode.isEmpty, "Every caller names the import mode.")
        let routesValue = includeWorkoutRoutes ? "routes-on" : "routes-off"
        var values = [mode, destination, routesValue, String(types.count)]
        values += types.map(\.rawValue).sorted()
        values.append(start.map { String($0.timeIntervalSince1970.bitPattern) } ?? "no-start")
        values.append(end.map { String($0.timeIntervalSince1970.bitPattern) } ?? "no-end")
        assert(values.count == types.count + 6, "The key holds four header values and two bounds.")
        // Each value is prefixed with its byte length, so no two lists of values share a key.
        return values.map { "\($0.utf8.count):\($0)" }.joined()
    }
}

enum SyncLogMessages {
    static func queued(_ payload: SyncPayload, destination: String) -> String {
        let counts = "\(payload.metrics.count) metrics, \(payload.workouts.count) workouts, "
            + "and \(payload.deletions.count) deletions"
        return "\(queuedPrefix)\(counts) for \(UploadConfiguration.host(of: destination))."
    }

    static func uploaded(_ batch: SyncBatch, result: UploadResult) -> String {
        let workspaceDetail = result.workspaceID.map { ", workspace \($0)" } ?? ""
        let exportID = batch.payload.exportID.uuidString
        let host = UploadConfiguration.host(of: batch.destination)
        let counts = "\(result.received) received, \(result.duplicates) duplicates, "
            + "\(result.deleted) deleted"
        return "\(uploadedPrefix)\(exportID) to \(host)\(workspaceDetail) (\(counts))."
    }

    private static let queuedPrefix = "Queued "
    private static let uploadedPrefix = "Uploaded batch "
    /// One upload holds about a hundred records; a server that claims far more isn't believed.
    private static let uploadedRecordsMax = 1_000_000

    static func isQueued(_ message: String) -> Bool { message.hasPrefix(queuedPrefix) }

    /// Reads back how many records an `uploaded` message counted, received and deleted, or `nil`
    /// for any other message. A test writes and reads every form of the message.
    static func uploadedRecordCount(in message: String) -> Int? {
        guard message.hasPrefix(uploadedPrefix) else { return nil }
        guard let counts = message.split(separator: "(").last else { return nil }
        let parts = counts.split(separator: ",").map { $0.split(separator: " ") }
        guard parts.count == 3 else { return nil }
        guard let received = parts[0].first.flatMap({ Int($0) }) else { return nil }
        guard let deleted = parts[2].first.flatMap({ Int($0) }) else { return nil }
        // The counts came from a server, so one out of bounds is refused rather than asserted.
        let valid = 0...uploadedRecordsMax
        guard valid.contains(received), valid.contains(deleted) else { return nil }
        return received + deleted
    }

    static func destinationMismatch(
        batch: SyncBatch, configuration: UploadConfiguration
    ) -> String {
        let exportID = batch.payload.exportID.uuidString
        let configuredHost = UploadConfiguration.host(of: configuration.destination)
        let queuedHost = UploadConfiguration.host(of: batch.destination)
        return "Did not upload batch \(exportID) to \(configuredHost): "
            + "it was queued for \(queuedHost)."
    }
}

struct SyncRunResult: Equatable {
    let uploadedCount: Int
    let failedCount: Int
    let messages: [String]
    var lastFailure: String? = nil
    var failureCategory: SyncDiagnosticFailureCategory? = nil

    static let empty = SyncRunResult(uploadedCount: 0, failedCount: 0, messages: [])
}

struct WorkoutRouteUploadResult: Equatable {
    let uploadedCount: Int
    let failureCategory: SyncDiagnosticFailureCategory?
}

actor SyncEngine {
    private static let workoutRoutesUnsupportedMessage =
        "Workout route sync is unavailable at this destination. Existing health sync continues; "
        + "route sync will retry after an app update."
    private static let workoutRouteRetryMessagePrefix = "Workout route upload is queued for retry: "

    private let store: BatchPersisting
    private let uploader: SyncUploading
    private let routeStore: WorkoutRouteBatchPersisting?
    private let routeUploader: WorkoutRouteUploading?
    private var isUploading = false
    private var isUploadingRoutes = false

    init(
        store: BatchPersisting,
        uploader: SyncUploading = APIClient(),
        routeStore: WorkoutRouteBatchPersisting? = nil,
        routeUploader: WorkoutRouteUploading? = nil
    ) {
        self.store = store
        self.uploader = uploader
        self.routeStore = routeStore
        self.routeUploader = routeUploader
    }

    @discardableResult
    func queue(payload: SyncPayload, destination: String) async throws -> SyncBatch {
        let batch = SyncBatch(payload: payload, destination: destination)
        assert(batch.destination == destination, "A batch keeps the destination it was queued for.")
        try await store.enqueueBatch(batch)
        let message = SyncLogMessages.queued(payload, destination: destination)
        try await store.appendLog(SyncLogEntry(level: .info, message: message))
        return batch
    }

    func queueWorkoutRoutes(
        _ routes: [HealthWorkoutRoute], deletedRouteIDs: [String] = [],
        configuration: UploadConfiguration
    ) async throws {
        guard let routeStore, !configuration.destination.isEmpty else { return }
        try Task.checkCancellation()
        let payloads = WorkoutRouteUploadPayload.make(
            routes: routes,
            deletedRouteIDs: deletedRouteIDs,
            deviceID: configuration.deviceID
        )
        try await routeStore.enqueueWorkoutRouteUploads(
            payloads,
            destination: configuration.destination,
            appVersion: configuration.workoutRouteCapabilityVersion
        )
    }

    @discardableResult
    func uploadPendingWorkoutRoutes(
        configuration: UploadConfiguration
    ) async throws -> WorkoutRouteUploadResult {
        guard !isUploadingRoutes, let routeStore, let routeUploader,
              !configuration.destination.isEmpty else {
            return WorkoutRouteUploadResult(uploadedCount: 0, failureCategory: nil)
        }
        isUploadingRoutes = true
        defer { isUploadingRoutes = false }
        var uploaded = 0
        var failureCategory: SyncDiagnosticFailureCategory?
        do {
            try Task.checkCancellation()
            let allowed = try await uploadPendingWorkoutRoutesStillAllowed(
                routeStore: routeStore, configuration: configuration
            )
            guard allowed else {
                return WorkoutRouteUploadResult(uploadedCount: 0, failureCategory: nil)
            }
            let batches = try await routeStore.pendingWorkoutRouteBatches(
                destination: configuration.destination
            )
            // The store returns a finite array, so the loop is bounded by its count.
            var deferred = Set<UUID>()
            batchLoop: for batch in batches {
                let export = batch.payload.exportID
                if deferred.contains(export) || (batch.retryAfter ?? .distantPast) > Date() {
                    deferred.insert(export)
                    failureCategory = .backend
                    continue
                }
                guard batch.destination == configuration.destination else { continue }
                try Task.checkCancellation()
                let stillAllowed = try await uploadPendingWorkoutRoutesStillAllowed(
                    routeStore: routeStore, configuration: configuration
                )
                guard stillAllowed else { break batchLoop }
                let outcome = try await uploadPendingWorkoutRoutesBatch(
                    batch, routeStore: routeStore, routeUploader: routeUploader,
                    configuration: configuration
                )
                switch outcome {
                case .uploaded:
                    uploaded += 1
                case .deferred:
                    deferred.insert(export)
                    failureCategory = .backend
                case .stopped:
                    break batchLoop
                case let .failed(category):
                    failureCategory = category
                    break batchLoop
                }
            }
            assert(uploaded <= batches.count, "Each queued route batch uploads at most once.")
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            try Task.checkCancellation()
            failureCategory = diagnosticFailureCategory(from: error)
            let message = safeMessage(from: error, token: configuration.token)
            // Logging is best effort: the batches stay queued, so the retry does not depend on it.
            try? await store.appendLog(SyncLogEntry(
                level: .error, message: Self.workoutRouteRetryMessagePrefix + message
            ))
        }
        assert(uploaded >= 0, "The uploaded count only grows.")
        return WorkoutRouteUploadResult(uploadedCount: uploaded, failureCategory: failureCategory)
    }

    /// Capability suppression pauses work. Revoked consent still clears it.
    private func uploadPendingWorkoutRoutesStillAllowed(
        routeStore: WorkoutRouteBatchPersisting, configuration: UploadConfiguration
    ) async throws -> Bool {
        let allowed = try await routeStore.shouldSyncWorkoutRoutes(
            destination: configuration.destination,
            appVersion: configuration.workoutRouteCapabilityVersion
        )
        if allowed {
            return true
        }
        if try await routeStore.areWorkoutRoutesSuppressed(
            destination: configuration.destination,
            appVersion: configuration.workoutRouteCapabilityVersion
        ) { return false }
        _ = try await routeStore.clearWorkoutRouteBatches(destination: configuration.destination)
        try await routeStore.clearWorkoutRouteAnchor(
            destination: configuration.destination,
            appVersion: configuration.workoutRouteCapabilityVersion
        )
        return false
    }

    /// Uploads one queued route batch. Errors from the upload and its bookkeeping are handled
    /// here; only cancellation and a failure to suppress route sync reach the caller.
    private func uploadPendingWorkoutRoutesBatch(
        _ batch: WorkoutRouteBatch, routeStore: WorkoutRouteBatchPersisting,
        routeUploader: WorkoutRouteUploading, configuration: UploadConfiguration
    ) async throws -> WorkoutRouteBatchOutcome {
        assert(batch.destination == configuration.destination, "The caller skips other batches.")
        do {
            try await store.recordSyncAttempt(at: Date())
            try await routeUploader.upload(routeBatch: batch, configuration: configuration)
            try Task.checkCancellation()
            let stillAllowed = try await uploadPendingWorkoutRoutesStillAllowed(
                routeStore: routeStore, configuration: configuration
            )
            guard stillAllowed else { return .stopped }
            try await routeStore.markWorkoutRouteBatchUploaded(id: batch.id)
            // The destination accepted the route batch and the store marked it uploaded, so the
            // success time is best effort: a failed write must not send the batch again.
            try? await store.recordSyncSuccess(at: Date())
            return .uploaded
        } catch let error as RouteAcknowledgementError {
            try Task.checkCancellation()
            let message = error.localizedDescription
            try await routeStore.markWorkoutRouteBatchFailed(
                id: batch.id, errorMessage: message, deferRetry: true
            )
            try? await store.appendLog(SyncLogEntry(level: .warning, message: message))
            return .deferred
        } catch APIClientError.routeEndpointUnsupported {
            try await routeStore.suppressWorkoutRoutes(
                destination: configuration.destination,
                appVersion: configuration.workoutRouteCapabilityVersion
            )
            // Logging is best effort: the suppression above already records the outcome.
            try? await store.appendLog(SyncLogEntry(
                level: .warning, message: Self.workoutRoutesUnsupportedMessage
            ))
            return .failed(.backend)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            try Task.checkCancellation()
            let message = safeMessage(from: error, token: configuration.token)
            // Both writes are best effort: the batch stays queued for retry either way.
            try? await routeStore.markWorkoutRouteBatchFailed(
                id: batch.id, errorMessage: message, deferRetry: false
            )
            try? await store.appendLog(SyncLogEntry(
                level: .error, message: Self.workoutRouteRetryMessagePrefix + message
            ))
            return .failed(diagnosticFailureCategory(from: error))
        }
    }

    func uploadPending(configuration: UploadConfiguration) async -> SyncRunResult {
        guard !isUploading else { return .empty }
        isUploading = true
        defer { isUploading = false }

        do {
            let pending = try await store.pendingBatches()
                .filter { $0.destination == configuration.destination }
            return await upload(batches: pending, configuration: configuration, attemptedAt: Date())
        } catch {
            let message = safeMessage(from: error, token: configuration.token)
            // Logging is best effort: the returned result already reports the failure.
            try? await store.appendLog(SyncLogEntry(level: .error, message: message))
            return SyncRunResult(
                uploadedCount: 0, failedCount: 1, messages: [message], lastFailure: message,
                failureCategory: diagnosticFailureCategory(from: error)
            )
        }
    }

    func uploadQueuedBatch(
        _ batch: SyncBatch, configuration: UploadConfiguration
    ) async -> SyncRunResult {
        await uploadQueuedBatches([batch], configuration: configuration, attemptedAt: Date())
    }

    func uploadQueuedBatches(
        _ batches: [SyncBatch], configuration: UploadConfiguration, attemptedAt: Date
    ) async -> SyncRunResult {
        guard !isUploading else { return .empty }
        isUploading = true
        defer { isUploading = false }

        return await upload(
            batches: batches, configuration: configuration, attemptedAt: attemptedAt
        )
    }

    private func upload(
        batches: [SyncBatch], configuration: UploadConfiguration, attemptedAt: Date
    ) async -> SyncRunResult {
        assert(isUploading, "Only uploadPending and uploadQueuedBatches start an upload.")
        do {
            guard !batches.isEmpty else { return .empty }

            var didRecordAttempt = false
            var tally = SyncUploadTally()
            // The caller passes a finite array, so the loop is bounded by its count.
            for batch in batches {
                if Task.isCancelled {
                    tally.recordCancelled()
                    break
                }
                guard !configuration.destination.isEmpty,
                      batch.destination == configuration.destination else {
                    let message = SyncLogMessages.destinationMismatch(
                        batch: batch, configuration: configuration
                    )
                    tally.recordFailure(message: message, category: .backend)
                    // Logging is best effort: the returned result already reports the mismatch.
                    try? await store.appendLog(SyncLogEntry(level: .error, message: message))
                    continue
                }
                if !didRecordAttempt {
                    try await store.recordSyncAttempt(at: Date())
                    didRecordAttempt = true
                }
                let shouldContinue = await uploadBatch(
                    batch, configuration: configuration, attemptedAt: attemptedAt, tally: &tally
                )
                guard shouldContinue else { break }
            }
            assert(tally.uploadedCount <= batches.count, "Each batch uploads at most once.")
            assert(tally.failedCount <= batches.count, "Each batch fails at most once.")
            return tally.result
        } catch {
            let message = safeMessage(from: error, token: configuration.token)
            // Logging is best effort: the returned result already reports the failure.
            try? await store.appendLog(SyncLogEntry(level: .error, message: message))
            return SyncRunResult(
                uploadedCount: 0, failedCount: 1, messages: [message], lastFailure: message,
                failureCategory: diagnosticFailureCategory(from: error)
            )
        }
    }

    /// Uploads one batch and records its outcome in the tally. Returns false when the upload was
    /// cancelled, because the run must then stop and leave the rest queued.
    private func uploadBatch(
        _ batch: SyncBatch, configuration: UploadConfiguration, attemptedAt: Date,
        tally: inout SyncUploadTally
    ) async -> Bool {
        assert(batch.destination == configuration.destination, "The caller skips other batches.")
        let result: UploadResult
        do {
            result = try await uploader.upload(batch: batch, configuration: configuration)
            // The result came from the network, so a rejection is an error, never an assertion.
            guard result.ok else { throw APIClientError.invalidResponse }
            try await store.markBatchUploaded(id: batch.id, result: result)
        } catch {
            if Self.isCancellation(error) {
                tally.recordCancelled()
                return false
            }
            let message = safeMessage(from: error, token: configuration.token)
            tally.recordFailure(message: message, category: diagnosticFailureCategory(from: error))
            // Both writes are best effort: the batch stays queued and the result reports it.
            try? await store.markBatchFailed(
                id: batch.id, errorMessage: message, attemptedAt: attemptedAt
            )
            try? await store.appendLog(SyncLogEntry(level: .error, message: message))
            return true
        }
        assert(result.ok, "Only an accepted batch reaches the success path.")

        // The destination accepted the batch and the store marked it uploaded. From here every
        // write is bookkeeping and best effort: a failed write must never count the batch as
        // failed too, because marking it failed would queue an accepted batch for another upload.
        let message = SyncLogMessages.uploaded(batch, result: result)
        tally.recordUploaded(message: message)
        try? await store.recordSyncSuccess(at: Date())
        try? await store.appendLog(SyncLogEntry(level: .success, message: message))
        return true
    }

    private static func isCancellation(_ error: Error) -> Bool {
        if error is CancellationError {
            return true
        }
        if let urlError = error as? URLError {
            return urlError.code == .cancelled
        }
        return false
    }

    private func safeMessage(from error: Error, token: String) -> String {
        var message: String
        if let apiError = error as? APIClientError {
            message = apiError.userMessage
        } else {
            message = error.localizedDescription
        }
        if !token.isEmpty {
            message = message.replacingOccurrences(of: token, with: "[redacted]")
        }
        return message
    }

    private func diagnosticFailureCategory(from error: Error) -> SyncDiagnosticFailureCategory {
        if let apiError = error as? APIClientError {
            switch apiError {
            case .authRejected, .missingToken:
                return .authentication
            case .transientFailure(_):
                return .network
            case .paymentRequired:
                return .payment
            case .noStorageDestination, .invalidBackendURL, .missingBackendURL,
                 .routeEndpointUnsupported, .serverRejected(_), .invalidResponse:
                return .backend
            }
        }
        if error is URLError { return .network }
        return .unknown
    }
}

/// The outcome of one route batch upload, which tells the caller whether to keep going.
private enum WorkoutRouteBatchOutcome {
    case uploaded
    case stopped
    case deferred
    case failed(SyncDiagnosticFailureCategory)
}

/// Counts the outcome of one upload run. Every count it adds also adds one message, so the
/// messages always match the counts.
private struct SyncUploadTally {
    static let cancelledMessage = "Sync cancelled. Queued uploads will retry."

    private(set) var uploadedCount = 0
    private(set) var failedCount = 0
    private(set) var messages: [String] = []
    private(set) var lastFailure: String?
    private(set) var lastFailureCategory: SyncDiagnosticFailureCategory?

    var result: SyncRunResult {
        assert(messages.count == uploadedCount + failedCount, "Each count has one message.")
        return SyncRunResult(
            uploadedCount: uploadedCount, failedCount: failedCount, messages: messages,
            lastFailure: lastFailure, failureCategory: lastFailureCategory
        )
    }

    mutating func recordUploaded(message: String) {
        assert(!message.isEmpty, "An upload always has a log message.")
        uploadedCount += 1
        messages.append(message)
        assert(messages.count == uploadedCount + failedCount, "Each count has one message.")
    }

    /// Records a cancellation as a failure but keeps the last failure category, because a
    /// cancellation says nothing about the destination.
    mutating func recordCancelled() {
        failedCount += 1
        lastFailure = Self.cancelledMessage
        messages.append(Self.cancelledMessage)
        assert(messages.count == uploadedCount + failedCount, "Each count has one message.")
    }

    mutating func recordFailure(message: String, category: SyncDiagnosticFailureCategory) {
        failedCount += 1
        lastFailure = message
        lastFailureCategory = category
        messages.append(message)
        assert(messages.count == uploadedCount + failedCount, "Each count has one message.")
    }
}

struct IncrementalSyncResult: Equatable {
    let foundData: Bool
    let acknowledgedUpload: Bool
}

actor IncrementalSyncRunner {
    /// The most records one queued batch holds. It matches the chunk size the store uses when it
    /// stages a history page, so every batch in the queue has the same upper bound.
    private static let batchRecordsMax = 100
    /// The most failed batches, and separately the most unattempted batches, one retry pass sends.
    private static let retryBatchesPerKindMax = 3
    /// How many days back the daily reconciliation reads recent samples again.
    private static let recentSamplesDaysCount = 3
    /// The share of the progress bar that staging the initial history fills.
    private static let historyProgressMax = 0.75
    /// The progress at which the initial import starts uploading staged batches.
    private static let initialUploadProgressStart = 0.8

    private let store: SQLiteLocalStore
    private let reader: HealthKitSyncReading
    private let engine: SyncEngine
    private let afterInitialPageStaged: (@Sendable () async throws -> Void)?

    init(
        store: SQLiteLocalStore,
        reader: HealthKitSyncReading,
        uploader: SyncUploading = APIClient(maxAttempts: 1),
        routeUploader: WorkoutRouteUploading? = APIClient(maxAttempts: 1),
        afterInitialPageStaged: (@Sendable () async throws -> Void)? = nil
    ) {
        self.store = store
        self.reader = reader
        self.engine = SyncEngine(
            store: store, uploader: uploader, routeStore: store, routeUploader: routeUploader
        )
        self.afterInitialPageStaged = afterInitialPageStaged
    }

    @discardableResult
    func run(
        types: Set<HealthDataType>, configuration: UploadConfiguration, now: Date = Date(),
        calendar: Calendar = .current, includeWorkoutRoutes: Bool = false,
        isInitialImport: Bool = false, requiresReadableHealthData: Bool = false,
        onProgress: (@MainActor @Sendable (Double) -> Void)? = nil
    ) async throws -> IncrementalSyncResult {
        try Task.checkCancellation()
        try await store.splitOversizedPendingBatches(maxRecords: Self.batchRecordsMax)
        var anchors = try await runLoadAnchors(types: types)
        var tally = IncrementalSyncTally()
        var routesEnabled = false
        if includeWorkoutRoutes && types.contains(.workouts) {
            routesEnabled = try await routeSyncEnabled(configuration: configuration)
        }
        // Without readable health data, queued routes wait for the run that can read it.
        if routesEnabled && !requiresReadableHealthData {
            try await runUploadRoutes(configuration: configuration, tally: &tally)
            routesEnabled = try await routeSyncEnabled(configuration: configuration)
        }
        let routeAnchor = try await runLoadRouteAnchor(
            routesEnabled: routesEnabled, configuration: configuration
        )
        var historyAnchors: [HealthDataType: String] = [:]
        if isInitialImport {
            historyAnchors = try await runStageInitialHistory(
                types: types, configuration: configuration, now: now, calendar: calendar,
                onProgress: onProgress, tally: &tally
            )
            anchors = historyAnchors
        }
        let reconciliationTypes = isInitialImport ? Set(historyAnchors.keys) : types
        let (result, batches) = try await runFetchAndQueue(
            types: reconciliationTypes, anchors: anchors, routeAnchor: routeAnchor,
            routesEnabled: routesEnabled, configuration: configuration, now: now,
            calendar: calendar, requiresReadableHealthData: requiresReadableHealthData
        )
        let routesFound = !result.fetchResult.workoutRoutes.isEmpty
            || !result.deletedRouteIDs.isEmpty
        tally.recordFound(!batches.isEmpty || routesFound)
        if !isInitialImport {
            try await runSaveAnchors(result.anchors, configuration: configuration)
        }
        let uploads = isInitialImport ? try await runStagedUploads(configuration) : batches
        try await runUploadNewBatches(
            uploads, isInitialImport: isInitialImport, configuration: configuration, now: now,
            onProgress: onProgress
        )
        tally.recordUploads(!uploads.isEmpty)
        if routesEnabled {
            try await runUploadRoutes(configuration: configuration, tally: &tally)
        }
        let recentUploaded = try await runReconcileRecentSamples(
            types: reconciliationTypes, configuration: configuration, now: now, calendar: calendar,
            requiresReadableHealthData: requiresReadableHealthData
        )
        tally.recordUploads(recentUploaded)
        if isInitialImport {
            let mergedAnchors = historyAnchors.merging(result.anchors) { _, latest in latest }
            try await runSaveAnchors(mergedAnchors, configuration: configuration)
        } else {
            let retriedPending = try await retryPending(configuration: configuration, now: now)
            tally.recordUploads(retriedPending)
        }
        await onProgress?(1)
        if let routeFailureCategory = tally.routeFailureCategory {
            throw BackfillSyncError.categorizedUploadFailed(routeFailureCategory)
        }
        return tally.result
    }

    /// Stages the whole HealthKit history before the first incremental read, and returns the
    /// anchors the history import reached.
    private func runStageInitialHistory(
        types: Set<HealthDataType>, configuration: UploadConfiguration, now: Date,
        calendar: Calendar, onProgress: (@MainActor @Sendable (Double) -> Void)?,
        tally: inout IncrementalSyncTally
    ) async throws -> [HealthDataType: String] {
        let history = try await stageInitialHistory(
            types: types, configuration: configuration, now: now, calendar: calendar,
            onProgress: onProgress
        )
        assert(history.anchors.count <= types.count, "Only requested types have anchors.")
        tally.recordUploads(history.uploadedRecords)
        return history.anchors
    }

    /// Reads what changed since the anchors and queues it. Returns the read and its batches.
    private func runFetchAndQueue(
        types: Set<HealthDataType>, anchors: [HealthDataType: String], routeAnchor: String?,
        routesEnabled: Bool, configuration: UploadConfiguration, now: Date, calendar: Calendar,
        requiresReadableHealthData: Bool
    ) async throws -> (result: HealthKitIncrementalResult, batches: [SyncBatch]) {
        let result = try await runFetchIncremental(
            types: types, anchors: anchors, routeAnchor: routeAnchor,
            routesEnabled: routesEnabled, configuration: configuration, now: now,
            requiresReadableHealthData: requiresReadableHealthData
        )
        try Task.checkCancellation()
        let batches = try await runQueueIncremental(
            result, routesEnabled: routesEnabled, configuration: configuration, now: now,
            calendar: calendar
        )
        return (result, batches)
    }

    /// Returns every batch queued for this destination, because the initial import uploads all
    /// the history it staged, not only the batches of the last read.
    private func runStagedUploads(
        _ configuration: UploadConfiguration
    ) async throws -> [SyncBatch] {
        try await store.pendingBatches().filter { $0.destination == configuration.destination }
    }

    /// Uploads queued route batches and records what they found and how they failed.
    private func runUploadRoutes(
        configuration: UploadConfiguration, tally: inout IncrementalSyncTally
    ) async throws {
        let routeUpload = try await engine.uploadPendingWorkoutRoutes(configuration: configuration)
        assert(routeUpload.uploadedCount >= 0, "Upload counts never go negative.")
        tally.recordUploads(routeUpload.uploadedCount > 0)
        tally.routeFailureCategory = routeUpload.failureCategory
    }

    private func runLoadAnchors(
        types: Set<HealthDataType>
    ) async throws -> [HealthDataType: String] {
        var anchors: [HealthDataType: String] = [:]
        // The set of types is finite and chosen by the app, so the loop is bounded by its count.
        for type in types {
            anchors[type] = try await store.loadAnchor(for: type)
        }
        assert(anchors.count <= types.count, "Only requested types have anchors.")
        return anchors
    }

    private func runLoadRouteAnchor(
        routesEnabled: Bool, configuration: UploadConfiguration
    ) async throws -> String? {
        guard routesEnabled else { return nil }
        return try await store.loadWorkoutRouteAnchor(
            destination: configuration.destination,
            appVersion: configuration.workoutRouteCapabilityVersion
        )
    }

    private func runFetchIncremental(
        types: Set<HealthDataType>, anchors: [HealthDataType: String], routeAnchor: String?,
        routesEnabled: Bool, configuration: UploadConfiguration, now: Date,
        requiresReadableHealthData: Bool
    ) async throws -> HealthKitIncrementalResult {
        if !routesEnabled {
            assert(routeAnchor == nil, "A route anchor is only loaded when routes sync.")
        }
        do {
            return try await reader.fetchIncremental(
                types: types,
                anchors: anchors,
                routeAnchor: routeAnchor,
                includeWorkoutRoutes: routesEnabled
            )
        } catch {
            try await runRetryAfterReadFailure(
                configuration: configuration, now: now,
                requiresReadableHealthData: requiresReadableHealthData
            )
            throw error
        }
    }

    /// Gives queued uploads a chance after a HealthKit read failed, then lets the caller rethrow
    /// the read error, which is the failure the user needs to see.
    private func runRetryAfterReadFailure(
        configuration: UploadConfiguration, now: Date, requiresReadableHealthData: Bool
    ) async throws {
        try Task.checkCancellation()
        if !requiresReadableHealthData {
            // The retry result is ignored on purpose: the read error is reported instead.
            _ = try? await retryPending(configuration: configuration, now: now)
        }
    }

    /// Logs route warnings, queues the fetched samples and persists fetched routes. Returns the
    /// batches it queued.
    private func runQueueIncremental(
        _ result: HealthKitIncrementalResult, routesEnabled: Bool,
        configuration: UploadConfiguration, now: Date, calendar: Calendar
    ) async throws -> [SyncBatch] {
        // HealthKit returns a finite array of warnings, so the loop is bounded by its count.
        for warning in result.fetchResult.workoutRouteWarnings {
            // Logging is best effort: a warning that cannot be logged must not stop the sync.
            try? await store.appendLog(SyncLogEntry(level: .warning, message: warning))
        }
        let batches = try await queue(
            result.fetchResult, deletions: result.deletions, configuration: configuration,
            range: SyncDateRange(start: now, end: now), timezone: calendar.timeZone.identifier
        )
        var canPersistRoutes = false
        if routesEnabled {
            canPersistRoutes = try await routeSyncEnabled(configuration: configuration)
        }
        if canPersistRoutes, let anchor = result.routeAnchor {
            let payloads = WorkoutRouteUploadPayload.make(
                routes: result.fetchResult.workoutRoutes,
                deletedRouteIDs: result.deletedRouteIDs, deviceID: configuration.deviceID
            )
            try Task.checkCancellation()
            try await store.stageRouteDelta(
                payloads, anchor: anchor, destination: configuration.destination,
                appVersion: configuration.workoutRouteCapabilityVersion
            )
        } else if canPersistRoutes {
            try await engine.queueWorkoutRoutes(
                result.fetchResult.workoutRoutes, deletedRouteIDs: result.deletedRouteIDs,
                configuration: configuration
            )
        }
        let routesUnchanged = result.fetchResult.workoutRoutes.isEmpty
            && result.deletedRouteIDs.isEmpty
        if batches.isEmpty && (!routesEnabled || routesUnchanged) {
            try await store.appendLog(SyncLogEntry(
                level: .info, message: HealthSyncUserMessages.noNewSamplesFound
            ))
        }
        return batches
    }

    private func runSaveAnchors(
        _ anchors: [HealthDataType: String], configuration: UploadConfiguration
    ) async throws {
        // The dictionary is keyed by the finite set of health types, so the loop is bounded.
        for (type, anchor) in anchors {
            try await store.saveAnchor(anchor, for: type, destination: configuration.destination)
        }
    }

    private func runUploadNewBatches(
        _ uploads: [SyncBatch], isInitialImport: Bool, configuration: UploadConfiguration,
        now: Date, onProgress: (@MainActor @Sendable (Double) -> Void)?
    ) async throws {
        // Local staging and recent-data reconciliation each count as one step.
        let totalSteps = Double(uploads.count + 2)
        assert(totalSteps >= 2, "There are always the two local steps.")
        let uploadProgressStart = Self.initialUploadProgressStart
        await onProgress?(isInitialImport ? uploadProgressStart : 1 / totalSteps)
        try await uploadNewBatches(uploads, configuration: configuration, now: now) { completed in
            let fraction = Double(completed + 1) / totalSteps
            await onProgress?(isInitialImport ? uploadProgressStart + fraction * 0.1 : fraction)
        }
    }

    /// Reads the last few days again once a day, because HealthKit can add samples to a day after
    /// its anchor moved past it. Returns whether it queued and uploaded anything.
    private func runReconcileRecentSamples(
        types: Set<HealthDataType>, configuration: UploadConfiguration, now: Date,
        calendar: Calendar, requiresReadableHealthData: Bool
    ) async throws -> Bool {
        let recentTypes = types.intersection([.stepCount, .sleepAnalysis, .workouts])
        guard !recentTypes.isEmpty else { return false }
        let claimed = try await store.claimDailyMaintenance(
            "recent_samples", now: now, calendar: calendar
        )
        guard claimed else { return false }
        guard let start = calendar.date(
            byAdding: .day, value: -Self.recentSamplesDaysCount, to: calendar.startOfDay(for: now)
        ) else {
            preconditionFailure("A calendar can always step back a few days from a start of day.")
        }
        assert(start <= now, "The reconciliation window ends now.")
        let recent: HealthKitFetchResult
        do {
            recent = try await reader.fetchSamples(types: recentTypes, start: start, end: now)
        } catch {
            try await runRetryAfterReadFailure(
                configuration: configuration, now: now,
                requiresReadableHealthData: requiresReadableHealthData
            )
            throw error
        }
        try Task.checkCancellation()
        let recentBatches = try await queue(
            recent, deletions: [], configuration: configuration,
            range: SyncDateRange(start: start, end: now), timezone: calendar.timeZone.identifier
        )
        try await uploadNewBatches(recentBatches, configuration: configuration, now: now)
        return !recentBatches.isEmpty
    }

    private func stageInitialHistory(
        types: Set<HealthDataType>, configuration: UploadConfiguration, now: Date,
        calendar: Calendar, onProgress: (@MainActor @Sendable (Double) -> Void)?
    ) async throws -> (anchors: [HealthDataType: String], uploadedRecords: Bool) {
        let scope = HistoryImportScope.key(
            destination: configuration.destination, types: types, mode: "initial"
        )
        var checkpoints = try await store.historyImportCheckpoints(scopeKey: scope)
        let orderedTypes = types.sorted { $0.rawValue < $1.rawValue }
        let total = Double(max(1, orderedTypes.count))
        var completedCount = orderedTypes.filter { checkpoints[$0.rawValue]?.isComplete == true }
            .count
        var completedAnchors: [HealthDataType: String] = [:]
        await onProgress?(Self.historyProgressMax * Double(completedCount) / total)

        let pending = await engine.uploadPending(configuration: configuration)
        try BackfillSync.validateNoUploadFailures(pending)
        var uploadedRecords = pending.uploadedCount > 0

        let dateRange = SyncDateRange(start: now, end: now)
        let timezone = calendar.timeZone.identifier
        // The set of types is finite and chosen by the app, so the loop is bounded by its count.
        // The reader bounds the pages of each type by the size of the HealthKit history.
        for type in orderedTypes {
            try Task.checkCancellation()
            if let checkpoint = checkpoints[type.rawValue], checkpoint.isComplete {
                completedAnchors[type] = checkpoint.anchor
                continue
            }
            let startingAnchor = try await stageInitialHistoryStartingAnchor(
                type: type, checkpoints: checkpoints, configuration: configuration
            )
            var pageCount = 0
            try await reader.forEachIncrementalPage(
                types: [type],
                anchors: startingAnchor.map { [type: $0] } ?? [:]
            ) { page in
                try Task.checkCancellation()
                pageCount += 1
                let updates = try await stageInitialHistoryPage(
                    page, startingAnchor: startingAnchor, checkpoints: checkpoints, scope: scope,
                    configuration: configuration, dateRange: dateRange, timezone: timezone
                )
                for update in updates { checkpoints[update.unit] = update }
                let pageUploaded = try await stageInitialHistoryUploadStaged(
                    configuration: configuration
                )
                uploadedRecords = uploadedRecords || pageUploaded
                let typeCompleted = page.completedTypes.contains(type)
                if typeCompleted {
                    completedCount += 1
                }
                await onProgress?(Self.stageInitialHistoryProgress(
                    completedCount: completedCount, pageCount: pageCount,
                    typeCompleted: typeCompleted, total: total
                ))
            }
            guard let checkpoint = checkpoints[type.rawValue], checkpoint.isComplete else {
                throw HealthKitManagerError.missingAnchor
            }
            completedAnchors[type] = checkpoint.anchor
        }
        assert(completedAnchors.count <= orderedTypes.count, "Only requested types complete.")
        await onProgress?(Self.historyProgressMax)
        return (completedAnchors, uploadedRecords)
    }

    /// Picks where the import of one type resumes: its own checkpoint first, then the global
    /// anchor, but only when that anchor was saved for this destination or for none.
    private func stageInitialHistoryStartingAnchor(
        type: HealthDataType, checkpoints: [String: HistoryImportCheckpoint],
        configuration: UploadConfiguration
    ) async throws -> String? {
        if let checkpointAnchor = checkpoints[type.rawValue]?.anchor {
            return checkpointAnchor
        }
        let globalAnchor = try await store.loadAnchor(for: type)
        let anchorDestination = try await store.loadAnchorDestination(for: type)
        if anchorDestination == nil {
            return globalAnchor
        } else if anchorDestination == configuration.destination {
            return globalAnchor
        } else {
            return nil
        }
    }

    /// Normalizes one HealthKit page and stages it with its checkpoints in one store
    /// transaction. Returns the checkpoints the page advanced.
    private func stageInitialHistoryPage(
        _ page: HealthKitHistoryPage, startingAnchor: String?,
        checkpoints: [String: HistoryImportCheckpoint], scope: String,
        configuration: UploadConfiguration, dateRange: SyncDateRange, timezone: String
    ) async throws -> [HistoryImportCheckpoint] {
        let payload = try HealthNormalizer().payload(
            deviceID: configuration.deviceID,
            dateRange: dateRange,
            timezone: timezone,
            quantitySamples: page.fetchResult.quantitySamples,
            sleepSamples: page.fetchResult.sleepSamples,
            categorySamples: page.fetchResult.categorySamples,
            workoutSamples: page.fetchResult.workoutSamples,
            deletions: page.deletions
        )
        // The page comes from HealthKit, so a page without progress is an error, not an assertion.
        let units = Set(page.anchors.keys).union(page.completedTypes)
        guard !units.isEmpty else { throw HealthKitManagerError.missingAnchor }
        let updates = units.map { unit in
            HistoryImportCheckpoint(
                unit: unit.rawValue,
                anchor: page.anchors[unit] ?? checkpoints[unit.rawValue]?.anchor ?? startingAnchor,
                isComplete: page.completedTypes.contains(unit)
            )
        }
        assert(updates.count == units.count, "Each unit gets exactly one checkpoint.")
        _ = try await store.stageHistoryImportPage(
            payload, destination: configuration.destination, scopeKey: scope, checkpoints: updates
        )
        if !payload.isEmpty {
            let message = SyncLogMessages.queued(payload, destination: configuration.destination)
            try await store.appendLog(SyncLogEntry(level: .info, message: message))
        }
        return updates
    }

    /// Uploads what the last page staged. Returns whether anything uploaded.
    private func stageInitialHistoryUploadStaged(
        configuration: UploadConfiguration
    ) async throws -> Bool {
        try await afterInitialPageStaged?()
        try Task.checkCancellation()
        let uploaded = await engine.uploadPending(configuration: configuration)
        try Task.checkCancellation()
        try BackfillSync.validateNoUploadFailures(uploaded)
        assert(uploaded.uploadedCount >= 0, "Upload counts never go negative.")
        return uploaded.uploadedCount > 0
    }

    /// Computes the progress of staging the initial history. A type that is still importing
    /// counts a tenth per page, up to nine tenths, so the bar moves without reaching the next type.
    private static func stageInitialHistoryProgress(
        completedCount: Int, pageCount: Int, typeCompleted: Bool, total: Double
    ) -> Double {
        assert(pageCount >= 1, "Progress is reported after a page.")
        assert(total >= 1, "The total counts at least one type.")
        let partial = typeCompleted ? 0 : min(0.9, Double(pageCount) * 0.1)
        let progress = Self.historyProgressMax * min(1, (Double(completedCount) + partial) / total)
        assert(progress >= 0, "Progress never goes negative.")
        return progress
    }

    @discardableResult
    func retryPendingUploads(
        configuration: UploadConfiguration, now: Date = Date()
    ) async throws -> Bool {
        try Task.checkCancellation()
        try await store.splitOversizedPendingBatches(maxRecords: Self.batchRecordsMax)
        let uploaded = try await retryPending(configuration: configuration, now: now)
        if try await routeSyncEnabled(configuration: configuration) {
            let routeUpload = try await engine.uploadPendingWorkoutRoutes(
                configuration: configuration
            )
            if let failureCategory = routeUpload.failureCategory {
                throw BackfillSyncError.categorizedUploadFailed(failureCategory)
            }
            return uploaded || routeUpload.uploadedCount > 0
        }
        return uploaded
    }

    func retryAllPending(configuration: UploadConfiguration) async throws -> SyncRunResult {
        try Task.checkCancellation()
        try await store.splitOversizedPendingBatches(maxRecords: Self.batchRecordsMax)
        let result = await engine.uploadPending(configuration: configuration)
        var routeMessages: [String] = []
        var uploadedCount = result.uploadedCount
        var failedCount = result.failedCount
        var lastFailure = result.lastFailure
        var failureCategory = result.failureCategory
        if try await routeSyncEnabled(configuration: configuration) {
            let routeUploads = try await engine.uploadPendingWorkoutRoutes(
                configuration: configuration
            )
            uploadedCount += routeUploads.uploadedCount
            if routeUploads.uploadedCount > 0 {
                routeMessages.append("Uploaded \(routeUploads.uploadedCount) workout route parts.")
            }
            let pendingRoutes = try await store.pendingWorkoutRouteBatches(
                destination: configuration.destination
            )
            if routeUploads.failureCategory != nil || !pendingRoutes.isEmpty {
                failedCount += 1
                let category = routeUploads.failureCategory ?? failureCategory ?? .backend
                let message = category.userMessage
                lastFailure = message
                failureCategory = category
                routeMessages.append(message)
            }
        }
        assert(uploadedCount >= result.uploadedCount, "Route uploads only add to the count.")
        assert(failedCount >= result.failedCount, "Route failures only add to the count.")
        return SyncRunResult(
            uploadedCount: uploadedCount,
            failedCount: failedCount,
            messages: result.messages + routeMessages,
            lastFailure: lastFailure,
            failureCategory: failureCategory
        )
    }

    private func routeSyncEnabled(configuration: UploadConfiguration) async throws -> Bool {
        try await store.shouldSyncWorkoutRoutes(
            destination: configuration.destination,
            appVersion: configuration.workoutRouteCapabilityVersion
        )
    }

    private func queue(
        _ samples: HealthKitFetchResult, deletions: [HealthRecordDeletion],
        configuration: UploadConfiguration, range: SyncDateRange, timezone: String
    ) async throws -> [SyncBatch] {
        let payload = try HealthNormalizer().payload(
            deviceID: configuration.deviceID, dateRange: range, timezone: timezone,
            quantitySamples: samples.quantitySamples, sleepSamples: samples.sleepSamples,
            categorySamples: samples.categorySamples, workoutSamples: samples.workoutSamples,
            deletions: deletions
        )
        guard !payload.isEmpty else { return [] }
        try Task.checkCancellation()
        let batches = try await store.enqueuePayloadChunks(
            payload, destination: configuration.destination, maxRecords: Self.batchRecordsMax
        )
        assert(!batches.isEmpty, "A payload with records fills at least one batch.")
        try await store.appendLog(SyncLogEntry(
            level: .info,
            message: SyncLogMessages.queued(payload, destination: configuration.destination)
        ))
        return batches
    }

    private func uploadNewBatches(
        _ batches: [SyncBatch], configuration: UploadConfiguration, now: Date,
        didUpload: ((Int) async -> Void)? = nil
    ) async throws {
        do {
            // The caller passes a finite array, so the loop is bounded by its count.
            for (index, batch) in batches.enumerated() {
                try await upload([batch], configuration: configuration, now: now)
                await didUpload?(index + 1)
            }
        } catch {
            try Task.checkCancellation()
            // Keep the remainder of the new export queued and give existing failures a retry
            // opportunity. The retry result is ignored on purpose: the upload error is reported.
            _ = try? await retryPending(
                configuration: configuration, now: now, createdBefore: batches.first?.createdAt
            )
            throw error
        }
    }

    private func upload(
        _ batches: [SyncBatch], configuration: UploadConfiguration, now: Date
    ) async throws {
        guard !batches.isEmpty else { return }
        try Task.checkCancellation()
        let result = await engine.uploadQueuedBatches(
            batches, configuration: configuration, attemptedAt: now
        )
        try Task.checkCancellation()
        try BackfillSync.validateUpload(result)
    }

    @discardableResult
    private func retryPending(
        configuration: UploadConfiguration, now: Date, createdBefore: Date? = nil
    ) async throws -> Bool {
        let failed = try await store.pendingRetries(
            destination: configuration.destination, failed: true, now: now,
            createdBefore: createdBefore, limit: Self.retryBatchesPerKindMax
        )
        let unattempted = try await store.pendingRetries(
            destination: configuration.destination, failed: false, now: now,
            createdBefore: createdBefore, limit: Self.retryBatchesPerKindMax
        )
        let batches = unattempted + failed
        // Our own query applies the limit, so this checks our code rather than stored data.
        assert(batches.count <= 2 * Self.retryBatchesPerKindMax, "The store honours the limit.")
        try await upload(batches, configuration: configuration, now: now)
        return !batches.isEmpty
    }
}

/// Collects what one incremental run found and uploaded. An upload always counts as found data,
/// so the result never acknowledges an upload without data.
private struct IncrementalSyncTally {
    private(set) var foundData = false
    private(set) var acknowledgedUpload = false
    var routeFailureCategory: SyncDiagnosticFailureCategory?

    var result: IncrementalSyncResult {
        if acknowledgedUpload {
            assert(foundData, "An acknowledged upload always found data.")
        }
        return IncrementalSyncResult(foundData: foundData, acknowledgedUpload: acknowledgedUpload)
    }

    mutating func recordFound(_ found: Bool) {
        if found {
            foundData = true
        }
    }

    mutating func recordUploads(_ uploaded: Bool) {
        if uploaded {
            foundData = true
            acknowledgedUpload = true
            assert(foundData, "Recording an upload records found data.")
        }
    }
}
