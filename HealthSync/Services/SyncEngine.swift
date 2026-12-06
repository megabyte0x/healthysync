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

    static let empty = SyncRunResult(uploadedCount: 0, failedCount: 0, messages: [])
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
    func uploadPendingWorkoutRoutes(configuration: UploadConfiguration) async throws -> Int {
        guard !isUploadingRoutes, let routeStore, let routeUploader,
              !configuration.destination.isEmpty else { return 0 }
        isUploadingRoutes = true
        defer { isUploadingRoutes = false }
        var uploaded = 0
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
                return 0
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
            let message = safeMessage(from: error, token: configuration.token)
            try? await store.appendLog(SyncLogEntry(level: .error, message: "Workout route upload is queued for retry: \(message)"))
        }
        return uploaded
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
            return SyncRunResult(uploadedCount: 0, failedCount: 1, messages: [message], lastFailure: message)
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
            try await store.recordSyncAttempt(at: attemptedAt)
            guard !batches.isEmpty else { return .empty }

            var uploaded = 0
            var failed = 0
            var messages: [String] = []
            var lastFailure: String?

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
                    messages.append(message)
                    try? await store.appendLog(SyncLogEntry(level: .error, message: message))
                    continue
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
                    messages.append(message)
                    try? await store.markBatchFailed(id: batch.id, errorMessage: message, attemptedAt: attemptedAt)
                    try? await store.appendLog(SyncLogEntry(level: .error, message: message))
                }
            }

            return SyncRunResult(uploadedCount: uploaded, failedCount: failed, messages: messages, lastFailure: lastFailure)
        } catch {
            let message = safeMessage(from: error, token: configuration.token)
            try? await store.appendLog(SyncLogEntry(level: .error, message: message))
            return SyncRunResult(uploadedCount: 0, failedCount: 1, messages: [message], lastFailure: message)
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

    func run(
        types: Set<HealthDataType>, configuration: UploadConfiguration, now: Date = Date(), calendar: Calendar = .current,
        includeWorkoutRoutes: Bool = false, isInitialImport: Bool = false,
        onProgress: (@MainActor @Sendable (Double) -> Void)? = nil
    ) async throws {
        try Task.checkCancellation()
        try await store.splitOversizedPendingBatches(maxRecords: 100)
        var anchors: [HealthDataType: String] = [:]
        for type in types {
            anchors[type] = try await store.loadAnchor(for: type)
        }
        var routesEnabled = includeWorkoutRoutes && types.contains(.workouts)
        if routesEnabled {
            routesEnabled = try await store.shouldSyncWorkoutRoutes(
                destination: configuration.destination,
                appVersion: configuration.workoutRouteCapabilityVersion
            )
        }
        if routesEnabled {
            try await engine.uploadPendingWorkoutRoutes(configuration: configuration)
            routesEnabled = try await store.shouldSyncWorkoutRoutes(
                destination: configuration.destination,
                appVersion: configuration.workoutRouteCapabilityVersion
            )
        }
        let routeAnchor = routesEnabled
            ? try await store.loadWorkoutRouteAnchor(destination: configuration.destination, appVersion: configuration.workoutRouteCapabilityVersion)
            : nil
        if isInitialImport {
            let historyAnchors = try await stageInitialHistory(
                types: types, configuration: configuration, now: now, calendar: calendar, onProgress: onProgress
            )
            anchors.merge(historyAnchors) { _, staged in staged }
            guard types.allSatisfy({ anchors[$0] != nil }) else { throw HealthKitManagerError.missingAnchor }
        }
        let result: HealthKitIncrementalResult
        do {
            result = try await reader.fetchIncremental(
                types: types,
                anchors: anchors,
                routeAnchor: routeAnchor,
                includeWorkoutRoutes: routesEnabled
            )
        } catch {
            try Task.checkCancellation()
            try? await retryPending(configuration: configuration, now: now)
            throw error
        }
        try Task.checkCancellation()
        for warning in result.fetchResult.workoutRouteWarnings {
            try? await store.appendLog(SyncLogEntry(level: .warning, message: warning))
        }
        let batches = try await queue(result.fetchResult, deletions: result.deletions, configuration: configuration,
            range: SyncDateRange(start: now, end: now), timezone: calendar.timeZone.identifier)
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
        for (type, anchor) in result.anchors {
            try await store.saveAnchor(anchor, for: type, destination: configuration.destination)
        }
        let uploads = isInitialImport
            ? try await store.pendingBatches().filter { $0.destination == configuration.destination }
            : batches
        // Local staging and recent-data reconciliation each count as one step.
        let totalSteps = Double(uploads.count + 2)
        await onProgress?(isInitialImport ? 0.8 : 1 / totalSteps)
        try await uploadNewBatches(uploads, configuration: configuration, now: now) { completed in
            await onProgress?(isInitialImport ? 0.8 + Double(completed + 1) / totalSteps * 0.1 : Double(completed + 1) / totalSteps)
        }
        if routesEnabled {
            try await engine.uploadPendingWorkoutRoutes(configuration: configuration)
        }

        let recentTypes = types.intersection([.stepCount, .sleepAnalysis, .workouts])
        if !recentTypes.isEmpty,
           try await store.claimDailyMaintenance("recent_samples", now: now, calendar: calendar) {
            let start = calendar.date(byAdding: .day, value: -3, to: calendar.startOfDay(for: now))!
            let recent: HealthKitFetchResult
            do {
                recent = try await reader.fetchSamples(types: recentTypes, start: start, end: now)
            } catch {
                try Task.checkCancellation()
                try? await retryPending(configuration: configuration, now: now)
                throw error
            }
            try Task.checkCancellation()
            let recentBatches = try await queue(recent, deletions: [], configuration: configuration,
                range: SyncDateRange(start: start, end: now), timezone: calendar.timeZone.identifier)
            try await uploadNewBatches(recentBatches, configuration: configuration, now: now)
        }
        if !isInitialImport {
            try await retryPending(configuration: configuration, now: now)
        }
        await onProgress?(1)
    }

    private func stageInitialHistory(
        types: Set<HealthDataType>, configuration: UploadConfiguration, now: Date, calendar: Calendar,
        onProgress: (@MainActor @Sendable (Double) -> Void)?
    ) async throws -> [HealthDataType: String] {
        let scope = HistoryImportScope.key(destination: configuration.destination, types: types, mode: "initial")
        var checkpoints = try await store.historyImportCheckpoints(scopeKey: scope)
        let orderedTypes = types.sorted { $0.rawValue < $1.rawValue }
        let total = Double(max(1, orderedTypes.count))
        var completedCount = orderedTypes.filter { checkpoints[$0.rawValue]?.isComplete == true }.count
        var completedAnchors: [HealthDataType: String] = [:]
        await onProgress?(0.75 * Double(completedCount) / total)

        let pending = await engine.uploadPending(configuration: configuration)
        guard pending.failedCount == 0 else {
            throw BackfillSyncError.uploadFailed(pending.lastFailure ?? "Queued uploads could not be resumed.")
        }

        let dateRange = SyncDateRange(start: now, end: now)
        for type in orderedTypes {
            try Task.checkCancellation()
            if let checkpoint = checkpoints[type.rawValue], checkpoint.isComplete {
                guard let anchor = checkpoint.anchor else { throw HealthKitManagerError.missingAnchor }
                try await store.saveAnchor(anchor, for: type, destination: configuration.destination)
                completedAnchors[type] = anchor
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
                guard uploaded.failedCount == 0 else {
                    throw BackfillSyncError.uploadFailed(uploaded.lastFailure ?? "A staged history page could not be uploaded.")
                }
                if page.completedTypes.contains(type), let anchor = checkpoints[type.rawValue]?.anchor {
                    try await store.saveAnchor(anchor, for: type, destination: configuration.destination)
                    completedCount += 1
                }
                let fraction = page.completedTypes.contains(type) ? 1 : min(0.9, Double(pageCount) * 0.1)
                await onProgress?(0.75 * min(1, (Double(completedCount) + (page.completedTypes.contains(type) ? 0 : fraction)) / total))
            }
            guard let checkpoint = checkpoints[type.rawValue], checkpoint.isComplete, let anchor = checkpoint.anchor else {
                throw HealthKitManagerError.missingAnchor
            }
            try await store.saveAnchor(anchor, for: type, destination: configuration.destination)
            completedAnchors[type] = anchor
        }
        await onProgress?(0.75)
        guard completedAnchors.count == types.count else { throw HealthKitManagerError.missingAnchor }
        return completedAnchors
    }

    func retryPendingUploads(configuration: UploadConfiguration, now: Date = Date()) async throws {
        try Task.checkCancellation()
        try await store.splitOversizedPendingBatches(maxRecords: 100)
        try await retryPending(configuration: configuration, now: now)
        if try await routeSyncEnabled(configuration: configuration) {
            try await engine.uploadPendingWorkoutRoutes(configuration: configuration)
        }
    }

    func retryAllPending(configuration: UploadConfiguration) async throws -> SyncRunResult {
        try Task.checkCancellation()
        try await store.splitOversizedPendingBatches(maxRecords: 100)
        let result = await engine.uploadPending(configuration: configuration)
        var routeMessages: [String] = []
        var uploadedCount = result.uploadedCount
        var failedCount = result.failedCount
        var lastFailure = result.lastFailure
        if try await routeSyncEnabled(configuration: configuration) {
            let routeUploads = try await engine.uploadPendingWorkoutRoutes(configuration: configuration)
            uploadedCount += routeUploads
            if routeUploads > 0 {
                routeMessages.append("Uploaded \(routeUploads) workout route parts.")
            }
            if !(try await store.pendingWorkoutRouteBatches(destination: configuration.destination)).isEmpty {
                failedCount += 1
                let message = "Workout route uploads are queued for retry."
                lastFailure = message
                routeMessages.append(message)
            }
        }
        return SyncRunResult(
            uploadedCount: uploadedCount,
            failedCount: failedCount,
            messages: result.messages + routeMessages,
            lastFailure: lastFailure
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
            try? await retryPending(configuration: configuration, now: now, createdBefore: batches.first?.createdAt)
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

    private func retryPending(configuration: UploadConfiguration, now: Date, createdBefore: Date? = nil) async throws {
        let failed = try await store.pendingRetries(destination: configuration.destination, failed: true, now: now, createdBefore: createdBefore, limit: 3)
        let unattempted = try await store.pendingRetries(destination: configuration.destination, failed: false, now: now, createdBefore: createdBefore, limit: 3)
        try await upload(unattempted + failed, configuration: configuration, now: now)
    }
}
