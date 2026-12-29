import XCTest
import SQLite3
@testable import HealthSync

// Goal: prove that the SQLite local store keeps settings, anchors, queued batches, history import
// checkpoints and diagnostics durable across restarts, and that every multi-step write is atomic.
//
// Method: each test opens a store on a fresh temporary database file, writes through the public
// API, then reopens the file with a new store, or reads it with the raw SQLite C API, to check
// what was persisted. Failure paths are forced with SQLite triggers that abort a write.
final class LocalStoreTests: XCTestCase {
    func testRouteDeltaCommitsQueueAndAnchorTogetherAcrossRestart() async throws {
        let url = temporaryDatabaseURL()
        let store = try SQLiteLocalStore(url: url)
        var settings = AppSettings.default
        settings.storageMode = .customBackend
        settings.backendURL = "https://example.com"
        settings.includeWorkoutRoutes = true
        settings.selectedTypes = [.workouts]
        try await store.saveSettings(settings)
        let destination = try XCTUnwrap(settings.uploadDestination)
        let parts = WorkoutRouteUploadPayload.make(
            routes: [], deletedRouteIDs: ["route-1"], deviceID: "phone"
        )
        XCTAssertEqual(parts.count, 1)
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(url.path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        let reject = "CREATE TRIGGER reject_anchor BEFORE INSERT ON workout_route_anchors"
            + " BEGIN SELECT RAISE(ABORT, 'interrupted'); END"
        XCTAssertEqual(sqlite3_exec(db, reject, nil, nil, nil), SQLITE_OK)
        do {
            try await store.stageRouteDelta(
                parts, anchor: "next", destination: destination, appVersion: "1"
            )
            XCTFail("Expected rejected anchor")
        } catch {}
        let pending = try await store.pendingWorkoutRouteBatches(destination: destination)
        XCTAssertTrue(pending.isEmpty)
        XCTAssertEqual(sqlite3_exec(db, "DROP TRIGGER reject_anchor", nil, nil, nil), SQLITE_OK)
        try await store.stageRouteDelta(
            parts, anchor: "next", destination: destination, appVersion: "1"
        )
        let reopened = try SQLiteLocalStore(url: url)
        let queued = try await reopened.pendingWorkoutRouteBatches(destination: destination)
        let anchor = try await reopened.loadWorkoutRouteAnchor(
            destination: destination, appVersion: "1"
        )
        XCTAssertEqual(queued.map { $0.payload }, parts)
        XCTAssertEqual(anchor, "next")
        try await reopened.suppressWorkoutRoutes(destination: destination, appVersion: "1")
        let paused = try await reopened.shouldSyncWorkoutRoutes(
            destination: destination, appVersion: "1"
        )
        XCTAssertFalse(paused)
        let retained = try await store.pendingWorkoutRouteBatches(destination: destination)
        XCTAssertEqual(retained, queued)
        let nextBuild = try await store.shouldSyncWorkoutRoutes(
            destination: destination, appVersion: "2"
        )
        XCTAssertTrue(nextBuild)
        try await store.saveHealthSelection(
            [.workouts], includeWorkoutRoutes: false, destination: destination, appVersion: "1"
        )
        let cleared = try await store.pendingWorkoutRouteBatches(destination: destination)
        XCTAssertTrue(cleared.isEmpty)
    }

    func testMissingOpenSyncPreferenceMigratesFromBackgroundFrequency() throws {
        XCTAssertFalse(AppSettings.default.syncOnOpenEnabled)

        for (frequency, expectedOpenSync) in [
            (SyncFrequency.hourlyBestEffort, true),
            (.dailyBestEffort, true),
            (.manualOnly, false)
        ] {
            var legacySettings = AppSettings.default
            legacySettings.syncFrequency = frequency
            let legacyObject = try JSONSerialization.jsonObject(
                with: JSONEncoder().encode(legacySettings)
            )
            var legacyJSON = try XCTUnwrap(legacyObject as? [String: Any])
            legacyJSON.removeValue(forKey: "syncOnOpenEnabled")
            let legacyData = try JSONSerialization.data(withJSONObject: legacyJSON)

            let migrated = try JSONDecoder().decode(AppSettings.self, from: legacyData)

            XCTAssertEqual(migrated.syncOnOpenEnabled, expectedOpenSync)
        }
    }

    func testExplicitOpenSyncOptOutSurvivesReloadWithBackgroundSyncEnabled() async throws {
        let url = temporaryDatabaseURL()
        let store = try SQLiteLocalStore(url: url)
        var settings = AppSettings.default
        settings.syncFrequency = .hourlyBestEffort
        settings.syncOnOpenEnabled = false
        try await store.saveSettings(settings)

        let reloaded = try await SQLiteLocalStore(url: url).loadSettings()

        XCTAssertEqual(reloaded.syncFrequency, .hourlyBestEffort)
        XCTAssertFalse(reloaded.syncOnOpenEnabled)
    }

    func testManualBackgroundFrequencyDisplaysOffWithoutChangingStoredValue() {
        XCTAssertEqual(SyncFrequency.manualOnly.label, "Off")
        XCTAssertEqual(SyncFrequency.manualOnly.rawValue, "manualOnly")
    }

    func testSavedAnchorPreventsRequiringAnotherInitialImportAfterRestart() async throws {
        let url = temporaryDatabaseURL()
        let store = try SQLiteLocalStore(url: url)
        let freshNeedsImport = try await store.requiresInitialImport()
        XCTAssertTrue(freshNeedsImport)

        try await store.saveAnchor("existing-anchor", for: .stepCount)
        let reopened = try SQLiteLocalStore(url: url)
        let reopenedNeedsImport = try await reopened.requiresInitialImport()
        XCTAssertFalse(reopenedNeedsImport)
    }

    func testInterruptedInitialImportStillRequiresConfirmationAfterSavingAnAnchor() async throws {
        let url = temporaryDatabaseURL()
        let store = try SQLiteLocalStore(url: url)
        try await store.setInitialImportCompleted(false)
        try await store.saveAnchor("saved-before-upload", for: .stepCount)

        let reopened = try SQLiteLocalStore(url: url)
        let interruptedNeedsImport = try await reopened.requiresInitialImport()
        XCTAssertTrue(interruptedNeedsImport)

        try await reopened.setInitialImportCompleted(true)
        let completedNeedsImport = try await reopened.requiresInitialImport()
        XCTAssertFalse(completedNeedsImport)
    }

    func testLegacyAnchorOwnershipIsAdoptedAndUpdatedWithDestination() async throws {
        let store = try SQLiteLocalStore(url: temporaryDatabaseURL())
        try await store.saveAnchor("legacy-anchor", for: .stepCount)

        try await store.associateUnownedAnchors(destination: "https://old.example.com")
        let adoptedDestination = try await store.loadAnchorDestination(for: .stepCount)
        XCTAssertEqual(adoptedDestination, "https://old.example.com")

        try await store.saveAnchor(
            "new-anchor", for: .stepCount, destination: "https://new.example.com"
        )
        let updatedDestination = try await store.loadAnchorDestination(for: .stepCount)
        XCTAssertEqual(updatedDestination, "https://new.example.com")
    }

    func testStagedHistoryPagesResumeFromCheckpointWithoutDuplicatingRecords(
    ) async throws {
        let url = temporaryDatabaseURL()
        let store = try SQLiteLocalStore(url: url)
        let destination = "https://example.com"
        let scope = "initial|\(destination)|heart_rate"
        let firstPage = legacyBatch().payload
        let firstBatches = try await store.stageHistoryImportPage(
            firstPage,
            destination: destination,
            scopeKey: scope,
            checkpoints: [HistoryImportCheckpoint(
                unit: HealthDataType.heartRate.rawValue, anchor: "page-1", isComplete: false
            )]
        )
        XCTAssertEqual(firstBatches.count, 3)

        let reopened = try SQLiteLocalStore(url: url)
        let reopenedCheckpoints = try await reopened.historyImportCheckpoints(scopeKey: scope)
        let checkpoint = try XCTUnwrap(reopenedCheckpoints[HealthDataType.heartRate.rawValue])
        XCTAssertEqual(checkpoint.anchor, "page-1")
        XCTAssertFalse(checkpoint.isComplete)

        let start = firstPage.generatedAt
        let nextPage = SyncPayload(
            deviceID: firstPage.deviceID,
            exportID: UUID(),
            generatedAt: start,
            timezone: firstPage.timezone,
            source: firstPage.source,
            schemaVersion: firstPage.schemaVersion,
            dateRange: firstPage.dateRange,
            metrics: [HealthMetric(
                id: "healthkit:resumed-page",
                type: HealthDataType.heartRate.rawValue,
                value: 72,
                unit: "count/min",
                startAt: start,
                endAt: start,
                sourceName: "Fixture",
                sourceBundleID: nil,
                metadata: [:]
            )],
            workouts: [],
            deletions: []
        )
        _ = try await reopened.stageHistoryImportPage(
            nextPage,
            destination: destination,
            scopeKey: scope,
            checkpoints: [HistoryImportCheckpoint(
                unit: HealthDataType.heartRate.rawValue, anchor: "page-2", isComplete: true
            )]
        )

        let finished = try SQLiteLocalStore(url: url)
        let finalCheckpoints = try await finished.historyImportCheckpoints(scopeKey: scope)
        let finalCheckpoint = try XCTUnwrap(finalCheckpoints[HealthDataType.heartRate.rawValue])
        let allPending = try await finished.pendingBatches()
        let pending = allPending.filter { $0.destination == destination }
        let ids = pending.flatMap { $0.payload.metrics.map(\.id) }
        XCTAssertEqual(finalCheckpoint.anchor, "page-2")
        XCTAssertTrue(finalCheckpoint.isComplete)
        XCTAssertEqual(ids.count, 206)
        XCTAssertEqual(Set(ids).count, 206)
        let unrelatedCheckpoints = try await finished.historyImportCheckpoints(
            scopeKey: "other-scope"
        )
        XCTAssertTrue(unrelatedCheckpoints.isEmpty)
    }

    func testResumableBackfillRequestRestoresRangeModeTypesAndScopeAfterRestart(
    ) async throws {
        let url = temporaryDatabaseURL()
        let store = try SQLiteLocalStore(url: url)
        let request = ResumableBackfillRequest(
            start: Date(timeIntervalSince1970: 1_700_000_000),
            end: Date(timeIntervalSince1970: 1_702_592_000),
            mode: .rawSamples,
            selectedTypes: [.heartRate, .workouts],
            destination: "https://example.com",
            includeWorkoutRoutes: false
        )
        try await store.saveResumableBackfillRequest(request)
        _ = try await store.stageHistoryImportPage(
            legacyBatch().payload,
            destination: request.destination,
            scopeKey: request.scopeKey,
            checkpoints: [HistoryImportCheckpoint(
                unit: "0:heart_rate", anchor: "page-1", isComplete: false
            )]
        )

        let reopened = try SQLiteLocalStore(url: url)
        let restoredRequest = try await reopened.resumableBackfillRequest()
        let restoredProgress = try await reopened.historyImportCheckpoints(
            scopeKey: request.scopeKey
        )

        XCTAssertEqual(restoredRequest, request)
        XCTAssertEqual(
            restoredProgress["0:heart_rate"],
            HistoryImportCheckpoint(unit: "0:heart_rate", anchor: "page-1", isComplete: false)
        )
        XCTAssertNotEqual(
            request.scopeKey,
            ResumableBackfillRequest(
                start: request.start,
                end: request.end,
                mode: request.mode,
                selectedTypes: request.selectedTypes,
                destination: "https://other.example.com",
                includeWorkoutRoutes: request.includeWorkoutRoutes
            ).scopeKey
        )
        XCTAssertNotEqual(
            request.scopeKey,
            ResumableBackfillRequest(
                start: request.start,
                end: request.end,
                mode: request.mode,
                selectedTypes: [.heartRate],
                destination: request.destination,
                includeWorkoutRoutes: request.includeWorkoutRoutes
            ).scopeKey
        )

        try await reopened.clearHistoryImportProgress(scopeKey: request.scopeKey)
        let clearedRequest = try await reopened.resumableBackfillRequest()
        XCTAssertNil(clearedRequest)
    }

    func testClearingPendingBackfillPagesKeepsTheSavedRequestButRewindsProgress(
    ) async throws {
        let url = temporaryDatabaseURL()
        let store = try SQLiteLocalStore(url: url)
        let request = ResumableBackfillRequest(
            start: Date(timeIntervalSince1970: 1_700_000_000),
            end: Date(timeIntervalSince1970: 1_702_592_000),
            mode: .rawSamples,
            selectedTypes: [.hrvSDNN],
            destination: "https://example.com",
            includeWorkoutRoutes: false
        )
        try await store.saveResumableBackfillRequest(request)
        _ = try await store.stageHistoryImportPage(
            legacyBatch().payload, destination: request.destination, scopeKey: request.scopeKey,
            checkpoints: [HistoryImportCheckpoint(
                unit: "0:hrv", anchor: "discarded-page", isComplete: true
            )]
        )
        let cleared = try await store.clearPendingBatches()
        XCTAssertGreaterThan(cleared.records, 0)
        let reopened = try SQLiteLocalStore(url: url)
        let restoredRequest = try await reopened.resumableBackfillRequest()
        let restoredProgress = try await reopened.historyImportCheckpoints(
            scopeKey: request.scopeKey
        )
        XCTAssertEqual(restoredRequest, request)
        XCTAssertTrue(restoredProgress.isEmpty)
    }

    func testFailedStagedHistoryPageRollsBackBatchesAndCheckpoint() async throws {
        let url = temporaryDatabaseURL()
        let store = try SQLiteLocalStore(url: url)
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(url.path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        XCTAssertEqual(sqlite3_exec(
            db,
            "CREATE TRIGGER reject_history_checkpoint BEFORE INSERT ON history_import_progress"
                + " BEGIN SELECT RAISE(ABORT, 'checkpoint rejected'); END",
            nil,
            nil,
            nil
        ), SQLITE_OK)

        do {
            _ = try await store.stageHistoryImportPage(
                legacyBatch().payload,
                destination: "https://example.com",
                scopeKey: "initial|example",
                checkpoints: [HistoryImportCheckpoint(
                    unit: "heart_rate", anchor: "page-1", isComplete: false
                )]
            )
            XCTFail("A failed checkpoint write must roll back staged batches")
        } catch {}

        let reopened = try SQLiteLocalStore(url: url)
        let pending = try await reopened.pendingBatches()
        let checkpoints = try await reopened.historyImportCheckpoints(scopeKey: "initial|example")
        XCTAssertTrue(pending.isEmpty)
        XCTAssertTrue(checkpoints.isEmpty)
    }

    func testLegacyHostedSettingsMoveToCloudflareAndPersistWithoutResettingLocalState(
    ) async throws {
        let url = temporaryDatabaseURL()
        let store = try SQLiteLocalStore(url: url)
        var original = AppSettings.default
        original.storageMode = .hostedHealthSync
        original.backendURL = "https://dtzydnjnqkruxaacgkio.supabase.co/functions/v1/healthsync"
        original.hostedAgentEndpoint = original.backendURL
            + "/api/agent/health-data?limit=50&tag=a%2Fb"
        original.hostedWorkspaceID = "wk_existing_migration_fixture"
        original.selectedTypes = [.stepCount, .heartRate]
        original.syncFrequency = .manualOnly
        original.hasRequestedHealthPermissions = true
        try await store.saveSettings(original)
        let deviceID = try await store.deviceID()
        try await store.saveAnchor("existing-anchor", for: .stepCount)
        let queued = legacyBatch()
        try await store.enqueueBatch(queued)

        var expected = original
        expected.backendURL = "https://api.healthysync.app"
        expected.hostedAgentEndpoint = "https://api.healthysync.app"
            + "/api/agent/health-data?limit=50&tag=a%2Fb"
        let migrated = try await store.loadSettings()
        XCTAssertEqual(migrated, expected)
        XCTAssertEqual(try persistedSettings(at: url), expected)

        let reopened = try SQLiteLocalStore(url: url)
        let afterRestart = try await reopened.loadSettings()
        let restoredDeviceID = try await reopened.deviceID()
        let restoredAnchor = try await reopened.loadAnchor(for: .stepCount)
        let restoredQueue = try await reopened.pendingBatches()
        XCTAssertEqual(afterRestart, expected)
        XCTAssertEqual(restoredDeviceID, deviceID)
        XCTAssertEqual(restoredAnchor, "existing-anchor")
        XCTAssertEqual(restoredQueue, [queued])
    }

    func testLegacyAgentPathsAndEncodedFiltersMigrateButUnrelatedEndpointsDoNot(
    ) async throws {
        let store = try SQLiteLocalStore(url: temporaryDatabaseURL())
        let old = "https://dtzydnjnqkruxaacgkio.supabase.co/functions/v1/healthsync"
        for path in ["health-data", "metrics", "workouts", "syncs"] {
            var settings = AppSettings.default
            settings.hostedAgentEndpoint = old
                + "/api/agent/\(path)?from=2026-10-01&tag=a%2Fb#details"
            try await store.saveSettings(settings)
            let migrated = try await store.loadSettings()
            XCTAssertEqual(
                migrated.hostedAgentEndpoint,
                "https://api.healthysync.app/api/agent/\(path)?from=2026-10-01&tag=a%2Fb#details"
            )
        }
        for endpoint in [
            "https://my-server.example/api/agent/health-data",
            "https://another-project.supabase.co/functions/v1/healthsync/api/agent/health-data",
            old + "/api/agent/health-data-other",
            old + "/api/hosted/agent-token",
            "https://user:password@dtzydnjnqkruxaacgkio.supabase.co/functions/v1/healthsync"
                + "/api/agent/health-data",
            "https://api.healthysync.app/api/agent/health-data"
        ] {
            var settings = AppSettings.default
            settings.hostedAgentEndpoint = endpoint
            try await store.saveSettings(settings)
            let unchanged = try await store.loadSettings()
            XCTAssertEqual(unchanged, settings)
        }
    }

    func testSettingsMigrationKeepsCredentialsUsableWhenPersistenceFailsAndRetriesOnReload(
    ) async throws {
        let url = temporaryDatabaseURL()
        let store = try SQLiteLocalStore(url: url)
        var original = AppSettings.default
        original.backendURL = "https://dtzydnjnqkruxaacgkio.supabase.co/functions/v1/healthsync"
        original.hostedAgentEndpoint = original.backendURL + "/api/agent/health-data"
        original.hostedWorkspaceID = "wk_existing_migration_fixture"
        try await store.saveSettings(original)
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(url.path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        let rejectMigration = "CREATE TRIGGER reject_migration BEFORE UPDATE ON settings"
            + " WHEN NEW.key='app_settings' BEGIN SELECT RAISE(ABORT, 'disk write failed'); END"
        XCTAssertEqual(sqlite3_exec(db, rejectMigration, nil, nil, nil), SQLITE_OK)

        let usable = try await store.loadSettings()
        XCTAssertEqual(usable.backendURL, "https://api.healthysync.app")
        XCTAssertEqual(
            usable.hostedAgentEndpoint, "https://api.healthysync.app/api/agent/health-data"
        )
        XCTAssertEqual(usable.hostedWorkspaceID, original.hostedWorkspaceID)
        XCTAssertEqual(try persistedSettings(at: url), original)
        XCTAssertEqual(sqlite3_exec(db, "DROP TRIGGER reject_migration", nil, nil, nil), SQLITE_OK)
        let retried = try await store.loadSettings()
        XCTAssertEqual(retried, usable)
        XCTAssertEqual(try persistedSettings(at: url), usable)
    }

    /// Reads the stored settings row directly, bypassing the store's migration on load.
    private func persistedSettings(at url: URL) throws -> AppSettings {
        var db: OpaquePointer?
        guard sqlite3_open(url.path, &db) == SQLITE_OK else {
            throw SQLiteStoreError.encodingFailed
        }
        defer { sqlite3_close(db) }
        var statement: OpaquePointer?
        let sql = "SELECT value FROM settings WHERE key='app_settings'"
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            throw SQLiteStoreError.encodingFailed
        }
        defer { sqlite3_finalize(statement) }
        guard sqlite3_step(statement) == SQLITE_ROW else {
            throw SQLiteStoreError.encodingFailed
        }
        guard let text = sqlite3_column_text(statement, 0) else {
            throw SQLiteStoreError.encodingFailed
        }
        let data = Data(String(cString: text).utf8)
        return try JSONDecoder().decode(AppSettings.self, from: data)
    }

    func testOversizedLegacyQueueIsReplacedAtomicallyAndChunksRemainStableAfterRestart(
    ) async throws {
        let url = temporaryDatabaseURL()
        let store = try SQLiteLocalStore(url: url)
        let original = legacyBatch()
        try await store.enqueueBatch(original)
        try await store.splitOversizedPendingBatches(maxRecords: 100)
        let chunks = try await store.pendingBatches()
        let reopened = try SQLiteLocalStore(url: url)
        try await reopened.splitOversizedPendingBatches(maxRecords: 100)
        let afterRestart = try await reopened.pendingBatches()

        XCTAssertEqual(chunks.count, 3)
        XCTAssertEqual(afterRestart, chunks)
        XCTAssertFalse(chunks.contains { $0.id == original.id })
        XCTAssertEqual(
            Set(chunks.flatMap { $0.payload.metrics.map(\.id) }),
            Set(original.payload.metrics.map(\.id))
        )
        XCTAssertTrue(chunks.allSatisfy {
            $0.payload.metrics.count <= 100 && $0.attemptCount == 0
        })
        XCTAssertTrue(chunks.allSatisfy {
            $0.payload.deviceID == original.payload.deviceID && $0.payload.schemaVersion == 1
        })
        XCTAssertTrue(chunks.flatMap { $0.payload.metrics }.allSatisfy {
            $0.sourceBundleID == "com.example.fitness"
        })
    }

    func testFailedLegacyQueueReplacementRollsBackEveryPartialChunk() async throws {
        let url = temporaryDatabaseURL()
        let store = try SQLiteLocalStore(url: url)
        let original = legacyBatch()
        try await store.enqueueBatch(original)
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(url.path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        let failChunk = "CREATE TRIGGER fail_chunk BEFORE INSERT ON batches"
            + " WHEN (SELECT count(*) FROM batches) >= 2"
            + " BEGIN SELECT RAISE(ABORT, 'disk write failed'); END"
        XCTAssertEqual(sqlite3_exec(db, failChunk, nil, nil, nil), SQLITE_OK)

        do {
            try await store.splitOversizedPendingBatches(maxRecords: 100)
            XCTFail("A failed chunk write must abort the replacement")
        } catch {}
        let reopened = try SQLiteLocalStore(url: url)
        let pending = try await reopened.pendingBatches()
        XCTAssertEqual(pending, [original])
    }

    func testExistingLegacyDeletionWinsBeforeAttemptCountReordering() async throws {
        let url = temporaryDatabaseURL()
        let store = try SQLiteLocalStore(url: url)
        let original = legacyBatch()
        try await store.enqueueBatch(original)
        let deletion = SyncPayload(
            deviceID: original.payload.deviceID, exportID: UUID(),
            generatedAt: original.createdAt, timezone: "UTC", source: "ios-healthkit",
            schemaVersion: 2, dateRange: original.payload.dateRange, metrics: [], workouts: [],
            deletions: [HealthRecordDeletion(id: original.payload.metrics[0].id, kind: .metric)]
        )
        let json = String(data: try PayloadJSON.encoder.encode(deletion), encoding: .utf8)!
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(url.path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        var statement: OpaquePointer?
        let insert = "INSERT INTO batches (id, payload_json, created_at, uploaded_at,"
            + " attempt_count, last_error, destination)"
            + " VALUES (?, ?, ?, NULL, 1, 'Timed out', '\(original.destination)')"
        XCTAssertEqual(sqlite3_prepare_v2(db, insert, -1, &statement, nil), SQLITE_OK)
        defer { sqlite3_finalize(statement) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        sqlite3_bind_text(statement, 1, UUID().uuidString, -1, transient)
        sqlite3_bind_text(statement, 2, json, -1, transient)
        sqlite3_bind_double(statement, 3, original.createdAt.timeIntervalSince1970)
        XCTAssertEqual(sqlite3_step(statement), SQLITE_DONE)

        try await store.splitOversizedPendingBatches(maxRecords: 100)
        let pending = try await store.pendingBatches()
        XCTAssertFalse(pending.flatMap { $0.payload.metrics }.contains {
            $0.id == original.payload.metrics[0].id
        })
        XCTAssertEqual(pending.flatMap { $0.payload.metrics }.count, 204)
        XCTAssertEqual(pending.flatMap { $0.payload.deletions }, deletion.deletions)
    }

    func testFailedSupersedingWriteRetainsOriginalPendingBatch() async throws {
        let url = temporaryDatabaseURL()
        let store = try SQLiteLocalStore(url: url)
        let original = legacyBatch()
        try await store.enqueueBatch(original)
        let metric = original.payload.metrics[0]
        let replacement = HealthMetric(
            id: metric.id, type: metric.type, value: 999, unit: metric.unit,
            startAt: metric.startAt, endAt: metric.endAt, sourceName: metric.sourceName,
            sourceBundleID: metric.sourceBundleID, metadata: ["test": "reject-new"]
        )
        let newPayload = SyncPayload(
            deviceID: original.payload.deviceID, exportID: UUID(), generatedAt: metric.endAt,
            timezone: "UTC", source: "ios-healthkit", schemaVersion: 1,
            dateRange: original.payload.dateRange, metrics: [replacement], workouts: []
        )
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(url.path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        let rejectNew = "CREATE TRIGGER reject_new BEFORE INSERT ON batches"
            + " WHEN NEW.payload_json LIKE '%reject-new%'"
            + " BEGIN SELECT RAISE(ABORT, 'disk write failed'); END"
        XCTAssertEqual(sqlite3_exec(db, rejectNew, nil, nil, nil), SQLITE_OK)
        do {
            try await store.enqueueBatch(
                SyncBatch(payload: newPayload, destination: "https://example.com")
            )
            XCTFail("A failed replacement must leave the older data durable")
        } catch {}
        let reopened = try SQLiteLocalStore(url: url)
        let pending = try await reopened.pendingBatches()
        XCTAssertEqual(pending, [original])
    }

    func testDailyMaintenanceUsesCalendarDaysAcrossDaylightSavingTime() async throws {
        let store = try SQLiteLocalStore(url: temporaryDatabaseURL())
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "America/Los_Angeles")!
        let first = calendar.date(
            from: DateComponents(year: 2026, month: 3, day: 8, hour: 0, minute: 30)
        )!
        let later = calendar.date(from: DateComponents(year: 2026, month: 3, day: 8, hour: 23))!
        let nextDay = calendar.date(
            from: DateComponents(year: 2026, month: 3, day: 9, hour: 0, minute: 30)
        )!
        let firstClaim = try await store.claimDailyMaintenance(
            "test", now: first, calendar: calendar
        )
        let sameDayClaim = try await store.claimDailyMaintenance(
            "test", now: later, calendar: calendar
        )
        let nextDayClaim = try await store.claimDailyMaintenance(
            "test", now: nextDay, calendar: calendar
        )
        XCTAssertTrue(firstClaim)
        XCTAssertFalse(sameDayClaim)
        XCTAssertTrue(nextDayClaim)
        XCTAssertEqual(nextDay.timeIntervalSince(first), 23 * 3600)
    }

    /// A failed batch of 205 step samples, more than one upload chunk of 100 holds.
    private func legacyBatch() -> SyncBatch {
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        let metrics = (0..<205).map { index in
            HealthMetric(
                id: "healthkit:\(index)", type: "step_count", value: Double(index), unit: "count",
                startAt: start, endAt: start, sourceName: "Mi Fitness",
                sourceBundleID: "com.example.fitness", metadata: [:]
            )
        }
        let payload = SyncPayload(
            deviceID: "existing-device", exportID: UUID(), generatedAt: start, timezone: "UTC",
            source: "ios-healthkit", schemaVersion: 1,
            dateRange: SyncDateRange(start: start, end: start), metrics: metrics, workouts: []
        )
        return SyncBatch(
            payload: payload, destination: "https://example.com", createdAt: start,
            attemptCount: 8, lastError: "Timed out"
        )
    }

    func testFreshBatchesPrecedeFailedBatchesAndSurviveReopening() async throws {
        let url = temporaryDatabaseURL()
        let store = try SQLiteLocalStore(url: url)
        let payload = SyncPayload.empty(
            deviceID: "existing-device",
            dateRange: SyncDateRange(start: .distantPast, end: .distantPast),
            timezone: "UTC"
        )
        let stale = SyncBatch(
            payload: payload, destination: "https://example.com",
            createdAt: Date(timeIntervalSince1970: 1), attemptCount: 2
        )
        let fresh = SyncBatch(
            payload: payload, destination: "https://example.com",
            createdAt: Date(timeIntervalSince1970: 2)
        )
        try await store.enqueueBatch(stale)
        try await store.enqueueBatch(fresh)
        try await store.saveAnchor("existing-anchor", for: .workouts)
        let deviceID = try await store.deviceID()

        let reopened = try SQLiteLocalStore(url: url)
        let pending = try await reopened.pendingBatches()
        let anchor = try await reopened.loadAnchor(for: .workouts)
        let reopenedDeviceID = try await reopened.deviceID()

        XCTAssertEqual(pending.map(\.id), [fresh.id, stale.id])
        XCTAssertEqual(pending.last?.attemptCount, 2)
        XCTAssertEqual(pending.last?.payload.exportID, stale.payload.exportID)
        XCTAssertEqual(anchor, "existing-anchor")
        XCTAssertEqual(reopenedDeviceID, deviceID)
    }

    func testSyncStatusDoesNotShowStaleErrorAfterLaterSuccess() async throws {
        let store = try SQLiteLocalStore(url: temporaryDatabaseURL())
        try await store.appendLog(
            SyncLogEntry(
                level: .error,
                message: "Network unavailable"
            )
        )
        try await store.appendLog(
            SyncLogEntry(
                level: .success,
                message: "Uploaded batch"
            )
        )

        let status = try await store.syncStatus()

        XCTAssertNil(status.lastError)
    }

    func testSyncDiagnosticsPersistOutcomesAndOnlyRetainRecentHistory() async throws {
        let boundedDetail = SyncDiagnosticEntry(
            source: .manual, appState: .foreground,
            detail: String(repeating: "x", count: 200)
        )
        XCTAssertEqual(boundedDetail.detail?.count, 160)

        let url = temporaryDatabaseURL()
        let store = try SQLiteLocalStore(url: url)
        let startedAt = Date(timeIntervalSince1970: 1_700_000_000)
        let started = SyncDiagnosticEntry(
            occurredAt: startedAt, kind: .sync, source: .bgAppRefresh,
            appState: .background, outcome: .started
        )
        try await store.saveSyncDiagnostic(started)

        var finished = started
        finished.finishedAt = startedAt.addingTimeInterval(30)
        finished.outcome = .noData
        finished.detail = "No new Apple Health samples were found."
        try await store.saveSyncDiagnostic(finished)

        let failedManual = SyncDiagnosticEntry(
            occurredAt: startedAt.addingTimeInterval(31), kind: .sync, source: .manual,
            appState: .foreground, outcome: .failed, failureCategory: .network
        )
        try await store.saveSyncDiagnostic(failedManual)
        let storedEntry = try await store.recentSyncDiagnostics().first
        XCTAssertEqual(storedEntry?.failureCategory, .network)
        try await store.setBackgroundRefreshSchedule(
            at: startedAt.addingTimeInterval(86_400), error: nil
        )

        for index in 1...22 {
            try await store.saveSyncDiagnostic(SyncDiagnosticEntry(
                occurredAt: startedAt.addingTimeInterval(Double(index + 40)), kind: .sync,
                source: .manual, appState: .foreground, outcome: .completed
            ))
        }

        let reopened = try SQLiteLocalStore(url: url)
        let entries = try await reopened.recentSyncDiagnostics()
        let latestWake = try await reopened.latestBackgroundWake()
        let schedule = try await reopened.backgroundRefreshSchedule()

        XCTAssertEqual(entries.count, 20)
        XCTAssertEqual(entries.first?.source, .manual)
        XCTAssertFalse(entries.contains(where: { $0.id == started.id }))
        XCTAssertEqual(latestWake?.id, started.id)
        XCTAssertEqual(latestWake?.outcome, .noData)
        XCTAssertEqual(latestWake?.detail, "No new Apple Health samples were found.")
        XCTAssertNil(latestWake?.failureCategory)
        XCTAssertEqual(schedule.requestedAt, startedAt.addingTimeInterval(86_400))
        XCTAssertNil(schedule.error)
    }

    func testOlderWakeFinishingInSameSecondDoesNotReplaceLatestWake() async throws {
        let store = try SQLiteLocalStore(url: temporaryDatabaseURL())
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        var older = SyncDiagnosticEntry(
            occurredAt: date.addingTimeInterval(0.25), source: .healthKitObserver,
            appState: .background
        )
        let newer = SyncDiagnosticEntry(
            occurredAt: date.addingTimeInterval(0.5), source: .bgAppRefresh, appState: .background
        )
        try await store.saveSyncDiagnostic(older)
        try await store.saveSyncDiagnostic(newer)
        older.outcome = .completed
        try await store.saveSyncDiagnostic(older)

        let latest = try await store.latestBackgroundWake()
        XCTAssertEqual(latest, newer)
    }

    func testUnfinishedSyncDiagnosticIsMarkedInterruptedAfterRestart() async throws {
        let url = temporaryDatabaseURL()
        let store = try SQLiteLocalStore(url: url)
        let started = SyncDiagnosticEntry(
            occurredAt: Date(timeIntervalSince1970: 1_700_000_000), kind: .sync,
            source: .healthKitObserver, appState: .background, outcome: .started
        )
        try await store.saveSyncDiagnostic(started)

        let reopened = try SQLiteLocalStore(url: url)
        try await reopened.markUnfinishedSyncDiagnosticsInterrupted(
            at: Date(timeIntervalSince1970: 1_700_000_030)
        )
        let entries = try await reopened.recentSyncDiagnostics()
        let latestWake = try await reopened.latestBackgroundWake()
        let recovered = try XCTUnwrap(entries.first)

        XCTAssertEqual(recovered.outcome, .interrupted)
        XCTAssertEqual(recovered.detail, "App stopped before this callback finished.")
        XCTAssertTrue(recovered.isBackgroundWake)
        XCTAssertEqual(latestWake?.outcome, .interrupted)
        XCTAssertEqual(latestWake?.finishedAt, Date(timeIntervalSince1970: 1_700_000_030))
    }

    func testForegroundObserverIsNotReportedAsBackgroundWake() {
        let entry = SyncDiagnosticEntry(
            occurredAt: Date(timeIntervalSince1970: 1_700_000_000), kind: .sync,
            source: .healthKitObserver, appState: .foreground, outcome: .noData
        )

        XCTAssertFalse(entry.isBackgroundWake)
    }

    func testLastFinishedSyncSurvivesDiagnosticPruningAndIgnoresSkips() async throws {
        let url = temporaryDatabaseURL()
        let store = try SQLiteLocalStore(url: url)
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        let finished = start.addingTimeInterval(30)
        let failure = SyncDiagnosticEntry(
            occurredAt: start, finishedAt: finished, source: .manual, appState: .foreground,
            outcome: .failed, detail: "https://private.example no details should be copied"
        )
        try await store.saveSyncDiagnostic(failure)
        let olderCompletion = SyncDiagnosticEntry(
            occurredAt: start.addingTimeInterval(1), finishedAt: start.addingTimeInterval(20),
            source: .shortcut, appState: .background, outcome: .completed
        )
        try await store.saveSyncDiagnostic(olderCompletion)
        for offset in 31...55 {
            let date = start.addingTimeInterval(Double(offset))
            try await store.saveSyncDiagnostic(SyncDiagnosticEntry(
                occurredAt: date, finishedAt: date, source: .periodicTimer,
                appState: .background, outcome: .skipped
            ))
        }

        let reopened = try SQLiteLocalStore(url: url)
        let statuses = try await reopened.recentSyncDiagnostics()
        let lastFinished = try await reopened.latestFinishedSync()
        XCTAssertFalse(statuses.contains { $0.id == failure.id })
        XCTAssertEqual(lastFinished, LastSyncStatus(entry: failure))
        XCTAssertFalse(
            LastSyncStatusIntent.statusMessage(for: lastFinished).contains("private.example")
        )
    }

    func testLastFinishedSyncRecordsInterruptedRunOnRecovery() async throws {
        let store = try SQLiteLocalStore(url: temporaryDatabaseURL())
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        try await store.saveSyncDiagnostic(SyncDiagnosticEntry(
            occurredAt: start, source: .shortcut, appState: .background
        ))
        let before = try await store.latestFinishedSync()
        XCTAssertNil(before)
        let recoveredAt = start.addingTimeInterval(15)
        try await store.markUnfinishedSyncDiagnosticsInterrupted(at: recoveredAt)
        let lastFinished = try await store.latestFinishedSync()
        XCTAssertEqual(lastFinished?.outcome, .interrupted)
        XCTAssertEqual(lastFinished?.finishedAt, recoveredAt)
    }

    func testOnlyBackgroundWakeSourcesCountAsBackgroundWake() {
        let occurredAt = Date(timeIntervalSince1970: 1_700_000_000)
        let backgroundRefresh = SyncDiagnosticEntry(
            occurredAt: occurredAt, kind: .sync, source: .bgAppRefresh,
            appState: .background, outcome: .started
        )
        XCTAssertTrue(backgroundRefresh.isBackgroundWake)

        for source in [SyncDiagnosticSource.appOpen, .manual, .shortcut, .periodicTimer] {
            let entry = SyncDiagnosticEntry(
                occurredAt: occurredAt, kind: .sync, source: source,
                appState: .background, outcome: .completed
            )
            XCTAssertFalse(entry.isBackgroundWake)
        }

        let setupFailure = SyncDiagnosticEntry(
            occurredAt: occurredAt, kind: .backgroundSchedule, source: .bgAppRefresh,
            appState: .background, outcome: .failed
        )
        XCTAssertFalse(setupFailure.isBackgroundWake)
    }

    func testSettingsPersistHostedStorageMode() async throws {
        let store = try SQLiteLocalStore(url: temporaryDatabaseURL())
        var settings = AppSettings.default
        settings.storageMode = .hostedHealthSync
        settings.hostedWorkspaceID = "wk_test"
        settings.hostedAgentEndpoint = "https://api.example.com/api/agent/health-data"

        try await store.saveSettings(settings)
        let loaded = try await store.loadSettings()

        XCTAssertEqual(loaded.storageMode, .hostedHealthSync)
        XCTAssertEqual(loaded.hostedWorkspaceID, "wk_test")
        XCTAssertEqual(loaded.hostedAgentEndpoint, "https://api.example.com/api/agent/health-data")
    }

    func testClearingPendingQueueRemovesOnlyUnsentBatchesAndCountsRecords() async throws {
        let url = temporaryDatabaseURL()
        let store = try SQLiteLocalStore(url: url)
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        func payload(metricIDs: [String], deletionIDs: [String] = []) -> SyncPayload {
            SyncPayload(
                deviceID: "existing-device", exportID: UUID(), generatedAt: start,
                timezone: "UTC", source: "ios-healthkit", schemaVersion: 1,
                dateRange: SyncDateRange(start: start, end: start),
                metrics: metricIDs.map {
                    HealthMetric(
                        id: $0, type: "step_count", value: 1, unit: "count", startAt: start,
                        endAt: start, sourceName: "iPhone", sourceBundleID: nil, metadata: [:]
                    )
                },
                workouts: [],
                deletions: deletionIDs.map { HealthRecordDeletion(id: $0, kind: .metric) }
            )
        }
        let uploaded = SyncBatch(
            payload: payload(metricIDs: ["uploaded:1", "uploaded:2", "uploaded:3"]),
            destination: AppSettings.hostedBackendURL
        )
        try await store.enqueueBatch(uploaded)
        try await store.markBatchUploaded(
            id: uploaded.id, result: UploadResult(ok: true, received: 3, duplicates: 0)
        )
        try await store.enqueueBatch(legacyBatch())
        try await store.enqueueBatch(SyncBatch(
            payload: payload(metricIDs: [], deletionIDs: ["gone:1", "gone:2"]),
            destination: AppSettings.hostedBackendURL
        ))
        try await store.saveAnchor("kept-anchor", for: .stepCount)

        let before = try await store.syncStatus()
        XCTAssertEqual(before.pendingUploadCount, 2)
        XCTAssertEqual(before.pendingRecordCount, 207)

        let cleared = try await store.clearPendingBatches()
        XCTAssertEqual(cleared.batches, 2)
        XCTAssertEqual(cleared.records, 207)

        let reopened = try SQLiteLocalStore(url: url)
        let pending = try await reopened.pendingBatches()
        let after = try await reopened.syncStatus()
        let anchor = try await reopened.loadAnchor(for: .stepCount)
        XCTAssertTrue(pending.isEmpty)
        XCTAssertEqual(after.pendingUploadCount, 0)
        XCTAssertEqual(after.pendingRecordCount, 0)
        XCTAssertEqual(anchor, "kept-anchor")
        XCTAssertEqual(try storedBatchIDs(at: url), [uploaded.id.uuidString])
    }

    /// Reads every batch ID directly, uploaded or not, in table order.
    private func storedBatchIDs(at url: URL) throws -> [String] {
        var db: OpaquePointer?
        guard sqlite3_open(url.path, &db) == SQLITE_OK else {
            throw SQLiteStoreError.encodingFailed
        }
        defer { sqlite3_close(db) }
        var statement: OpaquePointer?
        let sql = "SELECT id FROM batches"
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            throw SQLiteStoreError.encodingFailed
        }
        defer { sqlite3_finalize(statement) }
        var ids: [String] = []
        while sqlite3_step(statement) == SQLITE_ROW, let text = sqlite3_column_text(statement, 0) {
            ids.append(String(cString: text))
        }
        return ids
    }

    func testUpgradeDropsUnboundPendingBatchesWithoutTouchingUploadedHistory(
    ) async throws {
        let url = temporaryDatabaseURL()
        var settings = AppSettings.default
        settings.storageMode = .hostedHealthSync
        let settingsJSON = String(data: try JSONEncoder().encode(settings), encoding: .utf8)!
        let payload = SyncPayload.empty(
            deviceID: "existing-device",
            dateRange: SyncDateRange(start: .distantPast, end: .distantPast),
            timezone: "UTC"
        )
        let payloadJSON = String(data: try PayloadJSON.encoder.encode(payload), encoding: .utf8)!
        let uploadedID = UUID()
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(url.path, &db), SQLITE_OK)
        for sql in [
            "CREATE TABLE settings (key TEXT PRIMARY KEY, value TEXT NOT NULL)",
            "CREATE TABLE batches (id TEXT PRIMARY KEY, payload_json TEXT NOT NULL,"
                + " created_at REAL NOT NULL, uploaded_at REAL, attempt_count INTEGER NOT NULL,"
                + " last_error TEXT)",
            "INSERT INTO settings VALUES ('app_settings', '\(settingsJSON)')",
            "INSERT INTO batches VALUES ('\(UUID().uuidString)', '\(payloadJSON)',"
                + " 1, NULL, 0, NULL)",
            "INSERT INTO batches VALUES ('\(uploadedID.uuidString)', '\(payloadJSON)',"
                + " 2, 3, 0, NULL)"
        ] {
            XCTAssertEqual(sqlite3_exec(db, sql, nil, nil, nil), SQLITE_OK, sql)
        }
        sqlite3_close(db)

        let store = try SQLiteLocalStore(url: url)
        let migrated = try await store.pendingBatches()
        XCTAssertTrue(migrated.isEmpty)
        XCTAssertEqual(try storedBatchIDs(at: url), [uploadedID.uuidString])
        let restoredSettings = try await store.loadSettings()
        XCTAssertEqual(restoredSettings, settings)

        try await store.enqueueBatch(
            SyncBatch(payload: payload, destination: "https://mine.example")
        )
        let reopened = try SQLiteLocalStore(url: url)
        let remaining = try await reopened.pendingBatches()
        XCTAssertEqual(remaining.map(\.destination), ["https://mine.example"])
    }

    func testRetryMigrationPreservesPreviouslyBoundPendingUploads() async throws {
        let url = temporaryDatabaseURL()
        let batch = legacyBatch()
        let payload = String(decoding: try PayloadJSON.encoder.encode(batch.payload), as: UTF8.self)
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(url.path, &db), SQLITE_OK)
        for sql in [
            "CREATE TABLE batches (id TEXT PRIMARY KEY, payload_json TEXT NOT NULL,"
                + " created_at REAL NOT NULL, uploaded_at REAL, attempt_count INTEGER NOT NULL,"
                + " last_error TEXT, destination TEXT NOT NULL)",
            "INSERT INTO batches VALUES ('\(batch.id.uuidString)', '\(payload)',"
                + " 1, NULL, 1, 'Timed out', '\(batch.destination)')",
            "PRAGMA user_version = 1"
        ] {
            XCTAssertEqual(sqlite3_exec(db, sql, nil, nil, nil), SQLITE_OK, sql)
        }
        sqlite3_close(db)

        let store = try SQLiteLocalStore(url: url)
        let eligible = try await store.pendingRetries(
            destination: batch.destination, failed: true, now: Date(), createdBefore: nil,
            limit: 3
        )
        XCTAssertEqual(eligible.map(\.id), [batch.id])
        XCTAssertEqual(eligible.first?.payload, batch.payload)
        XCTAssertEqual(eligible.first?.attemptCount, 1)
    }

    func testSavingNarrowerSelectionPermanentlyFiltersPendingSamplesButKeepsDeletions(
    ) async throws {
        let url = temporaryDatabaseURL()
        let store = try SQLiteLocalStore(url: url)
        var settings = AppSettings.default
        settings.selectedTypes = [.stepCount, .heartRate, .workouts]
        try await store.saveSettings(settings)

        let date = Date(timeIntervalSince1970: 1_700_000_000)
        let deletion = HealthRecordDeletion(id: "old-workout", kind: .workout)
        let payload = SyncPayload(
            deviceID: "device", exportID: UUID(), generatedAt: date, timezone: "UTC",
            source: "ios-healthkit", schemaVersion: 1,
            dateRange: SyncDateRange(start: date, end: date),
            metrics: [HealthDataType.heartRate, .stepCount].map { type in
                HealthMetric(
                    id: type.rawValue, type: type.rawValue, value: 1, unit: "count",
                    startAt: date, endAt: date, sourceName: "Fixture", sourceBundleID: nil,
                    metadata: [:]
                )
            }, workouts: [], deletions: [deletion]
        )
        try await store.enqueueBatch(SyncBatch(
            payload: payload, destination: AppSettings.hostedBackendURL, attemptCount: 2
        ))

        try await store.saveHealthSelection([.stepCount])
        let reopened = try SQLiteLocalStore(url: url)
        let saved = try await reopened.loadSettings()
        XCTAssertEqual(saved.selectedTypes, [.stepCount])
        let pending = try await reopened.pendingBatches()
        let batch = try XCTUnwrap(pending.first)
        XCTAssertEqual(pending.count, 1)
        XCTAssertEqual(batch.payload.metrics.map(\.id), ["step_count"])
        XCTAssertEqual(batch.payload.deletions, [deletion])
        XCTAssertEqual(batch.attemptCount, 2)
        XCTAssertNotEqual(batch.payload.exportID, payload.exportID)
    }

    private func temporaryDatabaseURL() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("HealthSyncTests-\(UUID().uuidString).sqlite")
    }
}
