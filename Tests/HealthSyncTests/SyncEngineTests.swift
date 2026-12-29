import XCTest
import HealthKit
import AppIntents
import Security
import SwiftUI
@testable import HealthSync

// Goal: prove that health data reaches the chosen destination exactly once, that queued work
// survives failures, cancellation, restarts and destination changes, and that the app state
// reports every outcome truthfully.
// Method: drive SyncEngine, IncrementalSyncRunner and AppState against real SQLite stores in
// temporary files, with scripted HealthKit readers, recording uploaders and URL protocols in
// place of HealthKit and the network.

final actor SyncEngineTestsStore: BatchPersisting {
    private(set) var batches: [SyncBatch] = []
    private(set) var logs: [SyncLogEntry] = []
    private(set) var lastAttemptedSyncAt: Date?
    private(set) var lastSuccessfulSyncAt: Date?

    func enqueueBatch(_ batch: SyncBatch) async throws {
        batches.append(batch)
    }

    func pendingBatches() async throws -> [SyncBatch] {
        batches.filter { $0.uploadedAt == nil }
    }

    func markBatchUploaded(id: UUID, result: UploadResult) async throws {
        guard let index = batches.firstIndex(where: { $0.id == id }) else { return }
        batches[index].uploadedAt = Date()
        batches[index].lastError = nil
    }

    func markBatchFailed(id: UUID, errorMessage: String, attemptedAt: Date) async throws {
        guard let index = batches.firstIndex(where: { $0.id == id }) else { return }
        batches[index].attemptCount += 1
        batches[index].lastError = errorMessage
    }

    func appendLog(_ log: SyncLogEntry) async throws {
        if failsBookkeepingAfterUpload {
            if log.level == .success {
                throw SyncEngineTestsStoreError.bookkeepingWriteFailed
            }
        }
        logs.append(log)
    }

    func recordSyncAttempt(at date: Date) async throws {
        lastAttemptedSyncAt = date
    }

    func recordSyncSuccess(at date: Date) async throws {
        if failsBookkeepingAfterUpload {
            throw SyncEngineTestsStoreError.bookkeepingWriteFailed
        }
        lastSuccessfulSyncAt = date
    }

    /// Makes every write that follows a successful upload fail, as a full or locked database would.
    private(set) var failsBookkeepingAfterUpload = false

    func failBookkeepingAfterUpload() {
        failsBookkeepingAfterUpload = true
    }
}

enum SyncEngineTestsStoreError: Error {
    case bookkeepingWriteFailed
}

final actor FailingUploader: SyncUploading {
    func upload(batch: SyncBatch, configuration: UploadConfiguration) async throws -> UploadResult {
        throw APIClientError.transientFailure("network unavailable")
    }
}

final actor SucceedingUploader: SyncUploading {
    private(set) var uploadedIDs: [UUID] = []

    func upload(batch: SyncBatch, configuration: UploadConfiguration) async throws -> UploadResult {
        uploadedIDs.append(batch.id)
        return UploadResult(
            ok: true, received: batch.payload.metrics.count + batch.payload.workouts.count,
            duplicates: 0
        )
    }
}

private actor DestinationRecordingUploader: SyncUploading {
    struct Receipt: Equatable {
        let destination: String
        let recordIDs: [String]
    }

    private(set) var receipts: [Receipt] = []

    func upload(batch: SyncBatch, configuration: UploadConfiguration) async throws -> UploadResult {
        let recordIDs = batch.payload.metrics.map(\.id)
        receipts.append(Receipt(destination: configuration.destination, recordIDs: recordIDs))
        return UploadResult(ok: true, received: recordIDs.count, duplicates: 0)
    }
}

final actor FailingForDateRangeStartUploader: SyncUploading {
    let failingStart: Date
    private(set) var uploadedIDs: [UUID] = []

    init(failingStart: Date) {
        self.failingStart = failingStart
    }

    func upload(batch: SyncBatch, configuration: UploadConfiguration) async throws -> UploadResult {
        uploadedIDs.append(batch.id)
        if batch.payload.dateRange.start == failingStart {
            throw APIClientError.transientFailure("old batch failed")
        }
        return UploadResult(
            ok: true, received: batch.payload.metrics.count + batch.payload.workouts.count,
            duplicates: 0
        )
    }
}

final actor PausingUploader: SyncUploading {
    private(set) var uploadCount = 0
    private var waiters: [(Int, CheckedContinuation<Void, Never>)] = []
    private var releases: [CheckedContinuation<Void, Never>] = []

    func upload(batch: SyncBatch, configuration: UploadConfiguration) async throws -> UploadResult {
        uploadCount += 1
        resumeSatisfiedWaiters()
        await withCheckedContinuation { continuation in
            releases.append(continuation)
        }
        return UploadResult(
            ok: true, received: batch.payload.metrics.count + batch.payload.workouts.count,
            duplicates: 0
        )
    }

    func waitForUploadCount(_ count: Int) async {
        if uploadCount >= count { return }
        await withCheckedContinuation { continuation in
            waiters.append((count, continuation))
        }
    }

    func releaseUploads() {
        let pending = releases
        releases.removeAll()
        pending.forEach { $0.resume() }
    }

    private func resumeSatisfiedWaiters() {
        var remaining: [(Int, CheckedContinuation<Void, Never>)] = []
        for waiter in waiters {
            if uploadCount >= waiter.0 {
                waiter.1.resume()
            } else {
                remaining.append(waiter)
            }
        }
        waiters = remaining
    }
}

/// Holds every upload open until the calling task is cancelled, like a stalled request.
final actor StallingUploader: SyncUploading {
    private(set) var attempts = 0
    private var startWaiters: [CheckedContinuation<Void, Never>] = []

    func upload(batch: SyncBatch, configuration: UploadConfiguration) async throws -> UploadResult {
        attempts += 1
        startWaiters.forEach { $0.resume() }
        startWaiters.removeAll()
        try await Task.sleep(nanoseconds: 60_000_000_000)
        return UploadResult(ok: true, received: batch.payload.metrics.count, duplicates: 0)
    }

    func waitUntilUploadStarts() async {
        if attempts > 0 { return }
        await withCheckedContinuation { startWaiters.append($0) }
    }
}

final class SyncEngineTests: XCTestCase {
    // Goal: an accepted batch is counted once, as uploaded, even when the writes that follow the
    // upload fail. Method: the store fails the success time and the success log; the batch must
    // stay marked uploaded, with no failure recorded against it.
    func testFailedBookkeepingAfterUploadDoesNotCountAcceptedBatchAsFailed() async throws {
        let store = SyncEngineTestsStore()
        let uploader = SucceedingUploader()
        let engine = SyncEngine(store: store, uploader: uploader)
        let batch = try await engine.queue(
            payload: .empty(
                deviceID: "device",
                dateRange: SyncDateRange(start: .distantPast, end: .distantPast), timezone: "UTC"
            ),
            destination: "https://example.com"
        )
        await store.failBookkeepingAfterUpload()
        let result = await engine.uploadPending(
            configuration: UploadConfiguration(
                baseURL: "https://example.com", token: "token", deviceID: "device",
                appVersion: "1.0"
            )
        )
        let pending = try await store.pendingBatches()
        let batches = await store.batches
        let stored = batches.first { $0.id == batch.id }
        let uploadedIDs = await uploader.uploadedIDs
        XCTAssertEqual(result.uploadedCount, 1)
        XCTAssertEqual(result.failedCount, 0)
        XCTAssertNil(result.lastFailure)
        XCTAssertTrue(pending.isEmpty)
        XCTAssertEqual(uploadedIDs, [batch.id])
        XCTAssertEqual(stored?.attemptCount, 0)
        XCTAssertNil(stored?.lastError)
        XCTAssertNotNil(stored?.uploadedAt)
    }

    func testNegativeAcknowledgementKeepsBatchQueued() async throws {
        let store = SyncEngineTestsStore()
        let engine = SyncEngine(store: store, uploader: NegativeAcknowledgementUploader())
        let batch = try await engine.queue(
            payload: .empty(
                deviceID: "device",
                dateRange: SyncDateRange(start: .distantPast, end: .distantPast), timezone: "UTC"
            ),
            destination: "https://example.com"
        )
        let result = await engine.uploadPending(
            configuration: UploadConfiguration(
                baseURL: "https://example.com", token: "token", deviceID: "device",
                appVersion: "1.0"
            )
        )
        let pending = try await store.pendingBatches()
        XCTAssertEqual(result.failedCount, 1)
        XCTAssertEqual(result.failureCategory, .backend)
        XCTAssertEqual(pending.map(\.id), [batch.id])
    }

    func testCancellationStopsBeforeAttemptingQueuedBatches() async throws {
        let store = SyncEngineTestsStore()
        let uploader = SucceedingUploader()
        let engine = SyncEngine(store: store, uploader: uploader)
        _ = try await engine.queue(
            payload: .empty(
                deviceID: "device",
                dateRange: SyncDateRange(start: .distantPast, end: .distantPast), timezone: "UTC"
            ),
            destination: "https://example.com"
        )
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return await engine.uploadPending(
                configuration: UploadConfiguration(
                    baseURL: "https://example.com", token: "token", deviceID: "device",
                    appVersion: "1.0"
                )
            )
        }
        _ = await task.value
        let uploadedIDs = await uploader.uploadedIDs
        let pending = try await store.pendingBatches()
        XCTAssertTrue(uploadedIDs.isEmpty)
        XCTAssertEqual(pending.count, 1)
        XCTAssertEqual(pending.first?.attemptCount, 0)
    }

    func testStopDuringUploadEndsPromptlyAndLeavesEveryBatchQueued() async throws {
        let store = SyncEngineTestsStore()
        let uploader = StallingUploader()
        let engine = SyncEngine(store: store, uploader: uploader)
        for _ in 0..<3 {
            _ = try await engine.queue(
                payload: .empty(
                    deviceID: "device",
                    dateRange: SyncDateRange(start: .distantPast, end: .distantPast),
                    timezone: "UTC"
                ),
                destination: "https://example.com"
            )
        }
        let startedAt = Date()
        let task = Task {
            await engine.uploadPending(
                configuration: UploadConfiguration(
                    baseURL: "https://example.com", token: "token", deviceID: "device",
                    appVersion: "1.0"
                )
            )
        }
        await uploader.waitUntilUploadStarts()
        task.cancel()
        let result = await task.value

        XCTAssertLessThan(Date().timeIntervalSince(startedAt), 10)
        XCTAssertEqual(result.uploadedCount, 0)
        XCTAssertEqual(result.messages, ["Sync cancelled. Queued uploads will retry."])
        let attempts = await uploader.attempts
        XCTAssertEqual(attempts, 1)
        let pending = try await store.pendingBatches()
        XCTAssertEqual(pending.count, 3)
        XCTAssertTrue(pending.allSatisfy { $0.attemptCount == 0 && $0.lastError == nil })
    }

    func testBusyOperationRejectsSecondStart() {
        XCTAssertTrue(BusyOperation.canStart(isBusy: false))
        XCTAssertFalse(BusyOperation.canStart(isBusy: true))
    }

    func testPendingSyncIsDroppedOnlyForUserStop() async {
        XCTAssertFalse(
            BusyOperation.shouldRerunPendingSync(hasWaiters: false, stopRequested: false)
        )
        XCTAssertTrue(BusyOperation.shouldRerunPendingSync(hasWaiters: true, stopRequested: false))

        await Task {
            withUnsafeCurrentTask { $0?.cancel() }
            XCTAssertTrue(Task.isCancelled)
            XCTAssertTrue(
                BusyOperation.shouldRerunPendingSync(hasWaiters: true, stopRequested: false)
            )
            XCTAssertFalse(
                BusyOperation.shouldRerunPendingSync(hasWaiters: true, stopRequested: true)
            )
        }.value
    }

    func testFailedUploadKeepsBatchQueuedForRetry() async throws {
        let store = SyncEngineTestsStore()
        let engine = SyncEngine(store: store, uploader: FailingUploader())
        let payload = SyncPayload.empty(
            deviceID: "device-123",
            dateRange: SyncDateRange(
                start: Date(timeIntervalSince1970: 0), end: Date(timeIntervalSince1970: 60)
            ),
            timezone: "Asia/Kolkata"
        )

        let batch = try await engine.queue(payload: payload, destination: "https://example.com")
        let result = await engine.uploadPending(
            configuration: UploadConfiguration(
                baseURL: "https://example.com", token: "secret-token", deviceID: "device-123",
                appVersion: "1.0"
            )
        )
        let pending = try await store.pendingBatches()

        XCTAssertEqual(result.uploadedCount, 0)
        XCTAssertEqual(result.failedCount, 1)
        XCTAssertEqual(result.failureCategory, .network)
        XCTAssertEqual(pending.map(\.id), [batch.id])
        XCTAssertEqual(pending.first?.attemptCount, 1)
        XCTAssertFalse((pending.first?.lastError ?? "").contains("secret-token"))
    }

    func testEmptyQueueDoesNotRecordAnUploadAttempt() async throws {
        let store = SyncEngineTestsStore()
        let uploader = SucceedingUploader()
        let engine = SyncEngine(store: store, uploader: uploader)
        _ = await engine.uploadPending(configuration: UploadConfiguration(
            baseURL: "https://example.com", token: "synthetic-token", deviceID: "device",
            appVersion: "1.0"
        ))
        let attempted = await store.lastAttemptedSyncAt
        let uploadedIDs = await uploader.uploadedIDs
        XCTAssertNil(attempted)
        XCTAssertTrue(uploadedIDs.isEmpty)
    }

    func testSuccessfulUploadMarksBatchUploadedAndAvoidsResending() async throws {
        let store = SyncEngineTestsStore()
        let uploader = SucceedingUploader()
        let engine = SyncEngine(store: store, uploader: uploader)
        let payload = SyncPayload.empty(
            deviceID: "device-123",
            dateRange: SyncDateRange(
                start: Date(timeIntervalSince1970: 0), end: Date(timeIntervalSince1970: 60)
            ),
            timezone: "Asia/Kolkata"
        )

        let batch = try await engine.queue(payload: payload, destination: "https://example.com")
        _ = await engine.uploadPending(
            configuration: UploadConfiguration(
                baseURL: "https://example.com", token: "secret-token", deviceID: "device-123",
                appVersion: "1.0"
            )
        )
        _ = await engine.uploadPending(
            configuration: UploadConfiguration(
                baseURL: "https://example.com", token: "secret-token", deviceID: "device-123",
                appVersion: "1.0"
            )
        )

        let uploadedIDs = await uploader.uploadedIDs
        let pending = try await store.pendingBatches()
        let lastSuccessfulSyncAt = await store.lastSuccessfulSyncAt

        XCTAssertEqual(uploadedIDs, [batch.id])
        XCTAssertTrue(pending.isEmpty)
        XCTAssertNotNil(lastSuccessfulSyncAt)
    }

    func testUploadingSpecificBackfillBatchDoesNotRetryOlderPendingFailures() async throws {
        let store = SyncEngineTestsStore()
        let staleStart = Date(timeIntervalSince1970: 0)
        let currentStart = Date(timeIntervalSince1970: 60)
        let uploader = FailingForDateRangeStartUploader(failingStart: staleStart)
        let engine = SyncEngine(store: store, uploader: uploader)
        let stalePayload = SyncPayload.empty(
            deviceID: "device-123",
            dateRange: SyncDateRange(start: staleStart, end: currentStart),
            timezone: "Asia/Kolkata"
        )
        let currentPayload = SyncPayload.empty(
            deviceID: "device-123",
            dateRange: SyncDateRange(start: currentStart, end: Date(timeIntervalSince1970: 120)),
            timezone: "Asia/Kolkata"
        )
        let staleBatch = try await engine.queue(
            payload: stalePayload, destination: "https://example.com"
        )
        let currentBatch = try await engine.queue(
            payload: currentPayload, destination: "https://example.com"
        )

        let result = await engine.uploadQueuedBatch(
            currentBatch,
            configuration: UploadConfiguration(
                baseURL: "https://example.com", token: "secret-token", deviceID: "device-123",
                appVersion: "1.0"
            )
        )

        let uploadedIDs = await uploader.uploadedIDs
        let pending = try await store.pendingBatches()

        XCTAssertEqual(result.uploadedCount, 1)
        XCTAssertEqual(result.failedCount, 0)
        XCTAssertEqual(uploadedIDs, [currentBatch.id])
        XCTAssertEqual(pending.map(\.id), [staleBatch.id])
    }

    func testSuccessfulUploadLogIncludesWorkspaceWhenBackendReturnsIt() async throws {
        let store = SyncEngineTestsStore()
        let engine = SyncEngine(store: store, uploader: WorkspaceIdentifyingUploader())
        let payload = SyncPayload.empty(
            deviceID: "device-123",
            dateRange: SyncDateRange(
                start: Date(timeIntervalSince1970: 0), end: Date(timeIntervalSince1970: 60)
            ),
            timezone: "Asia/Kolkata"
        )

        _ = try await engine.queue(payload: payload, destination: "https://example.com")
        _ = await engine.uploadPending(
            configuration: UploadConfiguration(
                baseURL: "https://example.com", token: "secret-token", deviceID: "device-123",
                appVersion: "1.0"
            )
        )

        let logs = await store.logs
        XCTAssertTrue(logs.contains { $0.message.contains("workspace wk_test") })
        XCTAssertFalse(logs.contains { $0.message.contains("secret-token") })
    }

    func testConcurrentUploadPendingDoesNotUploadSameBatchTwice() async throws {
        let store = SyncEngineTestsStore()
        let uploader = PausingUploader()
        let engine = SyncEngine(store: store, uploader: uploader)
        let payload = SyncPayload.empty(
            deviceID: "device-123",
            dateRange: SyncDateRange(
                start: Date(timeIntervalSince1970: 0), end: Date(timeIntervalSince1970: 60)
            ),
            timezone: "Asia/Kolkata"
        )

        try await engine.queue(payload: payload, destination: "https://example.com")
        let firstRun = Task {
            await engine.uploadPending(
                configuration: UploadConfiguration(
                    baseURL: "https://example.com", token: "secret-token", deviceID: "device-123",
                    appVersion: "1.0"
                )
            )
        }
        await uploader.waitForUploadCount(1)

        let secondRun = Task {
            await engine.uploadPending(
                configuration: UploadConfiguration(
                    baseURL: "https://example.com", token: "secret-token", deviceID: "device-123",
                    appVersion: "1.0"
                )
            )
        }
        try await Task.sleep(nanoseconds: 100_000_000)

        let uploadCountWhileFirstRunIsActive = await uploader.uploadCount
        await uploader.releaseUploads()
        let firstResult = await firstRun.value
        let secondResult = await secondRun.value

        XCTAssertEqual(uploadCountWhileFirstRunIsActive, 1)
        XCTAssertEqual(firstResult.uploadedCount, 1)
        XCTAssertEqual(secondResult.uploadedCount, 0)
    }

    func testBackgroundScheduleUsesConfiguredBestEffortCadence() {
        let now = Date(timeIntervalSince1970: 1_700_000_000)

        XCTAssertNil(BackgroundSyncSchedule.earliestBeginDate(for: .manualOnly, now: now))
        XCTAssertEqual(
            BackgroundSyncSchedule.earliestBeginDate(for: .hourlyBestEffort, now: now),
            now.addingTimeInterval(60 * 60)
        )
        XCTAssertEqual(
            BackgroundSyncSchedule.earliestBeginDate(for: .dailyBestEffort, now: now),
            now.addingTimeInterval(24 * 60 * 60)
        )
    }
}

private actor NegativeAcknowledgementUploader: SyncUploading {
    func upload(batch: SyncBatch, configuration: UploadConfiguration) async throws -> UploadResult {
        UploadResult(ok: false, received: 0, duplicates: 0)
    }
}

final class BackfillSyncTests: XCTestCase {
    func testLargeBackfillPayloadSplitsIntoServerSizedUploads() {
        let start = Date(timeIntervalSince1970: 0)
        let end = Date(timeIntervalSince1970: 60)
        let metrics = (0..<205).map { index in
            HealthMetric(
                id: "healthkit:metric-\(index)",
                type: "step_count",
                value: Double(index),
                unit: "count",
                startAt: start,
                endAt: end,
                sourceName: "Codex",
                sourceBundleID: nil,
                metadata: [:]
            )
        }
        let payload = SyncPayload(
            deviceID: "device-123",
            exportID: UUID(uuidString: "11111111-1111-4111-8111-111111111111")!,
            generatedAt: start,
            timezone: "Asia/Kolkata",
            source: "ios-healthkit",
            schemaVersion: 1,
            dateRange: SyncDateRange(start: start, end: end),
            metrics: metrics,
            workouts: []
        )

        let chunks = BackfillSync.uploadPayloads(for: payload)

        XCTAssertEqual(chunks.map(\.metrics.count), [100, 100, 5])
        XCTAssertTrue(chunks.allSatisfy(\.workouts.isEmpty))
        XCTAssertEqual(Set(chunks.map(\.exportID)).count, 3)
        XCTAssertTrue(chunks.allSatisfy { $0.dateRange == payload.dateRange })
    }

    func testDeletionOnlyPayloadIsUploadableAndChunked() {
        let payload = SyncPayload(
            deviceID: "device-123",
            exportID: UUID(),
            generatedAt: Date(timeIntervalSince1970: 0),
            timezone: "Asia/Kolkata",
            source: "ios-healthkit",
            schemaVersion: 2,
            dateRange: SyncDateRange(
                start: Date(timeIntervalSince1970: 0),
                end: Date(timeIntervalSince1970: 60)
            ),
            metrics: [],
            workouts: [],
            deletions: (0..<205).map {
                HealthRecordDeletion(
                    id: "healthkit:deleted-\($0)", kind: $0.isMultiple(of: 2) ? .metric : .workout
                )
            }
        )

        let chunks = payload.chunked(maxRecords: 100)

        XCTAssertFalse(payload.isEmpty)
        XCTAssertEqual(chunks.map(\.deletions.count), [100, 100, 5])
        XCTAssertTrue(chunks.allSatisfy(\.metrics.isEmpty))
        XCTAssertTrue(chunks.allSatisfy(\.workouts.isEmpty))
    }

    func testEmptyBackfillPayloadDoesNotNeedUpload() {
        let payload = SyncPayload.empty(
            deviceID: "device-123",
            dateRange: SyncDateRange(
                start: Date(timeIntervalSince1970: 0), end: Date(timeIntervalSince1970: 60)
            ),
            timezone: "Asia/Kolkata"
        )

        XCTAssertFalse(BackfillSync.shouldUpload(payload))
    }

    func testBusyUploaderDoesNotAcknowledgeAnUnuploadedPage() {
        XCTAssertThrowsError(try BackfillSync.validateUpload(.empty))
        XCTAssertNoThrow(
            try BackfillSync.validateUpload(
                SyncRunResult(uploadedCount: 1, failedCount: 0, messages: [])
            )
        )
    }

    func testBackfillUploadFailureThrowsInsteadOfAllowingSuccess() {
        let result = SyncRunResult(
            uploadedCount: 0,
            failedCount: 1,
            messages: ["Cannot connect to the backend."]
        )

        XCTAssertThrowsError(try BackfillSync.validateUpload(result)) { error in
            XCTAssertEqual(error.localizedDescription, "Cannot connect to the backend.")
        }
    }

    func testBackfillDiagnosticFailureUsesSafeCategoryMessage() {
        let result = SyncRunResult(
            uploadedCount: 0,
            failedCount: 1,
            messages: ["raw server response"],
            lastFailure: "raw server response",
            failureCategory: .authentication
        )

        XCTAssertThrowsError(try BackfillSync.validateUpload(result)) { error in
            XCTAssertEqual(
                error.localizedDescription, SyncDiagnosticFailureCategory.authentication.userMessage
            )
            XCTAssertFalse(error.localizedDescription.contains("raw server response"))
        }
    }

    func testBackfillUsesMonthSizedChunksForOptimizedHistoricalUploads() {
        let calendar = Calendar(identifier: .gregorian)
        let start = calendar.date(from: DateComponents(year: 2026, month: 1, day: 1))!
        let end = calendar.date(from: DateComponents(year: 2026, month: 3, day: 17))!

        let chunks = BackfillSync.chunks(start: start, end: end, calendar: calendar)

        XCTAssertEqual(chunks.count, 3)
        XCTAssertEqual(chunks[0].start, start)
        XCTAssertEqual(
            chunks[0].end, calendar.date(from: DateComponents(year: 2026, month: 1, day: 31))!
        )
        XCTAssertEqual(
            chunks[1].end, calendar.date(from: DateComponents(year: 2026, month: 3, day: 2))!
        )
        XCTAssertEqual(chunks[2].end, end)
    }

    func testBackfillChunkBoundariesStayAtLocalMidnightAcrossDaylightSaving() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "America/Los_Angeles")!
        let start = calendar.date(from: DateComponents(year: 2026, month: 2, day: 20, hour: 15))!
        let end = calendar.date(from: DateComponents(year: 2026, month: 4, day: 12, hour: 9))!
        let chunks = BackfillSync.chunks(start: start, end: end, calendar: calendar)
        XCTAssertEqual(chunks.count, 2)
        XCTAssertEqual(chunks.first?.start, start)
        let boundary = calendar.date(from: DateComponents(year: 2026, month: 3, day: 22))!
        XCTAssertEqual(chunks.first?.end, boundary)
        XCTAssertEqual(chunks.last?.start, boundary)
        XCTAssertEqual(chunks.last?.end, end)
    }
}

final actor WorkspaceIdentifyingUploader: SyncUploading {
    func upload(batch: SyncBatch, configuration: UploadConfiguration) async throws -> UploadResult {
        UploadResult(
            ok: true,
            received: batch.payload.metrics.count + batch.payload.workouts.count,
            duplicates: 0,
            workspaceID: "wk_test",
            exportID: batch.payload.exportID.uuidString
        )
    }
}

private actor MaintenanceHealthReader: HealthKitSyncReading {
    var incremental: HealthKitIncrementalResult
    var raw: HealthKitFetchResult = .empty
    var readError = false
    var historyPages: [HealthKitHistoryPage] = []
    var historyFailureAfterPageCount: Int?
    private let lockedRead: Bool
    private let pausesFirstRead: Bool
    private var firstReadStarted = false
    private var firstReadWaiter: CheckedContinuation<Void, Never>?
    private var firstReadRelease: CheckedContinuation<Void, Never>?
    private(set) var incrementalReadCount = 0
    private(set) var rawRequests: [(Set<HealthDataType>, Date, Date)] = []
    private(set) var receivedAnchors: [[HealthDataType: String]] = []
    private(set) var receivedHistoryPageAnchors: [[HealthDataType: String]] = []

    init(
        incremental: HealthKitIncrementalResult = HealthKitIncrementalResult(
            fetchResult: .empty, anchors: [:], deletions: []
        ),
        lockedRead: Bool = false,
        pausesFirstRead: Bool = false
    ) {
        self.incremental = incremental
        self.lockedRead = lockedRead
        self.pausesFirstRead = pausesFirstRead
    }

    func setRaw(_ result: HealthKitFetchResult, fail: Bool = false) {
        raw = result
        readError = fail
    }

    func setHistoryPages(_ pages: [HealthKitHistoryPage], failAfterPageCount: Int? = nil) {
        historyPages = pages
        historyFailureAfterPageCount = failAfterPageCount
    }

    func fetchIncremental(
        types: Set<HealthDataType>, anchors: [HealthDataType: String]
    ) async throws -> HealthKitIncrementalResult {
        incrementalReadCount += 1
        receivedAnchors.append(anchors)
        if pausesFirstRead && incrementalReadCount == 1 {
            firstReadStarted = true
            firstReadWaiter?.resume()
            firstReadWaiter = nil
            await withCheckedContinuation { firstReadRelease = $0 }
        }
        if lockedRead {
            throw NSError(
                domain: HKErrorDomain, code: HKError.Code.errorDatabaseInaccessible.rawValue
            )
        }
        let result = incremental
        incremental = HealthKitIncrementalResult(fetchResult: .empty, anchors: [:], deletions: [])
        return result
    }

    func waitForFirstRead() async {
        guard !firstReadStarted else { return }
        await withCheckedContinuation { firstReadWaiter = $0 }
    }

    func releaseFirstRead() {
        firstReadRelease?.resume()
        firstReadRelease = nil
    }

    func forEachIncrementalPage(
        types: Set<HealthDataType>, anchors: [HealthDataType: String],
        consume: (HealthKitHistoryPage) async throws -> Void
    ) async throws {
        receivedHistoryPageAnchors.append(anchors)
        guard !historyPages.isEmpty else {
            let result = try await fetchIncremental(types: types, anchors: anchors)
            try await consume(HealthKitHistoryPage(
                fetchResult: result.fetchResult,
                deletions: result.deletions,
                anchors: result.anchors,
                completedTypes: types
            ))
            return
        }

        var shouldEmit = anchors.isEmpty
        let startingAnchor = anchors.values.first
        var emittedCount = 0
        for page in historyPages {
            guard !types.isDisjoint(
                with: page.completedTypes.union(page.anchors.keys)
            ) else { continue }
            if !shouldEmit {
                if let startingAnchor,
                page.anchors.values.contains(startingAnchor) { shouldEmit = true }
                continue
            }
            try await consume(page)
            emittedCount += 1
            if emittedCount == historyFailureAfterPageCount { throw URLError(.timedOut) }
        }
    }

    func fetchSamples(
        types: Set<HealthDataType>, start: Date, end: Date
    ) async throws -> HealthKitFetchResult {
        rawRequests.append((types, start, end))
        if readError { throw URLError(.notConnectedToInternet) }
        return raw
    }
}

private actor MaintenanceUploader: SyncUploading {
    private(set) var payloads: [SyncPayload] = []
    let fails: Bool
    init(fails: Bool = false) { self.fails = fails }

    func upload(batch: SyncBatch, configuration: UploadConfiguration) async throws -> UploadResult {
        payloads.append(batch.payload)
        if fails { throw URLError(.timedOut) }
        return UploadResult(
            ok: true, received: batch.payload.metrics.count + batch.payload.workouts.count,
            duplicates: 0
        )
    }
}

private actor MaintenanceWorkoutRouteUploader: WorkoutRouteUploading {
    private(set) var uploadCount = 0
    let fails: Bool

    init(fails: Bool = false) { self.fails = fails }

    func upload(routeBatch: WorkoutRouteBatch, configuration: UploadConfiguration) async throws {
        uploadCount += 1
        if fails { throw URLError(.timedOut) }
    }
}

final class IncrementalMaintenanceTests: XCTestCase {
    private let configuration = UploadConfiguration(
        baseURL: "https://example.com", token: "token", deviceID: "existing-device",
        appVersion: "1.0.1"
    )
    private var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        return calendar
    }
    private let now = Date(timeIntervalSince1970: 1_792_166_400)

    private func databaseURL() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent(
            "Maintenance-\(UUID()).sqlite"
        )
    }

    private func enqueuePendingWorkoutRoute(in store: SQLiteLocalStore) async throws {
        var settings = AppSettings.default
        settings.backendURL = configuration.baseURL
        settings.storageMode = .customBackend
        settings.selectedTypes = [.workouts]
        settings.includeWorkoutRoutes = true
        try await store.saveSettings(settings)
        let payload = WorkoutRouteUploadPayload(
            deviceID: configuration.deviceID,
            exportID: UUID(),
            routeID: "fixture-route",
            workoutID: "fixture-workout",
            startAt: now,
            endAt: now,
            sourceName: "Synthetic fixture",
            part: 1,
            parts: 1,
            points: [],
            deletedRouteIDs: []
        )
        try await store.enqueueWorkoutRouteUploads(
            [payload], destination: configuration.destination,
            appVersion: configuration.workoutRouteCapabilityVersion
        )
    }

    private func samples(_ count: Int) -> HealthKitFetchResult {
        HealthKitFetchResult(quantitySamples: (0..<count).map { index in
            HealthQuantitySampleDTO(
                uuid: UUID(), type: .stepCount, value: Double(index), unit: .count,
                startAt: now.addingTimeInterval(-60), endAt: now, sourceName: "Mi Fitness",
                sourceBundleIdentifier: "com.example.fitness", metadata: [:]
            )
        }, categorySamples: [], sleepSamples: [], workoutSamples: [])
    }

    func testStopCancelsIncrementalRunMidUploadWithoutMarkingBatchesFailed() async throws {
        let store = try SQLiteLocalStore(url: databaseURL())
        let reader = MaintenanceHealthReader(incremental: HealthKitIncrementalResult(
            fetchResult: samples(205), anchors: [.stepCount: "after-read"], deletions: []))
        let uploader = StallingUploader()
        let runner = IncrementalSyncRunner(store: store, reader: reader, uploader: uploader)
        let startedAt = Date()
        let task = Task {
            try await runner.run(
                types: [.stepCount], configuration: configuration, now: now, calendar: calendar
            )
        }
        await uploader.waitUntilUploadStarts()
        task.cancel()
        let result = await task.result

        XCTAssertLessThan(Date().timeIntervalSince(startedAt), 10)
        XCTAssertThrowsError(try result.get()) { XCTAssertTrue($0 is CancellationError, "\($0)") }
        let attempts = await uploader.attempts
        XCTAssertEqual(attempts, 1)
        let pending = try await store.pendingBatches()
        XCTAssertEqual(pending.map(\.payload.metrics.count).sorted(), [5, 100, 100])
        XCTAssertTrue(pending.allSatisfy { $0.attemptCount == 0 })
    }

    func testFreshDeletionSuppressesOldAdditionWhileRetainingUnrelatedQueuedData() async throws {
        let url = databaseURL()
        let store = try SQLiteLocalStore(url: url)
        let oldSamples = samples(2)
        let oldPayload = try HealthNormalizer().payload(deviceID: configuration.deviceID,
            dateRange: SyncDateRange(start: now, end: now), timezone: "UTC",
            quantitySamples: oldSamples.quantitySamples, sleepSamples: [], workoutSamples: [])
        try await store.enqueueBatch(
            SyncBatch(payload: oldPayload, destination: "https://example.com", attemptCount: 2)
        )
        let deletedID = oldPayload.metrics[0].id
        let reader = MaintenanceHealthReader(incremental: HealthKitIncrementalResult(
            fetchResult: .empty,
            anchors: [.heartRate: "after-delete"],
            deletions: [HealthRecordDeletion(id: deletedID, kind: .metric)]
        ))
        do {
            try await IncrementalSyncRunner(
                store: store, reader: reader, uploader: MaintenanceUploader(fails: true)
            ).run(
                types: [.heartRate], configuration: configuration, now: now, calendar: calendar
            )
            XCTFail("The failed deletion must remain queued")
        } catch {}
        let reopened = try SQLiteLocalStore(url: url)
        let pending = try await reopened.pendingBatches()
        XCTAssertFalse(pending.flatMap { $0.payload.metrics }.contains { $0.id == deletedID })
        XCTAssertTrue(
            pending.flatMap { $0.payload.metrics }.contains { $0.id == oldPayload.metrics[1].id }
        )
        XCTAssertEqual(pending.flatMap { $0.payload.deletions }.map(\.id), [deletedID])
        let uploader = MaintenanceUploader()
        try await IncrementalSyncRunner(
            store: reopened, reader: MaintenanceHealthReader(), uploader: uploader
        ).run(
            types: [.heartRate], configuration: configuration,
            now: now.addingTimeInterval(15 * 60), calendar: calendar
        )
        let retried = await uploader.payloads
        XCTAssertFalse(retried.flatMap(\.metrics).contains { $0.id == deletedID })
        let remaining = try await reopened.pendingBatches()
        XCTAssertTrue(remaining.isEmpty)
    }

    func testNewerSampleCannotBeOverwrittenByAnOlderPendingSnapshot() async throws {
        let store = try SQLiteLocalStore(url: databaseURL())
        let old = samples(1).quantitySamples[0]
        let oldPayload = try HealthNormalizer().payload(deviceID: configuration.deviceID,
            dateRange: SyncDateRange(
                start: now, end: now
            ), timezone: "UTC", quantitySamples: [old], sleepSamples: [], workoutSamples: [])
        try await store.enqueueBatch(
            SyncBatch(payload: oldPayload, destination: "https://example.com", attemptCount: 2)
        )
        let newer = HealthQuantitySampleDTO(
            uuid: old.uuid, type: old.type, value: 999, unit: old.unit,
            startAt: old.startAt, endAt: old.endAt, sourceName: old.sourceName,
            sourceBundleIdentifier: old.sourceBundleIdentifier, metadata: [:]
        )
        let reader = MaintenanceHealthReader(incremental: HealthKitIncrementalResult(
            fetchResult: HealthKitFetchResult(
                quantitySamples: [newer], categorySamples: [], sleepSamples: [], workoutSamples: []
            ),
            anchors: [:], deletions: []))
        let uploader = MaintenanceUploader()
        try await IncrementalSyncRunner(store: store, reader: reader, uploader: uploader)
            .run(types: [.heartRate], configuration: configuration, now: now, calendar: calendar)
        let payloads = await uploader.payloads
        XCTAssertEqual(payloads.flatMap(\.metrics).map(\.value), [999])
    }

    @MainActor
    func testInitialImportReportsProgressAsBatchesAreAcknowledged() async throws {
        let store = try SQLiteLocalStore(url: databaseURL())
        let reader = MaintenanceHealthReader(incremental: HealthKitIncrementalResult(
            fetchResult: samples(150), anchors: [.heartRate: "saved-anchor"], deletions: []))
        let uploader = MaintenanceUploader()
        var progress: [Double] = []
        try await IncrementalSyncRunner(store: store, reader: reader, uploader: uploader)
            .run(types: [.heartRate], configuration: configuration, now: now, calendar: calendar) {
                progress.append($0)
            }

        XCTAssertEqual(progress, [0.25, 0.5, 0.75, 1])
        let payloads = await uploader.payloads
        XCTAssertEqual(payloads.map(\.metrics.count), [100, 50])
    }

    func testInitialImportRetryDrainsEveryQueuedBatch() async throws {
        let url = databaseURL()
        let store = try SQLiteLocalStore(url: url)
        let reader = MaintenanceHealthReader(incremental: HealthKitIncrementalResult(
            fetchResult: samples(450), anchors: [.heartRate: "saved-anchor"], deletions: []))
        do {
            try await IncrementalSyncRunner(
                store: store, reader: reader, uploader: MaintenanceUploader(fails: true)
            ).run(
                types: [.heartRate], configuration: configuration, now: now, calendar: calendar,
                isInitialImport: true
            )
            XCTFail("An unacknowledged import must fail")
        } catch {}

        let foreign = SyncBatch(
            payload: .empty(
                deviceID: configuration.deviceID, dateRange: SyncDateRange(start: now, end: now),
                timezone: "UTC"
            ),
            destination: "https://other.example"
        )
        try await store.enqueueBatch(foreign)
        let reopened = try SQLiteLocalStore(url: url)
        let retry = MaintenanceHealthReader()
        let uploader = MaintenanceUploader()
        try await IncrementalSyncRunner(store: reopened, reader: retry, uploader: uploader)
            .run(
                types: [.heartRate], configuration: configuration, now: now, calendar: calendar,
                isInitialImport: true
            )

        let pending = try await reopened.pendingBatches()
        let acknowledged = await uploader.payloads
        XCTAssertEqual(pending.map(\.id), [foreign.id])
        XCTAssertEqual(acknowledged.flatMap(\.metrics).count, 450)
    }

    func testInterruptedInitialImportResumesFromDurablePageWithoutSkippingOrDuplicatingRecords(
    ) async throws {
        let url = databaseURL()
        let store = try SQLiteLocalStore(url: url)
        let firstPage = HealthKitHistoryPage(
            fetchResult: samples(1), deletions: [], anchors: [.stepCount: "page-1"],
            completedTypes: []
        )
        let secondPage = HealthKitHistoryPage(
            fetchResult: samples(1), deletions: [], anchors: [.stepCount: "page-2"],
            completedTypes: [.stepCount]
        )
        let interruptedReader = MaintenanceHealthReader()
        await interruptedReader.setHistoryPages([firstPage, secondPage], failAfterPageCount: 1)
        let firstUploader = MaintenanceUploader()
        do {
            try await IncrementalSyncRunner(
                store: store, reader: interruptedReader, uploader: firstUploader
            ).run(
                types: [.stepCount], configuration: configuration, now: now, calendar: calendar,
                isInitialImport: true
            )
            XCTFail("The synthetic interruption must stop the import after its first staged page")
        } catch {
            XCTAssertEqual((error as? URLError)?.code, .timedOut)
        }

        let reopened = try SQLiteLocalStore(url: url)
        let checkpoint = try await reopened.historyImportCheckpoints(
            scopeKey: HistoryImportScope.key(
                destination: configuration.destination, types: [.stepCount], mode: "initial"
            )
        )
        XCTAssertEqual(checkpoint[HealthDataType.stepCount.rawValue]?.anchor, "page-1")
        XCTAssertFalse(checkpoint[HealthDataType.stepCount.rawValue]?.isComplete ?? true)

        let resumedReader = MaintenanceHealthReader()
        await resumedReader.setHistoryPages([firstPage, secondPage])
        let resumedUploader = MaintenanceUploader()
        let resumedWithData = try await IncrementalSyncRunner(
            store: reopened, reader: resumedReader, uploader: resumedUploader
        ).run(
            types: [.stepCount], configuration: configuration, now: now.addingTimeInterval(60),
            calendar: calendar, isInitialImport: true
        )
        XCTAssertTrue(resumedWithData.foundData)

        let resumedAnchors = await resumedReader.receivedHistoryPageAnchors
        XCTAssertEqual(resumedAnchors.first?[.stepCount], "page-1")
        let firstPayloads = await firstUploader.payloads
        let resumedPayloads = await resumedUploader.payloads
        let ids = (firstPayloads + resumedPayloads).flatMap { $0.metrics.map(\.id) }
        XCTAssertEqual(ids.count, 2)
        let pageSamples = firstPage.fetchResult.quantitySamples
            + secondPage.fetchResult.quantitySamples
        let expectedIDs = pageSamples.map { "healthkit:\($0.uuid.uuidString)" }
        XCTAssertEqual(Set(ids), Set(expectedIDs))
        XCTAssertEqual(Set(ids).count, 2)
        let finalCheckpoint = try await reopened.historyImportCheckpoints(
            scopeKey: HistoryImportScope.key(
                destination: configuration.destination, types: [.stepCount], mode: "initial"
            )
        )
        XCTAssertEqual(finalCheckpoint[HealthDataType.stepCount.rawValue]?.anchor, "page-2")
        XCTAssertTrue(finalCheckpoint[HealthDataType.stepCount.rawValue]?.isComplete ?? false)
    }

    func testStagedInitialPageSurvivesInterruptionBeforeUploadAndResumes() async throws {
        let url = databaseURL()
        let store = try SQLiteLocalStore(url: url)
        let firstPage = HealthKitHistoryPage(
            fetchResult: samples(1), deletions: [], anchors: [.stepCount: "page-1"],
            completedTypes: []
        )
        let secondPage = HealthKitHistoryPage(
            fetchResult: samples(1), deletions: [], anchors: [.stepCount: "page-2"],
            completedTypes: [.stepCount]
        )
        let interruptedReader = MaintenanceHealthReader()
        await interruptedReader.setHistoryPages([firstPage, secondPage])
        let interruptedUploader = MaintenanceUploader()
        do {
            try await IncrementalSyncRunner(
                store: store,
                reader: interruptedReader,
                uploader: interruptedUploader,
                afterInitialPageStaged: { throw URLError(.cancelled) }
            ).run(
                types: [.stepCount], configuration: configuration, now: now, calendar: calendar,
                isInitialImport: true
            )
            XCTFail("The synthetic interruption must happen before the first page upload")
        } catch {
            XCTAssertEqual((error as? URLError)?.code, .cancelled)
        }

        let stagedBeforeUpload = try await store.pendingBatches()
        let interruptedUploads = await interruptedUploader.payloads
        let checkpoint = try await store.historyImportCheckpoints(
            scopeKey: HistoryImportScope.key(
                destination: configuration.destination, types: [.stepCount], mode: "initial"
            )
        )
        XCTAssertEqual(stagedBeforeUpload.flatMap { $0.payload.metrics.map(\.id) }.count, 1)
        XCTAssertTrue(interruptedUploads.isEmpty)
        XCTAssertEqual(checkpoint[HealthDataType.stepCount.rawValue]?.anchor, "page-1")
        XCTAssertFalse(checkpoint[HealthDataType.stepCount.rawValue]?.isComplete ?? true)

        let reopened = try SQLiteLocalStore(url: url)
        let resumedReader = MaintenanceHealthReader()
        await resumedReader.setHistoryPages([firstPage, secondPage])
        let resumedUploader = MaintenanceUploader()
        try await IncrementalSyncRunner(
            store: reopened, reader: resumedReader, uploader: resumedUploader
        ).run(
            types: [.stepCount], configuration: configuration, now: now.addingTimeInterval(60),
            calendar: calendar, isInitialImport: true
        )

        let uploads = await resumedUploader.payloads
        let ids = uploads.flatMap { $0.metrics.map(\.id) }
        let remaining = try await reopened.pendingBatches()
        let pageSamples = firstPage.fetchResult.quantitySamples
            + secondPage.fetchResult.quantitySamples
        let expectedIDs = pageSamples.map { "healthkit:\($0.uuid.uuidString)" }
        XCTAssertEqual(Set(ids), Set(expectedIDs))
        XCTAssertEqual(ids.count, 2)
        XCTAssertEqual(Set(ids).count, 2)
        XCTAssertTrue(remaining.isEmpty)
    }

    func testClearingInitialImportQueueReplaysDiscardedPage() async throws {
        let store = try SQLiteLocalStore(url: databaseURL())
        let page = HealthKitHistoryPage(
            fetchResult: samples(1), deletions: [], anchors: [.stepCount: "end"],
            completedTypes: [.stepCount]
        )
        let reader = MaintenanceHealthReader()
        await reader.setHistoryPages([page])
        let runner = IncrementalSyncRunner(
            store: store, reader: reader, uploader: MaintenanceUploader(),
            afterInitialPageStaged: { throw URLError(.cancelled) }
        )
        do {
            try await runner.run(
                types: [.stepCount], configuration: configuration, now: now, calendar: calendar,
                isInitialImport: true
            )
            XCTFail("The staged page should not upload")
        } catch let error as URLError {
            XCTAssertEqual(error.code, .cancelled)
        }
        let cleared = try await store.clearPendingBatches()
        XCTAssertEqual(cleared.records, 1)

        let uploader = MaintenanceUploader()
        try await IncrementalSyncRunner(store: store, reader: reader, uploader: uploader)
            .run(
                types: [.stepCount], configuration: configuration, now: now, calendar: calendar,
                isInitialImport: true
            )
        let anchors = await reader.receivedHistoryPageAnchors
        let records = await uploader.payloads.flatMap(\.metrics)
        XCTAssertEqual(anchors, [[:], [:]])
        XCTAssertEqual(
            records.map(\.id),
            page.fetchResult.quantitySamples.map { "healthkit:\($0.uuid.uuidString)" }
        )
    }

    func testFirstSyncCompletesWhenSelectedTypeIsUnavailable() async throws {
        let store = try SQLiteLocalStore(url: databaseURL())
        let reader = MaintenanceHealthReader()
        await reader.setHistoryPages([
            HealthKitHistoryPage(
                fetchResult: .empty, deletions: [], anchors: [:], completedTypes: [.cyclingSpeed]
            ),
            HealthKitHistoryPage(
                fetchResult: samples(1), deletions: [], anchors: [.heartRate: "heart-rate"],
                completedTypes: [.heartRate]
            )
        ])
        let uploader = MaintenanceUploader()
        try await IncrementalSyncRunner(store: store, reader: reader, uploader: uploader)
            .run(
                types: [.cyclingSpeed, .heartRate], configuration: configuration, now: now,
                calendar: calendar, isInitialImport: true
            )
        let skipped = try await store.loadAnchor(for: .cyclingSpeed)
        let saved = try await store.loadAnchor(for: .heartRate)
        let records = await uploader.payloads.flatMap(\.metrics)
        let reconciliation = await reader.receivedAnchors
        XCTAssertEqual(reconciliation, [[.heartRate: "heart-rate"]])
        XCTAssertNil(skipped)
        XCTAssertEqual(saved, "heart-rate")
        XCTAssertEqual(records.count, 1)
    }

    func testInitialImportStartsFromCompletedGlobalAnchorInsteadOfRereadingHistory() async throws {
        let store = try SQLiteLocalStore(url: databaseURL())
        try await store.saveAnchor(
            "completed-anchor", for: .stepCount, destination: configuration.destination
        )
        let reader = MaintenanceHealthReader()
        let uploader = MaintenanceUploader()

        try await IncrementalSyncRunner(store: store, reader: reader, uploader: uploader)
            .run(
                types: [.stepCount], configuration: configuration, now: now, calendar: calendar,
                isInitialImport: true
            )

        let pageAnchors = await reader.receivedHistoryPageAnchors
        let incrementalAnchors = await reader.receivedAnchors
        XCTAssertEqual(pageAnchors, [[.stepCount: "completed-anchor"]])
        XCTAssertEqual(incrementalAnchors.count, 2)
        XCTAssertTrue(incrementalAnchors.allSatisfy { $0[.stepCount] == "completed-anchor" })
    }

    func testInitialImportDoesNotUseGlobalAnchorFromAnotherDestination() async throws {
        let store = try SQLiteLocalStore(url: databaseURL())
        let oldDestination = "https://old.example.com"
        let newConfiguration = UploadConfiguration(
            baseURL: "https://new.example.com", token: configuration.token,
            deviceID: configuration.deviceID, appVersion: configuration.appVersion
        )
        try await store.setInitialImportCompleted(false)
        try await store.saveAnchor(
            "old-destination-anchor", for: .stepCount, destination: oldDestination
        )
        let page = HealthKitHistoryPage(
            fetchResult: samples(1), deletions: [], anchors: [.stepCount: "new-destination-anchor"],
            completedTypes: [.stepCount]
        )
        let reader = MaintenanceHealthReader()
        await reader.setHistoryPages([page])

        try await IncrementalSyncRunner(
            store: store, reader: reader, uploader: MaintenanceUploader()
        ).run(
            types: [.stepCount], configuration: newConfiguration, now: now, calendar: calendar,
            isInitialImport: true
        )

        let pageAnchors = await reader.receivedHistoryPageAnchors
        XCTAssertTrue(pageAnchors.first?.isEmpty ?? false)
        let savedAnchorDestination = try await store.loadAnchorDestination(for: .stepCount)
        XCTAssertEqual(savedAnchorDestination, newConfiguration.destination)
    }

    func testIncrementalRunReportsSuccessfulPendingRetryAsData() async throws {
        let store = try SQLiteLocalStore(url: databaseURL())
        let batch = SyncBatch(
            payload: .empty(
                deviceID: configuration.deviceID,
                dateRange: SyncDateRange(start: now, end: now),
                timezone: "UTC"
            ),
            destination: configuration.destination,
            createdAt: now.addingTimeInterval(-60)
        )
        try await store.enqueueBatch(batch)
        let uploader = MaintenanceUploader()
        let runner = IncrementalSyncRunner(
            store: store, reader: MaintenanceHealthReader(), uploader: uploader
        )

        let foundData = try await runner.run(
            types: [.heartRate], configuration: configuration, now: now, calendar: calendar
        )
        let pending = try await store.pendingBatches()
        let uploadedPayloads = await uploader.payloads

        XCTAssertTrue(foundData.foundData)
        XCTAssertTrue(pending.isEmpty)
        XCTAssertEqual(uploadedPayloads.count, 1)
    }

    func testIncrementalRunReportsSuccessfulPendingWorkoutRouteAsData() async throws {
        let store = try SQLiteLocalStore(url: databaseURL())
        try await enqueuePendingWorkoutRoute(in: store)
        let routeUploader = MaintenanceWorkoutRouteUploader()
        let runner = IncrementalSyncRunner(
            store: store,
            reader: MaintenanceHealthReader(),
            uploader: MaintenanceUploader(),
            routeUploader: routeUploader
        )

        let foundData = try await runner.run(
            types: [.workouts], configuration: configuration, now: now, calendar: calendar,
            includeWorkoutRoutes: true
        )
        let uploadCount = await routeUploader.uploadCount
        let pendingRoutes = try await store.pendingWorkoutRouteBatches(
            destination: configuration.destination
        )

        XCTAssertTrue(foundData.foundData)
        XCTAssertEqual(uploadCount, 1)
        XCTAssertTrue(pendingRoutes.isEmpty)
    }

    func testIncrementalRunReportsPendingWorkoutRouteFailureCategory() async throws {
        let store = try SQLiteLocalStore(url: databaseURL())
        try await enqueuePendingWorkoutRoute(in: store)
        let runner = IncrementalSyncRunner(
            store: store,
            reader: MaintenanceHealthReader(),
            uploader: MaintenanceUploader(),
            routeUploader: MaintenanceWorkoutRouteUploader(fails: true)
        )

        do {
            _ = try await runner.run(
                types: [.workouts], configuration: configuration, now: now, calendar: calendar,
                includeWorkoutRoutes: true
            )
            XCTFail("A failed pending route upload must be reported to diagnostics.")
        } catch let error as BackfillSyncError {
            XCTAssertEqual(error, .categorizedUploadFailed(.network))
        }
    }

    func testCoalescedAutomaticDiagnosticKeepsFollowUpSyncOutcome() {
        let completed = SyncDiagnosticCompletion(
            syncOutcome: .completed(hasData: true), wasCoalesced: true
        )
        XCTAssertEqual(completed.outcome, .completed)
        XCTAssertEqual(completed.detail, "This callback was coalesced with an active sync.")

        let noData = SyncDiagnosticCompletion(
            syncOutcome: .completed(hasData: false), wasCoalesced: true
        )
        XCTAssertEqual(noData.outcome, .noData)
        XCTAssertTrue(noData.detail?.contains("No new Apple Health samples were found.") == true)
        XCTAssertTrue(noData.detail?.contains("coalesced with an active sync") == true)

        let failed = SyncDiagnosticCompletion(
            syncOutcome: .failed(.network), wasCoalesced: true
        )
        XCTAssertEqual(failed.outcome, .failed)
        XCTAssertEqual(failed.failureCategory, .network)
    }

    func testPendingOnlyRetrySplitsLegacyBatchesWithoutReadingHealthKit() async throws {
        let store = try SQLiteLocalStore(url: databaseURL())
        let legacyPayload = try HealthNormalizer().payload(
            deviceID: configuration.deviceID, dateRange: SyncDateRange(
                start: now, end: now
            ), timezone: "UTC",
            quantitySamples: samples(205).quantitySamples, sleepSamples: [], workoutSamples: []
        )
        try await store.enqueueBatch(
            SyncBatch(payload: legacyPayload, destination: configuration.destination)
        )
        let reader = MaintenanceHealthReader()
        let uploader = MaintenanceUploader()
        let runner = IncrementalSyncRunner(store: store, reader: reader, uploader: uploader)

        try await runner.retryPendingUploads(configuration: configuration, now: now)

        let payloads = await uploader.payloads
        let reads = await reader.receivedAnchors
        XCTAssertEqual(payloads.map(\.metrics.count), [100, 100, 5])
        XCTAssertTrue(reads.isEmpty)
    }

    func testFreshIncrementalIsChunkedBeforeStaleRetryAndAnchorsSurviveRestart() async throws {
        let url = databaseURL()
        let store = try SQLiteLocalStore(url: url)
        let stale = SyncBatch(
            payload: .empty(
                deviceID: configuration.deviceID,
                dateRange: SyncDateRange(start: .distantPast, end: .distantPast), timezone: "UTC"
            ),
            destination: "https://example.com", attemptCount: 2
        )
        try await store.enqueueBatch(stale)
        let reader = MaintenanceHealthReader(
            incremental: HealthKitIncrementalResult(
                fetchResult: samples(205), anchors: [.stepCount: "new-anchor"],
                deletions: [HealthRecordDeletion(id: "healthkit:deleted", kind: .metric)]
            )
        )
        let uploader = MaintenanceUploader()
        let runner = IncrementalSyncRunner(store: store, reader: reader, uploader: uploader)
        try await runner.run(
            types: [.stepCount], configuration: configuration, now: now, calendar: calendar
        )
        let payloads = await uploader.payloads
        XCTAssertEqual(payloads.prefix(3).map(\.metrics.count), [100, 100, 5])
        XCTAssertEqual(payloads[3].deletions.count, 1)
        XCTAssertEqual(payloads.last?.exportID, stale.payload.exportID)
        XCTAssertTrue(
            payloads.allSatisfy { $0.metrics.count + $0.workouts.count + $0.deletions.count <= 100 }
        )
        let reopened = try SQLiteLocalStore(url: url)
        let anchor = try await reopened.loadAnchor(for: .stepCount)
        let pending = try await reopened.pendingBatches()
        XCTAssertEqual(anchor, "new-anchor")
        XCTAssertTrue(pending.isEmpty)
    }

    func testTimeoutKeepsEveryChunkAndReplaysSameExportAfterRestart() async throws {
        let url = databaseURL()
        let store = try SQLiteLocalStore(url: url)
        let reader = MaintenanceHealthReader(
            incremental: HealthKitIncrementalResult(
                fetchResult: samples(205), anchors: [.heartRate: "saved-anchor"], deletions: []
            )
        )
        let failing = MaintenanceUploader(fails: true)
        do {
            try await IncrementalSyncRunner(
                store: store, reader: reader, uploader: failing
            ).run(types: [.heartRate], configuration: configuration, now: now, calendar: calendar)
            XCTFail("A timed-out upload must remain visibly unsuccessful")
        } catch {}
        let attempted = await failing.payloads
        let pending = try await store.pendingBatches()
        XCTAssertEqual(attempted.count, 1)
        XCTAssertEqual(pending.count, 3)
        XCTAssertEqual(pending.reduce(0) { $0 + $1.payload.metrics.count }, 205)
        let reopened = try SQLiteLocalStore(url: url)
        let succeeding = MaintenanceUploader()
        let resumedReader = MaintenanceHealthReader()
        try await IncrementalSyncRunner(
            store: reopened, reader: resumedReader, uploader: succeeding
        ).run(
            types: [.heartRate], configuration: configuration, now: now.addingTimeInterval(15 * 60),
            calendar: calendar
        )
        let replayed = await succeeding.payloads
        let receivedAnchors = await resumedReader.receivedAnchors
        let remaining = try await reopened.pendingBatches()
        XCTAssertTrue(replayed.contains { $0.exportID == attempted.first?.exportID })
        XCTAssertEqual(receivedAnchors.first?[.heartRate], "saved-anchor")
        XCTAssertTrue(remaining.isEmpty)
    }

    func testRollingReadPreservesSourceAndRunsOncePerLocalDayAcrossRestart() async throws {
        let url = databaseURL()
        let store = try SQLiteLocalStore(url: url)
        let reader = MaintenanceHealthReader()
        let raw = samples(1)
        await reader.setRaw(raw)
        let uploader = MaintenanceUploader()
        try await IncrementalSyncRunner(
            store: store, reader: reader, uploader: uploader
        ).run(
            types: [.stepCount, .sleepAnalysis, .workouts, .heartRate],
            configuration: configuration, now: now, calendar: calendar
        )
        let reopened = try SQLiteLocalStore(url: url)
        let runner = IncrementalSyncRunner(store: reopened, reader: reader, uploader: uploader)
        try await runner.run(
            types: [.stepCount, .sleepAnalysis, .workouts, .heartRate],
            configuration: configuration, now: now.addingTimeInterval(3600), calendar: calendar
        )
        let requests = await reader.rawRequests
        let sent = await uploader.payloads
        XCTAssertEqual(requests.count, 1)
        XCTAssertEqual(requests.first?.0, [.stepCount, .sleepAnalysis, .workouts])
        XCTAssertEqual(
            requests.first?.1,
            calendar.date(byAdding: .day, value: -3, to: calendar.startOfDay(for: now))
        )
        XCTAssertEqual(
            sent.first?.metrics.first?.id, "healthkit:\(raw.quantitySamples[0].uuid.uuidString)"
        )
        XCTAssertEqual(sent.first?.metrics.first?.sourceName, "Mi Fitness")
        XCTAssertEqual(sent.first?.metrics.first?.sourceBundleID, "com.example.fitness")
        try await runner.run(
            types: [.stepCount], configuration: configuration,
            now: calendar.date(byAdding: .day, value: 1, to: now)!, calendar: calendar
        )
        let nextRequests = await reader.rawRequests
        XCTAssertEqual(nextRequests.count, 2)
    }

    func testFailedReconciliationDoesNotRepeatOnEveryWake() async throws {
        let store = try SQLiteLocalStore(url: databaseURL())
        let reader = MaintenanceHealthReader()
        await reader.setRaw(.empty, fail: true)
        let runner = IncrementalSyncRunner(
            store: store, reader: reader, uploader: MaintenanceUploader()
        )
        do {
            try await runner.run(
                types: [.stepCount], configuration: configuration, now: now, calendar: calendar
            )
            XCTFail("Read error must be surfaced")
        } catch {}
        try await runner.run(
            types: [.stepCount], configuration: configuration, now: now.addingTimeInterval(3600),
            calendar: calendar
        )
        let requests = await reader.rawRequests
        XCTAssertEqual(requests.count, 1)
    }

    func testFailedReconciliationUploadsPendingBatchBeforeRethrowingReadError() async throws {
        let url = databaseURL()
        let store = try SQLiteLocalStore(url: url)
        let batch = SyncBatch(payload: .empty(deviceID: configuration.deviceID,
            dateRange: SyncDateRange(
                start: now, end: now
            ), timezone: "UTC"), destination: "https://example.com", attemptCount: 2)
        try await store.enqueueBatch(batch)
        let reader = MaintenanceHealthReader()
        await reader.setRaw(.empty, fail: true)
        let uploader = MaintenanceUploader()
        let runner = IncrementalSyncRunner(store: store, reader: reader, uploader: uploader)

        do {
            try await runner.run(
                types: [.stepCount], configuration: configuration, now: now, calendar: calendar
            )
            XCTFail("Read error must be surfaced after retrying pending uploads")
        } catch {
            XCTAssertEqual((error as? URLError)?.code, .notConnectedToInternet)
        }

        let reopened = try SQLiteLocalStore(url: url)
        let pending = try await reopened.pendingBatches()
        XCTAssertTrue(pending.isEmpty)
        let payloads = await uploader.payloads
        XCTAssertEqual(payloads.map(\.exportID), [batch.payload.exportID])
        try await IncrementalSyncRunner(store: reopened, reader: reader, uploader: uploader)
            .run(
                types: [.stepCount], configuration: configuration,
                now: now.addingTimeInterval(3600), calendar: calendar
            )
        let requests = await reader.rawRequests
        XCTAssertEqual(requests.count, 1)
    }

    func testFailedReconciliationPreservesReadErrorWhenPendingRetryFails() async throws {
        let store = try SQLiteLocalStore(url: databaseURL())
        let batch = SyncBatch(payload: .empty(deviceID: configuration.deviceID,
            dateRange: SyncDateRange(
                start: now, end: now
            ), timezone: "UTC"), destination: "https://example.com", attemptCount: 2)
        try await store.enqueueBatch(batch)
        let reader = MaintenanceHealthReader()
        await reader.setRaw(.empty, fail: true)
        let uploader = MaintenanceUploader(fails: true)
        let runner = IncrementalSyncRunner(store: store, reader: reader, uploader: uploader)

        do {
            try await runner.run(
                types: [.stepCount], configuration: configuration, now: now, calendar: calendar
            )
            XCTFail("Read error must be preserved when retrying also fails")
        } catch {
            XCTAssertEqual((error as? URLError)?.code, .notConnectedToInternet)
        }

        let pending = try await store.pendingBatches()
        XCTAssertEqual(pending.map(\.id), [batch.id])
        XCTAssertEqual(pending.first?.attemptCount, 3)
        try await runner.run(
            types: [.stepCount], configuration: configuration, now: now.addingTimeInterval(60),
            calendar: calendar
        )
        let payloads = await uploader.payloads
        XCTAssertEqual(payloads.map(\.exportID), [batch.payload.exportID])
    }

    func testBacklogRetriesMultipleBatchesTheSameDayWithDurableCooldown() async throws {
        let url = databaseURL()
        let store = try SQLiteLocalStore(url: url)
        for index in 0..<4 {
            try await store.enqueueBatch(
                SyncBatch(
                    payload: .empty(
                        deviceID: configuration.deviceID,
                        dateRange: SyncDateRange(start: now, end: now), timezone: "UTC"
                    ),
                    destination: "https://example.com",
                    createdAt: now.addingTimeInterval(Double(index)), attemptCount: 2
                )
            )
        }
        let reader = MaintenanceHealthReader()
        let uploader = MaintenanceUploader(fails: true)
        let runner = IncrementalSyncRunner(store: store, reader: reader, uploader: uploader)
        do { try await runner.run(
            types: [.heartRate], configuration: configuration, now: now, calendar: calendar
        ) } catch {}
        let firstRun = await uploader.payloads
        XCTAssertEqual(firstRun.count, 3)

        let reopened = try SQLiteLocalStore(url: url)
        let succeeding = MaintenanceUploader()
        let resumed = IncrementalSyncRunner(store: reopened, reader: reader, uploader: succeeding)
        try await resumed.run(
            types: [.heartRate], configuration: configuration, now: now.addingTimeInterval(60),
            calendar: calendar
        )
        let secondRun = await succeeding.payloads
        XCTAssertEqual(secondRun.count, 1)
        XCTAssertFalse(firstRun.contains { $0.exportID == secondRun.first?.exportID })

        try await resumed.run(
            types: [.heartRate], configuration: configuration, now: now.addingTimeInterval(15 * 60),
            calendar: calendar
        )
        let recovered = await succeeding.payloads
        let pending = try await reopened.pendingBatches()
        XCTAssertEqual(Set(recovered.dropFirst().map(\.exportID)), Set(firstRun.map(\.exportID)))
        XCTAssertTrue(pending.isEmpty)
    }

    func testFailedNewUploadStillDrainsOlderQueuedBatches() async throws {
        let store = try SQLiteLocalStore(url: databaseURL())
        let payload = SyncPayload.empty(deviceID: configuration.deviceID,
            dateRange: SyncDateRange(start: .distantPast, end: .distantPast), timezone: "UTC")
        let unattempted = SyncBatch(
            payload: payload, destination: configuration.destination, createdAt: .distantPast
        )
        let failed = SyncBatch(payload: .empty(
            deviceID: configuration.deviceID, dateRange: payload.dateRange, timezone: "UTC"
        ),
            destination: configuration.destination, createdAt: .distantPast, attemptCount: 2)
        try await store.enqueueBatch(unattempted)
        try await store.enqueueBatch(failed)
        let reader = MaintenanceHealthReader(
            incremental: HealthKitIncrementalResult(
                fetchResult: samples(1), anchors: [:], deletions: []
            )
        )
        let uploader = FailingForDateRangeStartUploader(failingStart: now)
        let runner = IncrementalSyncRunner(store: store, reader: reader, uploader: uploader)

        do {
            try await runner.run(
                types: [.heartRate], configuration: configuration, now: now, calendar: calendar
            )
            XCTFail("New upload failure must remain visible")
        } catch {
            XCTAssertEqual(
                error.localizedDescription, SyncDiagnosticFailureCategory.network.userMessage
            )
        }

        let attempted = await uploader.uploadedIDs
        let remaining = try await store.pendingBatches()
        XCTAssertEqual(Array(attempted.dropFirst()), [unattempted.id, failed.id])
        XCTAssertEqual(remaining.map(\.id), Array(attempted.prefix(1)))
    }
}


final class PagedBackfillQueueTests: XCTestCase {
    func testFailedRawPageIsDurableAndStopsReadingUntilRetry() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(
            UUID().uuidString
        )
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("backfill.sqlite")
        let store = try SQLiteLocalStore(url: url)
        let engine = SyncEngine(store: store, uploader: FailingUploader())
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        let end = start.addingTimeInterval(60)
        let samples = (0..<100).map { _ in
            HKQuantitySample(
                type: HKQuantityType(.oxygenSaturation),
                quantity: HKQuantity(unit: .percent(), doubleValue: 0.97), start: start, end: start
            )
        }
        var reads = 0
        let manager = HealthKitManager(backfillPageReader: { _, _, _, _ in
            reads += 1
            return .init(samples: samples, deletedCount: 0, anchor: HKQueryAnchor(fromValue: reads))
        })
        let configuration = UploadConfiguration(
            baseURL: "https://example.com", token: "fixture-token", deviceID: "fixture",
            appVersion: "1.0"
        )
        do {
            try await manager.forEachBackfillBatch(
                types: [.oxygenSaturation], start: start, end: end, mode: .rawSamples
            ) { page in
                let payload = try HealthNormalizer().payload(
                    deviceID: "fixture", dateRange: SyncDateRange(start: start, end: end),
                    timezone: "UTC", quantitySamples: page.quantitySamples, sleepSamples: [],
                    workoutSamples: []
                )
                for upload in BackfillSync.uploadPayloads(for: payload) {
                    let queued = try await engine.queue(
                        payload: upload, destination: "https://example.com"
                    )
                    try BackfillSync.validateUpload(
                        await engine.uploadQueuedBatch(queued, configuration: configuration)
                    )
                }
            }
            XCTFail("Failed upload must stop pagination")
        } catch { XCTAssertTrue(error is BackfillSyncError) }
        XCTAssertEqual(reads, 1)
        let reopened = try SQLiteLocalStore(url: url)
        let pending = try await reopened.pendingBatches()
        XCTAssertEqual(pending.count, 1)
        XCTAssertEqual(pending[0].payload.metrics.count, 100)
        XCTAssertEqual(
            Set(pending[0].payload.metrics.map(\.id)),
            Set(samples.map { "healthkit:\($0.uuid.uuidString)" })
        )
        let retry = SyncEngine(store: reopened, uploader: SucceedingUploader())
        let result = await retry.uploadPending(configuration: configuration)
        XCTAssertEqual(result.uploadedCount, 1)
        let remaining = try await reopened.pendingBatches()
        XCTAssertTrue(remaining.isEmpty)
    }
}

final class UploadDestinationContractTests: XCTestCase {
    private let hosted = AppSettings.hostedBackendURL
    private let own = UploadConfiguration(
        baseURL: "https://mine.example/", token: "token", deviceID: "device", appVersion: "1.0"
    )

    private func emptyPayload() -> SyncPayload {
        .empty(
            deviceID: "device", dateRange: SyncDateRange(start: .distantPast, end: .distantPast),
            timezone: "UTC"
        )
    }

    private func hrvPayload(_ indices: Range<Int>, date: Date) -> SyncPayload {
        let metrics = indices.map { index in
            HealthMetric(
                id: "synthetic-hrv-\(index)",
                type: HealthDataType.hrvSDNN.rawValue,
                value: Double(index),
                unit: "ms",
                startAt: date,
                endAt: date,
                sourceName: "Synthetic Fixture",
                sourceBundleID: nil,
                metadata: [:]
            )
        }
        return SyncPayload(
            deviceID: "synthetic-device",
            exportID: UUID(),
            generatedAt: date,
            timezone: "UTC",
            source: "ios-healthkit",
            schemaVersion: 1,
            dateRange: SyncDateRange(start: date, end: date),
            metrics: metrics,
            workouts: []
        )
    }

    func testBatchesOnlyUploadToTheDestinationTheyWereQueuedForAndLogTheHost() async throws {
        let store = SyncEngineTestsStore()
        let uploader = SucceedingUploader()
        let engine = SyncEngine(store: store, uploader: uploader)
        let hostedBatch = try await engine.queue(payload: emptyPayload(), destination: hosted)

        let pendingRun = await engine.uploadPending(configuration: own)
        let directRun = await engine.uploadQueuedBatch(hostedBatch, configuration: own)

        let uploadedAfterSwitch = await uploader.uploadedIDs
        XCTAssertTrue(uploadedAfterSwitch.isEmpty)
        XCTAssertEqual(pendingRun.uploadedCount, 0)
        XCTAssertEqual(directRun.failedCount, 1)
        let stillQueued = try await store.pendingBatches()
        XCTAssertEqual(stillQueued.map(\.id), [hostedBatch.id])

        let ownBatch = try await engine.queue(payload: emptyPayload(), destination: own.destination)
        let ownRun = await engine.uploadPending(configuration: own)
        let uploaded = await uploader.uploadedIDs
        let logs = await store.logs.map(\.message)
        XCTAssertEqual(ownRun.uploadedCount, 1)
        XCTAssertEqual(uploaded, [ownBatch.id])
        XCTAssertTrue(
            logs.contains { $0.hasPrefix(
                "Uploaded batch \(ownBatch.payload.exportID.uuidString) to mine.example "
            ) },
            "\(logs)"
        )
        XCTAssertTrue(logs.contains { $0.contains("queued for api.healthysync.app") }, "\(logs)")
        XCTAssertTrue(
            logs.contains { $0.hasSuffix("for api.healthysync.app.") && $0.hasPrefix("Queued ") },
            "\(logs)"
        )
    }

    func testIncrementalRetryNeverSendsBatchesQueuedForAnotherDestination() async throws {
        let store = try SQLiteLocalStore(
            url: FileManager.default.temporaryDirectory.appendingPathComponent(
                "Destination-\(UUID()).sqlite"
            )
        )
        let hostedBatch = SyncBatch(payload: emptyPayload(), destination: hosted)
        try await store.enqueueBatch(hostedBatch)
        let uploader = MaintenanceUploader()

        try await IncrementalSyncRunner(
            store: store, reader: MaintenanceHealthReader(), uploader: uploader
        ).run(types: [.heartRate], configuration: own)

        let sent = await uploader.payloads
        let pending = try await store.pendingBatches()
        XCTAssertTrue(sent.isEmpty)
        XCTAssertEqual(pending.map(\.id), [hostedBatch.id])
    }

    func testResumableBackfillQueueAndHRVCheckpointSurviveDestinationSwitchAndRestore(
    ) async throws {
        // Goal: an HRV backfill keeps its queue and checkpoint while another destination is
        // selected, and delivers each record once after the switch back. Pages are staged by hand.
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(
            "DestinationBackfill-\(UUID()).sqlite"
        )
        let store = try SQLiteLocalStore(url: url)
        let destinationA = "https://resume-a.example"
        let destinationB = "https://resume-b.example"
        let configurationA = UploadConfiguration(
            baseURL: destinationA, token: "fixture-a", deviceID: "synthetic-device",
            appVersion: "1.0"
        )
        let configurationB = UploadConfiguration(
            baseURL: destinationB, token: "fixture-b", deviceID: "synthetic-device",
            appVersion: "1.0"
        )
        let date = Date(timeIntervalSince1970: 1_792_166_400)
        let (settings, request) = try await saveResumableHRVBackfill(
            store: store, configuration: configurationA, date: date
        )
        let scopeKey = request.scopeKey
        let uploader = DestinationRecordingUploader()
        let engine = SyncEngine(store: store, uploader: uploader)

        _ = try await stageHRVPage(
            0..<100, store: store, date: date, destination: destinationA, scopeKey: scopeKey,
            anchor: "after-100", isComplete: false
        )
        let firstUpload = await engine.uploadPending(configuration: configurationA)
        XCTAssertEqual(firstUpload.uploadedCount, 1)

        let secondPage = try await stageHRVPage(
            100..<200, store: store, date: date, destination: destinationA, scopeKey: scopeKey,
            anchor: "after-200", isComplete: false
        )
        XCTAssertEqual(secondPage.count, 1)
        let secondBatchID = try XCTUnwrap(secondPage.first?.id)

        let reopened = try await switchHRVBackfillDestination(
            store: store, url: url, settings: settings, destination: destinationB,
            request: request
        )
        try await assertOtherDestinationLeavesBatchQueued(
            store: reopened, uploader: uploader, configuration: configurationB,
            batchID: secondBatchID
        )

        let restored = try await reopened.saveDestinationWithDiscardCounts(
            settings, authorization: "binding-a", previousAuthorization: "binding-b"
        )
        XCTAssertEqual(restored.batches, 0)
        let engineA = SyncEngine(store: reopened, uploader: uploader)
        let resumedRun = await engineA.uploadPending(configuration: configurationA)
        XCTAssertEqual(resumedRun.uploadedCount, 1)
        let pending = try await reopened.pendingBatches()
        XCTAssertTrue(pending.isEmpty)

        _ = try await stageHRVPage(
            200..<205, store: reopened, date: date, destination: destinationA, scopeKey: scopeKey,
            anchor: "after-205", isComplete: true
        )
        let finalRun = await engineA.uploadPending(configuration: configurationA)
        XCTAssertEqual(finalRun.uploadedCount, 1)
        try await assertHRVDeliveredOnceAndCleared(
            uploader: uploader, store: reopened, scopeKey: scopeKey,
            destination: destinationA, otherDestination: destinationB
        )
    }

    /// Saves settings for the first destination and a resumable HRV backfill request for it.
    private func saveResumableHRVBackfill(
        store: SQLiteLocalStore, configuration: UploadConfiguration, date: Date
    ) async throws -> (settings: AppSettings, request: ResumableBackfillRequest) {
        var settings = AppSettings.default
        settings.storageMode = .customBackend
        settings.backendURL = configuration.baseURL
        settings.selectedTypes = [.hrvSDNN]
        try await store.saveSettings(settings)

        let request = ResumableBackfillRequest(
            start: date.addingTimeInterval(-86_400),
            end: date,
            mode: .rawSamples,
            selectedTypes: [.hrvSDNN],
            destination: configuration.destination,
            includeWorkoutRoutes: false
        )
        try await store.saveResumableBackfillRequest(request)
        return (settings, request)
    }

    private func stageHRVPage(
        _ indices: Range<Int>, store: SQLiteLocalStore, date: Date, destination: String,
        scopeKey: String, anchor: String, isComplete: Bool
    ) async throws -> [SyncBatch] {
        try await store.stageHistoryImportPage(
            hrvPayload(indices, date: date),
            destination: destination,
            scopeKey: scopeKey,
            checkpoints: [
                HistoryImportCheckpoint(
                    unit: HealthDataType.hrvSDNN.rawValue, anchor: anchor, isComplete: isComplete
                )
            ]
        )
    }

    /// Switches the saved destination, reopens the store and checks that the backfill request
    /// and its checkpoint survived. Returns the reopened store.
    private func switchHRVBackfillDestination(
        store: SQLiteLocalStore, url: URL, settings: AppSettings, destination: String,
        request: ResumableBackfillRequest
    ) async throws -> SQLiteLocalStore {
        var settingsB = settings
        settingsB.backendURL = destination
        let changed = try await store.saveDestinationWithDiscardCounts(
            settingsB, authorization: "binding-b", previousAuthorization: "binding-a"
        )
        XCTAssertEqual(changed.batches, 0)
        let reopened = try SQLiteLocalStore(url: url)
        let restoredRequest = try await reopened.resumableBackfillRequest()
        XCTAssertEqual(restoredRequest, request)
        let savedCheckpoint = try await reopened.historyImportCheckpoints(
            scopeKey: request.scopeKey
        )
        XCTAssertEqual(savedCheckpoint[HealthDataType.hrvSDNN.rawValue]?.anchor, "after-200")
        XCTAssertFalse(savedCheckpoint[HealthDataType.hrvSDNN.rawValue]?.isComplete ?? true)
        return reopened
    }

    private func assertOtherDestinationLeavesBatchQueued(
        store: SQLiteLocalStore, uploader: DestinationRecordingUploader,
        configuration: UploadConfiguration, batchID: UUID
    ) async throws {
        let engineB = SyncEngine(store: store, uploader: uploader)
        let wrongDestinationRun = await engineB.uploadPending(configuration: configuration)
        XCTAssertEqual(wrongDestinationRun.uploadedCount, 0)
        let pending = try await store.pendingBatches()
        XCTAssertEqual(pending.map(\.id), [batchID])
        XCTAssertEqual(
            pending.flatMap { $0.payload.metrics.map(\.id) },
            (100..<200).map { "synthetic-hrv-\($0)" }
        )
    }

    private func assertHRVDeliveredOnceAndCleared(
        uploader: DestinationRecordingUploader, store: SQLiteLocalStore, scopeKey: String,
        destination: String, otherDestination: String
    ) async throws {
        let receipts = await uploader.receipts
        let deliveredIDs = receipts.filter { $0.destination == destination }.flatMap(\.recordIDs)
        XCTAssertEqual(receipts.filter { $0.destination == otherDestination }.count, 0)
        XCTAssertEqual(deliveredIDs, (0..<205).map { "synthetic-hrv-\($0)" })
        XCTAssertEqual(Set(deliveredIDs).count, 205)
        let completed = try await store.historyImportCheckpoints(scopeKey: scopeKey)
        XCTAssertEqual(completed[HealthDataType.hrvSDNN.rawValue]?.anchor, "after-205")
        XCTAssertTrue(completed[HealthDataType.hrvSDNN.rawValue]?.isComplete ?? false)

        try await store.clearHistoryImportProgress(scopeKey: scopeKey)
        let clearedRequest = try await store.resumableBackfillRequest()
        let clearedCheckpoints = try await store.historyImportCheckpoints(scopeKey: scopeKey)
        XCTAssertNil(clearedRequest)
        XCTAssertTrue(clearedCheckpoints.isEmpty)
    }
}

private final class NetworkRecordingURLProtocol: URLProtocol {
    private static let lock = NSLock()
    private static var recorded: [URLRequest] = []
    private static var delayedRejection: NetworkRecordingURLProtocol?
    private static var pausedResponses: [() -> Void] = []
    private static var pausesHostedReset = false
    private static var hostedApplePlan = "plus"
    private static var webPurchaseStatusCode = 200
    static var requests: [String] {
        lock.withLock { recorded.map { $0.url?.absoluteString ?? "" } }
    }
    static var requestMethods: [String?] { lock.withLock { recorded.map(\.httpMethod) } }
    static var hasDelayedRejection: Bool { lock.withLock { delayedRejection != nil } }
    static var pausedRequestCount: Int { lock.withLock { pausedResponses.count } }
    static func reset(pausesHostedReset: Bool = false) {
        lock.withLock {
            recorded = []
            delayedRejection = nil
            pausedResponses.removeAll()
            self.pausesHostedReset = pausesHostedReset
            hostedApplePlan = "plus"
            webPurchaseStatusCode = 200
        }
    }

    static func setHostedApplePlan(_ state: String) {
        lock.withLock { hostedApplePlan = state }
    }

    static func answerWebPurchases(with statusCode: Int) {
        lock.withLock { webPurchaseStatusCode = statusCode }
    }

    static func rejectDelayedUpload() {
        let pending = lock.withLock {
            let pending = delayedRejection
            delayedRejection = nil
            return pending
        }
        guard let pending, let url = pending.request.url else { return }
        let response = HTTPURLResponse(
            url: url, statusCode: 422, httpVersion: nil, headerFields: nil
        )!
        pending.client?.urlProtocol(pending, didReceive: response, cacheStoragePolicy: .notAllowed)
        pending.client?.urlProtocolDidFinishLoading(pending)
    }

    static func releasePausedRequests() {
        let responses = lock.withLock {
            let responses = pausedResponses
            pausedResponses.removeAll()
            return responses
        }
        responses.forEach { $0() }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        Self.lock.withLock { Self.recorded.append(request) }
        guard let url = request.url else { return }
        let body: String
        let statusCode: Int
        if url.host == "mine.example", url.path == "/api/apple-health/routes" {
            statusCode = 404
        } else if url.path == "/api/hosted/billing/redeem-license" {
            statusCode = Self.lock.withLock { Self.webPurchaseStatusCode }
        } else {
            statusCode = 200
        }
        switch (url.host, url.path) {
        case ("delayed-reject.example", _):
            Self.lock.withLock { Self.delayedRejection = self }
            return
        case ("stall.example", _): return // The active sync stays in flight until Save stops it.
        case ("reject.example", _): body = #"{"ok":false,"received":0,"duplicates":0}"#
        case ("mine.example", _), ("alternate.example", _), ("pause.example", _):
            body = #"{"ok":true,"received":0,"duplicates":0}"#
        case ("api.healthysync.app", "/api/hosted/agent-token"):
            body = #"{"workspace_id":"existing","#
                + #""agent_endpoint":"https://api.healthysync.app/api/agent/health-data","#
                + #""agent_token":"refreshed"}"#
        case ("api.healthysync.app", "/api/hosted/workspaces/reset"):
            body = #"{"workspace_id":"replacement","backend_url":"https://api.healthysync.app","#
                + #""agent_endpoint":"https://api.healthysync.app/api/agent/health-data","#
                + #""ingest_token":"replacement-ingest","agent_token":"replacement-agent"}"#
        case ("api.healthysync.app", "/api/hosted/workspaces"):
            body = #"{"workspace_id":"new-hosted","backend_url":"https://api.healthysync.app","#
                + #""agent_endpoint":"https://api.healthysync.app/api/agent/health-data","#
                + #""ingest_token":"new-ingest","agent_token":"new-agent"}"#
        case ("api.healthysync.app", "/api/hosted/billing/redeem-license"):
            body = #"{"workspace_id":"new-hosted","enforcement_mode":"enforce","#
                + #""access_allowed":true,"billing_status":"active","billing_provider":"dodo","#
                + #""plan_slug":"hosted_yearly","grace_ends_at":null,"#
                + #""current_period_end":"2027-12-26T00:00:00Z","cancel_at_period_end":false,"#
                + #""has_customer_portal":true,"plans":[]}"#
        case ("api.healthysync.app", "/api/billing/apple/transaction"):
            let state = Self.lock.withLock { Self.hostedApplePlan }
            body = #"{"state":"\#(state)","access_allowed":true,"paywall_enforced":false}"#
        default:
            client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
            return
        }
        let sendResponse = { [self] in
            let response = HTTPURLResponse(
                url: url, statusCode: statusCode, httpVersion: nil, headerFields: nil
            )!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data(body.utf8))
            client?.urlProtocolDidFinishLoading(self)
        }
        let paused = Self.lock.withLock {
            let isHostedReset = url.host == "api.healthysync.app"
                && url.path == "/api/hosted/workspaces/reset"
            guard url.host == "pause.example" || (
                Self.pausesHostedReset && isHostedReset
            ) else { return false }
            Self.pausedResponses.append(sendResponse)
            return true
        }
        if !paused { sendResponse() }
    }
    override func stopLoading() {}
}

final class MemoryKeychain: TokenProviding {
    var tokens: [UUID: String] = [:]
    var uploadAuthorizationKey: String?
    var hostedIngestToken: String?
    var hostedAgentToken: String?
    var pendingHostedWorkspace: HostedWorkspaceProvisioningResponse?

    func readUploadToken(id: UUID) -> String? { tokens[id] }
    func saveUploadToken(_ token: String, id: UUID) { tokens[id] = token }
    func deleteUploadToken(id: UUID) { tokens[id] = nil }
    func readUploadAuthorizationKey() -> String? { uploadAuthorizationKey }
    func saveUploadAuthorizationKey(_ key: String) { uploadAuthorizationKey = key }
    func readHostedIngestToken() -> String? { hostedIngestToken }
    func readHostedAgentToken() -> String? { hostedAgentToken }
    func saveHostedAgentToken(_ token: String) { hostedAgentToken = token }
    func readPendingHostedWorkspace() -> HostedWorkspaceProvisioningResponse? {
        pendingHostedWorkspace
    }
    func savePendingHostedWorkspace(_ workspace: HostedWorkspaceProvisioningResponse?) {
        pendingHostedWorkspace = workspace
    }
}

@MainActor
private final class ControlledPeriodicSyncSleep {
    private(set) var intervals: [Duration] = []
    private(set) var cancellationCount = 0
    private var ticks: [AsyncStream<Void>.Continuation] = []

    func wait(for interval: Duration) async throws {
        let (stream, tick) = AsyncStream<Void>.makeStream()
        intervals.append(interval)
        ticks.append(tick)
        var iterator = stream.makeAsyncIterator()
        guard await iterator.next() != nil else {
            if Task.isCancelled { cancellationCount += 1 }
            throw CancellationError()
        }
    }

    func fire(_ index: Int) {
        ticks[index].yield(())
        ticks[index].finish()
    }

    func finish() {
        ticks.forEach { $0.finish() }
    }
}

@MainActor
final class StorageOptInAppStateTests: XCTestCase {
    private let customTokenID = UUID()

    override func setUp() {
        super.setUp()
        NetworkRecordingURLProtocol.reset()
    }

    private func databaseURL() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("OptIn-\(UUID()).sqlite")
    }

    private func makeAppState(
        databaseURL: URL, keychain: MemoryKeychain = MemoryKeychain()
    ) -> AppState {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [NetworkRecordingURLProtocol.self]
        return AppState(
            storeURL: databaseURL, keychain: keychain,
            apiSession: URLSession(configuration: configuration)
        )
    }

    private func pendingBatch(for destination: String) -> SyncBatch {
        SyncBatch(payload: .empty(
            deviceID: "device", dateRange: SyncDateRange(start: .distantPast, end: .distantPast),
            timezone: "UTC"
        ),
                  destination: destination)
    }

    private func syncReadySettings(mode: StorageMode?, backendURL: String = "") -> AppSettings {
        var settings = AppSettings.default
        settings.storageMode = mode
        settings.backendURL = backendURL
        settings.customTokenID = mode == .customBackend ? customTokenID : nil
        settings.hasRequestedHealthPermissions = true
        // Retry a queued batch without depending on any Health samples on the simulator.
        settings.selectedTypes = []
        return settings
    }

    func testBootstrapRestoresResumableBackfillRequestAndSelection() async throws {
        let url = databaseURL()
        let store = try SQLiteLocalStore(url: url)
        var settings = syncReadySettings(
            mode: .customBackend, backendURL: "https://api.example.com"
        )
        settings.selectedTypes = [.heartRate, .stepCount]
        settings.syncFrequency = .manualOnly
        settings.hasRequestedHealthPermissions = false
        try await store.saveSettings(settings)
        let keychain = MemoryKeychain()
        keychain.saveUploadToken("test-token", id: customTokenID)
        let destination = try XCTUnwrap(settings.uploadDestination)
        var importCalendar = Calendar(identifier: .buddhist)
        importCalendar.timeZone = TimeZone(identifier: "Asia/Bangkok")!
        let request = ResumableBackfillRequest(
            start: Date(timeIntervalSince1970: 1_700_000_000),
            end: Date(timeIntervalSince1970: 1_702_592_000),
            mode: .rawSamples,
            selectedTypes: settings.selectedTypes,
            destination: destination,
            includeWorkoutRoutes: false,
            calendar: importCalendar
        )
        try await store.saveResumableBackfillRequest(request)

        let appState = makeAppState(databaseURL: url, keychain: keychain)
        await appState.bootstrap()

        XCTAssertEqual(appState.resumableBackfillRequest, request)
        XCTAssertEqual(appState.resumableBackfillRequest?.calendar.identifier, .buddhist)
        XCTAssertEqual(
            appState.resumableBackfillRequest?.calendar.timeZone.identifier, "Asia/Bangkok"
        )
        let savedCalendar = try XCTUnwrap(appState.resumableBackfillRequest?.calendar)
        XCTAssertEqual(HealthKitManager.aggregateRecordID(
            type: .stepCount, day: request.start, calendar: savedCalendar
        ),
                       "healthkit:aggregate:step_count:2566-11-15")
        XCTAssertTrue(appState.canResumeBackfill)
        XCTAssertNil(appState.backfillResumeUnavailableReason)
    }

    func testRouteRejectionDoesNotBlockRecentHealthSamplesOrResumingHistory() async throws {
        let url = databaseURL()
        let store = try SQLiteLocalStore(url: url)
        var settings = syncReadySettings(mode: .customBackend, backendURL: "https://mine.example")
        settings.selectedTypes = [.workouts]
        settings.includeWorkoutRoutes = true
        settings.syncFrequency = .manualOnly
        try await store.saveSettings(settings)
        let keychain = MemoryKeychain()
        keychain.tokens[customTokenID] = "test-token"
        let destination = try XCTUnwrap(settings.uploadDestination)
        let end = Date(timeIntervalSince1970: 1_700_000_000)
        let start = end.addingTimeInterval(-3600)
        let request = ResumableBackfillRequest(
            start: start, end: end, mode: .rawSamples, selectedTypes: [.workouts],
            destination: destination, includeWorkoutRoutes: true
        )
        try await store.saveResumableBackfillRequest(request)
        _ = try await store.stageHistoryImportPage(
            .empty(
                deviceID: "fixture", dateRange: SyncDateRange(start: start, end: end),
                timezone: "UTC"
            ),
            destination: destination, scopeKey: request.scopeKey,
            checkpoints: [
                HistoryImportCheckpoint(
                    unit: "0:\(HealthDataType.workouts.rawValue)", anchor: nil, isComplete: true
                )
            ]
        )
        let appState = makeAppState(databaseURL: url, keychain: keychain)
        await appState.bootstrap()
        let appVersion = Bundle.main.infoDictionary?[
            "CFBundleShortVersionString"
        ] as? String ?? "1.0"
        let configuration = UploadConfiguration(
            baseURL: destination, token: "test-token", deviceID: "fixture", appVersion: appVersion
        )
        var samples = HealthKitFetchResult.empty
        samples.quantitySamples = [HealthQuantitySampleDTO(
            uuid: UUID(), type: .stepCount, value: 10, unit: .count, startAt: start, endAt: end,
            sourceName: "Synthetic fixture", sourceBundleIdentifier: nil, metadata: [:]
        )]
        samples.workoutRoutes = [HealthWorkoutRoute(
            routeID: "fixture-route", workoutID: "fixture-workout", startAt: start, endAt: end,
            sourceName: "Synthetic fixture",
            points: [HealthWorkoutRoutePoint(
                t: start, lat: 0, lon: 0, alt: nil, hAcc: nil, vAcc: nil, speed: nil, course: nil
            )]
        )]

        let result = try await appState.uploadFetchResult(
            samples, deviceID: "fixture", start: start, end: end, configuration: configuration
        )
        XCTAssertTrue(result.uploaded)
        XCTAssertEqual(result.routeFailure, .backend)
        XCTAssertEqual(NetworkRecordingURLProtocol.requests, [
            "\(destination)/api/apple-health/routes", "\(destination)/api/apple-health/sync"
        ])

        await appState.resumeBackfill()
        XCTAssertNil(appState.backfillError)
        XCTAssertNil(appState.resumableBackfillRequest)
    }

    func testBootstrapRejectsResumableBackfillAfterSelectedTypesChange() async throws {
        let url = databaseURL()
        let store = try SQLiteLocalStore(url: url)
        var settings = syncReadySettings(
            mode: .customBackend, backendURL: "https://api.example.com"
        )
        settings.selectedTypes = [.heartRate]
        settings.syncFrequency = .manualOnly
        settings.hasRequestedHealthPermissions = false
        try await store.saveSettings(settings)
        let keychain = MemoryKeychain()
        keychain.saveUploadToken("test-token", id: customTokenID)
        let request = ResumableBackfillRequest(
            start: Date(timeIntervalSince1970: 1_700_000_000),
            end: Date(timeIntervalSince1970: 1_702_592_000),
            mode: .rawSamples,
            selectedTypes: [.stepCount],
            destination: try XCTUnwrap(settings.uploadDestination),
            includeWorkoutRoutes: false
        )
        try await store.saveResumableBackfillRequest(request)

        let appState = makeAppState(databaseURL: url, keychain: keychain)
        await appState.bootstrap()

        XCTAssertFalse(appState.canResumeBackfill)
        XCTAssertEqual(
            appState.backfillResumeUnavailableReason,
            "Restore the selected Health data types used by this historical sync to resume it."
        )
    }

    func testFreshInstallNeverProvisionsOrUploadsBeforeChoosingStorage() async throws {
        let url = databaseURL()
        let appState = makeAppState(databaseURL: url)
        await appState.bootstrap()
        XCTAssertNil(appState.settings.storageMode)

        await appState.connectAppleHealth()
        XCTAssertEqual(appState.lastError, APIClientError.noStorageDestination.userMessage)
        XCTAssertFalse(appState.settings.hasRequestedHealthPermissions)

        await appState.syncLast24Hours()
        await appState.backfill(start: Date().addingTimeInterval(-3 * 24 * 60 * 60), end: Date())
        let synced = await appState.syncIncremental()
        XCTAssertEqual(synced, .failed(.backend))

        XCTAssertEqual(NetworkRecordingURLProtocol.requests, [])
        XCTAssertNil(appState.settings.storageMode)
        XCTAssertFalse(appState.hasChosenStorageDestination)
        XCTAssertEqual(appState.lastError, APIClientError.noStorageDestination.userMessage)
        let reopened = try SQLiteLocalStore(url: url)
        let saved = try await reopened.loadSettings()
        XCTAssertNil(saved.storageMode)
        let pending = try await reopened.pendingBatches()
        XCTAssertNil(saved.hostedWorkspaceID)
        XCTAssertTrue(pending.isEmpty)
    }

    func testManualRetryUploadsCoolingDownBatchWithoutHealthKitAccess() async throws {
        let url = databaseURL()
        let store = try SQLiteLocalStore(url: url)
        var settings = syncReadySettings(mode: .customBackend, backendURL: "https://mine.example")
        settings.syncFrequency = .manualOnly
        settings.hasRequestedHealthPermissions = false
        settings.syncOnOpenEnabled = true
        try await store.saveSettings(settings)
        let batch = pendingBatch(for: "https://mine.example")
        try await store.enqueueBatch(batch)
        try await store.markBatchFailed(
            id: batch.id, errorMessage: "Timed out", attemptedAt: Date()
        )
        let keychain = MemoryKeychain()
        keychain.tokens[customTokenID] = "confirmed-token"
        let appState = makeAppState(databaseURL: url, keychain: keychain)
        await appState.bootstrap()
        await appState.sceneDidBecomeActive()
        XCTAssertTrue(NetworkRecordingURLProtocol.requests.isEmpty)

        await appState.retryPendingQueue()

        XCTAssertEqual(
            NetworkRecordingURLProtocol.requests, ["https://mine.example/api/apple-health/sync"]
        )
        XCTAssertEqual(appState.status.pendingUploadCount, 0)
        XCTAssertEqual(appState.actionFeedback?.message, "Pending uploads completed.")
        XCTAssertFalse(appState.settings.hasRequestedHealthPermissions)
    }

    func testFirstHistoryReadWaitsForConfirmationAfterStorageAndPermissions() async throws {
        let url = databaseURL()
        let store = try SQLiteLocalStore(url: url)
        var settings = syncReadySettings(mode: .customBackend, backendURL: "https://mine.example")
        settings.selectedTypes = [.stepCount]
        settings.syncOnOpenEnabled = true
        try await store.saveSettings(settings)
        let keychain = MemoryKeychain()
        keychain.tokens[customTokenID] = "confirmed-token"
        let appState = makeAppState(databaseURL: url, keychain: keychain)
        await appState.bootstrap()
        await appState.sceneDidBecomeActive()

        XCTAssertTrue(appState.shouldOfferInitialImport)
        let ranAutomatically = await appState.syncIncremental()
        XCTAssertEqual(ranAutomatically, .completed(hasData: false))
        XCTAssertTrue(NetworkRecordingURLProtocol.requests.isEmpty)
    }

    func testFailedInitialImportKeepsItsOutcomeWhenObserverStartsFollowUp() async throws {
        let url = databaseURL()
        let store = try SQLiteLocalStore(url: url)
        let destination = "https://delayed-reject.example"
        var settings = syncReadySettings(mode: .customBackend, backendURL: destination)
        settings.selectedTypes = [.heartRate]
        settings.syncFrequency = .dailyBestEffort
        try await store.saveSettings(settings)
        try await store.enqueueBatch(pendingBatch(for: destination))
        let keychain = MemoryKeychain()
        keychain.tokens[customTokenID] = "test-token"
        let appState = makeAppState(databaseURL: url, keychain: keychain)
        await appState.bootstrap()
        let initial = Task { await appState.startInitialImport() }
        defer {
            initial.cancel()
            NetworkRecordingURLProtocol.rejectDelayedUpload()
        }
        for _ in 0..<200 where !NetworkRecordingURLProtocol.hasDelayedRejection {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(NetworkRecordingURLProtocol.hasDelayedRejection)
        let callback = Task {
            await appState.handleHealthKitObserverCallback(
                at: Date(), appState: .background, failed: false
            )
        }
        for _ in 0..<200 where !appState.hasPendingIncrementalSync {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(appState.hasPendingIncrementalSync)

        NetworkRecordingURLProtocol.rejectDelayedUpload()
        await initial.value
        await callback.value

        let diagnostics = try await store.recentSyncDiagnostics()
        let manual = try XCTUnwrap(diagnostics.first { $0.source == .manual })
        XCTAssertEqual(manual.outcome, .failed)
        XCTAssertEqual(manual.failureCategory, .backend)
        let observer = try XCTUnwrap(
            diagnostics.first { $0.source == .healthKitObserver && $0.kind == .sync }
        )
        XCTAssertTrue(observer.detail?.contains("coalesced") == true)
    }

    func testInjectedObserverCallbackUploadsSyntheticDataOverLoopback() async throws {
        let baseURL = "http://127.0.0.1:18765"
        let session = URLSession(configuration: .ephemeral)
        let receiptURL = try XCTUnwrap(URL(string: "\(baseURL)/receipt"))
        let baseline: (requests: Int, records: Int)
        do {
            baseline = try await receiverCounts(at: receiptURL, session: session)
        } catch let error as URLError where error.code == .cannotConnectToHost {
            throw XCTSkip(
                "Start Tests/HealthSyncTests/synthetic_upload_server.py "
                    + "to verify real socket receipt."
            )
        }
        let url = databaseURL()
        let store = try SQLiteLocalStore(url: url)
        var settings = syncReadySettings(mode: .customBackend, backendURL: baseURL)
        settings.selectedTypes = []
        settings.syncFrequency = .dailyBestEffort
        try await store.saveSettings(settings)
        let occurredAt = Date()
        let metric = HealthMetric(
            id: "synthetic-metric", type: "step_count", value: 123, unit: "count",
            startAt: occurredAt.addingTimeInterval(-60), endAt: occurredAt,
            sourceName: "Synthetic fixture", sourceBundleID: nil, metadata: [:]
        )
        let payload = SyncPayload(
            deviceID: "synthetic-device", exportID: UUID(), generatedAt: occurredAt,
            timezone: "UTC", source: "synthetic_fixture", schemaVersion: 1,
            dateRange: SyncDateRange(start: occurredAt.addingTimeInterval(-60), end: occurredAt),
            metrics: [metric], workouts: []
        )
        try await store.enqueueBatch(SyncBatch(payload: payload, destination: baseURL))
        let keychain = MemoryKeychain()
        keychain.tokens[customTokenID] = "local-test-token"
        let appState = AppState(storeURL: url, keychain: keychain, apiSession: session)

        await appState.handleHealthKitObserverCallback(
            at: occurredAt, appState: .background, failed: false
        )

        let receipt = try await receiverCounts(at: receiptURL, session: session)
        XCTAssertEqual(receipt.requests - baseline.requests, 1)
        XCTAssertEqual(receipt.records - baseline.records, 1)
        let pending = try await store.pendingBatches()
        XCTAssertTrue(pending.isEmpty)
        XCTAssertEqual(appState.lastBackgroundWake?.outcome, .completed)
        let wakeAt = try XCTUnwrap(appState.lastBackgroundWake?.occurredAt)
        XCTAssertEqual(
            wakeAt.timeIntervalSince1970, occurredAt.timeIntervalSince1970, accuracy: 0.001
        )
        XCTAssertNotNil(appState.status.lastAttemptedSyncAt)
        XCTAssertNotNil(appState.status.lastSuccessfulSyncAt)
    }

    private func receiverCounts(
        at url: URL, session: URLSession
    ) async throws -> (requests: Int, records: Int) {
        struct Receipt: Decodable {
            let request_count: Int
            let synthetic_record_count: Int
        }
        let (data, response) = try await session.data(from: url)
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
        let receipt = try JSONDecoder().decode(Receipt.self, from: data)
        return (receipt.request_count, receipt.synthetic_record_count)
    }

    func testObserverCallbackRecordsEntryStateAndOutcomeWithoutUploadingWhenDisabled(
    ) async throws {
        let url = databaseURL()
        let store = try SQLiteLocalStore(url: url)
        var settings = syncReadySettings(mode: .customBackend, backendURL: "https://mine.example")
        settings.syncFrequency = .manualOnly
        try await store.saveSettings(settings)
        let keychain = MemoryKeychain()
        keychain.tokens[customTokenID] = "synthetic-token"
        let appState = makeAppState(databaseURL: url, keychain: keychain)
        let foregroundAt = Date(timeIntervalSince1970: 1_800_000_000)
        let backgroundAt = foregroundAt.addingTimeInterval(1)

        await appState.handleHealthKitObserverCallback(
            at: foregroundAt, appState: .foreground, failed: true
        )
        XCTAssertNil(appState.lastBackgroundWake)
        await appState.handleHealthKitObserverCallback(
            at: backgroundAt, appState: .background, failed: false
        )

        let reopened = try SQLiteLocalStore(url: url)
        let callbacks = try await reopened.recentSyncDiagnostics().filter { $0.kind == .sync }
        XCTAssertEqual(callbacks.map(\.occurredAt), [backgroundAt, foregroundAt])
        XCTAssertEqual(callbacks.map(\.outcome), [.skipped, .failed])
        XCTAssertEqual(callbacks.last?.failureCategory, .healthKit)
        XCTAssertEqual(appState.lastBackgroundWake?.occurredAt, backgroundAt)
        XCTAssertNil(appState.status.lastAttemptedSyncAt)
        XCTAssertEqual(NetworkRecordingURLProtocol.requests, [])
    }

    func testAutomaticSyncDoesNotStartWithoutDestinationEvenWithHealthAccess() async throws {
        let url = databaseURL()
        let seed = try SQLiteLocalStore(url: url)
        var settings = syncReadySettings(mode: nil)
        settings.syncOnOpenEnabled = true
        try await seed.saveSettings(settings)
        try await seed.enqueueBatch(pendingBatch(for: AppSettings.hostedBackendURL))
        let keychain = MemoryKeychain()
        keychain.hostedIngestToken = "old-hosted-token"

        let appState = makeAppState(databaseURL: url, keychain: keychain)
        await appState.bootstrap()
        appState.sceneDidEnterBackground()
        await appState.performBackgroundSync()
        await appState.sceneDidBecomeActive()
        XCTAssertTrue(appState.settings.hasRequestedHealthPermissions)
        XCTAssertNil(appState.lastError)
        XCTAssertNil(appState.status.lastAttemptedSyncAt)
        XCTAssertEqual(NetworkRecordingURLProtocol.requests, [])
    }

    func testOpenSyncRunsIndependentlyOfManualBackgroundFrequency() async throws {
        let url = databaseURL()
        let store = try SQLiteLocalStore(url: url)
        var settings = syncReadySettings(mode: .customBackend, backendURL: "https://mine.example")
        settings.syncFrequency = .manualOnly
        settings.syncOnOpenEnabled = false
        try await store.saveSettings(settings)
        try await store.enqueueBatch(pendingBatch(for: "https://mine.example"))
        let keychain = MemoryKeychain()
        keychain.tokens[customTokenID] = "confirmed-token"
        let appState = makeAppState(databaseURL: url, keychain: keychain)
        await appState.bootstrap()

        await appState.performBackgroundSync()
        await appState.sceneDidBecomeActive()
        XCTAssertTrue(NetworkRecordingURLProtocol.requests.isEmpty)

        await appState.setSyncOnOpenEnabled(true)
        await appState.performBackgroundSync()
        XCTAssertTrue(NetworkRecordingURLProtocol.requests.isEmpty)
        await appState.sceneDidBecomeActive()

        XCTAssertEqual(
            NetworkRecordingURLProtocol.requests, ["https://mine.example/api/apple-health/sync"]
        )
        let diagnostics = try await store.recentSyncDiagnostics()
        XCTAssertEqual(diagnostics.first { $0.source == .appOpen }?.outcome, .completed)
        XCTAssertEqual(
            diagnostics.first { $0.source == .bgAppRefresh && $0.kind == .sync }?.outcome, .skipped
        )
        XCTAssertEqual(appState.settings.syncFrequency, .manualOnly)
        XCTAssertTrue(appState.settings.syncOnOpenEnabled)
        let persistedSettings = try await store.loadSettings()
        XCTAssertTrue(persistedSettings.syncOnOpenEnabled)
        XCTAssertEqual(persistedSettings.syncFrequency, .manualOnly)

        let restartedAppState = makeAppState(databaseURL: url, keychain: keychain)
        await restartedAppState.bootstrap()
        XCTAssertTrue(restartedAppState.settings.syncOnOpenEnabled)
        XCTAssertEqual(restartedAppState.settings.syncFrequency, .manualOnly)
    }

    func testOpenSyncOptOutDoesNotStopBackgroundObserverSync() async throws {
        let url = databaseURL()
        let store = try SQLiteLocalStore(url: url)
        let destination = "https://mine.example"
        var settings = syncReadySettings(mode: .customBackend, backendURL: destination)
        settings.syncFrequency = .dailyBestEffort
        settings.syncOnOpenEnabled = false
        try await store.saveSettings(settings)
        try await store.enqueueBatch(pendingBatch(for: destination))
        let keychain = MemoryKeychain()
        keychain.tokens[customTokenID] = "confirmed-token"
        let appState = makeAppState(databaseURL: url, keychain: keychain)

        await appState.sceneDidBecomeActive()
        XCTAssertTrue(NetworkRecordingURLProtocol.requests.isEmpty)
        await appState.handleHealthKitObserverCallback(
            at: Date(), appState: .background, failed: false
        )

        XCTAssertEqual(
            NetworkRecordingURLProtocol.requests, ["https://mine.example/api/apple-health/sync"]
        )
        let diagnostics = try await store.recentSyncDiagnostics()
        XCTAssertEqual(diagnostics.first { $0.source == .appOpen }?.outcome, .skipped)
        XCTAssertEqual(appState.lastBackgroundWake?.outcome, .completed)
    }

    func testHourlyTimerUploadsAfterLifecycleTransitionsWithoutSyncOnOpen() async throws {
        let url = databaseURL()
        let store = try SQLiteLocalStore(url: url)
        let destination = "https://mine.example"
        var settings = syncReadySettings(mode: .customBackend, backendURL: destination)
        settings.syncFrequency = .hourlyBestEffort
        settings.syncOnOpenEnabled = false
        try await store.saveSettings(settings)
        let now = Date()
        let metric = HealthMetric(
            id: "timer-fixture", type: "step_count", value: 123, unit: "count",
            startAt: now.addingTimeInterval(-60), endAt: now,
            sourceName: "Synthetic fixture", sourceBundleID: nil, metadata: [:]
        )
        let payload = SyncPayload(
            deviceID: "synthetic-device", exportID: UUID(), generatedAt: now,
            timezone: "UTC", source: "synthetic_fixture", schemaVersion: 1,
            dateRange: SyncDateRange(start: metric.startAt, end: now), metrics: [metric],
            workouts: []
        )
        try await store.enqueueBatch(SyncBatch(payload: payload, destination: destination))
        let keychain = MemoryKeychain()
        keychain.tokens[customTokenID] = "local-test-token"
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [NetworkRecordingURLProtocol.self]
        let sleep = ControlledPeriodicSyncSleep()
        defer { sleep.finish() }
        let appState = AppState(
            storeURL: url, keychain: keychain, apiSession: URLSession(configuration: configuration),
            waitForPeriodicSync: { try await sleep.wait(for: $0) }
        )

        await appState.bootstrap()
        for _ in 0..<200 where sleep.intervals.isEmpty {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(sleep.intervals, [.seconds(3_600)])
        guard !sleep.intervals.isEmpty else { return }

        appState.setScenePhase(.active)
        await appState.sceneDidBecomeActive()
        appState.setScenePhase(.background)
        appState.sceneDidEnterBackground()
        appState.setScenePhase(.active)
        await appState.sceneDidBecomeActive()
        XCTAssertTrue(NetworkRecordingURLProtocol.requests.isEmpty)
        XCTAssertEqual(sleep.intervals, [.seconds(3_600)])

        sleep.fire(0)
        for _ in 0..<200 where sleep.intervals.count < 2 {
            try await Task.sleep(for: .milliseconds(10))
        }

        XCTAssertEqual(sleep.intervals, [.seconds(3_600), .seconds(3_600)])
        XCTAssertEqual(
            NetworkRecordingURLProtocol.requests, ["https://mine.example/api/apple-health/sync"]
        )
        XCTAssertEqual(appState.status.pendingUploadCount, 0)
        XCTAssertNotNil(appState.status.lastSuccessfulSyncAt)
        let history = try await store.recentSyncDiagnostics()
        let timer = try XCTUnwrap(history.first { $0.source == .periodicTimer })
        XCTAssertEqual(timer.outcome, .completed)
        XCTAssertFalse(timer.isBackgroundWake)
        XCTAssertEqual(history.first { $0.source == .appOpen }?.outcome, .skipped)
    }

    func testFrequencySelectionPersistsAndReplacesOrStopsTheTimer() async throws {
        let url = databaseURL()
        let store = try SQLiteLocalStore(url: url)
        var settings = syncReadySettings(mode: .customBackend, backendURL: "https://mine.example")
        settings.syncFrequency = .dailyBestEffort
        try await store.saveSettings(settings)
        let keychain = MemoryKeychain()
        keychain.tokens[customTokenID] = "local-test-token"
        let sleep = ControlledPeriodicSyncSleep()
        defer { sleep.finish() }
        let appState = AppState(
            storeURL: url, keychain: keychain,
            waitForPeriodicSync: { try await sleep.wait(for: $0) }
        )

        await appState.bootstrap()
        for _ in 0..<200 where sleep.intervals.isEmpty {
            try await Task.sleep(for: .milliseconds(10))
        }
        await appState.setSyncFrequency(.hourlyBestEffort)
        for _ in 0..<200 where sleep.intervals.count < 2 {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(sleep.intervals, [.seconds(86_400), .seconds(3_600)])
        let hourly = try await store.loadSettings()
        XCTAssertEqual(hourly.syncFrequency, .hourlyBestEffort)

        await appState.setSyncFrequency(.manualOnly)
        let off = try await store.loadSettings()
        XCTAssertEqual(off.syncFrequency, .manualOnly)
        await appState.sceneDidBecomeActive()
        for _ in 0..<200 where sleep.cancellationCount < 2 {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(sleep.intervals.count, 2)
        XCTAssertEqual(sleep.cancellationCount, 2)
    }

    func testOverlappingSceneActivationsCoalesceIntoOneIncrementalRun() async throws {
        let url = databaseURL()
        let store = try SQLiteLocalStore(url: url)
        var settings = syncReadySettings(mode: .customBackend, backendURL: "https://pause.example")
        settings.syncFrequency = .manualOnly
        settings.syncOnOpenEnabled = true
        try await store.saveSettings(settings)
        try await store.enqueueBatch(pendingBatch(for: "https://pause.example"))
        let keychain = MemoryKeychain()
        keychain.tokens[customTokenID] = "confirmed-token"
        let appState = makeAppState(databaseURL: url, keychain: keychain)
        await appState.bootstrap()
        defer { NetworkRecordingURLProtocol.releasePausedRequests() }

        let firstActivation = Task { await appState.sceneDidBecomeActive() }
        for _ in 0..<200 where NetworkRecordingURLProtocol.pausedRequestCount == 0 {
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTAssertEqual(NetworkRecordingURLProtocol.requests.count, 1)

        let secondActivation = Task { await appState.sceneDidBecomeActive() }
        for _ in 0..<200 where !appState.hasPendingIncrementalSync {
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTAssertTrue(appState.hasPendingIncrementalSync)
        XCTAssertEqual(NetworkRecordingURLProtocol.requests.count, 1)

        NetworkRecordingURLProtocol.releasePausedRequests()
        await firstActivation.value
        await secondActivation.value

        XCTAssertEqual(NetworkRecordingURLProtocol.requests.count, 1)
    }

    func testOpeningPlansAndChangingFrequencyNeverUploadsToHosted() async throws {
        let url = databaseURL()
        let store = try SQLiteLocalStore(url: url)
        try await store.saveSettings(
            syncReadySettings(mode: .customBackend, backendURL: "https://mine.example")
        )
        try await store.enqueueBatch(pendingBatch(for: "https://mine.example"))
        try await store.enqueueBatch(pendingBatch(for: AppSettings.hostedBackendURL))
        let keychain = MemoryKeychain()
        keychain.tokens[customTokenID] = "custom-token"
        keychain.hostedIngestToken = "old-hosted-token"
        let appState = makeAppState(databaseURL: url, keychain: keychain)
        await appState.bootstrap()

        // Opening the plans is only a look at HealthSync storage. It changes no destination.
        let navigator = AppNavigator(tab: .settings)
        navigator.push(.plans, isSettingUp: false)
        _ = await appState.syncIncremental()
        await appState.sceneDidBecomeActive()
        await appState.setSyncFrequency(.dailyBestEffort)
        await appState.performBackgroundSync()

        XCTAssertEqual(navigator.settingsPath, [.plans])
        XCTAssertEqual(
            NetworkRecordingURLProtocol.requests, ["https://mine.example/api/apple-health/sync"]
        )
        XCTAssertEqual(appState.settings.storageMode, .customBackend)
        let persisted = try await store.loadSettings()
        XCTAssertEqual(persisted.storageMode, .customBackend)
        XCTAssertEqual(persisted.syncFrequency, .dailyBestEffort)

        let confirmed = await appState.useHostedStorage()
        XCTAssertTrue(confirmed)
        let hosted = try await store.loadSettings()
        XCTAssertEqual(hosted.storageMode, .hostedHealthSync)
        XCTAssertEqual(
            NetworkRecordingURLProtocol.requests, [
                "https://mine.example/api/apple-health/sync",
                "\(AppSettings.hostedBackendURL)/api/hosted/billing/status",
            ]
        )
        XCTAssertEqual(NetworkRecordingURLProtocol.requestMethods, ["POST", "GET"])
    }

    func testCancelledOnboardingPurchaseDoesNotCreateOrSelectHostedStorage() async throws {
        let url = databaseURL()
        let appState = makeAppState(databaseURL: url)
        await appState.bootstrap()

        let saved = await appState.createHostedStorageWithAppleIAP(plan: .hostedMonthly) { plan in
            XCTAssertEqual(plan.appleProductID, "monthly")
            return nil
        }

        XCTAssertFalse(saved)
        XCTAssertNil(appState.settings.storageMode)
        XCTAssertTrue(NetworkRecordingURLProtocol.requests.isEmpty)
    }

    func testExistingHostedWorkspaceDoesNotStartNewOnboardingPurchase() async {
        let keychain = MemoryKeychain()
        keychain.hostedIngestToken = "existing-ingest"
        let appState = makeAppState(databaseURL: databaseURL(), keychain: keychain)
        await appState.bootstrap()

        let saved = await appState.createHostedStorageWithAppleIAP(plan: .hostedMonthly) { _ in
            XCTFail("A saved hosted token must not start a new purchase.")
            return nil
        }

        XCTAssertFalse(saved)
        XCTAssertTrue(NetworkRecordingURLProtocol.requests.isEmpty)
    }

    func testNewHostedStorageWaitsForVerifiedPurchaseAndReusesPendingWorkspace() async throws {
        let url = databaseURL()
        let keychain = MemoryKeychain()
        let appState = makeAppState(databaseURL: url, keychain: keychain)
        await appState.bootstrap()
        NetworkRecordingURLProtocol.setHostedApplePlan("free")
        var finished = false
        let purchase: (HostedBillingPlanSlug) async throws -> AppState.HostedOnboardingPurchase? = {
            plan in
            XCTAssertEqual(plan.appleProductID, "yearly_hosted_storage")
            return .init(signedTransaction: "signed-test-transaction") { finished = true }
        }

        let unverified = await appState.createHostedStorageWithAppleIAP(
            plan: .hostedYearly, purchase: purchase
        )
        XCTAssertFalse(unverified)
        XCTAssertFalse(finished)
        XCTAssertNil(appState.settings.storageMode)
        XCTAssertFalse(appState.hasHostedIngestToken)
        XCTAssertEqual(keychain.pendingHostedWorkspace?.workspaceID, "new-hosted")

        NetworkRecordingURLProtocol.setHostedApplePlan("plus")
        let resumed = makeAppState(databaseURL: url, keychain: keychain)
        await resumed.bootstrap()
        let verified = await resumed.createHostedStorageWithAppleIAP(
            plan: .hostedYearly, purchase: purchase
        )
        XCTAssertTrue(verified)
        XCTAssertTrue(finished)
        XCTAssertEqual(resumed.settings.storageMode, .hostedHealthSync)
        XCTAssertTrue(resumed.hasHostedIngestToken)
        XCTAssertNil(keychain.pendingHostedWorkspace)
        XCTAssertEqual(
            NetworkRecordingURLProtocol.requests.compactMap { URL(string: $0)?.path }.prefix(3),
            ["/api/hosted/workspaces", "/api/billing/apple/transaction",
             "/api/billing/apple/transaction"]
        )
    }

    private func webPurchase() throws -> WebPurchase {
        let link = "com.megabyte0x.healthsync://plus?purchase=synthetic-code"
        return try XCTUnwrap(URL(string: link).flatMap(WebPurchase.init(url:)))
    }

    func testWebPurchaseMakesStorageOnceAndSelectsItOnlyWhenAccepted() async throws {
        let keychain = MemoryKeychain()
        let appState = makeAppState(databaseURL: databaseURL(), keychain: keychain)
        await appState.bootstrap()
        let purchase = try webPurchase()

        for refused in [409, 422, 502] {
            NetworkRecordingURLProtocol.answerWebPurchases(with: refused)
            let isOn = await appState.turnOnWebPurchase(purchase)
            XCTAssertFalse(isOn)
            XCTAssertNotNil(appState.lastError)
            XCTAssertNil(appState.settings.storageMode)
            XCTAssertFalse(appState.hasHostedIngestToken)
        }

        NetworkRecordingURLProtocol.answerWebPurchases(with: 200)
        let isOn = await appState.turnOnWebPurchase(purchase)
        XCTAssertTrue(isOn)
        XCTAssertEqual(appState.settings.storageMode, .hostedHealthSync)
        XCTAssertTrue(appState.hasHostedIngestToken)
        XCTAssertTrue(appState.planState.isOn)
        XCTAssertNil(keychain.pendingHostedWorkspace)
        let paths = NetworkRecordingURLProtocol.requests.compactMap { URL(string: $0)?.path }
        XCTAssertEqual(paths.filter { $0 == "/api/hosted/workspaces" }.count, 1)
        XCTAssertEqual(paths.filter { $0 == "/api/hosted/billing/redeem-license" }.count, 4)
        XCTAssertFalse(NetworkRecordingURLProtocol.requests.contains { $0.contains("synthetic") })
    }

    func testWebPurchaseUsesTheStorageThatIsAlreadyThere() async throws {
        let url = databaseURL()
        let store = try SQLiteLocalStore(url: url)
        try await store.saveSettings(syncReadySettings(mode: .hostedHealthSync))
        let keychain = MemoryKeychain()
        keychain.hostedIngestToken = "existing-ingest"
        let appState = makeAppState(databaseURL: url, keychain: keychain)
        await appState.bootstrap()

        let isOn = await appState.turnOnWebPurchase(try webPurchase())

        XCTAssertTrue(isOn)
        XCTAssertTrue(appState.planState.isOn)
        XCTAssertFalse(NetworkRecordingURLProtocol.requests.contains {
            $0.hasSuffix("/api/hosted/workspaces")
        })
    }

    func testOwnBackendNegativeAcknowledgementDoesNotSaveDestination() async throws {
        let url = databaseURL()
        let store = try SQLiteLocalStore(url: url)
        try await store.saveSettings(
            syncReadySettings(mode: .customBackend, backendURL: "https://mine.example")
        )
        try await store.enqueueBatch(pendingBatch(for: "https://mine.example"))
        let keychain = MemoryKeychain()
        keychain.tokens[customTokenID] = "original-token"
        let appState = makeAppState(databaseURL: url, keychain: keychain)
        await appState.bootstrap()

        let savedWithoutToken = await appState.useOwnBackend(
            backendURL: "https://reject.example", tokenDraft: ""
        )
        XCTAssertFalse(savedWithoutToken)
        XCTAssertEqual(NetworkRecordingURLProtocol.requests, [])
        let saved = await appState.useOwnBackend(
            backendURL: "https://reject.example", tokenDraft: "test-token"
        )
        XCTAssertFalse(saved)
        XCTAssertEqual(
            NetworkRecordingURLProtocol.requests, ["https://reject.example/api/apple-health/sync"]
        )
        XCTAssertEqual(appState.lastError, APIClientError.invalidResponse.userMessage)
        XCTAssertEqual(appState.backendFeedback?.kind, .error)
        await appState.setSyncFrequency(.dailyBestEffort)
        let persisted = try await store.loadSettings()
        XCTAssertEqual(persisted.backendURL, "https://mine.example")
        XCTAssertEqual(persisted.customTokenID, customTokenID)
        XCTAssertEqual(keychain.tokens[customTokenID], "original-token")
        XCTAssertEqual(appState.status.pendingUploadCount, 1)
    }

    func testChangingOnlyTheBearerRetiresTheOldQueueAndRequiresTheCommittedKeychainItem(
    ) async throws {
        let url = databaseURL()
        let store = try SQLiteLocalStore(url: url)
        let endpoint = "https://mine.example"
        try await store.saveSettings(syncReadySettings(mode: .customBackend, backendURL: endpoint))
        try await store.enqueueBatch(pendingBatch(for: endpoint))
        let keychain = MemoryKeychain()
        keychain.tokens[customTokenID] = "original-token"
        let appState = makeAppState(databaseURL: url, keychain: keychain)
        await appState.bootstrap()

        let unchanged = await appState.useOwnBackend(backendURL: endpoint, tokenDraft: "")
        XCTAssertTrue(unchanged)
        XCTAssertEqual(appState.status.pendingUploadCount, 1)

        let replaced = await appState.useOwnBackend(
            backendURL: endpoint, tokenDraft: "replacement-token"
        )
        XCTAssertTrue(replaced)
        XCTAssertEqual(appState.status.pendingUploadCount, 0)
        let saved = try await store.loadSettings()
        let id = try XCTUnwrap(saved.customTokenID)
        XCTAssertEqual(keychain.tokens[id], "replacement-token")
        XCTAssertNil(keychain.tokens[customTokenID])

        keychain.tokens[id] = nil
        keychain.tokens[UUID()] = "uncommitted-token"
        let relaunched = makeAppState(databaseURL: url, keychain: keychain)
        NetworkRecordingURLProtocol.reset()
        await relaunched.bootstrap()
        let synced = await relaunched.syncIncremental()
        XCTAssertEqual(synced, .failed(.authentication))
        XCTAssertEqual(relaunched.lastError, APIClientError.missingToken.userMessage)
        XCTAssertTrue(NetworkRecordingURLProtocol.requests.isEmpty)
    }

    func testReturningToAnEndpointKeepsHistoryOnlyForTheOriginalAuthorization() async throws {
        for returningToken in ["original-token", "different-token"] {
            let url = databaseURL()
            let store = try SQLiteLocalStore(url: url)
            let endpoint = "https://mine.example"
            var settings = syncReadySettings(mode: .customBackend, backendURL: endpoint)
            settings.syncFrequency = .manualOnly
            try await store.saveSettings(settings)
            let keychain = MemoryKeychain()
            keychain.tokens[customTokenID] = "original-token"
            let appState = makeAppState(databaseURL: url, keychain: keychain)
            await appState.bootstrap()

            let now = Date(timeIntervalSince1970: 1_700_000_000)
            let request = ResumableBackfillRequest(
                start: now.addingTimeInterval(-3600), end: now, mode: .rawSamples,
                selectedTypes: [.hrvSDNN], destination: endpoint, includeWorkoutRoutes: false
            )
            try await store.saveResumableBackfillRequest(request)
            let metric = HealthMetric(
                id: "synthetic-staged-hrv", type: HealthDataType.hrvSDNN.rawValue, value: 60,
                unit: "ms", startAt: now, endAt: now, sourceName: "Fixture",
                sourceBundleID: nil, metadata: [:]
            )
            let payload = SyncPayload(
                deviceID: "device", exportID: UUID(), generatedAt: now, timezone: "UTC",
                source: "ios-healthkit", schemaVersion: 1,
                dateRange: SyncDateRange(start: request.start, end: now),
                metrics: [metric], workouts: []
            )
            _ = try await store.stageHistoryImportPage(
                payload, destination: endpoint, scopeKey: request.scopeKey,
                checkpoints: [
                    HistoryImportCheckpoint(unit: "0:hrv", anchor: "staged", isComplete: false)
                ]
            )
            let switched = await appState.useOwnBackend(
                backendURL: "https://alternate.example", tokenDraft: "other-endpoint"
            )
            XCTAssertTrue(switched)
            let relaunched = makeAppState(databaseURL: url, keychain: keychain)
            await relaunched.bootstrap()
            let returned = await relaunched.useOwnBackend(
                backendURL: endpoint, tokenDraft: returningToken
            )
            XCTAssertTrue(returned)

            let pending = try await store.pendingBatches()
            let progress = try await store.historyImportCheckpoints(scopeKey: request.scopeKey)
            if returningToken == "original-token" {
                XCTAssertEqual(pending.flatMap { $0.payload.metrics.map(\.id) }, [metric.id])
                XCTAssertEqual(relaunched.resumableBackfillRequest, request)
                XCTAssertEqual(progress["0:hrv"]?.anchor, "staged")
            } else {
                XCTAssertTrue(pending.isEmpty)
                XCTAssertNil(relaunched.resumableBackfillRequest)
                XCTAssertTrue(progress.isEmpty)
                NetworkRecordingURLProtocol.reset()
                await relaunched.retryPendingQueue()
                XCTAssertTrue(NetworkRecordingURLProtocol.requests.isEmpty)
            }
        }
    }

    func testSavingNoneRemovesPendingSamplesWithoutRequestingHealthAccess() async throws {
        let url = databaseURL()
        let store = try SQLiteLocalStore(url: url)
        var settings = syncReadySettings(mode: .customBackend, backendURL: "https://mine.example")
        settings.selectedTypes = [.heartRate]
        settings.syncFrequency = .manualOnly
        try await store.saveSettings(settings)
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        let sample = HealthMetric(
            id: "sample", type: HealthDataType.heartRate.rawValue, value: 75, unit: "count/min",
            startAt: date, endAt: date, sourceName: "Fixture", sourceBundleID: nil, metadata: [:]
        )
        let payload = SyncPayload(
            deviceID: "device", exportID: UUID(), generatedAt: date, timezone: "UTC",
            source: "ios-healthkit", schemaVersion: 1,
            dateRange: SyncDateRange(start: date, end: date),
            metrics: [sample], workouts: []
        )
        try await store.enqueueBatch(SyncBatch(payload: payload, destination: settings.backendURL))
        let keychain = MemoryKeychain()
        keychain.tokens[customTokenID] = "fixture-token"
        let appState = makeAppState(databaseURL: url, keychain: keychain)
        await appState.bootstrap()

        appState.set(type: .heartRate, enabled: false)
        await appState.connectAppleHealth()
        let saved = try await store.loadSettings()
        XCTAssertTrue(saved.selectedTypes.isEmpty)
        XCTAssertEqual(appState.status.pendingUploadCount, 0)
        XCTAssertTrue(NetworkRecordingURLProtocol.requests.isEmpty)
    }

    func testSwitchingDestinationPreservesPreviousQueueWithoutSendingItToTheNewDestination(
    ) async throws {
        let url = databaseURL()
        let seed = try SQLiteLocalStore(url: url)
        var settings = AppSettings.default
        settings.storageMode = .hostedHealthSync
        try await seed.saveSettings(settings)
        try await seed.enqueueBatch(pendingBatch(for: AppSettings.hostedBackendURL))

        let appState = makeAppState(databaseURL: url)
        await appState.bootstrap()
        XCTAssertEqual(appState.status.pendingUploadCount, 1)

        let saved = await appState.useOwnBackend(
            backendURL: "https://mine.example", tokenDraft: "custom-token"
        )
        XCTAssertTrue(saved)

        XCTAssertEqual(appState.status.pendingUploadCount, 1)
        XCTAssertFalse(
            appState.logs.contains { $0.message.hasPrefix("Discarded 1 queued uploads") }
        )
        XCTAssertEqual(
            NetworkRecordingURLProtocol.requests, ["https://mine.example/api/apple-health/sync"]
        )
    }

    func testSaveAndTestStayResponsiveDuringAnActiveSync() async throws {
        let url = databaseURL()
        let store = try SQLiteLocalStore(url: url)
        try await store.saveSettings(
            syncReadySettings(mode: .customBackend, backendURL: "https://stall.example")
        )
        let originalBatchID = UUID()
        let originalExportID = UUID()
        let originalRecordID = "synthetic-stall-destination-record"
        try await enqueueStalledDestinationBatch(
            store: store, batchID: originalBatchID, exportID: originalExportID,
            recordID: originalRecordID
        )
        let keychain = MemoryKeychain()
        keychain.tokens[customTokenID] = "original-token"
        let appState = makeAppState(databaseURL: url, keychain: keychain)
        await appState.bootstrap()
        let sync = Task { await appState.syncIncremental() }
        defer { sync.cancel() }
        for _ in 0..<200 where NetworkRecordingURLProtocol.requests.isEmpty {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(
            NetworkRecordingURLProtocol.requests, ["https://stall.example/api/apple-health/sync"]
        )
        XCTAssertTrue(appState.canStopSync)

        await appState.testConnection(backendURL: "https://mine.example", tokenDraft: "new-token")
        XCTAssertEqual(appState.backendFeedback?.kind, .success)
        XCTAssertTrue(appState.canStopSync)
        let beforeSave = try await store.loadSettings()
        XCTAssertEqual(beforeSave.backendURL, "https://stall.example")

        let saved = await appState.useOwnBackend(
            backendURL: "https://mine.example", tokenDraft: "new-token"
        )
        XCTAssertTrue(saved)
        XCTAssertFalse(appState.canStopSync)
        let persisted = try await store.loadSettings()
        XCTAssertEqual(persisted.backendURL, "https://mine.example")
        XCTAssertEqual(persisted.customTokenID.flatMap { keychain.tokens[$0] }, "new-token")
        let pendingBatches = try await store.pendingBatches()
        XCTAssertEqual(appState.status.pendingUploadCount, 1)
        XCTAssertEqual(pendingBatches.map(\.id), [originalBatchID])
        XCTAssertEqual(pendingBatches.map(\.destination), ["https://stall.example"])
        XCTAssertEqual(pendingBatches.map(\.payload.exportID), [originalExportID])
        XCTAssertEqual(pendingBatches.flatMap { $0.payload.metrics.map(\.id) }, [originalRecordID])
        XCTAssertTrue(
            appState.backendFeedback?.message.contains("running sync was stopped") == true
        )
    }

    /// Queues one heart rate record for the stalled destination, so the test can check that the
    /// queue survives a destination change made while the sync hangs.
    private func enqueueStalledDestinationBatch(
        store: SQLiteLocalStore, batchID: UUID, exportID: UUID, recordID: String
    ) async throws {
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        let record = HealthMetric(
            id: recordID,
            type: HealthDataType.heartRate.rawValue,
            value: 75,
            unit: "count/min",
            startAt: date,
            endAt: date,
            sourceName: "Fixture",
            sourceBundleID: nil,
            metadata: [:]
        )
        let payload = SyncPayload(
            deviceID: "device",
            exportID: exportID,
            generatedAt: date,
            timezone: "UTC",
            source: "ios-healthkit",
            schemaVersion: 1,
            dateRange: SyncDateRange(start: date, end: date),
            metrics: [record],
            workouts: []
        )
        try await store.enqueueBatch(SyncBatch(
            id: batchID,
            payload: payload,
            destination: "https://stall.example"
        ))
    }

    func testRefreshingHostedAgentTokenDoesNotSwitchDestination() async throws {
        let url = databaseURL()
        let store = try SQLiteLocalStore(url: url)
        try await store.saveSettings(
            syncReadySettings(mode: .customBackend, backendURL: "https://mine.example")
        )
        let keychain = MemoryKeychain()
        keychain.hostedIngestToken = "old-hosted-token"
        let appState = makeAppState(databaseURL: url, keychain: keychain)
        await appState.bootstrap()
        await appState.refreshHostedAgentToken()

        XCTAssertEqual(keychain.hostedAgentToken, "refreshed")
        let saved = try await store.loadSettings()
        XCTAssertEqual(saved.storageMode, .customBackend)
        XCTAssertEqual(appState.settings.storageMode, .customBackend)
    }

    func testConfirmedHostedResetClearsPendingUploadsEvenForTheSameEndpoint() async throws {
        let url = databaseURL()
        let store = try SQLiteLocalStore(url: url)
        try await store.saveSettings(syncReadySettings(mode: .hostedHealthSync))
        try await store.enqueueBatch(pendingBatch(for: AppSettings.hostedBackendURL))
        let keychain = MemoryKeychain()
        keychain.hostedIngestToken = "old-hosted-token"
        let appState = makeAppState(databaseURL: url, keychain: keychain)
        await appState.bootstrap()
        await appState.resetHostedStorage()
        XCTAssertEqual(appState.settings.hostedWorkspaceID, "replacement")
        XCTAssertEqual(appState.status.pendingUploadCount, 0)
        XCTAssertTrue(appState.logs.contains { $0.message.contains("won't be re-sent") })
    }

    func testOpenSyncPreferenceCanChangeOnlyAfterHostedResetCompletes() async throws {
        NetworkRecordingURLProtocol.reset(pausesHostedReset: true)
        let url = databaseURL()
        let store = try SQLiteLocalStore(url: url)
        var settings = syncReadySettings(mode: .hostedHealthSync)
        settings.syncOnOpenEnabled = true
        try await store.saveSettings(settings)
        let keychain = MemoryKeychain()
        keychain.hostedIngestToken = "old-hosted-token"
        let appState = makeAppState(databaseURL: url, keychain: keychain)
        await appState.bootstrap()

        let reset = Task { await appState.resetHostedStorage() }
        defer { NetworkRecordingURLProtocol.releasePausedRequests() }
        for _ in 0..<200 where NetworkRecordingURLProtocol.pausedRequestCount == 0 {
            try await Task.sleep(for: .milliseconds(10))
        }
        guard NetworkRecordingURLProtocol.pausedRequestCount == 1 else {
            reset.cancel()
            return XCTFail("Expected the hosted reset to be in flight")
        }

        XCTAssertFalse(appState.canEditSyncOnOpen)
        await appState.setSyncOnOpenEnabled(false)
        XCTAssertTrue(appState.settings.syncOnOpenEnabled)
        let duringReset = try await store.loadSettings()
        XCTAssertTrue(duringReset.syncOnOpenEnabled)

        NetworkRecordingURLProtocol.releasePausedRequests()
        await reset.value
        XCTAssertEqual(appState.settings.hostedWorkspaceID, "replacement")
        XCTAssertTrue(appState.canEditSyncOnOpen)
        await appState.setSyncOnOpenEnabled(false)
        XCTAssertFalse(appState.settings.syncOnOpenEnabled)
        let afterReset = try await store.loadSettings()
        XCTAssertFalse(afterReset.syncOnOpenEnabled)
    }
}

private final class LockedMemoryKeychain: TokenProviding {
    private(set) var readAttempts = 0

    func readUploadToken(id: UUID) throws -> String? {
        readAttempts += 1
        throw KeychainError.unexpectedStatus(errSecInteractionNotAllowed)
    }
    func saveUploadToken(_ token: String, id: UUID) {}
    func deleteUploadToken(id: UUID) {}
    func readUploadAuthorizationKey() throws -> String? { nil }
    func saveUploadAuthorizationKey(_ key: String) {}
    func readHostedIngestToken() throws -> String? { nil }
    func readHostedAgentToken() throws -> String? { nil }
    func saveHostedAgentToken(_ token: String) {}
    func readPendingHostedWorkspace() -> HostedWorkspaceProvisioningResponse? { nil }
    func savePendingHostedWorkspace(_ workspace: HostedWorkspaceProvisioningResponse?) {}
}

@MainActor
final class SyncNowOutcomeTests: XCTestCase {
    override func setUp() {
        super.setUp()
        NetworkRecordingURLProtocol.reset()
    }

    func testShortcutReturnsSuccessOrARunningSyncAndThrowsOtherIncompleteRuns() throws {
        let returned: [SyncNowOutcome] = [
            .completed, .noNewData, .readsWaitForUnlock(sentQueuedUploads: true, stillQueued: 0),
            .readsWaitForUnlock(sentQueuedUploads: false, stillQueued: 2), .alreadyRunning
        ]
        for outcome in returned {
            XCTAssertEqual(try SyncNowIntent.successMessage(for: outcome), outcome.dialogMessage)
        }

        let incomplete: [SyncNowOutcome] = [
            .deviceLocked, .healthDataUnavailable, .permissionsRequired, .healthTypesRequired,
            .initialImportRequired, .settingsUpdating, .couldNotStart, .interrupted,
            .uploadsPending(1), .destinationUnavailable("The backend connection timed out."),
            .failed("The backend rejected the saved credential.")
        ]
        for outcome in incomplete {
            XCTAssertThrowsError(try SyncNowIntent.successMessage(for: outcome)) { error in
                XCTAssertEqual(error.localizedDescription, outcome.dialogMessage)
            }
        }
    }

    func testBackgroundShortcutThrowsOnlyWhenThePersonHasToAct() throws {
        let returned: [SyncNowOutcome] = [
            .completed, .noNewData, .readsWaitForUnlock(sentQueuedUploads: false, stillQueued: 2),
            .alreadyRunning, .settingsUpdating, .couldNotStart, .interrupted, .uploadsPending(3),
            .destinationUnavailable("The backend connection timed out.")
        ]
        for outcome in returned {
            XCTAssertEqual(
                try SyncNowIntent.backgroundMessage(for: outcome), outcome.dialogMessage
            )
        }

        let needsAction: [SyncNowOutcome] = [
            .deviceLocked, .healthDataUnavailable, .permissionsRequired, .healthTypesRequired,
            .initialImportRequired, .failed("The backend rejected the saved credential.")
        ]
        for outcome in needsAction {
            XCTAssertThrowsError(try SyncNowIntent.backgroundMessage(for: outcome)) { error in
                XCTAssertEqual(error.localizedDescription, outcome.dialogMessage)
            }
        }
    }

    func testBackgroundSyncReportsAnUnreachableDestinationWithoutThrowing() async throws {
        let reader = MaintenanceHealthReader(
            incremental: HealthKitIncrementalResult(
                fetchResult: samples(1), anchors: [.stepCount: "after-offline-run"],
                deletions: []
            )
        )
        // The test URL protocol fails an unknown host as if the iPhone were offline.
        let (appState, store) = try await makeConfiguredSyncNowState(
            reader: reader, backend: "https://offline.example"
        )

        let outcome = await appState.syncNow(
            requiresReadableHealthData: true, whenLocked: .sendQueuedUploads
        )

        guard case .destinationUnavailable = outcome else {
            return XCTFail("Expected an unreachable destination, got \(outcome)")
        }
        XCTAssertEqual(try SyncNowIntent.backgroundMessage(for: outcome), outcome.dialogMessage)
        XCTAssertThrowsError(try SyncNowIntent.successMessage(for: outcome))
        let pending = try await store.pendingBatches()
        XCTAssertEqual(pending.count, 1, "The upload stays queued for a later run.")
        let shortcutRun = try await store.recentSyncDiagnostics().first
        XCTAssertEqual(shortcutRun?.source, .shortcut)
        XCTAssertEqual(shortcutRun?.outcome, .failed)
    }

    func testBackgroundSyncRunsWithoutUnlockButLastStatusRequiresIt() {
        XCTAssertEqual(BackgroundSyncNowIntent.authenticationPolicy, .alwaysAllowed)
        XCTAssertEqual(
            LastSyncStatusIntent.authenticationPolicy, .requiresLocalDeviceAuthentication
        )
        #if compiler(>=6.2)
        if #available(iOS 26.0, *) {
            XCTAssertEqual(BackgroundSyncNowIntent.supportedModes, .background)
            XCTAssertEqual(LastSyncStatusIntent.supportedModes, .background)
            XCTAssertEqual(SyncNowIntent.supportedModes, .foreground(.immediate))
        }
        #endif
    }

    func testLockedLastStatusDoesNotOpenLocalDataOrReadCredentials() async throws {
        let url = databaseURL()
        let keychain = LockedMemoryKeychain()
        let appState = AppState(
            storeURL: url, keychain: keychain, protectedDataAvailable: { false }
        )

        do {
            _ = try await appState.lastSyncStatus()
            XCTFail("Expected lock protection")
        } catch LastSyncStatusError.deviceLocked {}
        XCTAssertEqual(keychain.readAttempts, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        XCTAssertTrue(NetworkRecordingURLProtocol.requests.isEmpty)
    }

    func testLockedForegroundSyncNowIsRefusedAndRecorded() async throws {
        let reader = MaintenanceHealthReader()
        let (appState, store) = try await makeConfiguredSyncNowState(
            reader: reader, isUnlocked: false
        )
        try await store.enqueueBatch(pendingBatch(destination: "https://mine.example"))

        let outcome = await appState.syncNow()

        XCTAssertEqual(outcome, .deviceLocked)
        let reads = await reader.incrementalReadCount
        XCTAssertEqual(reads, 0)
        XCTAssertTrue(NetworkRecordingURLProtocol.requests.isEmpty)
        let shortcutRun = try await store.recentSyncDiagnostics().first
        XCTAssertEqual(shortcutRun?.source, .shortcut)
        XCTAssertEqual(shortcutRun?.outcome, .skipped)
        XCTAssertEqual(shortcutRun?.detail, SyncNowOutcome.deviceLocked.dialogMessage)
    }

    func testLockedBackgroundSyncSendsQueuedUploadsWithoutReadingHealth() async throws {
        let reader = MaintenanceHealthReader(
            incremental: HealthKitIncrementalResult(
                fetchResult: samples(1), anchors: [:], deletions: []
            )
        )
        let (appState, store) = try await makeConfiguredSyncNowState(
            reader: reader, isUnlocked: false
        )
        try await store.enqueueBatch(pendingBatch(destination: "https://mine.example"))

        let outcome = await appState.syncNow(
            requiresReadableHealthData: true, whenLocked: .sendQueuedUploads
        )

        XCTAssertEqual(outcome, .readsWaitForUnlock(sentQueuedUploads: true, stillQueued: 0))
        XCTAssertEqual(try SyncNowIntent.successMessage(for: outcome), outcome.dialogMessage)
        let reads = await reader.incrementalReadCount
        XCTAssertEqual(reads, 0)
        XCTAssertEqual(
            NetworkRecordingURLProtocol.requests, ["https://mine.example/api/apple-health/sync"]
        )
        let pending = try await store.pendingBatches()
        XCTAssertTrue(pending.isEmpty)
        let shortcutRun = try await store.recentSyncDiagnostics().first
        XCTAssertEqual(shortcutRun?.source, .shortcut)
        XCTAssertEqual(shortcutRun?.outcome, .completed)
        XCTAssertEqual(shortcutRun?.detail, outcome.dialogMessage)
    }

    func testLockedBackgroundSyncWithNothingQueuedSucceedsAndRecordsSkip() async throws {
        let reader = MaintenanceHealthReader()
        let (appState, store) = try await makeConfiguredSyncNowState(
            reader: reader, isUnlocked: false
        )

        let outcome = await appState.syncNow(
            requiresReadableHealthData: true, whenLocked: .sendQueuedUploads
        )

        XCTAssertEqual(outcome, .readsWaitForUnlock(sentQueuedUploads: false, stillQueued: 0))
        XCTAssertEqual(try SyncNowIntent.successMessage(for: outcome), outcome.dialogMessage)
        let reads = await reader.incrementalReadCount
        XCTAssertEqual(reads, 0)
        XCTAssertTrue(NetworkRecordingURLProtocol.requests.isEmpty)
        let shortcutRun = try await store.recentSyncDiagnostics().first
        XCTAssertEqual(shortcutRun?.source, .shortcut)
        XCTAssertEqual(shortcutRun?.outcome, .skipped)
        XCTAssertEqual(shortcutRun?.detail, outcome.dialogMessage)
        let logs = try await store.recentLogs()
        XCTAssertFalse(logs.contains { $0.level == .error })
    }

    func testLockedBackgroundSyncReportsRejectedQueuedUpload() async throws {
        let (appState, store) = try await makeConfiguredSyncNowState(
            reader: MaintenanceHealthReader(), backend: "https://reject.example",
            isUnlocked: false
        )
        try await store.enqueueBatch(pendingBatch(destination: "https://reject.example"))

        let outcome = await appState.syncNow(
            requiresReadableHealthData: true, whenLocked: .sendQueuedUploads
        )

        guard case .failed = outcome else { return XCTFail("Expected rejection, got \(outcome)") }
        XCTAssertThrowsError(try SyncNowIntent.successMessage(for: outcome))
        XCTAssertEqual(
            NetworkRecordingURLProtocol.requests, ["https://reject.example/api/apple-health/sync"]
        )
        let pending = try await store.pendingBatches()
        XCTAssertEqual(pending.count, 1)
    }

    func testLockedBackgroundSyncSucceedsWhenTheRetryCooldownHoldsAnUpload() async throws {
        let (appState, store) = try await makeConfiguredSyncNowState(
            reader: MaintenanceHealthReader(), isUnlocked: false
        )
        let batch = pendingBatch(destination: "https://mine.example")
        try await store.enqueueBatch(batch)
        try await store.markBatchFailed(
            id: batch.id, errorMessage: "Recent failure", attemptedAt: Date()
        )

        let outcome = await appState.syncNow(
            requiresReadableHealthData: true, whenLocked: .sendQueuedUploads
        )

        XCTAssertEqual(outcome, .readsWaitForUnlock(sentQueuedUploads: false, stillQueued: 1))
        XCTAssertEqual(try SyncNowIntent.successMessage(for: outcome), outcome.dialogMessage)
        XCTAssertTrue(outcome.dialogMessage.hasSuffix("1 upload still waits for a retry."))
        XCTAssertTrue(NetworkRecordingURLProtocol.requests.isEmpty)
        let pending = try await store.pendingBatches()
        XCTAssertEqual(pending.map(\.id), [batch.id])
    }

    func testBackgroundSyncThatLocksDuringTheReadSendsQueuedUploads() async throws {
        let reader = MaintenanceHealthReader(lockedRead: true)
        let (appState, store) = try await makeConfiguredSyncNowState(reader: reader)
        try await store.enqueueBatch(pendingBatch(destination: "https://mine.example"))

        let outcome = await appState.syncNow(
            requiresReadableHealthData: true, whenLocked: .sendQueuedUploads
        )

        XCTAssertEqual(outcome, .readsWaitForUnlock(sentQueuedUploads: true, stillQueued: 0))
        let reads = await reader.incrementalReadCount
        XCTAssertEqual(reads, 1)
        XCTAssertEqual(
            NetworkRecordingURLProtocol.requests, ["https://mine.example/api/apple-health/sync"]
        )
        let logs = try await store.recentLogs()
        XCTAssertFalse(logs.contains { $0.level == .error })
    }

    func testShortcutBeforeFirstUnlockWaitsAndBootstrapRetriesLater() async throws {
        // A regular file where the database folder should be makes the open fail, as the
        // closed data protection class does before the first unlock after a restart.
        let blocker = FileManager.default.temporaryDirectory
            .appendingPathComponent("SyncNow-blocker-\(UUID())")
        try Data().write(to: blocker)
        let url = blocker.appendingPathComponent("store.sqlite")
        var isUnlocked = false
        let appState = AppState(
            storeURL: url, keychain: MemoryKeychain(), healthDataAvailable: { true },
            protectedDataAvailable: { isUnlocked }
        )

        let background = await appState.syncNow(whenLocked: .sendQueuedUploads)
        let foreground = await appState.syncNow()

        XCTAssertEqual(background, .readsWaitForUnlock(sentQueuedUploads: false, stillQueued: 0))
        XCTAssertEqual(foreground, .deviceLocked)
        try FileManager.default.removeItem(at: blocker)
        try FileManager.default.createDirectory(at: blocker, withIntermediateDirectories: true)
        isUnlocked = true
        let afterUnlock = await appState.syncNow()
        XCTAssertEqual(afterUnlock, .permissionsRequired)
    }

    func testShortcutRecordsARunThatStopsBeforeSyncing() async throws {
        let url = databaseURL()
        let appState = AppState(
            storeURL: url, keychain: MemoryKeychain(), healthDataAvailable: { true },
            protectedDataAvailable: { true }
        )

        let outcome = await appState.syncNow()

        XCTAssertEqual(outcome, .permissionsRequired)
        let shortcutRun = try await SQLiteLocalStore(url: url).recentSyncDiagnostics().first
        XCTAssertEqual(shortcutRun?.source, .shortcut)
        XCTAssertEqual(shortcutRun?.outcome, .skipped)
        XCTAssertEqual(shortcutRun?.detail, SyncNowOutcome.permissionsRequired.dialogMessage)
        XCTAssertNotNil(shortcutRun?.finishedAt)
    }

    func testLockedObserverWakeSendsQueuedUploadsWithoutLoggingAnError() async throws {
        let reader = MaintenanceHealthReader()
        let (appState, store) = try await makeConfiguredSyncNowState(
            // No observed types, so the test registers no HealthKit observers on the simulator.
            reader: reader, syncFrequency: .hourlyBestEffort, selectedTypes: [],
            isUnlocked: false
        )
        try await store.enqueueBatch(pendingBatch(destination: "https://mine.example"))

        await appState.handleHealthKitObserverCallback(
            at: Date(), appState: .background, failed: false
        )

        let reads = await reader.incrementalReadCount
        XCTAssertEqual(reads, 0)
        XCTAssertEqual(
            NetworkRecordingURLProtocol.requests, ["https://mine.example/api/apple-health/sync"]
        )
        let wake = try await store.recentSyncDiagnostics().first {
            $0.source == .healthKitObserver && $0.kind == .sync
        }
        XCTAssertEqual(wake?.outcome, .completed)
        XCTAssertTrue(wake?.detail?.hasPrefix("iPhone was locked") == true)
        let logs = try await store.recentLogs()
        XCTAssertFalse(logs.contains { $0.level == .error })
    }

    func testLockedObserverWakeWithNothingQueuedIsSkippedNotFailed() async throws {
        let reader = MaintenanceHealthReader()
        let (appState, store) = try await makeConfiguredSyncNowState(
            // No observed types, so the test registers no HealthKit observers on the simulator.
            reader: reader, syncFrequency: .hourlyBestEffort, selectedTypes: [],
            isUnlocked: false
        )

        await appState.handleHealthKitObserverCallback(
            at: Date(), appState: .background, failed: false
        )

        let reads = await reader.incrementalReadCount
        XCTAssertEqual(reads, 0)
        XCTAssertTrue(NetworkRecordingURLProtocol.requests.isEmpty)
        let wake = try await store.recentSyncDiagnostics().first {
            $0.source == .healthKitObserver && $0.kind == .sync
        }
        XCTAssertEqual(wake?.outcome, .skipped)
        XCTAssertNil(wake?.failureCategory)
        let logs = try await store.recentLogs()
        XCTAssertFalse(logs.contains { $0.level == .error })
    }

    func testRefusingSyncNowDoesNotSendQueuedRecordsIfHealthKitReadIsLocked() async throws {
        let reader = MaintenanceHealthReader(lockedRead: true)
        let (appState, store) = try await makeConfiguredSyncNowState(reader: reader)
        let batch = SyncBatch(
            payload: .empty(
                deviceID: "device",
                dateRange: SyncDateRange(start: .distantPast, end: .distantPast), timezone: "UTC"
            ),
            destination: "https://mine.example"
        )
        try await store.enqueueBatch(batch)

        let outcome = await appState.syncNow(requiresReadableHealthData: true)

        XCTAssertTrue(outcome.dialogMessage.hasPrefix("Unlock your iPhone"))
        XCTAssertTrue(NetworkRecordingURLProtocol.requests.isEmpty)
        let reads = await reader.incrementalReadCount
        let pending = try await store.pendingBatches()
        let status = try await appState.lastSyncStatus()
        XCTAssertEqual(reads, 1)
        XCTAssertEqual(pending.first?.id, batch.id)
        XCTAssertEqual(pending.first?.attemptCount, 0)
        XCTAssertEqual(status?.outcome, .failed)
    }

    func testBackgroundSyncReportsAcknowledgmentAndReadOnlyStatusWithoutAppOpen() async throws {
        let reader = MaintenanceHealthReader(
            incremental: HealthKitIncrementalResult(
                fetchResult: samples(1), anchors: [:], deletions: []
            )
        )
        let (appState, store) = try await makeConfiguredSyncNowState(reader: reader)
        let before = try await appState.lastSyncStatus()
        XCTAssertNil(before)
        XCTAssertTrue(NetworkRecordingURLProtocol.requests.isEmpty)
        XCTAssertEqual(
            LastSyncStatusIntent.statusMessage(for: before),
            "No finished sync has been recorded yet."
        )

        let outcome = await appState.syncNow(requiresReadableHealthData: true)
        let status = try await appState.lastSyncStatus()
        let diagnostics = try await store.recentSyncDiagnostics()
        XCTAssertEqual(outcome, .completed)
        XCTAssertEqual(status?.outcome, .completed)
        XCTAssertNotNil(status?.finishedAt)
        XCTAssertEqual(diagnostics.first?.source, .shortcut)
        XCTAssertTrue(LastSyncStatusIntent.statusMessage(for: status).hasPrefix("Completed — "))
        let reads = await reader.incrementalReadCount
        XCTAssertEqual(reads, 1)
        XCTAssertEqual(
            NetworkRecordingURLProtocol.requests, ["https://mine.example/api/apple-health/sync"]
        )
    }

    func testShortcutRequiresHealthKitAvailabilityAndPermissionSetup() async throws {
        let unavailable = AppState(
            storeURL: databaseURL(), healthDataAvailable: { false }
        )
        let unavailableOutcome = await unavailable.syncNow()
        XCTAssertEqual(unavailableOutcome, .healthDataUnavailable)

        let permissionRequired = AppState(
            storeURL: databaseURL(), healthDataAvailable: { true }
        )
        let permissionOutcome = await permissionRequired.syncNow()
        XCTAssertEqual(permissionOutcome, .permissionsRequired)

        let noTypesURL = databaseURL()
        let noTypesStore = try SQLiteLocalStore(url: noTypesURL)
        var noTypesSettings = AppSettings.default
        noTypesSettings.hasRequestedHealthPermissions = true
        noTypesSettings.selectedTypes = []
        try await noTypesStore.saveSettings(noTypesSettings)
        let noTypes = AppState(storeURL: noTypesURL, healthDataAvailable: { true })
        let noTypesOutcome = await noTypes.syncNow()
        XCTAssertEqual(noTypesOutcome, .healthTypesRequired)
    }

    func testShortcutRequiresInitialImportAndConfiguredDestination() async throws {
        let databasePath = databaseURL()
        let store = try SQLiteLocalStore(url: databasePath)
        var settings = AppSettings.default
        settings.storageMode = .customBackend
        settings.backendURL = "https://sync.example"
        settings.customTokenID = UUID()
        settings.hasRequestedHealthPermissions = true
        settings.selectedTypes = [.stepCount]
        settings.syncFrequency = .manualOnly
        try await store.saveSettings(settings)
        let keychain = MemoryKeychain()
        keychain.tokens[settings.customTokenID!] = "sync-token"
        let appState = AppState(
            storeURL: databasePath, keychain: keychain, healthDataAvailable: { true }
        )

        let importOutcome = await appState.syncNow()
        XCTAssertEqual(importOutcome, .initialImportRequired)
        XCTAssertTrue(NetworkRecordingURLProtocol.requests.isEmpty)

        keychain.tokens.removeValue(forKey: settings.customTokenID!)
        let missingToken = await appState.syncNow()
        XCTAssertEqual(
            missingToken,
            .failed("Open HealthSync Settings and add an auth token before using Sync Now.")
        )

        let noDestinationURL = databaseURL()
        let noDestinationStore = try SQLiteLocalStore(url: noDestinationURL)
        var noDestinationSettings = AppSettings.default
        noDestinationSettings.hasRequestedHealthPermissions = true
        noDestinationSettings.selectedTypes = [.stepCount]
        try await noDestinationStore.saveSettings(noDestinationSettings)
        let noDestination = AppState(storeURL: noDestinationURL, healthDataAvailable: { true })

        let destinationOutcome = await noDestination.syncNow()
        XCTAssertEqual(
            destinationOutcome,
            SyncNowOutcome.failed(
                "Open HealthSync Settings and choose a storage destination before using Sync Now."
            )
        )
    }

    func testSyncNowReportsLockedHealthKitRead() async throws {
        let reader = MaintenanceHealthReader(lockedRead: true)
        let (appState, _) = try await makeConfiguredSyncNowState(reader: reader)

        let outcome = await appState.syncNow()

        XCTAssertEqual(
            outcome,
            .failed(
                "Unlock your iPhone and run Sync Now again; Apple Health data is protected "
                    + "while the device is locked."
            )
        )
        let readCount = await reader.incrementalReadCount
        XCTAssertEqual(readCount, 1)
        XCTAssertTrue(NetworkRecordingURLProtocol.requests.isEmpty)
        // HealthKit's own text for a locked read never reaches Recent Activity as an error.
        let logs = appState.logs
        XCTAssertTrue(logs.contains {
            $0.level == .info && $0.message == AppState.lockedHealthDataMessage
        })
        XCTAssertFalse(logs.contains { $0.level == .error })
    }

    func testSyncNowReportsLockedKeychainAccess() async throws {
        let keychain = LockedMemoryKeychain()
        let (appState, _) = try await makeConfiguredSyncNowState(
            reader: MaintenanceHealthReader(), keychain: keychain
        )

        let outcome = await appState.syncNow()

        XCTAssertEqual(
            outcome,
            .failed(
                "Unlock your iPhone and run Sync Now again to access the saved sync credentials."
            )
        )
        XCTAssertGreaterThan(keychain.readAttempts, 0)
        XCTAssertTrue(NetworkRecordingURLProtocol.requests.isEmpty)
    }

    func testSyncNowReportsSuccessfulNoDataRead() async throws {
        let reader = MaintenanceHealthReader()
        let (appState, _) = try await makeConfiguredSyncNowState(reader: reader)

        let outcome = await appState.syncNow()

        XCTAssertEqual(outcome, .noNewData)
        let readCount = await reader.incrementalReadCount
        XCTAssertEqual(readCount, 1)
        XCTAssertEqual(appState.status.pendingUploadCount, 0)
        XCTAssertTrue(NetworkRecordingURLProtocol.requests.isEmpty)
    }

    func testSyncNowReportsPendingBatchDuringRetryCooldown() async throws {
        let (
            appState, store
        ) = try await makeConfiguredSyncNowState(reader: MaintenanceHealthReader())
        let batch = SyncBatch(
            payload: .empty(
                deviceID: "device",
                dateRange: SyncDateRange(start: .distantPast, end: .distantPast), timezone: "UTC"
            ),
            destination: "https://mine.example"
        )
        try await store.enqueueBatch(batch)
        try await store.markBatchFailed(
            id: batch.id, errorMessage: "Recent failure", attemptedAt: Date()
        )

        let outcome = await appState.syncNow(requiresReadableHealthData: true)

        XCTAssertEqual(outcome, .uploadsPending(1))
        let status = try await appState.lastSyncStatus()
        XCTAssertEqual(status?.outcome, .pending)
        let pending = try await store.pendingBatches()
        XCTAssertEqual(pending.map(\.id), [batch.id])
        XCTAssertEqual(pending.first?.attemptCount, 1)
        XCTAssertTrue(NetworkRecordingURLProtocol.requests.isEmpty)
    }

    func testSyncNowDoesNotCountAnotherDestinationsPendingBatch() async throws {
        let (
            appState, store
        ) = try await makeConfiguredSyncNowState(reader: MaintenanceHealthReader())
        let batch = SyncBatch(
            payload: .empty(
                deviceID: "device",
                dateRange: SyncDateRange(start: .distantPast, end: .distantPast), timezone: "UTC"
            ),
            destination: "https://previous.example"
        )
        try await store.enqueueBatch(batch)

        let outcome = await appState.syncNow()

        XCTAssertEqual(outcome, .noNewData)
        XCTAssertEqual(appState.status.pendingUploadCount, 1)
        XCTAssertTrue(NetworkRecordingURLProtocol.requests.isEmpty)
    }

    func testOverlappingShortcutReportsItsOwnRunAcrossQueuedSyncRerun() async throws {
        let reader = MaintenanceHealthReader(
            incremental: HealthKitIncrementalResult(
                fetchResult: samples(2), anchors: [.stepCount: "after-first-shortcut"],
                deletions: []
            ),
            pausesFirstRead: true
        )
        let (appState, _) = try await makeConfiguredSyncNowState(reader: reader)
        let shortcut = Task { await appState.syncNow() }
        await reader.waitForFirstRead()

        let overlappingShortcut = await appState.syncNow()
        XCTAssertEqual(overlappingShortcut, SyncNowOutcome.alreadyRunning)

        let queuedSync = Task { await appState.syncIncremental() }
        for _ in 0..<1_000 where !appState.hasPendingIncrementalSync {
            await Task.yield()
        }
        XCTAssertTrue(appState.hasPendingIncrementalSync)

        await reader.releaseFirstRead()
        let shortcutOutcome = await shortcut.value
        let queuedSyncSucceeded = await queuedSync.value

        XCTAssertEqual(shortcutOutcome, SyncNowOutcome.completed)
        XCTAssertEqual(queuedSyncSucceeded, .completed(hasData: false))
        let readCount = await reader.incrementalReadCount
        XCTAssertEqual(readCount, 2)
        XCTAssertEqual(appState.status.pendingUploadCount, 0)
        XCTAssertEqual(
            NetworkRecordingURLProtocol.requests, ["https://mine.example/api/apple-health/sync"]
        )
    }

    func testSyncNowReportsBackendRejectionWithoutAcknowledgingQueuedUpload() async throws {
        let reader = MaintenanceHealthReader(
            incremental: HealthKitIncrementalResult(
                fetchResult: samples(2), anchors: [:], deletions: []
            )
        )
        let (
            appState, store
        ) = try await makeConfiguredSyncNowState(reader: reader, backend: "https://reject.example")

        let outcome = await appState.syncNow()

        guard case .failed = outcome else { return XCTFail("Expected rejection, got \(outcome)") }
        let pending = try await store.pendingBatches()
        XCTAssertEqual(pending.count, 1)
        XCTAssertEqual(
            NetworkRecordingURLProtocol.requests, ["https://reject.example/api/apple-health/sync"]
        )
    }

    private func makeConfiguredSyncNowState(
        reader: any HealthKitSyncReading,
        keychain providedKeychain: (any TokenProviding)? = nil,
        backend: String = "https://mine.example",
        syncFrequency: SyncFrequency = .manualOnly,
        selectedTypes: Set<HealthDataType> = [.stepCount],
        isUnlocked: Bool = true
    ) async throws -> (AppState, SQLiteLocalStore) {
        let url = databaseURL()
        let store = try SQLiteLocalStore(url: url)
        let tokenID = UUID()
        var settings = AppSettings.default
        settings.storageMode = .customBackend
        settings.backendURL = backend
        settings.customTokenID = tokenID
        settings.hasRequestedHealthPermissions = true
        settings.selectedTypes = selectedTypes
        settings.syncFrequency = syncFrequency
        try await store.saveSettings(settings)
        try await store.setInitialImportCompleted(true)

        let keychain: any TokenProviding
        if let providedKeychain {
            keychain = providedKeychain
        } else {
            let memoryKeychain = MemoryKeychain()
            memoryKeychain.tokens[tokenID] = "sync-token"
            keychain = memoryKeychain
        }
        let sessionConfiguration = URLSessionConfiguration.ephemeral
        sessionConfiguration.protocolClasses = [NetworkRecordingURLProtocol.self]
        let appState = AppState(
            storeURL: url,
            keychain: keychain,
            apiSession: URLSession(configuration: sessionConfiguration),
            incrementalSyncReader: reader,
            healthDataAvailable: { true },
            protectedDataAvailable: { isUnlocked }
        )
        return (appState, store)
    }

    private func pendingBatch(destination: String) -> SyncBatch {
        SyncBatch(
            payload: .empty(
                deviceID: "device",
                dateRange: SyncDateRange(start: .distantPast, end: .distantPast), timezone: "UTC"
            ),
            destination: destination
        )
    }

    private func samples(_ count: Int) -> HealthKitFetchResult {
        let now = Date()
        return HealthKitFetchResult(quantitySamples: (0..<count).map { index in
            HealthQuantitySampleDTO(
                uuid: UUID(), type: .stepCount, value: Double(index), unit: .count,
                startAt: now.addingTimeInterval(-60), endAt: now, sourceName: "Mi Fitness",
                sourceBundleIdentifier: "com.example.fitness", metadata: [:]
            )
        }, categorySamples: [], sleepSamples: [], workoutSamples: [])
    }

    private func databaseURL() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("SyncNow-\(UUID()).sqlite")
    }
}

final class RouteDiscoveryTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_700_000_000)
    private let empty = UUID()
    private let readable = UUID()
    private let orphan = UUID()

    func testEmptyAndUnmatchedSurviveRestartWithoutRequeuingReadableSibling() throws {
        let old = try RouteDiscoveryCursor.load("legacy")
        XCTAssertEqual(old.anchor, "legacy")
        let ids: Set<UUID> = [empty, readable, orphan]
        let first = try old.advanced(
            anchor: "second", changed: ids, deleted: [], extracted: [readable], now: now
        )
        let reopened = try RouteDiscoveryCursor.load(first)
        XCTAssertEqual(reopened.anchor, "second")
        XCTAssertEqual(reopened.due(changed: [], deleted: [], now: now), [])
        let later = now.addingTimeInterval(900)
        XCTAssertEqual(reopened.due(changed: [], deleted: [], now: later), [empty, orphan])
        let last = try reopened.advanced(
            anchor: "third", changed: [], deleted: [orphan], extracted: [empty], now: later
        )
        XCTAssertEqual(last, "third")
        XCTAssertThrowsError(try RouteDiscoveryCursor.load("routes-v1:broken"))
    }

    func testBoundedRetriesDoNotDropOverflowAndChangesBypassDelay() throws {
        let ids = Set((0..<66).map { _ in UUID() })
        let old = try RouteDiscoveryCursor.load(nil)
        let value = try old.advanced(
            anchor: "next", changed: ids, deleted: [], extracted: [], now: now
        )
        let state = try RouteDiscoveryCursor.load(value)
        XCTAssertEqual(state.due(changed: [empty], deleted: [], now: now), [empty])
        XCTAssertEqual(state.due(changed: [empty], deleted: [empty], now: now), [])
        let later = now.addingTimeInterval(900)
        let due = state.due(changed: [], deleted: [], now: later)
        XCTAssertEqual(due.count, 64)
        let second = try state.advanced(
            anchor: "next", changed: [], deleted: [], extracted: [], now: later
        )
        let restarted = try RouteDiscoveryCursor.load(second)
        XCTAssertEqual(restarted.due(changed: [], deleted: [], now: later), ids.subtracting(due))
        XCTAssertEqual(RouteDiscoveryCursor.delay(99), 86_400)
    }

    private struct Receiver: WorkoutRouteUploading {
        func upload(
            routeBatch: WorkoutRouteBatch, configuration: UploadConfiguration
        ) async throws {
            if routeBatch.payload.routeID == "first" {
                throw RouteAcknowledgementError.unconfirmed
            }
        }
    }

    func testUnconfirmedPartKeepsIdentityAcrossRestartAndSiblingProgresses() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let store = try SQLiteLocalStore(url: url)
        var settings = AppSettings.default
        settings.storageMode = .customBackend
        settings.backendURL = "https://example.com"
        settings.selectedTypes = [.workouts]
        settings.includeWorkoutRoutes = true
        try await store.saveSettings(settings)
        let config = UploadConfiguration(
            baseURL: settings.backendURL, token: "test", deviceID: "device", appVersion: "1"
        )
        let point = HealthWorkoutRoutePoint(
            t: now, lat: 1, lon: 2, alt: nil, hAcc: nil, vAcc: nil, speed: nil, course: nil
        )
        let routes = ["first", "second"].map {
            HealthWorkoutRoute(
                routeID: $0, workoutID: "workout", startAt: now, endAt: now,
                sourceName: "Fixture", points: [point]
            )
        }
        let payloads = WorkoutRouteUploadPayload.make(
            routes: routes, deletedRouteIDs: [], deviceID: config.deviceID
        )
        let destination = config.destination
        let version = config.workoutRouteCapabilityVersion
        try await store.stageRouteDelta(
            payloads, anchor: "a", destination: destination, appVersion: version
        )
        let engine = SyncEngine(store: store, routeStore: store, routeUploader: Receiver())
        let result = try await engine.uploadPendingWorkoutRoutes(configuration: config)
        XCTAssertEqual(result.uploadedCount, 1)
        XCTAssertEqual(result.failureCategory, .backend)
        let reopened = try SQLiteLocalStore(url: url)
        let queue = try await reopened.pendingWorkoutRouteBatches(destination: destination)
        XCTAssertEqual(queue.map(\.payload), [payloads[0]])
        XCTAssertNotNil(queue.first?.retryAfter)
        let deletions = WorkoutRouteUploadPayload.make(
            routes: [], deletedRouteIDs: ["first"], deviceID: config.deviceID
        )
        try await reopened.stageRouteDelta(
            deletions, anchor: "b", destination: destination, appVersion: version
        )
        let after = try await reopened.pendingWorkoutRouteBatches(destination: destination)
        XCTAssertEqual(after.map(\.payload), deletions)
    }
    func testHistoricalReadSatisfiesOnlyItsDeferredIdentity() throws {
        let seed = try RouteDiscoveryCursor.load(nil)
        let value = try seed.advanced(
            anchor: "same", changed: [empty, orphan], deleted: [], extracted: [], now: now
        )
        let cursor = try RouteDiscoveryCursor.load(value)
        let point = HealthWorkoutRoutePoint(
            t: now, lat: 1, lon: 2, alt: nil, hAcc: nil, vAcc: nil, speed: nil, course: nil
        )
        let route = HealthWorkoutRoute(
            routeID: "healthkit:\(empty.uuidString)", workoutID: "workout",
            startAt: now, endAt: now, sourceName: "Synthetic",
            points: Array(repeating: point, count: 2_001)
        )
        let parts = WorkoutRouteUploadPayload.make(
            routes: [route], deletedRouteIDs: [], deviceID: "fixture"
        )
        XCTAssertNil(try cursor.afterBackfill(Array(parts.suffix(1))))
        let updated = try RouteDiscoveryCursor.load(cursor.afterBackfill(parts))
        XCTAssertEqual(updated.anchor, "same")
        XCTAssertEqual(updated.due(changed: [], deleted: [], now: .distantFuture), [orphan])
    }

    private actor LostReply: WorkoutRouteUploading {
        var sent = [WorkoutRouteUploadPayload]()
        func upload(
            routeBatch: WorkoutRouteBatch, configuration: UploadConfiguration
        ) async throws {
            sent.append(routeBatch.payload)
            if sent.count == 2 { throw URLError(.networkConnectionLost) }
        }
    }

    func testMultipartRetryUsesOriginalExportAfterPartialSuccessAndRestart() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let store = try SQLiteLocalStore(url: url)
        var settings = AppSettings.default
        settings.storageMode = .customBackend
        settings.backendURL = "https://example.com"
        settings.selectedTypes = [.workouts]
        settings.includeWorkoutRoutes = true
        try await store.saveSettings(settings)
        let config = UploadConfiguration(
            baseURL: settings.backendURL, token: "test", deviceID: "device", appVersion: "1"
        )
        let point = HealthWorkoutRoutePoint(
            t: now, lat: 1, lon: 2, alt: nil, hAcc: nil, vAcc: nil, speed: nil, course: nil
        )
        let route = HealthWorkoutRoute(
            routeID: "r", workoutID: "w", startAt: now, endAt: now,
            sourceName: "Synthetic", points: Array(repeating: point, count: 2_001)
        )
        let parts = WorkoutRouteUploadPayload.make(
            routes: [route], deletedRouteIDs: [], deviceID: config.deviceID
        )
        XCTAssertEqual(parts.map { $0.points.count }, [2_000, 1])
        try await store.stageRouteDelta(
            parts, anchor: "saved", destination: config.destination,
            appVersion: config.workoutRouteCapabilityVersion
        )
        let uploader = LostReply()
        let engine = SyncEngine(store: store, routeStore: store, routeUploader: uploader)
        let result = try await engine.uploadPendingWorkoutRoutes(configuration: config)
        XCTAssertEqual(result.uploadedCount, 1)
        let restarted = try SQLiteLocalStore(url: url)
        let retry = SyncEngine(store: restarted, routeStore: restarted, routeUploader: uploader)
        let resumed = try await retry.uploadPendingWorkoutRoutes(configuration: config)
        XCTAssertEqual(resumed.uploadedCount, 1)
        let sent = await uploader.sent
        XCTAssertEqual(sent.count, 3)
        XCTAssertEqual(sent[1], sent[2])
        XCTAssertEqual(Set(sent.map(\.exportID)), [parts[0].exportID])
        XCTAssertEqual(Set(sent.compactMap(\.part)), [1, 2])
        let remaining = try await restarted.pendingWorkoutRouteBatches(
            destination: config.destination
        )
        XCTAssertTrue(remaining.isEmpty)
    }
}
