import Foundation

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
    static func key(
        destination: String, types: Set<HealthDataType>, start: Date? = nil, end: Date? = nil, mode: String,
        includeWorkoutRoutes: Bool = false
    ) -> String {
        var values = [mode, destination, includeWorkoutRoutes ? "routes-on" : "routes-off", String(types.count)] + types.map(\.rawValue).sorted()
        values.append(start.map { String($0.timeIntervalSince1970.bitPattern) } ?? "no-start")
        values.append(end.map { String($0.timeIntervalSince1970.bitPattern) } ?? "no-end")
        return values.map { "\($0.utf8.count):\($0)" }.joined()
    }
}

enum SyncLogMessages {
    static func queued(_ payload: SyncPayload, destination: String) -> String {
        "Queued \(payload.metrics.count) metrics, \(payload.workouts.count) workouts, and \(payload.deletions.count) deletions for \(UploadConfiguration.host(of: destination))."
    }

    static func uploaded(_ batch: SyncBatch, result: UploadResult) -> String {
        let workspaceDetail = result.workspaceID.map { ", workspace \($0)" } ?? ""
        return "Uploaded batch \(batch.payload.exportID.uuidString) to \(UploadConfiguration.host(of: batch.destination))\(workspaceDetail) (\(result.received) received, \(result.duplicates) duplicates, \(result.deleted) deleted)."
    }

    static func destinationMismatch(batch: SyncBatch, configuration: UploadConfiguration) -> String {
        "Did not upload batch \(batch.payload.exportID.uuidString) to \(UploadConfiguration.host(of: configuration.destination)): it was queued for \(UploadConfiguration.host(of: batch.destination))."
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
        try await store.enqueueBatch(batch)
        try await store.appendLog(SyncLogEntry(level: .info, message: SyncLogMessages.queued(payload, destination: destination)))
        return batch
    }

    func queueWorkoutRoutes(
        _ routes: [HealthWorkoutRoute], deletedRouteIDs: [String] = [], configuration: UploadConfiguration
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
    func uploadPendingWorkoutRoutes(configuration: UploadConfiguration) async throws -> WorkoutRouteUploadResult {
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
            guard try await routeStore.shouldSyncWorkoutRoutes(
                destination: configuration.destination,
                appVersion: configuration.workoutRouteCapabilityVersion
            ) else {
                _ = try await routeStore.clearWorkoutRouteBatches(destination: configuration.destination)
                try await routeStore.clearWorkoutRouteAnchor(
                    destination: configuration.destination,
                    appVersion: configuration.workoutRouteCapabilityVersion
                )
                return WorkoutRouteUploadResult(uploadedCount: 0, failureCategory: nil)
            }
            let batches = try await routeStore.pendingWorkoutRouteBatches(destination: configuration.destination)
            for batch in batches {
                guard batch.destination == configuration.destination else { continue }
                try Task.checkCancellation()
                guard try await routeStore.shouldSyncWorkoutRoutes(
                    destination: configuration.destination,
                    appVersion: configuration.workoutRouteCapabilityVersion
                ) else {
                    _ = try await routeStore.clearWorkoutRouteBatches(destination: configuration.destination)
                    try await routeStore.clearWorkoutRouteAnchor(
                        destination: configuration.destination,
                        appVersion: configuration.workoutRouteCapabilityVersion
                    )
                    break
                }
                do {
                    try await store.recordSyncAttempt(at: Date())
                    try await routeUploader.upload(routeBatch: batch, configuration: configuration)
                    try Task.checkCancellation()
                    guard try await routeStore.shouldSyncWorkoutRoutes(
                        destination: configuration.destination,
                        appVersion: configuration.workoutRouteCapabilityVersion
                    ) else {
                        _ = try await routeStore.clearWorkoutRouteBatches(destination: configuration.destination)
                        try await routeStore.clearWorkoutRouteAnchor(
                            destination: configuration.destination,
                            appVersion: configuration.workoutRouteCapabilityVersion
                        )
                        break
                    }
                    try await store.recordSyncSuccess(at: Date())
                    try await routeStore.markWorkoutRouteBatchUploaded(id: batch.id)
                    uploaded += 1
                } catch APIClientError.routeEndpointUnsupported {
                    failureCategory = .backend
                    try await routeStore.suppressWorkoutRoutes(
                        destination: configuration.destination,
                        appVersion: configuration.workoutRouteCapabilityVersion
                    )
                    try? await store.appendLog(SyncLogEntry(
                        level: .warning,
                        message: "Workout route sync is unavailable at this destination. Existing health sync continues; route sync will retry after an app update."
                    ))
                    break
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    try Task.checkCancellation()
                    failureCategory = diagnosticFailureCategory(from: error)
                    let message = safeMessage(from: error, token: configuration.token)
                    try? await routeStore.markWorkoutRouteBatchFailed(id: batch.id, errorMessage: message)
                    try? await store.appendLog(SyncLogEntry(
                        level: .error,
                        message: "Workout route upload is queued for retry: \(message)"
                    ))
                    break
                }
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            try Task.checkCancellation()
            failureCategory = diagnosticFailureCategory(from: error)
            let message = safeMessage(from: error, token: configuration.token)
            try? await store.appendLog(SyncLogEntry(level: .error, message: "Workout route upload is queued for retry: \(message)"))
        }
        return WorkoutRouteUploadResult(uploadedCount: uploaded, failureCategory: failureCategory)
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
            try? await store.appendLog(SyncLogEntry(level: .error, message: message))
            return SyncRunResult(
                uploadedCount: 0, failedCount: 1, messages: [message], lastFailure: message,
                failureCategory: diagnosticFailureCategory(from: error)
            )
        }
    }

    func uploadQueuedBatch(_ batch: SyncBatch, configuration: UploadConfiguration) async -> SyncRunResult {
        await uploadQueuedBatches([batch], configuration: configuration, attemptedAt: Date())
    }

    func uploadQueuedBatches(_ batches: [SyncBatch], configuration: UploadConfiguration, attemptedAt: Date) async -> SyncRunResult {
        guard !isUploading else { return .empty }
        isUploading = true
        defer { isUploading = false }

        return await upload(batches: batches, configuration: configuration, attemptedAt: attemptedAt)
    }

    private func upload(batches: [SyncBatch], configuration: UploadConfiguration, attemptedAt: Date) async -> SyncRunResult {
        do {
            guard !batches.isEmpty else { return .empty }

            var didRecordAttempt = false
            var uploaded = 0
            var failed = 0
            var messages: [String] = []
            var lastFailure: String?
            var lastFailureCategory: SyncDiagnosticFailureCategory?

            for batch in batches {
                if Task.isCancelled {
                    failed += 1
                    let message = "Sync cancelled. Queued uploads will retry."
                    lastFailure = message
                    messages.append(message)
                    break
                }
                guard !configuration.destination.isEmpty, batch.destination == configuration.destination else {
                    failed += 1
                    let message = SyncLogMessages.destinationMismatch(batch: batch, configuration: configuration)
                    lastFailure = message
                    lastFailureCategory = .backend
                    messages.append(message)
                    try? await store.appendLog(SyncLogEntry(level: .error, message: message))
                    continue
                }
                if !didRecordAttempt {
                    try await store.recordSyncAttempt(at: Date())
                    didRecordAttempt = true
                }
                do {
                    let result = try await uploader.upload(batch: batch, configuration: configuration)
                    guard result.ok else { throw APIClientError.invalidResponse }
                    try await store.markBatchUploaded(id: batch.id, result: result)
                    try await store.recordSyncSuccess(at: Date())
                    uploaded += 1
                    let message = SyncLogMessages.uploaded(batch, result: result)
                    messages.append(message)
                    try await store.appendLog(SyncLogEntry(level: .success, message: message))
                } catch {
                    if error is CancellationError || (error as? URLError)?.code == .cancelled {
                        failed += 1
                        let message = "Sync cancelled. Queued uploads will retry."
                        lastFailure = message
                        messages.append(message)
                        break
                    }
                    failed += 1
                    let message = safeMessage(from: error, token: configuration.token)
                    lastFailure = message
                    lastFailureCategory = diagnosticFailureCategory(from: error)
                    messages.append(message)
                    try? await store.markBatchFailed(id: batch.id, errorMessage: message, attemptedAt: attemptedAt)
                    try? await store.appendLog(SyncLogEntry(level: .error, message: message))
                }
            }

            return SyncRunResult(
                uploadedCount: uploaded, failedCount: failed, messages: messages,
                lastFailure: lastFailure, failureCategory: lastFailureCategory
            )
        } catch {
            let message = safeMessage(from: error, token: configuration.token)
            try? await store.appendLog(SyncLogEntry(level: .error, message: message))
            return SyncRunResult(
                uploadedCount: 0, failedCount: 1, messages: [message], lastFailure: message,
                failureCategory: diagnosticFailureCategory(from: error)
            )
        }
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
            case .noStorageDestination, .invalidBackendURL, .missingBackendURL,
                 .routeEndpointUnsupported, .serverRejected(_), .invalidResponse:
                return .backend
            }
        }
        if error is URLError { return .network }
        return .unknown
    }
}

struct IncrementalSyncResult: Equatable {
    let foundData: Bool
    let acknowledgedUpload: Bool
}

actor IncrementalSyncRunner {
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
        self.engine = SyncEngine(store: store, uploader: uploader, routeStore: store, routeUploader: routeUploader)
        self.afterInitialPageStaged = afterInitialPageStaged
    }

    @discardableResult
    func run(
        types: Set<HealthDataType>, configuration: UploadConfiguration, now: Date = Date(), calendar: Calendar = .current,
        includeWorkoutRoutes: Bool = false, isInitialImport: Bool = false, requiresReadableHealthData: Bool = false,
        onProgress: (@MainActor @Sendable (Double) -> Void)? = nil
    ) async throws -> IncrementalSyncResult {
        try Task.checkCancellation()
        try await store.splitOversizedPendingBatches(maxRecords: 100)
        var anchors: [HealthDataType: String] = [:]
        for type in types {
            anchors[type] = try await store.loadAnchor(for: type)
        }
        var foundData = false
        var acknowledgedUpload = false
        var routeFailureCategory: SyncDiagnosticFailureCategory?
        var routesEnabled = includeWorkoutRoutes && types.contains(.workouts)
        if routesEnabled {
            routesEnabled = try await store.shouldSyncWorkoutRoutes(
                destination: configuration.destination,
                appVersion: configuration.workoutRouteCapabilityVersion
            )
        }
        if routesEnabled && !requiresReadableHealthData {
            let routeUpload = try await engine.uploadPendingWorkoutRoutes(configuration: configuration)
            foundData = routeUpload.uploadedCount > 0
            acknowledgedUpload = foundData
            routeFailureCategory = routeUpload.failureCategory
            routesEnabled = try await store.shouldSyncWorkoutRoutes(
                destination: configuration.destination,
                appVersion: configuration.workoutRouteCapabilityVersion
            )
        }
        let routeAnchor = routesEnabled
            ? try await store.loadWorkoutRouteAnchor(destination: configuration.destination, appVersion: configuration.workoutRouteCapabilityVersion)
            : nil
        var reconciliationTypes = types
        var historyAnchors: [HealthDataType: String] = [:]
        if isInitialImport {
            let history = try await stageInitialHistory(
                types: types, configuration: configuration, now: now, calendar: calendar, onProgress: onProgress
            )
            historyAnchors = history.anchors
            foundData = foundData || history.uploadedRecords
            acknowledgedUpload = acknowledgedUpload || history.uploadedRecords
            reconciliationTypes = Set(historyAnchors.keys)
            anchors = historyAnchors
        }
        let result: HealthKitIncrementalResult
        do {
            result = try await reader.fetchIncremental(
                types: reconciliationTypes,
                anchors: anchors,
                routeAnchor: routeAnchor,
                includeWorkoutRoutes: routesEnabled
            )
        } catch {
            try Task.checkCancellation()
            if !requiresReadableHealthData {
                _ = try? await retryPending(configuration: configuration, now: now)
            }
            throw error
        }
        try Task.checkCancellation()
        for warning in result.fetchResult.workoutRouteWarnings {
            try? await store.appendLog(SyncLogEntry(level: .warning, message: warning))
        }
        let batches = try await queue(result.fetchResult, deletions: result.deletions, configuration: configuration,
            range: SyncDateRange(start: now, end: now), timezone: calendar.timeZone.identifier)
        foundData = foundData || !batches.isEmpty || !result.fetchResult.workoutRoutes.isEmpty || !result.deletedRouteIDs.isEmpty
        let canPersistRoutes: Bool
        if routesEnabled {
            canPersistRoutes = try await store.shouldSyncWorkoutRoutes(
                destination: configuration.destination,
                appVersion: configuration.workoutRouteCapabilityVersion
            )
        } else {
            canPersistRoutes = false
        }
        if canPersistRoutes {
            try await engine.queueWorkoutRoutes(result.fetchResult.workoutRoutes, deletedRouteIDs: result.deletedRouteIDs, configuration: configuration)
            if let routeAnchor = result.routeAnchor {
                try Task.checkCancellation()
                try await store.saveWorkoutRouteAnchor(routeAnchor, destination: configuration.destination, appVersion: configuration.workoutRouteCapabilityVersion)
            }
        }
        if batches.isEmpty && (!routesEnabled || (result.fetchResult.workoutRoutes.isEmpty && result.deletedRouteIDs.isEmpty)) {
            try await store.appendLog(SyncLogEntry(level: .info, message: HealthSyncUserMessages.noNewSamplesFound))
        }
        if !isInitialImport {
            for (type, anchor) in result.anchors {
                try await store.saveAnchor(anchor, for: type, destination: configuration.destination)
            }
        }
        let uploads = isInitialImport
            ? try await store.pendingBatches().filter { $0.destination == configuration.destination }
            : batches
        foundData = foundData || !uploads.isEmpty
        // Local staging and recent-data reconciliation each count as one step.
        let totalSteps = Double(uploads.count + 2)
        await onProgress?(isInitialImport ? 0.8 : 1 / totalSteps)
        try await uploadNewBatches(uploads, configuration: configuration, now: now) { completed in
            await onProgress?(isInitialImport ? 0.8 + Double(completed + 1) / totalSteps * 0.1 : Double(completed + 1) / totalSteps)
        }
        acknowledgedUpload = acknowledgedUpload || !uploads.isEmpty
        if routesEnabled {
            let routeUpload = try await engine.uploadPendingWorkoutRoutes(configuration: configuration)
            foundData = foundData || routeUpload.uploadedCount > 0
            acknowledgedUpload = acknowledgedUpload || routeUpload.uploadedCount > 0
            routeFailureCategory = routeUpload.failureCategory
        }

        let recentTypes = reconciliationTypes.intersection([.stepCount, .sleepAnalysis, .workouts])
        if !recentTypes.isEmpty,
           try await store.claimDailyMaintenance("recent_samples", now: now, calendar: calendar) {
            let start = calendar.date(byAdding: .day, value: -3, to: calendar.startOfDay(for: now))!
            let recent: HealthKitFetchResult
            do {
                recent = try await reader.fetchSamples(types: recentTypes, start: start, end: now)
            } catch {
                try Task.checkCancellation()
                if !requiresReadableHealthData {
                    _ = try? await retryPending(configuration: configuration, now: now)
                }
                throw error
            }
            try Task.checkCancellation()
            let recentBatches = try await queue(recent, deletions: [], configuration: configuration,
                range: SyncDateRange(start: start, end: now), timezone: calendar.timeZone.identifier)
            foundData = foundData || !recentBatches.isEmpty
            try await uploadNewBatches(recentBatches, configuration: configuration, now: now)
            acknowledgedUpload = acknowledgedUpload || !recentBatches.isEmpty
        }
        if isInitialImport {
            for (type, anchor) in historyAnchors.merging(result.anchors, uniquingKeysWith: { _, latest in latest }) {
                try await store.saveAnchor(anchor, for: type, destination: configuration.destination)
            }
        } else {
            let retriedPending = try await retryPending(configuration: configuration, now: now)
            foundData = foundData || retriedPending
            acknowledgedUpload = acknowledgedUpload || retriedPending
        }
        await onProgress?(1)
        if let routeFailureCategory {
            throw BackfillSyncError.categorizedUploadFailed(routeFailureCategory)
        }
        return IncrementalSyncResult(foundData: foundData, acknowledgedUpload: acknowledgedUpload)
    }

    private func stageInitialHistory(
        types: Set<HealthDataType>, configuration: UploadConfiguration, now: Date, calendar: Calendar,
        onProgress: (@MainActor @Sendable (Double) -> Void)?
    ) async throws -> (anchors: [HealthDataType: String], uploadedRecords: Bool) {
        let scope = HistoryImportScope.key(destination: configuration.destination, types: types, mode: "initial")
        var checkpoints = try await store.historyImportCheckpoints(scopeKey: scope)
        let orderedTypes = types.sorted { $0.rawValue < $1.rawValue }
        let total = Double(max(1, orderedTypes.count))
        var completedCount = orderedTypes.filter { checkpoints[$0.rawValue]?.isComplete == true }.count
        var completedAnchors: [HealthDataType: String] = [:]
        await onProgress?(0.75 * Double(completedCount) / total)

        let pending = await engine.uploadPending(configuration: configuration)
        try BackfillSync.validateNoUploadFailures(pending)
        var uploadedRecords = pending.uploadedCount > 0

        let dateRange = SyncDateRange(start: now, end: now)
        for type in orderedTypes {
            try Task.checkCancellation()
            if let checkpoint = checkpoints[type.rawValue], checkpoint.isComplete {
                completedAnchors[type] = checkpoint.anchor
                continue
            }

            let startingAnchor: String?
            if let checkpointAnchor = checkpoints[type.rawValue]?.anchor {
                startingAnchor = checkpointAnchor
            } else {
                let globalAnchor = try await store.loadAnchor(for: type)
                let anchorDestination = try await store.loadAnchorDestination(for: type)
                startingAnchor = anchorDestination == nil || anchorDestination == configuration.destination ? globalAnchor : nil
            }
            var pageCount = 0
            try await reader.forEachIncrementalPage(
                types: [type],
                anchors: startingAnchor.map { [type: $0] } ?? [:]
            ) { page in
                try Task.checkCancellation()
                pageCount += 1
                let payload = try HealthNormalizer().payload(
                    deviceID: configuration.deviceID,
                    dateRange: dateRange,
                    timezone: calendar.timeZone.identifier,
                    quantitySamples: page.fetchResult.quantitySamples,
                    sleepSamples: page.fetchResult.sleepSamples,
                    categorySamples: page.fetchResult.categorySamples,
                    workoutSamples: page.fetchResult.workoutSamples,
                    deletions: page.deletions
                )
                let units = Set(page.anchors.keys).union(page.completedTypes)
                guard !units.isEmpty else { throw HealthKitManagerError.missingAnchor }
                let updates = units.map { unit in
                    HistoryImportCheckpoint(
                        unit: unit.rawValue,
                        anchor: page.anchors[unit] ?? checkpoints[unit.rawValue]?.anchor ?? startingAnchor,
                        isComplete: page.completedTypes.contains(unit)
                    )
                }
                _ = try await store.stageHistoryImportPage(
                    payload, destination: configuration.destination, scopeKey: scope, checkpoints: updates
                )
                for update in updates { checkpoints[update.unit] = update }
                if !payload.isEmpty {
                    try await store.appendLog(SyncLogEntry(level: .info, message: SyncLogMessages.queued(payload, destination: configuration.destination)))
                }

                try await afterInitialPageStaged?()
                try Task.checkCancellation()
                let uploaded = await engine.uploadPending(configuration: configuration)
                try Task.checkCancellation()
                try BackfillSync.validateNoUploadFailures(uploaded)
                uploadedRecords = uploadedRecords || uploaded.uploadedCount > 0
                if page.completedTypes.contains(type) {
                    completedCount += 1
                }
                let fraction = page.completedTypes.contains(type) ? 1 : min(0.9, Double(pageCount) * 0.1)
                await onProgress?(0.75 * min(1, (Double(completedCount) + (page.completedTypes.contains(type) ? 0 : fraction)) / total))
            }
            guard let checkpoint = checkpoints[type.rawValue], checkpoint.isComplete else {
                throw HealthKitManagerError.missingAnchor
            }
            completedAnchors[type] = checkpoint.anchor
        }
        await onProgress?(0.75)
        return (completedAnchors, uploadedRecords)
    }

    @discardableResult
    func retryPendingUploads(configuration: UploadConfiguration, now: Date = Date()) async throws -> Bool {
        try Task.checkCancellation()
        try await store.splitOversizedPendingBatches(maxRecords: 100)
        let uploaded = try await retryPending(configuration: configuration, now: now)
        if try await routeSyncEnabled(configuration: configuration) {
            let routeUpload = try await engine.uploadPendingWorkoutRoutes(configuration: configuration)
            if let failureCategory = routeUpload.failureCategory {
                throw BackfillSyncError.categorizedUploadFailed(failureCategory)
            }
            return uploaded || routeUpload.uploadedCount > 0
        }
        return uploaded
    }

    func retryAllPending(configuration: UploadConfiguration) async throws -> SyncRunResult {
        try Task.checkCancellation()
        try await store.splitOversizedPendingBatches(maxRecords: 100)
        let result = await engine.uploadPending(configuration: configuration)
        var routeMessages: [String] = []
        var uploadedCount = result.uploadedCount
        var failedCount = result.failedCount
        var lastFailure = result.lastFailure
        var failureCategory = result.failureCategory
        if try await routeSyncEnabled(configuration: configuration) {
            let routeUploads = try await engine.uploadPendingWorkoutRoutes(configuration: configuration)
            uploadedCount += routeUploads.uploadedCount
            if routeUploads.uploadedCount > 0 {
                routeMessages.append("Uploaded \(routeUploads.uploadedCount) workout route parts.")
            }
            let pendingRoutes = try await store.pendingWorkoutRouteBatches(destination: configuration.destination)
            if routeUploads.failureCategory != nil || !pendingRoutes.isEmpty {
                failedCount += 1
                let category = routeUploads.failureCategory ?? failureCategory ?? .backend
                let message = category.userMessage
                lastFailure = message
                failureCategory = category
                routeMessages.append(message)
            }
        }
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

    private func queue(_ samples: HealthKitFetchResult, deletions: [HealthRecordDeletion], configuration: UploadConfiguration,
                       range: SyncDateRange, timezone: String) async throws -> [SyncBatch] {
        let payload = try HealthNormalizer().payload(deviceID: configuration.deviceID, dateRange: range, timezone: timezone,
            quantitySamples: samples.quantitySamples, sleepSamples: samples.sleepSamples, categorySamples: samples.categorySamples,
            workoutSamples: samples.workoutSamples, deletions: deletions)
        guard !payload.isEmpty else { return [] }
        try Task.checkCancellation()
        let batches = try await store.enqueuePayloadChunks(payload, destination: configuration.destination, maxRecords: 100)
        try await store.appendLog(SyncLogEntry(level: .info,
            message: SyncLogMessages.queued(payload, destination: configuration.destination)))
        return batches
    }

    private func uploadNewBatches(
        _ batches: [SyncBatch], configuration: UploadConfiguration, now: Date,
        didUpload: ((Int) async -> Void)? = nil
    ) async throws {
        do {
            for (index, batch) in batches.enumerated() {
                try await upload([batch], configuration: configuration, now: now)
                await didUpload?(index + 1)
            }
        } catch {
            try Task.checkCancellation()
            // Keep the remainder of the new export queued and give existing failures a retry opportunity.
            _ = try? await retryPending(configuration: configuration, now: now, createdBefore: batches.first?.createdAt)
            throw error
        }
    }

    private func upload(_ batches: [SyncBatch], configuration: UploadConfiguration, now: Date) async throws {
        guard !batches.isEmpty else { return }
        try Task.checkCancellation()
        let result = await engine.uploadQueuedBatches(batches, configuration: configuration, attemptedAt: now)
        try Task.checkCancellation()
        try BackfillSync.validateUpload(result)
    }

    @discardableResult
    private func retryPending(configuration: UploadConfiguration, now: Date, createdBefore: Date? = nil) async throws -> Bool {
        let failed = try await store.pendingRetries(destination: configuration.destination, failed: true, now: now, createdBefore: createdBefore, limit: 3)
        let unattempted = try await store.pendingRetries(destination: configuration.destination, failed: false, now: now, createdBefore: createdBefore, limit: 3)
        let batches = unattempted + failed
        try await upload(batches, configuration: configuration, now: now)
        return !batches.isEmpty
    }
}
