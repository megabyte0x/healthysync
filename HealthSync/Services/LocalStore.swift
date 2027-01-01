import Foundation
import SQLite3

// The local store is the durable queue between HealthKit reads and uploads. It keeps settings,
// HealthKit anchors, pending upload batches, history import checkpoints, logs and diagnostics in
// one SQLite database, written through the raw SQLite C API.
//
// Two kinds of checks live here. Assertions cover what our own code guarantees, such as a batch
// we built being within its record limit, or a write by primary key changing at most one row.
// Rows read back from the database are external data: they are validated and handled as
// operating errors, never asserted on.

enum SQLiteStoreError: LocalizedError {
    case openFailed(String)
    case statementFailed(String)
    case encodingFailed

    var errorDescription: String? {
        switch self {
        case let .openFailed(message):
            "Could not open local database: \(message)"
        case let .statementFailed(message):
            "Local database error: \(message)"
        case .encodingFailed:
            "Could not encode local data."
        }
    }
}

protocol WorkoutRouteBatchPersisting {
    func enqueueWorkoutRouteUploads(
        _ payloads: [WorkoutRouteUploadPayload], destination: String, appVersion: String
    ) async throws
    func pendingWorkoutRouteBatches(destination: String) async throws -> [WorkoutRouteBatch]
    func markWorkoutRouteBatchUploaded(id: UUID) async throws
    func markWorkoutRouteBatchFailed(id: UUID, errorMessage: String, deferRetry: Bool) async throws
    func clearWorkoutRouteBatches(destination: String?) async throws -> Int
    func shouldSyncWorkoutRoutes(destination: String, appVersion: String) async throws -> Bool
    func areWorkoutRoutesSuppressed(destination: String, appVersion: String) async throws -> Bool
    func suppressWorkoutRoutes(destination: String, appVersion: String) async throws
    func loadWorkoutRouteAnchor(destination: String, appVersion: String) async throws -> String?
    func saveWorkoutRouteAnchor(
        _ anchor: String, destination: String, appVersion: String
    ) async throws
    func clearWorkoutRouteAnchor(destination: String, appVersion: String) async throws
}

struct HistoryImportCheckpoint: Equatable {
    let unit: String
    let anchor: String?
    let isComplete: Bool
}

struct ResumableBackfillRequest: Equatable {
    let start: Date
    let end: Date
    let mode: BackfillDataMode
    let selectedTypes: Set<HealthDataType>
    let destination: String
    let includeWorkoutRoutes: Bool
    var calendar: Calendar = .current

    var scopeKey: String {
        // The mode key names the calendar, because day boundaries depend on it.
        let modeKey = "backfill:\(mode.rawValue):\(calendar.identifier)"
            + ":\(calendar.timeZone.identifier)"
        return HistoryImportScope.key(
            destination: destination,
            types: selectedTypes,
            start: start,
            end: end,
            mode: modeKey,
            includeWorkoutRoutes: includeWorkoutRoutes
        )
    }
}

actor SQLiteLocalStore: BatchPersisting, WorkoutRouteBatchPersisting {
    /// History import pages are split into upload batches of at most this many records.
    private static let historyImportBatchRecordsMax = 100
    /// A failed batch waits this long after its last attempt before it is retried.
    private static let failedBatchRetryDelaySeconds: TimeInterval = 15 * 60
    /// Diagnostics keep this many entries. The pruning SQL in `saveSyncDiagnostic` repeats the
    /// literal, because SQL text stays byte-identical.
    private static let syncDiagnosticsCountMax = 20
    /// A stored background refresh error is cut to this many characters.
    private static let backgroundRefreshErrorCharactersMax = 160
    /// Reads of the upload queues stop at these many rows. The bounds are far above any queue a
    /// phone can hold in memory, so reaching one means the database is not what we wrote.
    private static let pendingBatchesCountMax = 1_000_000
    private static let workoutRouteBatchesCountMax = 1_000_000
    /// A history import scope has one checkpoint per unit of work.
    private static let historyImportCheckpointsCountMax = 100_000
    /// SQLite allows at most 2,000 columns in a table unless it is compiled otherwise.
    private static let tableColumnsCountMax = 2_000
    /// The detail written when the app stopped before a sync callback finished.
    private static let interruptedDetail = "App stopped before this callback finished."

    private var db: OpaquePointer?

    init(url: URL? = nil) throws {
        let databaseURL = try url ?? Self.defaultDatabaseURL()
        assert(databaseURL.isFileURL, "The local database must be a file")
        // These flags are the ones `sqlite3_open` uses, spelled out so that they cannot change.
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE
        // Open into a local, so that the assertion below does not read the actor's state from a
        // nonisolated initializer. The store keeps the handle even when the open fails, because
        // SQLite returns one that deinit must still close.
        var connection: OpaquePointer?
        let openStatus = sqlite3_open_v2(databaseURL.path, &connection, flags, nil)
        db = connection
        if openStatus != SQLITE_OK {
            throw SQLiteStoreError.openFailed(Self.message(from: connection))
        }
        assert(connection != nil, "A successful open returns a connection")
        try Self.migrate(db: connection)
    }

    deinit {
        // Every statement is finalized where it is prepared, so the connection is never busy.
        let status = sqlite3_close(db)
        assert(status == SQLITE_OK, "Closing the local database must succeed")
    }

    // MARK: - Settings

    func loadSettings() throws -> AppSettings {
        guard let value = try selectSetting("app_settings") else {
            return .default
        }
        guard let data = value.data(using: .utf8) else {
            return .default
        }
        var settings = try Self.makeJSONDecoder().decode(AppSettings.self, from: data)
        if settings.migrateHostedEndpoints() {
            // Keep loaded credentials usable if the local write fails; the next load retries
            // persistence.
            try? saveSettings(settings)
        }
        return settings
    }

    func updateSettings(_ update: @Sendable (inout AppSettings) -> Void) throws {
        var settings = try loadSettings()
        update(&settings)
        try saveSettings(settings)
    }

    func saveSettings(_ settings: AppSettings) throws {
        let data = try Self.makeJSONEncoder().encode(settings)
        guard let value = String(data: data, encoding: .utf8) else {
            throw SQLiteStoreError.encodingFailed
        }
        assert(!value.isEmpty, "Encoded settings are never empty")
        try upsertSetting(key: "app_settings", value: value)
    }

    func saveDestinationWithDiscardCounts(
        _ settings: AppSettings,
        authorization: String,
        previousAuthorization: String?
    ) throws -> (batches: Int, workoutRouteParts: Int) {
        let previousDestination = try loadSettings().uploadDestination
        return try writeTransaction {
            if let previousDestination, let previousAuthorization {
                try saveDestinationKeepingAuthorization(
                    previousAuthorization, destination: previousDestination
                )
            }
            var discarded = (batches: 0, workoutRouteParts: 0)
            if let destination = settings.uploadDestination {
                discarded = try saveDestinationAuthorization(
                    authorization, destination: destination
                )
            }
            try saveSettings(settings)
            assert(discarded.batches >= 0, "Discarded batch counts are never negative")
            assert(discarded.workoutRouteParts >= 0, "Discarded route counts are never negative")
            return discarded
        }
    }

    /// Stores the credential approved for the previous destination, unless one is stored already,
    /// so that switching back does not discard its queue.
    private func saveDestinationKeepingAuthorization(
        _ authorization: String, destination: String
    ) throws {
        let key = "upload_authorization:\(destination)"
        if try selectSetting(key) == nil {
            try upsertSetting(key: key, value: authorization)
        }
    }

    /// Stores the credential for a destination. A queue built under another credential cannot be
    /// proven to be approved by this one, so it is discarded with its cursors.
    private func saveDestinationAuthorization(
        _ authorization: String, destination: String
    ) throws -> (batches: Int, workoutRouteParts: Int) {
        let key = "upload_authorization:\(destination)"
        var discarded = (batches: 0, workoutRouteParts: 0)
        if try selectSetting(key) != authorization {
            discarded.batches = try clearPendingBatches(destination: destination).batches
            discarded.workoutRouteParts = try clearWorkoutRouteBatchesSync(destination: destination)
            try deleteWorkoutRouteAnchors(destination: destination)
            try deleteHistoryImportState(destination: destination)
        }
        try upsertSetting(key: key, value: authorization)
        return discarded
    }

    func saveHealthSelection(
        _ types: Set<HealthDataType>,
        includeWorkoutRoutes: Bool? = nil,
        destination: String? = nil,
        appVersion: String? = nil
    ) throws {
        try writeTransaction {
            try saveHealthSelectionFilterPendingBatches(types)
            try updateSettings {
                $0.hasRequestedHealthPermissions = true
                $0.selectedTypes = types
                if let includeWorkoutRoutes {
                    $0.includeWorkoutRoutes = includeWorkoutRoutes
                }
            }
            if let destination, let appVersion {
                let routesStayEnabled = includeWorkoutRoutes == true && types.contains(.workouts)
                if !routesStayEnabled {
                    _ = try clearWorkoutRouteBatchesSync(destination: destination)
                    try deleteWorkoutRouteAnchor(destination: destination, appVersion: appVersion)
                }
            }
        }
    }

    /// Removes samples of types that are no longer selected from every pending batch. A batch
    /// keeps its identity and attempt count, and is deleted only when nothing is left in it.
    private func saveHealthSelectionFilterPendingBatches(_ types: Set<HealthDataType>) throws {
        for batch in try readPendingBatches() {
            let retained = batch.payload.retainingSelectedTypes(types)
            if retained == batch.payload {
                continue
            }
            assert(
                Self.recordCount(of: retained) < Self.recordCount(of: batch.payload),
                "Filtering by type only removes records"
            )
            if retained.isEmpty {
                try deleteBatch(id: batch.id)
            } else {
                try updateBatchPayload(retained, id: batch.id)
            }
        }
    }

    private func updateBatchPayload(_ payload: SyncPayload, id: UUID) throws {
        let statement = try prepare("UPDATE batches SET payload_json = ? WHERE id = ?")
        defer { Self.finalizeStatement(statement) }
        try bindText(try payloadJSON(payload), to: statement, at: 1)
        try bindText(id.uuidString, to: statement, at: 2)
        try stepDone(statement)
        assert(sqlite3_changes(db) <= 1, "A batch ID is a primary key")
    }

    /// Runs `change` inside one immediate write transaction, so that it is applied whole or not
    /// at all.
    private func writeTransaction<T>(_ change: () throws -> T) throws -> T {
        assert(db != nil, "A transaction needs an open connection")
        try Self.execute("BEGIN IMMEDIATE", db: db)
        do {
            let result = try change()
            try Self.execute("COMMIT", db: db)
            return result
        } catch {
            // The change's error is the one the caller must see. A failed rollback leaves the
            // transaction to SQLite, which rolls it back when the connection closes.
            try? Self.execute("ROLLBACK", db: db)
            throw error
        }
    }

    func deviceID() async throws -> String {
        if let existing = try selectSetting("device_id") {
            if !existing.isEmpty {
                return existing
            }
        }
        let id = UUID().uuidString
        try upsertSetting(key: "device_id", value: id)
        assert(!id.isEmpty, "A UUID string is never empty")
        return id
    }

    // MARK: - Anchors

    func loadAnchor(for type: HealthDataType) async throws -> String? {
        try selectAnchor(type.rawValue)
    }

    func loadAnchorDestination(for type: HealthDataType) async throws -> String? {
        try selectAnchorDestination(type.rawValue)
    }

    func associateUnownedAnchors(destination: String) async throws {
        guard !destination.isEmpty else { return }
        let statement = try prepare("""
        INSERT OR IGNORE INTO anchor_destinations (type, destination)
        SELECT type, ? FROM anchors
        """)
        defer { Self.finalizeStatement(statement) }
        try bindText(destination, to: statement, at: 1)
        try stepDone(statement)
    }

    func requiresInitialImport() throws -> Bool {
        if let completed = try selectSetting("initial_import_completed") {
            return completed != "1"
        }
        let statement = try prepare("SELECT EXISTS(SELECT 1 FROM anchors)")
        defer { Self.finalizeStatement(statement) }
        try stepExpectingRow(statement)
        return sqlite3_column_int(statement, 0) == 0
    }

    func setInitialImportCompleted(_ completed: Bool) throws {
        try upsertSetting(key: "initial_import_completed", value: completed ? "1" : "0")
    }

    func saveAnchor(_ anchor: String, for type: HealthDataType) async throws {
        try writeTransaction {
            try upsertAnchor(key: type.rawValue, value: anchor)
            let statement = try prepare("DELETE FROM anchor_destinations WHERE type = ?")
            defer { Self.finalizeStatement(statement) }
            try bindText(type.rawValue, to: statement, at: 1)
            try stepDone(statement)
            assert(sqlite3_changes(db) <= 1, "An anchor type is a primary key")
        }
    }

    func saveAnchor(
        _ anchor: String, for type: HealthDataType, destination: String
    ) async throws {
        try writeTransaction {
            try upsertAnchor(key: type.rawValue, value: anchor)
            let statement = try prepare("""
            INSERT INTO anchor_destinations (type, destination) VALUES (?, ?)
            ON CONFLICT(type) DO UPDATE SET destination = excluded.destination
            """)
            defer { Self.finalizeStatement(statement) }
            try bindText(type.rawValue, to: statement, at: 1)
            try bindText(destination, to: statement, at: 2)
            try stepDone(statement)
            assert(sqlite3_changes(db) == 1, "An upsert writes exactly one row")
        }
    }

    // MARK: - History import

    func historyImportCheckpoints(
        scopeKey: String
    ) async throws -> [String: HistoryImportCheckpoint] {
        let statement = try prepare(
            "SELECT unit_key, anchor, is_complete FROM history_import_progress"
                + " WHERE scope_key = ?"
        )
        defer { Self.finalizeStatement(statement) }
        try bindText(scopeKey, to: statement, at: 1)
        var checkpoints: [String: HistoryImportCheckpoint] = [:]
        var rowCount = 0
        while try stepRow(statement) {
            rowCount += 1
            guard rowCount <= Self.historyImportCheckpointsCountMax else {
                throw Self.rowLimitError(
                    "history_import_progress", rowCountMax: Self.historyImportCheckpointsCountMax
                )
            }
            let unit = columnText(statement, 0)
            checkpoints[unit] = HistoryImportCheckpoint(
                unit: unit,
                anchor: columnOptionalText(statement, 1),
                isComplete: sqlite3_column_int(statement, 2) != 0
            )
        }
        assert(checkpoints.count <= rowCount, "Each row adds at most one checkpoint")
        return checkpoints
    }

    func saveResumableBackfillRequest(_ request: ResumableBackfillRequest) async throws {
        assert(request.end > request.start, "A backfill request covers a non-empty range")
        let typeNames = request.selectedTypes.map(\.rawValue).sorted()
        let typeData = try Self.makeJSONEncoder().encode(typeNames)
        let calendarData = try Self.makeJSONEncoder().encode(request.calendar)
        guard let encodedTypes = String(data: typeData, encoding: .utf8) else {
            throw SQLiteStoreError.encodingFailed
        }
        guard let encodedCalendar = String(data: calendarData, encoding: .utf8) else {
            throw SQLiteStoreError.encodingFailed
        }
        try writeTransaction {
            // Only one backfill can be resumed, so requests for other scopes are replaced.
            let previous = try prepare("DELETE FROM history_import_requests WHERE scope_key != ?")
            defer { Self.finalizeStatement(previous) }
            try bindText(request.scopeKey, to: previous, at: 1)
            try stepDone(previous)

            try saveResumableBackfillRequestUpsert(
                request, encodedTypes: encodedTypes, encodedCalendar: encodedCalendar
            )
        }
    }

    private func saveResumableBackfillRequestUpsert(
        _ request: ResumableBackfillRequest, encodedTypes: String, encodedCalendar: String
    ) throws {
        let statement = try prepare("""
        INSERT INTO history_import_requests (scope_key, destination, start_date, end_date, \
        mode, selected_types, include_routes, calendar_json, updated_at)
        VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
        ON CONFLICT(scope_key) DO UPDATE SET
            destination = excluded.destination,
            start_date = excluded.start_date,
            end_date = excluded.end_date,
            mode = excluded.mode,
            selected_types = excluded.selected_types,
            include_routes = excluded.include_routes,
            calendar_json = excluded.calendar_json,
            updated_at = excluded.updated_at
        """)
        defer { Self.finalizeStatement(statement) }
        try bindText(request.scopeKey, to: statement, at: 1)
        try bindText(request.destination, to: statement, at: 2)
        try bindDouble(request.start.timeIntervalSince1970, to: statement, at: 3)
        try bindDouble(request.end.timeIntervalSince1970, to: statement, at: 4)
        try bindText(request.mode.rawValue, to: statement, at: 5)
        try bindText(encodedTypes, to: statement, at: 6)
        try bindInt(request.includeWorkoutRoutes ? 1 : 0, to: statement, at: 7)
        try bindText(encodedCalendar, to: statement, at: 8)
        try bindDouble(Date().timeIntervalSince1970, to: statement, at: 9)
        try stepDone(statement)
        assert(sqlite3_changes(db) == 1, "An upsert writes exactly one row")
    }

    func resumableBackfillRequest() async throws -> ResumableBackfillRequest? {
        let statement = try prepare("""
        SELECT scope_key, destination, start_date, end_date, mode, selected_types, \
        include_routes, calendar_json
        FROM history_import_requests ORDER BY updated_at DESC LIMIT 1
        """)
        defer { Self.finalizeStatement(statement) }
        guard try stepRow(statement) else { return nil }
        // The row is external data: every field is validated, and a mismatch is an error.
        let typeData = Data(columnText(statement, 5).utf8)
        let typeNames = try Self.makeJSONDecoder().decode([String].self, from: typeData)
        let types = Set(typeNames.compactMap(HealthDataType.init(rawValue:)))
        guard types.count == typeNames.count else {
            throw SQLiteStoreError.encodingFailed
        }
        guard let mode = BackfillDataMode(rawValue: columnText(statement, 4)) else {
            throw SQLiteStoreError.encodingFailed
        }
        let calendarData = Data(columnText(statement, 7).utf8)
        let request = ResumableBackfillRequest(
            start: columnDate(statement, 2),
            end: columnDate(statement, 3),
            mode: mode,
            selectedTypes: types,
            destination: columnText(statement, 1),
            includeWorkoutRoutes: sqlite3_column_int(statement, 6) != 0,
            calendar: try Self.makeJSONDecoder().decode(Calendar.self, from: calendarData)
        )
        guard request.end > request.start else {
            throw SQLiteStoreError.encodingFailed
        }
        guard request.scopeKey == columnText(statement, 0) else {
            throw SQLiteStoreError.encodingFailed
        }
        return request
    }

    func stageHistoryImportPage(
        _ payload: SyncPayload, destination: String, scopeKey: String,
        checkpoints: [HistoryImportCheckpoint],
        routePayloads: [WorkoutRouteUploadPayload] = [], routeAppVersion: String? = nil
    ) async throws -> [SyncBatch] {
        let batches = payload.isEmpty
            ? []
            : payload.chunked(maxRecords: Self.historyImportBatchRecordsMax).map {
                SyncBatch(payload: $0, destination: destination)
            }
        for batch in batches {
            assert(
                Self.recordCount(of: batch.payload) <= Self.historyImportBatchRecordsMax,
                "A staged batch is within its record limit"
            )
            assert(batch.destination == destination, "A staged batch keeps its destination")
        }
        try writeTransaction {
            try replaceSupersededRecordsInCurrentTransaction(
                with: payload, destination: destination, batches: batches
            )
            if let routeAppVersion {
                try enqueueWorkoutRouteUploadsInCurrentTransaction(
                    routePayloads, destination: destination, appVersion: routeAppVersion
                )
            }
            for checkpoint in checkpoints {
                try saveHistoryImportCheckpoint(
                    checkpoint, scopeKey: scopeKey, destination: destination
                )
            }
        }
        return batches
    }

    func clearHistoryImportProgress(scopeKey: String) async throws {
        try writeTransaction {
            let progress = try prepare("DELETE FROM history_import_progress WHERE scope_key = ?")
            defer { Self.finalizeStatement(progress) }
            try bindText(scopeKey, to: progress, at: 1)
            try stepDone(progress)

            let request = try prepare("DELETE FROM history_import_requests WHERE scope_key = ?")
            defer { Self.finalizeStatement(request) }
            try bindText(scopeKey, to: request, at: 1)
            try stepDone(request)
            assert(sqlite3_changes(db) <= 1, "A request scope key is a primary key")
        }
    }

    private func deleteHistoryImportState(destination: String) throws {
        for table in ["history_import_requests", "history_import_progress"] {
            let statement = try prepare("DELETE FROM \(table) WHERE destination = ?")
            defer { Self.finalizeStatement(statement) }
            try bindText(destination, to: statement, at: 1)
            try stepDone(statement)
        }
    }

    private func saveHistoryImportCheckpoint(
        _ checkpoint: HistoryImportCheckpoint, scopeKey: String, destination: String
    ) throws {
        let statement = try prepare("""
        INSERT INTO history_import_progress (scope_key, unit_key, anchor, is_complete, \
        updated_at, destination)
        VALUES (?, ?, ?, ?, ?, ?)
        ON CONFLICT(scope_key, unit_key) DO UPDATE SET
            anchor = excluded.anchor,
            is_complete = excluded.is_complete,
            updated_at = excluded.updated_at
        """)
        defer { Self.finalizeStatement(statement) }
        try bindText(scopeKey, to: statement, at: 1)
        try bindText(checkpoint.unit, to: statement, at: 2)
        try bindOptionalText(checkpoint.anchor, to: statement, at: 3)
        try bindInt(checkpoint.isComplete ? 1 : 0, to: statement, at: 4)
        try bindDouble(Date().timeIntervalSince1970, to: statement, at: 5)
        try bindText(destination, to: statement, at: 6)
        try stepDone(statement)
        assert(sqlite3_changes(db) == 1, "An upsert writes exactly one row")
    }

    // MARK: - Workout route queue

    func stageRouteDelta(
        _ payloads: [WorkoutRouteUploadPayload], anchor: String,
        destination: String, appVersion: String
    ) async throws {
        try writeTransaction {
            guard !destination.isEmpty, try loadSettings().shouldSyncWorkoutRoutes(
                destination: destination, appVersion: appVersion
            ) else { throw CancellationError() }
            // Retire queued points only for explicit deletions from the same sender.
            let deleted = Dictionary(
                grouping: payloads.filter { !$0.deletedRouteIDs.isEmpty }, by: { $0.deviceID }
            ).mapValues { Set($0.flatMap { $0.deletedRouteIDs }) }
            if !deleted.isEmpty {
                for batch in try readRouteQueue(destination: destination) {
                    if let route = batch.payload.routeID,
                       batch.payload.deletedRouteIDs.isEmpty,
                       deleted[batch.payload.deviceID]?.contains(route) == true {
                        try deleteRouteBatch(id: batch.id)
                    }
                }
            }
            for payload in payloads {
                if let route = payload.routeID, deleted[payload.deviceID]?.contains(route) == true {
                    throw SQLiteStoreError.encodingFailed
                }
                let batch = WorkoutRouteBatch(payload: payload, destination: destination)
                try insertWorkoutRouteBatch(batch)
                guard sqlite3_changes(db) == 1 else { throw SQLiteStoreError.encodingFailed }
            }
            try Task.checkCancellation()
            try writeRouteAnchor(anchor, destination: destination, appVersion: appVersion)
        }
    }

    func enqueueWorkoutRouteUploads(
        _ payloads: [WorkoutRouteUploadPayload], destination: String, appVersion: String
    ) async throws {
        try writeTransaction {
            try enqueueWorkoutRouteUploadsInCurrentTransaction(
                payloads, destination: destination, appVersion: appVersion
            )
        }
    }

    private func enqueueWorkoutRouteUploadsInCurrentTransaction(
        _ payloads: [WorkoutRouteUploadPayload], destination: String, appVersion: String
    ) throws {
        guard !destination.isEmpty else { return }
        let settings = try loadSettings()
        guard settings.shouldSyncWorkoutRoutes(
            destination: destination, appVersion: appVersion
        ) else { return }
        for payload in payloads {
            let batch = WorkoutRouteBatch(payload: payload, destination: destination)
            assert(batch.attemptCount == 0, "A new route batch has no attempts")
            assert(batch.lastError == nil, "A new route batch has no error")
            try insertWorkoutRouteBatch(batch)
            guard sqlite3_changes(db) == 1 else { throw SQLiteStoreError.encodingFailed }
        }
        // A complete historical export also satisfies a deferred incremental read.
        // Hand off to the queue without advancing the HealthKit discovery position.
        guard !payloads.isEmpty,
              let stored = try readRouteAnchor(destination: destination, appVersion: appVersion)
        else { return }
        let cursor = try RouteDiscoveryCursor.load(stored)
        if let updated = try cursor.afterBackfill(payloads) {
            try writeRouteAnchor(updated, destination: destination, appVersion: appVersion)
        }
    }

    private func insertWorkoutRouteBatch(_ batch: WorkoutRouteBatch) throws {
        let statement = try prepare(
            "INSERT OR IGNORE INTO workout_route_batches (id, batch_json, destination, "
                + "created_at, attempt_count, last_error) VALUES (?, ?, ?, ?, ?, ?)"
        )
        defer { Self.finalizeStatement(statement) }
        try bindText(batch.id.uuidString, to: statement, at: 1)
        try bindText(try routeBatchJSON(batch), to: statement, at: 2)
        try bindText(batch.destination, to: statement, at: 3)
        try bindDouble(batch.createdAt.timeIntervalSince1970, to: statement, at: 4)
        try bindInt(Int32(batch.attemptCount), to: statement, at: 5)
        try bindNull(to: statement, at: 6)
        try stepDone(statement)
        assert(sqlite3_changes(db) <= 1, "An ignored insert writes at most one row")
    }

    func pendingWorkoutRouteBatches(destination: String) async throws -> [WorkoutRouteBatch] {
        try readRouteQueue(destination: destination)
    }

    private func readRouteQueue(destination: String) throws -> [WorkoutRouteBatch] {
        let statement = try prepare(
            "SELECT batch_json FROM workout_route_batches WHERE destination = ?"
                + " ORDER BY created_at, id"
        )
        defer { Self.finalizeStatement(statement) }
        try bindText(destination, to: statement, at: 1)
        var batches: [WorkoutRouteBatch] = []
        // A step error throws rather than ending the read early.
        while try stepRow(statement) {
            guard batches.count < Self.workoutRouteBatchesCountMax else {
                throw Self.rowLimitError(
                    "workout_route_batches", rowCountMax: Self.workoutRouteBatchesCountMax
                )
            }
            guard let data = columnText(statement, 0).data(using: .utf8) else {
                throw SQLiteStoreError.encodingFailed
            }
            batches.append(try PayloadJSON.decoder.decode(WorkoutRouteBatch.self, from: data))
        }
        assert(batches.count <= Self.workoutRouteBatchesCountMax, "The read stays bounded")
        return batches
    }

    func markWorkoutRouteBatchUploaded(id: UUID) async throws {
        try deleteRouteBatch(id: id)
    }

    private func deleteRouteBatch(id: UUID) throws {
        let statement = try prepare("DELETE FROM workout_route_batches WHERE id = ?")
        defer { Self.finalizeStatement(statement) }
        try bindText(id.uuidString, to: statement, at: 1)
        try stepDone(statement)
        assert(sqlite3_changes(db) <= 1, "A route batch ID is a primary key")
    }

    func markWorkoutRouteBatchFailed(
        id: UUID, errorMessage: String, deferRetry: Bool
    ) async throws {
        guard var batch = try readWorkoutRouteBatch(id: id) else { return }
        batch.attemptCount += 1
        batch.retryAfter = deferRetry
            ? Date().addingTimeInterval(RouteDiscoveryCursor.delay(batch.attemptCount)) : nil
        batch.lastError = errorMessage
        let statement = try prepare(
            "UPDATE workout_route_batches SET batch_json = ?, attempt_count = ?, last_error = ?"
                + " WHERE id = ?"
        )
        defer { Self.finalizeStatement(statement) }
        try bindText(try routeBatchJSON(batch), to: statement, at: 1)
        try bindInt(Int32(batch.attemptCount), to: statement, at: 2)
        try bindText(errorMessage, to: statement, at: 3)
        try bindText(id.uuidString, to: statement, at: 4)
        try stepDone(statement)
        assert(sqlite3_changes(db) <= 1, "A route batch ID is a primary key")
    }

    func clearWorkoutRouteBatches(destination: String?) async throws -> Int {
        try clearWorkoutRouteBatchesSync(destination: destination)
    }

    private func clearWorkoutRouteBatchesSync(destination: String?) throws -> Int {
        let statement = try prepare(destination == nil
            ? "DELETE FROM workout_route_batches"
            : "DELETE FROM workout_route_batches WHERE destination = ?")
        defer { Self.finalizeStatement(statement) }
        if let destination {
            try bindText(destination, to: statement, at: 1)
        }
        try stepDone(statement)
        let cleared = Int(sqlite3_changes(db))
        assert(cleared >= 0, "A change count is never negative")
        return cleared
    }

    func areWorkoutRoutesSuppressed(destination: String, appVersion: String) async throws -> Bool {
        try loadSettings().workoutRouteUnsupportedDestinations[destination] == appVersion
    }

    func shouldSyncWorkoutRoutes(destination: String, appVersion: String) async throws -> Bool {
        try loadSettings().shouldSyncWorkoutRoutes(destination: destination, appVersion: appVersion)
    }

    func suppressWorkoutRoutes(destination: String, appVersion: String) async throws {
        try writeTransaction {
            try updateSettings {
                $0.markWorkoutRoutesUnsupported(destination: destination, appVersion: appVersion)
            }
            // Unsupported is a capability of this build, not a withdrawal of consent.
            // Preserve the outbox for the next supported build. Selection and credential
            // changes still remove it independently.
        }
    }

    func loadWorkoutRouteAnchor(destination: String, appVersion: String) async throws -> String? {
        try readRouteAnchor(destination: destination, appVersion: appVersion)
    }

    private func readRouteAnchor(destination: String, appVersion: String) throws -> String? {
        let statement = try prepare(
            "SELECT value FROM workout_route_anchors WHERE destination = ? AND app_version = ?"
        )
        defer { Self.finalizeStatement(statement) }
        try bindText(destination, to: statement, at: 1)
        try bindText(appVersion, to: statement, at: 2)
        guard try stepRow(statement) else { return nil }
        return columnText(statement, 0)
    }

    func saveWorkoutRouteAnchor(
        _ anchor: String, destination: String, appVersion: String
    ) async throws {
        guard try loadSettings().shouldSyncWorkoutRoutes(
            destination: destination,
            appVersion: appVersion
        ) else { return }
        try writeRouteAnchor(anchor, destination: destination, appVersion: appVersion)
    }

    private func writeRouteAnchor(
        _ anchor: String, destination: String, appVersion: String
    ) throws {
        let statement = try prepare(
            "INSERT INTO workout_route_anchors (destination, app_version, value) VALUES (?, ?, ?)"
                + " ON CONFLICT(destination, app_version) DO UPDATE SET value = excluded.value"
        )
        defer { Self.finalizeStatement(statement) }
        try bindText(destination, to: statement, at: 1)
        try bindText(appVersion, to: statement, at: 2)
        try bindText(anchor, to: statement, at: 3)
        try stepDone(statement)
        assert(sqlite3_changes(db) == 1, "An upsert writes exactly one row")
    }

    func clearWorkoutRouteAnchor(destination: String, appVersion: String) async throws {
        try deleteWorkoutRouteAnchor(destination: destination, appVersion: appVersion)
    }

    // MARK: - Upload queue

    func enqueueBatch(_ batch: SyncBatch) async throws {
        try replaceSupersededRecords(
            with: batch.payload, destination: batch.destination, batches: [batch]
        )
    }

    func enqueuePayloadChunks(
        _ payload: SyncPayload, destination: String, maxRecords: Int
    ) throws -> [SyncBatch] {
        assert(maxRecords > 0, "A chunk holds at least one record")
        let batches = payload.chunked(maxRecords: maxRecords).map {
            SyncBatch(payload: $0, destination: destination)
        }
        for batch in batches {
            assert(
                Self.recordCount(of: batch.payload) <= max(1, maxRecords),
                "A chunk is within its record limit"
            )
        }
        try replaceSupersededRecords(with: payload, destination: destination, batches: batches)
        return batches
    }

    private func replaceSupersededRecords(
        with payload: SyncPayload, destination: String, batches: [SyncBatch]
    ) throws {
        try writeTransaction {
            try replaceSupersededRecordsInCurrentTransaction(
                with: payload, destination: destination, batches: batches
            )
        }
    }

    /// Removes records that `payload` supersedes from older pending batches bound for the same
    /// device and destination, then queues `batches`.
    private func replaceSupersededRecordsInCurrentTransaction(
        with payload: SyncPayload, destination: String, batches: [SyncBatch]
    ) throws {
        var superseded = SupersededRecordIDs()
        superseded.insert(payload)
        for pending in try readPendingBatches() {
            guard pending.payload.deviceID == payload.deviceID else { continue }
            guard pending.destination == destination else { continue }
            let remaining = pending.payload.excludingRecords(
                metricIDs: superseded.metricIDs, workoutIDs: superseded.workoutIDs
            )
            if remaining == pending.payload {
                continue
            }
            try replacePendingBatch(pending, remaining: remaining)
        }
        for batch in batches {
            try insertBatch(batch)
        }
    }

    /// Replaces a pending batch with what is left of it after newer records superseded the
    /// rest. Nothing is queued when nothing is left.
    private func replacePendingBatch(_ pending: SyncBatch, remaining: SyncPayload) throws {
        assert(remaining != pending.payload, "Only a changed batch is replaced")
        assert(
            Self.recordCount(of: remaining) < Self.recordCount(of: pending.payload),
            "Superseding only removes records"
        )
        try deleteBatch(id: pending.id)
        if !remaining.isEmpty {
            try insertBatch(SyncBatch(
                payload: remaining, destination: pending.destination, createdAt: pending.createdAt
            ))
        }
    }

    /// The record IDs that newer data already carries, so older copies of them are dropped.
    private struct SupersededRecordIDs {
        var metricIDs: Set<String> = []
        var workoutIDs: Set<String> = []

        mutating func insert(_ payload: SyncPayload) {
            metricIDs.formUnion(payload.metrics.map(\.id))
            workoutIDs.formUnion(payload.workouts.map(\.id))
            for deletion in payload.deletions {
                switch deletion.kind {
                case .metric:
                    metricIDs.insert(deletion.id)
                case .workout:
                    workoutIDs.insert(deletion.id)
                }
            }
        }
    }

    private func payloadJSON(_ payload: SyncPayload) throws -> String {
        String(decoding: try PayloadJSON.encoder.encode(payload), as: UTF8.self)
    }

    private func insertBatch(_ batch: SyncBatch) throws {
        let sql = """
        INSERT INTO batches (id, payload_json, created_at, uploaded_at, attempt_count, \
        last_error, destination)
        VALUES (?, ?, ?, ?, ?, ?, ?)
        """
        let statement = try prepare(sql)
        defer { Self.finalizeStatement(statement) }
        try bindText(batch.id.uuidString, to: statement, at: 1)
        try bindText(try payloadJSON(batch.payload), to: statement, at: 2)
        try bindDouble(batch.createdAt.timeIntervalSince1970, to: statement, at: 3)
        try bindOptionalDouble(batch.uploadedAt?.timeIntervalSince1970, to: statement, at: 4)
        try bindInt(Int32(batch.attemptCount), to: statement, at: 5)
        try bindOptionalText(batch.lastError, to: statement, at: 6)
        try bindText(batch.destination, to: statement, at: 7)
        try stepDone(statement)
        // A plain insert that succeeded wrote exactly the one row we bound.
        assert(sqlite3_changes(db) == 1, "Inserting a batch writes exactly one row")
    }

    func pendingBatches() async throws -> [SyncBatch] {
        try readPendingBatches()
    }

    func pendingRetries(
        destination: String, failed: Bool, now: Date, createdBefore: Date?, limit: Int
    ) throws -> [SyncBatch] {
        assert(limit >= 0, "A retry page size is never negative")
        assert(limit <= Int(Int32.max), "A retry page size fits a SQLite integer")
        let eligibility = failed
            ? "attempt_count > 0 AND (last_attempt_at IS NULL OR last_attempt_at <= ?)"
            : "attempt_count = 0"
        let statement = try prepare("""
        SELECT id, payload_json, created_at, uploaded_at, attempt_count, last_error, destination
        FROM batches WHERE uploaded_at IS NULL AND destination = ? AND created_at < ? \
        AND \(eligibility)
        ORDER BY attempt_count ASC, created_at ASC, rowid ASC LIMIT ?
        """)
        defer { Self.finalizeStatement(statement) }
        try bindText(destination, to: statement, at: 1)
        let createdBeforeSeconds = createdBefore?.timeIntervalSince1970 ?? .infinity
        try bindDouble(createdBeforeSeconds, to: statement, at: 2)
        if failed {
            let retryCutoff = now.addingTimeInterval(-Self.failedBatchRetryDelaySeconds)
            try bindDouble(retryCutoff.timeIntervalSince1970, to: statement, at: 3)
        }
        try bindInt(Int32(limit), to: statement, at: failed ? 4 : 3)
        let batches = try readBatches(from: statement)
        assert(batches.count <= limit, "SQLite returns at most LIMIT rows")
        return batches
    }

    private func readPendingBatches(oldestFirst: Bool = false) throws -> [SyncBatch] {
        let order = oldestFirst
            ? "created_at ASC, rowid ASC"
            : "attempt_count ASC, created_at ASC, rowid ASC"
        let sql = """
        SELECT id, payload_json, created_at, uploaded_at, attempt_count, last_error, destination
        FROM batches
        WHERE uploaded_at IS NULL
        ORDER BY \(order)
        """
        let statement = try prepare(sql)
        defer { Self.finalizeStatement(statement) }
        return try readBatches(from: statement)
    }

    private func readBatches(from statement: OpaquePointer?) throws -> [SyncBatch] {
        assert(statement != nil, "Batches are read from a prepared statement")
        var batches: [SyncBatch] = []
        while try stepRow(statement) {
            guard batches.count < Self.pendingBatchesCountMax else {
                throw Self.rowLimitError("batches", rowCountMax: Self.pendingBatchesCountMax)
            }
            batches.append(try readBatch(from: statement))
        }
        assert(batches.count <= Self.pendingBatchesCountMax, "The read stays bounded")
        return batches
    }

    func splitOversizedPendingBatches(maxRecords: Int) throws {
        precondition(maxRecords > 0, "A chunk holds at least one record")
        try normalizePendingRecords()
        for batch in try readPendingBatches() {
            let chunks = batch.payload.chunked(maxRecords: maxRecords)
            if chunks.count <= 1 {
                continue
            }
            // The chunks replace the batch in one transaction, so a failure keeps the original.
            try writeTransaction {
                for payload in chunks {
                    assert(
                        Self.recordCount(of: payload) <= maxRecords,
                        "A chunk is within its record limit"
                    )
                    try insertBatch(SyncBatch(
                        payload: payload, destination: batch.destination,
                        createdAt: batch.createdAt
                    ))
                }
                try deleteBatch(id: batch.id)
            }
        }
    }

    /// Drops records from older pending batches when a newer batch for the same device and
    /// destination carries the same record or deletes it.
    private func normalizePendingRecords() throws {
        try writeTransaction {
            var superseded: [String: SupersededRecordIDs] = [:]
            for batch in try readPendingBatches(oldestFirst: true).reversed() {
                // Newer records only supersede older ones bound for the same destination.
                let key = batch.payload.deviceID + "\n" + batch.destination
                let newer = superseded[key, default: SupersededRecordIDs()]
                let remaining = batch.payload.excludingRecords(
                    metricIDs: newer.metricIDs, workoutIDs: newer.workoutIDs
                )
                superseded[key, default: SupersededRecordIDs()].insert(batch.payload)
                if remaining == batch.payload {
                    continue
                }
                try replacePendingBatch(batch, remaining: remaining)
            }
        }
    }

    func claimDailyMaintenance(_ key: String, now: Date, calendar: Calendar) throws -> Bool {
        assert(!key.isEmpty, "A maintenance task has a name")
        let settingKey = "maintenance_\(key)_attempted_at"
        if let previous = try dateSetting(settingKey) {
            if previous >= calendar.startOfDay(for: now) {
                return false
            }
        }
        try upsertSetting(key: settingKey, value: String(now.timeIntervalSince1970))
        return true
    }

    private func deleteBatch(id: UUID) throws {
        let statement = try prepare("DELETE FROM batches WHERE id = ?")
        defer { Self.finalizeStatement(statement) }
        try bindText(id.uuidString, to: statement, at: 1)
        try stepDone(statement)
        assert(sqlite3_changes(db) <= 1, "A batch ID is a primary key")
    }

    private func readWorkoutRouteBatch(id: UUID) throws -> WorkoutRouteBatch? {
        let statement = try prepare("SELECT batch_json FROM workout_route_batches WHERE id = ?")
        defer { Self.finalizeStatement(statement) }
        try bindText(id.uuidString, to: statement, at: 1)
        guard try stepRow(statement) else { return nil }
        guard let data = columnText(statement, 0).data(using: .utf8) else { return nil }
        return try PayloadJSON.decoder.decode(WorkoutRouteBatch.self, from: data)
    }

    private func routeBatchJSON(_ batch: WorkoutRouteBatch) throws -> String {
        let data = try PayloadJSON.encoder.encode(batch)
        guard let value = String(data: data, encoding: .utf8) else {
            throw SQLiteStoreError.encodingFailed
        }
        return value
    }

    private func deleteWorkoutRouteAnchor(destination: String, appVersion: String) throws {
        let statement = try prepare(
            "DELETE FROM workout_route_anchors WHERE destination = ? AND app_version = ?"
        )
        defer { Self.finalizeStatement(statement) }
        try bindText(destination, to: statement, at: 1)
        try bindText(appVersion, to: statement, at: 2)
        try stepDone(statement)
        assert(sqlite3_changes(db) <= 1, "Destination and version form the primary key")
    }

    private func deleteWorkoutRouteAnchors(destination: String) throws {
        let statement = try prepare("DELETE FROM workout_route_anchors WHERE destination = ?")
        defer { Self.finalizeStatement(statement) }
        try bindText(destination, to: statement, at: 1)
        try stepDone(statement)
    }

    func markBatchUploaded(id: UUID, result: UploadResult) async throws {
        let sql = "UPDATE batches SET uploaded_at = ?, last_error = NULL WHERE id = ?"
        let statement = try prepare(sql)
        defer { Self.finalizeStatement(statement) }
        try bindDouble(Date().timeIntervalSince1970, to: statement, at: 1)
        try bindText(id.uuidString, to: statement, at: 2)
        try stepDone(statement)
        assert(sqlite3_changes(db) <= 1, "A batch ID is a primary key")
    }

    func markBatchFailed(id: UUID, errorMessage: String, attemptedAt: Date) async throws {
        let sql = "UPDATE batches SET attempt_count = attempt_count + 1, last_error = ?,"
            + " last_attempt_at = ? WHERE id = ?"
        let statement = try prepare(sql)
        defer { Self.finalizeStatement(statement) }
        try bindText(errorMessage, to: statement, at: 1)
        try bindDouble(attemptedAt.timeIntervalSince1970, to: statement, at: 2)
        try bindText(id.uuidString, to: statement, at: 3)
        try stepDone(statement)
        assert(sqlite3_changes(db) <= 1, "A batch ID is a primary key")
    }

    // MARK: - Logs and diagnostics

    func appendLog(_ log: SyncLogEntry) async throws {
        let sql = "INSERT INTO logs (id, created_at, level, message) VALUES (?, ?, ?, ?)"
        let statement = try prepare(sql)
        defer { Self.finalizeStatement(statement) }
        try bindText(log.id.uuidString, to: statement, at: 1)
        try bindDouble(log.createdAt.timeIntervalSince1970, to: statement, at: 2)
        try bindText(log.level.rawValue, to: statement, at: 3)
        try bindText(log.message, to: statement, at: 4)
        try stepDone(statement)
        assert(sqlite3_changes(db) == 1, "Inserting a log writes exactly one row")
    }

    func recentLogs(limit: Int = 25) async throws -> [SyncLogEntry] {
        assert(limit >= 0, "A log page size is never negative")
        assert(limit <= Int(Int32.max), "A log page size fits a SQLite integer")
        let sql = "SELECT id, created_at, level, message FROM logs ORDER BY created_at DESC LIMIT ?"
        let statement = try prepare(sql)
        defer { Self.finalizeStatement(statement) }
        try bindInt(Int32(limit), to: statement, at: 1)

        var logs: [SyncLogEntry] = []
        var rowCount = 0
        // The query's LIMIT bounds this loop. A step error throws rather than ending the read.
        while try stepRow(statement) {
            rowCount += 1
            assert(rowCount <= limit, "SQLite returns at most LIMIT rows")
            // A row that is not a valid log entry is skipped rather than shown.
            guard let id = UUID(uuidString: columnText(statement, 0)) else { continue }
            guard let level = SyncLogLevel(rawValue: columnText(statement, 2)) else { continue }
            logs.append(
                SyncLogEntry(
                    id: id,
                    createdAt: columnDate(statement, 1),
                    level: level,
                    message: columnText(statement, 3)
                )
            )
        }
        assert(logs.count <= rowCount, "Each row adds at most one log")
        return logs
    }

    func saveSyncDiagnostic(_ entry: SyncDiagnosticEntry) async throws {
        try saveSyncDiagnosticUpsert(entry)
        try Self.execute("""
        DELETE FROM sync_diagnostics WHERE id NOT IN (
            SELECT id FROM sync_diagnostics ORDER BY occurred_at DESC, rowid DESC LIMIT 20
        )
        """, db: db)
        if entry.isBackgroundWake {
            if try saveSyncDiagnosticReplacesLatestWake(entry) {
                try saveLatestBackgroundWakeSnapshot(entry)
            }
        }
        if let status = LastSyncStatus(entry: entry) {
            try saveLastSyncStatus(status)
        }
    }

    private func saveSyncDiagnosticUpsert(_ entry: SyncDiagnosticEntry) throws {
        let statement = try prepare("""
        INSERT INTO sync_diagnostics (id, occurred_at, finished_at, kind, source, app_state, \
        outcome, detail, failure_category)
        VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
        ON CONFLICT(id) DO UPDATE SET
            finished_at = excluded.finished_at,
            outcome = excluded.outcome,
            detail = excluded.detail,
            failure_category = excluded.failure_category
        """)
        defer { Self.finalizeStatement(statement) }
        let detail = entry.detail.map { String($0.prefix(SyncDiagnosticEntry.detailCharactersMax)) }
        try bindText(entry.id.uuidString, to: statement, at: 1)
        try bindDouble(entry.occurredAt.timeIntervalSince1970, to: statement, at: 2)
        try bindOptionalDouble(entry.finishedAt?.timeIntervalSince1970, to: statement, at: 3)
        try bindText(entry.kind.rawValue, to: statement, at: 4)
        try bindText(entry.source.rawValue, to: statement, at: 5)
        try bindText(entry.appState.rawValue, to: statement, at: 6)
        try bindText(entry.outcome.rawValue, to: statement, at: 7)
        try bindOptionalText(detail, to: statement, at: 8)
        try bindOptionalText(entry.failureCategory?.rawValue, to: statement, at: 9)
        try stepDone(statement)
        assert(sqlite3_changes(db) == 1, "An upsert writes exactly one row")
    }

    /// A background wake replaces the saved one when it is the same callback finishing, or a
    /// callback that started later.
    private func saveSyncDiagnosticReplacesLatestWake(_ entry: SyncDiagnosticEntry) throws -> Bool {
        assert(entry.isBackgroundWake, "Only background wakes are compared")
        guard let latest = try latestBackgroundWakeSnapshot() else { return true }
        if entry.id == latest.id {
            return true
        }
        return entry.occurredAt > latest.occurredAt
    }

    func latestBackgroundWake() async throws -> SyncDiagnosticEntry? {
        try latestBackgroundWakeSnapshot()
    }

    func latestFinishedSync() throws -> LastSyncStatus? {
        if let snapshot = try lastSyncStatusSnapshot() {
            return snapshot
        }
        return try recentSyncDiagnostics()
            .compactMap(LastSyncStatus.init(entry:))
            .max { $0.finishedAt < $1.finishedAt }
    }

    func recentSyncDiagnostics(limit: Int = 20) throws -> [SyncDiagnosticEntry] {
        let statement = try prepare("""
        SELECT id, occurred_at, finished_at, kind, source, app_state, outcome, detail, \
        failure_category
        FROM sync_diagnostics ORDER BY occurred_at DESC, rowid DESC LIMIT ?
        """)
        defer { Self.finalizeStatement(statement) }
        let rowCountMax = min(max(limit, 0), Self.syncDiagnosticsCountMax)
        assert(rowCountMax >= 0, "The clamped page size is never negative")
        assert(rowCountMax <= Self.syncDiagnosticsCountMax, "The page size is clamped")
        try bindInt(Int32(rowCountMax), to: statement, at: 1)

        var entries: [SyncDiagnosticEntry] = []
        var rowCount = 0
        while try stepRow(statement) {
            rowCount += 1
            assert(rowCount <= rowCountMax, "SQLite returns at most LIMIT rows")
            // A row that is not a valid diagnostic is skipped rather than shown.
            if let entry = readSyncDiagnostic(from: statement) {
                entries.append(entry)
            }
        }
        assert(entries.count <= rowCountMax, "The read stays bounded")
        return entries
    }

    private func readSyncDiagnostic(from statement: OpaquePointer?) -> SyncDiagnosticEntry? {
        guard let id = UUID(uuidString: columnText(statement, 0)) else { return nil }
        guard let kind = SyncDiagnosticKind(rawValue: columnText(statement, 3)) else {
            return nil
        }
        guard let source = SyncDiagnosticSource(rawValue: columnText(statement, 4)) else {
            return nil
        }
        guard let appState = SyncDiagnosticAppState(rawValue: columnText(statement, 5)) else {
            return nil
        }
        guard let outcome = SyncDiagnosticOutcome(rawValue: columnText(statement, 6)) else {
            return nil
        }
        // An unknown failure category is dropped, but the entry is still shown.
        let failureCategory = columnOptionalText(statement, 8)
            .flatMap(SyncDiagnosticFailureCategory.init(rawValue:))
        return SyncDiagnosticEntry(
            id: id,
            occurredAt: columnDate(statement, 1),
            finishedAt: columnOptionalDate(statement, 2),
            kind: kind,
            source: source,
            appState: appState,
            outcome: outcome,
            detail: columnOptionalText(statement, 7),
            failureCategory: failureCategory
        )
    }

    func markUnfinishedSyncDiagnosticsInterrupted(at date: Date = Date()) async throws {
        let interruptedSync = try recentSyncDiagnostics().first {
            $0.kind == .sync && $0.outcome == .started
        }
        let statement = try prepare("""
        UPDATE sync_diagnostics SET finished_at = ?, outcome = ?, detail = ? WHERE outcome = ?
        """)
        defer { Self.finalizeStatement(statement) }
        try bindDouble(date.timeIntervalSince1970, to: statement, at: 1)
        try bindText(SyncDiagnosticOutcome.interrupted.rawValue, to: statement, at: 2)
        try bindText(Self.interruptedDetail, to: statement, at: 3)
        try bindText(SyncDiagnosticOutcome.started.rawValue, to: statement, at: 4)
        try stepDone(statement)
        if var interruptedSync {
            interruptedSync.finishedAt = date
            interruptedSync.outcome = .interrupted
            if let status = LastSyncStatus(entry: interruptedSync) {
                try saveLastSyncStatus(status)
            }
        }
        if var latestWake = try latestBackgroundWakeSnapshot() {
            if latestWake.outcome == .started {
                latestWake.finishedAt = date
                latestWake.outcome = .interrupted
                latestWake.detail = Self.interruptedDetail
                try saveLatestBackgroundWakeSnapshot(latestWake)
            }
        }
    }

    private func lastSyncStatusSnapshot() throws -> LastSyncStatus? {
        guard let value = try selectSetting("last_sync_status") else { return nil }
        return try Self.makeJSONDecoder().decode(LastSyncStatus.self, from: Data(value.utf8))
    }

    private func saveLastSyncStatus(_ status: LastSyncStatus) throws {
        if let saved = try lastSyncStatusSnapshot() {
            if saved.finishedAt > status.finishedAt {
                return
            }
        }
        let encoded = try Self.makeJSONEncoder().encode(status)
        try upsertSetting(key: "last_sync_status", value: String(decoding: encoded, as: UTF8.self))
    }

    private func latestBackgroundWakeSnapshot() throws -> SyncDiagnosticEntry? {
        guard let value = try selectSetting("latest_background_wake") else { return nil }
        guard let data = value.data(using: .utf8) else { return nil }
        let decoder = Self.makeJSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        return try decoder.decode(SyncDiagnosticEntry.self, from: data)
    }

    private func saveLatestBackgroundWakeSnapshot(_ entry: SyncDiagnosticEntry) throws {
        // No assertion on `entry`: recovery after a restart saves a wake read back from the
        // database, which is external data.
        let encoder = Self.makeJSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        let data = try encoder.encode(entry)
        guard let value = String(data: data, encoding: .utf8) else {
            throw SQLiteStoreError.encodingFailed
        }
        try upsertSetting(key: "latest_background_wake", value: value)
    }

    func setBackgroundRefreshSchedule(at date: Date?, error: String?) throws {
        if let date {
            try upsertSetting(
                key: "background_refresh_requested_at", value: String(date.timeIntervalSince1970)
            )
        } else {
            try deleteSetting("background_refresh_requested_at")
        }
        if let error {
            let stored = String(error.prefix(Self.backgroundRefreshErrorCharactersMax))
            assert(stored.count <= Self.backgroundRefreshErrorCharactersMax, "The error is cut")
            try upsertSetting(key: "background_refresh_error", value: stored)
        } else {
            try deleteSetting("background_refresh_error")
        }
    }

    func backgroundRefreshSchedule() throws -> (requestedAt: Date?, error: String?) {
        let requestedAt = try dateSetting("background_refresh_requested_at")
        let error = try selectSetting("background_refresh_error")
        return (requestedAt, error)
    }

    func recordSyncAttempt(at date: Date) async throws {
        try upsertSetting(key: "last_attempted_sync_at", value: String(date.timeIntervalSince1970))
    }

    func recordSyncSuccess(at date: Date) async throws {
        try upsertSetting(key: "last_successful_sync_at", value: String(date.timeIntervalSince1970))
    }

    func syncStatus() async throws -> SyncStatus {
        let pending = try pendingQueueCounts()
        let pendingRoutes = try pendingWorkoutRouteQueueCounts()
        assert(pending.batches >= 0, "A row count is never negative")
        assert(pendingRoutes.batches >= 0, "A row count is never negative")
        return SyncStatus(
            lastSuccessfulSyncAt: try dateSetting("last_successful_sync_at"),
            lastAttemptedSyncAt: try dateSetting("last_attempted_sync_at"),
            pendingUploadCount: pending.batches + pendingRoutes.batches,
            pendingRecordCount: pending.records + pendingRoutes.records,
            lastError: try latestError()
        )
    }

    func pendingUploadCount(destination: String) throws -> Int {
        let batches = try pendingQueueCounts(destination: destination).batches
        let routeParts = try pendingWorkoutRouteQueueCounts(destination: destination).batches
        assert(batches >= 0, "A row count is never negative")
        assert(routeParts >= 0, "A row count is never negative")
        return batches + routeParts
    }

    /// Discards pending uploads and resets history cursors that may depend on them.
    @discardableResult
    func clearPendingBatches() throws -> (batches: Int, records: Int, workoutRouteParts: Int) {
        try writeTransaction {
            let cleared = try pendingQueueCounts()
            try Self.execute("""
            DELETE FROM history_import_progress WHERE destination IN (
                SELECT destination FROM batches WHERE uploaded_at IS NULL
                UNION SELECT destination FROM workout_route_batches
            )
            """, db: db)
            try Self.execute("DELETE FROM batches WHERE uploaded_at IS NULL", db: db)
            assert(
                Int(sqlite3_changes(db)) == cleared.batches,
                "The transaction deletes exactly the batches it counted"
            )
            let routes = try clearWorkoutRouteBatchesSync(destination: nil)
            return (cleared.batches, cleared.records, routes)
        }
    }

    private func clearPendingBatches(destination: String) throws -> (batches: Int, records: Int) {
        let cleared = try pendingQueueCounts(destination: destination)
        let statement = try prepare(
            "DELETE FROM batches WHERE uploaded_at IS NULL AND destination = ?"
        )
        defer { Self.finalizeStatement(statement) }
        try bindText(destination, to: statement, at: 1)
        try stepDone(statement)
        return cleared
    }

    func pruneUploaded(olderThan cutoff: Date) async throws {
        let sql = "DELETE FROM batches WHERE uploaded_at IS NOT NULL AND uploaded_at < ?"
        let statement = try prepare(sql)
        defer { Self.finalizeStatement(statement) }
        try bindDouble(cutoff.timeIntervalSince1970, to: statement, at: 1)
        try stepDone(statement)
    }

    // MARK: - Schema

    private static func defaultDatabaseURL() throws -> URL {
        let directories = FileManager.default.urls(
            for: .applicationSupportDirectory, in: .userDomainMask
        )
        let root = directories[0].appendingPathComponent("HealthSync", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let url = root.appendingPathComponent("HealthSync.sqlite")
        assert(url.isFileURL, "The default database lives in Application Support")
        return url
    }

    /// Brings the schema up to date. Every step is idempotent and runs in this order on every
    /// launch, so the SQL of each step must never change.
    private static func migrate(db: OpaquePointer?) throws {
        assert(db != nil, "Migrations need an open connection")
        try execute("PRAGMA journal_mode = WAL", db: db)
        try migrateSettingsAndAnchorTables(db: db)
        try migrateQueueTables(db: db)
        try migrateHistoryImportTables(db: db)
        try migrateQueue(db: db)
        try migrateDiagnosticTables(db: db)
    }

    private static func migrateSettingsAndAnchorTables(db: OpaquePointer?) throws {
        try execute(
            "CREATE TABLE IF NOT EXISTS settings (key TEXT PRIMARY KEY, value TEXT NOT NULL)",
            db: db
        )
        try execute(
            "CREATE TABLE IF NOT EXISTS anchors (type TEXT PRIMARY KEY, value TEXT NOT NULL)",
            db: db
        )
        try execute(
            "CREATE TABLE IF NOT EXISTS anchor_destinations"
                + " (type TEXT PRIMARY KEY, destination TEXT NOT NULL)",
            db: db
        )
        try execute("""
        CREATE TABLE IF NOT EXISTS workout_route_anchors (
            destination TEXT NOT NULL,
            app_version TEXT NOT NULL,
            value TEXT NOT NULL,
            PRIMARY KEY (destination, app_version)
        )
        """, db: db)
        try execute("DELETE FROM anchors WHERE type LIKE 'workout_routes:%'", db: db)
    }

    private static func migrateQueueTables(db: OpaquePointer?) throws {
        try execute("""
        CREATE TABLE IF NOT EXISTS batches (
            id TEXT PRIMARY KEY,
            payload_json TEXT NOT NULL,
            created_at REAL NOT NULL,
            uploaded_at REAL,
            attempt_count INTEGER NOT NULL,
            last_error TEXT,
            destination TEXT NOT NULL DEFAULT ''
        )
        """, db: db)
        try execute("""
        CREATE TABLE IF NOT EXISTS workout_route_batches (
            id TEXT PRIMARY KEY,
            batch_json TEXT NOT NULL,
            destination TEXT NOT NULL,
            created_at REAL NOT NULL,
            attempt_count INTEGER NOT NULL,
            last_error TEXT
        )
        """, db: db)
    }

    private static func migrateHistoryImportTables(db: OpaquePointer?) throws {
        try execute("""
        CREATE TABLE IF NOT EXISTS history_import_progress (
            scope_key TEXT NOT NULL,
            destination TEXT NOT NULL,
            unit_key TEXT NOT NULL,
            anchor TEXT,
            is_complete INTEGER NOT NULL,
            updated_at REAL NOT NULL,
            PRIMARY KEY (scope_key, unit_key)
        )
        """, db: db)
        try execute("""
        CREATE TABLE IF NOT EXISTS history_import_requests (
            scope_key TEXT PRIMARY KEY,
            destination TEXT NOT NULL,
            start_date REAL NOT NULL,
            end_date REAL NOT NULL,
            mode TEXT NOT NULL,
            selected_types TEXT NOT NULL,
            include_routes INTEGER NOT NULL,
            calendar_json TEXT NOT NULL,
            updated_at REAL NOT NULL
        )
        """, db: db)
    }

    private static func migrateDiagnosticTables(db: OpaquePointer?) throws {
        try execute("""
        CREATE TABLE IF NOT EXISTS logs (
            id TEXT PRIMARY KEY,
            created_at REAL NOT NULL,
            level TEXT NOT NULL,
            message TEXT NOT NULL
        )
        """, db: db)
        try execute("""
        CREATE TABLE IF NOT EXISTS sync_diagnostics (
            id TEXT PRIMARY KEY,
            occurred_at REAL NOT NULL,
            finished_at REAL,
            kind TEXT NOT NULL,
            source TEXT NOT NULL,
            app_state TEXT NOT NULL,
            outcome TEXT NOT NULL,
            detail TEXT,
            failure_category TEXT
        )
        """, db: db)
        let hasFailureCategory = try tableHasColumn(
            "sync_diagnostics", name: "failure_category", db: db
        )
        if !hasFailureCategory {
            try execute("ALTER TABLE sync_diagnostics ADD COLUMN failure_category TEXT", db: db)
        }
    }

    private static func tableHasColumn(
        _ table: String, name: String, db: OpaquePointer?
    ) throws -> Bool {
        assert(!table.isEmpty, "A table has a name")
        assert(!name.isEmpty, "A column has a name")
        var statement: OpaquePointer?
        let sql = "PRAGMA table_info(\(table))"
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            throw SQLiteStoreError.statementFailed(message(from: db))
        }
        defer { finalizeStatement(statement) }
        var rowCount = 0
        // A step error throws rather than reading as a missing column.
        while try stepRow(statement, db: db) {
            rowCount += 1
            guard rowCount <= tableColumnsCountMax else {
                throw rowLimitError(table, rowCountMax: tableColumnsCountMax)
            }
            guard let columnName = sqlite3_column_text(statement, 1) else { continue }
            if String(cString: columnName) == name {
                return true
            }
        }
        return false
    }

    private static func migrateQueue(db: OpaquePointer?) throws {
        let version = try migrateQueueUserVersion(db: db)
        guard version < 2 else { return }

        try execute("BEGIN IMMEDIATE", db: db)
        do {
            if version < 1 {
                try migrateQueueBindDestination(db: db)
            }
            try execute("ALTER TABLE batches ADD COLUMN last_attempt_at REAL", db: db)
            try execute("PRAGMA user_version = 2", db: db)
            try execute("COMMIT", db: db)
        } catch {
            // The migration's error is the one the caller must see. A failed rollback leaves the
            // transaction to SQLite, which rolls it back when the connection closes.
            try? execute("ROLLBACK", db: db)
            throw error
        }
    }

    private static func migrateQueueUserVersion(db: OpaquePointer?) throws -> Int32 {
        var statement: OpaquePointer?
        let sql = "SELECT user_version FROM pragma_user_version"
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            finalizeStatement(statement)
            throw SQLiteStoreError.statementFailed(message(from: db))
        }
        guard sqlite3_step(statement) == SQLITE_ROW else {
            finalizeStatement(statement)
            throw SQLiteStoreError.statementFailed(message(from: db))
        }
        let version = sqlite3_column_int(statement, 0)
        finalizeStatement(statement)
        return version
    }

    /// Version one bound every queued batch to a destination.
    private static func migrateQueueBindDestination(db: OpaquePointer?) throws {
        var statement: OpaquePointer?
        let sql = "SELECT 1 FROM pragma_table_info('batches') WHERE name = 'destination'"
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            throw SQLiteStoreError.statementFailed(message(from: db))
        }
        // A step error throws rather than reading as a missing column. The statement is finalized
        // before the ALTER TABLE below, which fails while a statement is still open.
        let hasColumn: Bool
        do {
            hasColumn = try stepRow(statement, db: db)
        } catch {
            finalizeStatement(statement)
            throw error
        }
        finalizeStatement(statement)
        if !hasColumn {
            try execute(
                "ALTER TABLE batches ADD COLUMN destination TEXT NOT NULL DEFAULT ''", db: db
            )
        }
        // Queues from version zero cannot prove which credential was approved.
        try execute("DELETE FROM batches WHERE uploaded_at IS NULL", db: db)
    }

    // MARK: - SQLite helpers

    private static func execute(_ sql: String, db: OpaquePointer?) throws {
        assert(!sql.isEmpty, "Only non-empty SQL is executed")
        var error: UnsafeMutablePointer<Int8>?
        let status = sqlite3_exec(db, sql, nil, nil, &error)
        if status != SQLITE_OK {
            let errorMessage = error.map { String(cString: $0) } ?? Self.message(from: db)
            sqlite3_free(error)
            throw SQLiteStoreError.statementFailed(errorMessage)
        }
        assert(error == nil, "SQLite sets no error message on success")
    }

    /// Finalizes a prepared statement. `sqlite3_finalize` only repeats the error of the
    /// statement's last step, which that step's own check has already handled.
    private static func finalizeStatement(_ statement: OpaquePointer?) {
        _ = sqlite3_finalize(statement)
    }

    private static func rowLimitError(_ table: String, rowCountMax: Int) -> SQLiteStoreError {
        assert(rowCountMax > 0, "A row limit allows at least one row")
        return .statementFailed("Table \(table) has more than \(rowCountMax) rows to read.")
    }

    /// Returns a decoder with Foundation's default strategies spelled out, so that a change of
    /// defaults cannot change how stored values are read.
    private static func makeJSONDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .deferredToDate
        decoder.dataDecodingStrategy = .base64
        decoder.keyDecodingStrategy = .useDefaultKeys
        decoder.nonConformingFloatDecodingStrategy = .throw
        return decoder
    }

    /// Returns an encoder with Foundation's default strategies spelled out, so that a change of
    /// defaults cannot change how stored values are written.
    private static func makeJSONEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = []
        encoder.dateEncodingStrategy = .deferredToDate
        encoder.dataEncodingStrategy = .base64
        encoder.keyEncodingStrategy = .useDefaultKeys
        encoder.nonConformingFloatEncodingStrategy = .throw
        return encoder
    }

    private static func recordCount(of payload: SyncPayload) -> Int {
        payload.metrics.count + payload.workouts.count + payload.deletions.count
    }

    private func upsertSetting(key: String, value: String) throws {
        assert(!key.isEmpty, "A setting has a key")
        let statement = try prepare(
            "INSERT INTO settings (key, value) VALUES (?, ?)"
                + " ON CONFLICT(key) DO UPDATE SET value = excluded.value"
        )
        defer { Self.finalizeStatement(statement) }
        try bindText(key, to: statement, at: 1)
        try bindText(value, to: statement, at: 2)
        try stepDone(statement)
        assert(sqlite3_changes(db) == 1, "An upsert writes exactly one row")
    }

    private func selectSetting(_ key: String) throws -> String? {
        assert(!key.isEmpty, "A setting has a key")
        let statement = try prepare("SELECT value FROM settings WHERE key = ?")
        defer { Self.finalizeStatement(statement) }
        try bindText(key, to: statement, at: 1)
        guard try stepRow(statement) else { return nil }
        return columnText(statement, 0)
    }

    private func deleteSetting(_ key: String) throws {
        assert(!key.isEmpty, "A setting has a key")
        let statement = try prepare("DELETE FROM settings WHERE key = ?")
        defer { Self.finalizeStatement(statement) }
        try bindText(key, to: statement, at: 1)
        try stepDone(statement)
        assert(sqlite3_changes(db) <= 1, "A setting key is a primary key")
    }

    private func upsertAnchor(key: String, value: String) throws {
        assert(!key.isEmpty, "An anchor has a type")
        let statement = try prepare(
            "INSERT INTO anchors (type, value) VALUES (?, ?)"
                + " ON CONFLICT(type) DO UPDATE SET value = excluded.value"
        )
        defer { Self.finalizeStatement(statement) }
        try bindText(key, to: statement, at: 1)
        try bindText(value, to: statement, at: 2)
        try stepDone(statement)
        assert(sqlite3_changes(db) == 1, "An upsert writes exactly one row")
    }

    private func selectAnchor(_ key: String) throws -> String? {
        assert(!key.isEmpty, "An anchor has a type")
        let statement = try prepare("SELECT value FROM anchors WHERE type = ?")
        defer { Self.finalizeStatement(statement) }
        try bindText(key, to: statement, at: 1)
        guard try stepRow(statement) else { return nil }
        return columnText(statement, 0)
    }

    private func selectAnchorDestination(_ key: String) throws -> String? {
        assert(!key.isEmpty, "An anchor has a type")
        let statement = try prepare("SELECT destination FROM anchor_destinations WHERE type = ?")
        defer { Self.finalizeStatement(statement) }
        try bindText(key, to: statement, at: 1)
        guard try stepRow(statement) else { return nil }
        return columnText(statement, 0)
    }

    private func dateSetting(_ key: String) throws -> Date? {
        guard let value = try selectSetting(key) else { return nil }
        // A stored value that is not a number reads as missing.
        guard let interval = TimeInterval(value) else { return nil }
        return Date(timeIntervalSince1970: interval)
    }

    private func pendingQueueCounts(
        destination: String? = nil
    ) throws -> (batches: Int, records: Int) {
        let destinationClause = destination == nil ? "" : " AND destination = ?"
        let statement = try prepare("""
        SELECT COUNT(*), COALESCE(SUM(
            COALESCE(json_array_length(payload_json, '$.metrics'), 0)
            + COALESCE(json_array_length(payload_json, '$.workouts'), 0)
            + COALESCE(json_array_length(payload_json, '$.deletions'), 0)
        ), 0)
        FROM batches WHERE uploaded_at IS NULL\(destinationClause)
        """)
        defer { Self.finalizeStatement(statement) }
        if let destination {
            try bindText(destination, to: statement, at: 1)
        }
        try stepExpectingRow(statement)
        let batches = Int(sqlite3_column_int64(statement, 0))
        assert(batches >= 0, "COUNT(*) is never negative")
        return (batches, Int(sqlite3_column_int64(statement, 1)))
    }

    private func pendingWorkoutRouteQueueCounts(
        destination: String? = nil
    ) throws -> (batches: Int, records: Int) {
        let destinationClause = destination == nil ? "" : " WHERE destination = ?"
        let statement = try prepare("""
        SELECT COUNT(*), COALESCE(SUM(
            COALESCE(json_array_length(batch_json, '$.payload.points'), 0)
            + COALESCE(json_array_length(batch_json, '$.payload.deleted_route_ids'), 0)
        ), 0)
        FROM workout_route_batches\(destinationClause)
        """)
        defer { Self.finalizeStatement(statement) }
        if let destination {
            try bindText(destination, to: statement, at: 1)
        }
        try stepExpectingRow(statement)
        let batches = Int(sqlite3_column_int64(statement, 0))
        assert(batches >= 0, "COUNT(*) is never negative")
        return (batches, Int(sqlite3_column_int64(statement, 1)))
    }

    private func latestError() throws -> String? {
        let statement = try prepare(
            "SELECT level, message FROM logs ORDER BY created_at DESC LIMIT 1"
        )
        defer { Self.finalizeStatement(statement) }
        guard try stepRow(statement) else { return nil }
        // Only an error that is the latest log is shown; a later success clears it.
        guard columnText(statement, 0) == SyncLogLevel.error.rawValue else { return nil }
        return columnText(statement, 1)
    }

    /// Reads one batch row. The row is external data: an unreadable ID gets a fresh one, as it
    /// always has, and an undecodable payload throws.
    private func readBatch(from statement: OpaquePointer?) throws -> SyncBatch {
        let id = UUID(uuidString: columnText(statement, 0)) ?? UUID()
        let payloadData = Data(columnText(statement, 1).utf8)
        let payload = try PayloadJSON.decoder.decode(SyncPayload.self, from: payloadData)
        return SyncBatch(
            id: id,
            payload: payload,
            destination: columnText(statement, 6),
            createdAt: columnDate(statement, 2),
            uploadedAt: columnOptionalDate(statement, 3),
            attemptCount: Int(sqlite3_column_int(statement, 4)),
            lastError: columnOptionalText(statement, 5)
        )
    }

    private func prepare(_ sql: String) throws -> OpaquePointer? {
        assert(!sql.isEmpty, "Only non-empty SQL is prepared")
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            throw SQLiteStoreError.statementFailed(Self.message(from: db))
        }
        // SQLite returns no statement only for SQL that is empty or only a comment.
        assert(statement != nil, "Preparing SQL text returns a statement")
        return statement
    }

    private func bindText(_ value: String, to statement: OpaquePointer?, at index: Int32) throws {
        precondition(index >= 1, "SQLite parameters are numbered from one")
        assert(statement != nil, "Values are bound to a prepared statement")
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        guard sqlite3_bind_text(statement, index, value, -1, transient) == SQLITE_OK else {
            throw SQLiteStoreError.statementFailed(Self.message(from: db))
        }
    }

    private func bindDouble(_ value: Double, to statement: OpaquePointer?, at index: Int32) throws {
        precondition(index >= 1, "SQLite parameters are numbered from one")
        assert(statement != nil, "Values are bound to a prepared statement")
        guard sqlite3_bind_double(statement, index, value) == SQLITE_OK else {
            throw SQLiteStoreError.statementFailed(Self.message(from: db))
        }
    }

    private func bindInt(_ value: Int32, to statement: OpaquePointer?, at index: Int32) throws {
        precondition(index >= 1, "SQLite parameters are numbered from one")
        assert(statement != nil, "Values are bound to a prepared statement")
        guard sqlite3_bind_int(statement, index, value) == SQLITE_OK else {
            throw SQLiteStoreError.statementFailed(Self.message(from: db))
        }
    }

    private func bindNull(to statement: OpaquePointer?, at index: Int32) throws {
        precondition(index >= 1, "SQLite parameters are numbered from one")
        assert(statement != nil, "Values are bound to a prepared statement")
        guard sqlite3_bind_null(statement, index) == SQLITE_OK else {
            throw SQLiteStoreError.statementFailed(Self.message(from: db))
        }
    }

    private func bindOptionalText(
        _ value: String?, to statement: OpaquePointer?, at index: Int32
    ) throws {
        if let value {
            try bindText(value, to: statement, at: index)
        } else {
            try bindNull(to: statement, at: index)
        }
    }

    private func bindOptionalDouble(
        _ value: Double?, to statement: OpaquePointer?, at index: Int32
    ) throws {
        if let value {
            try bindDouble(value, to: statement, at: index)
        } else {
            try bindNull(to: statement, at: index)
        }
    }

    private func stepDone(_ statement: OpaquePointer?) throws {
        assert(statement != nil, "Only a prepared statement is stepped")
        guard sqlite3_step(statement) == SQLITE_DONE else {
            throw SQLiteStoreError.statementFailed(Self.message(from: db))
        }
    }

    /// Steps a query that always returns one row, such as an aggregate.
    private func stepExpectingRow(_ statement: OpaquePointer?) throws {
        assert(statement != nil, "Only a prepared statement is stepped")
        guard sqlite3_step(statement) == SQLITE_ROW else {
            throw SQLiteStoreError.statementFailed(Self.message(from: db))
        }
    }

    /// Steps a query and returns whether it produced a row. The end of the rows returns false,
    /// and any other result is an error.
    /// A step error, such as a busy database, is never read as a missing row: a caller that
    /// took it for one could return defaults and later write them over the real values.
    private func stepRow(_ statement: OpaquePointer?) throws -> Bool {
        try Self.stepRow(statement, db: db)
    }

    private static func stepRow(_ statement: OpaquePointer?, db: OpaquePointer?) throws -> Bool {
        assert(statement != nil, "Only a prepared statement is stepped")
        assert(db != nil, "A statement belongs to an open database")
        let result = sqlite3_step(statement)
        if result == SQLITE_ROW {
            return true
        }
        guard result == SQLITE_DONE else {
            throw SQLiteStoreError.statementFailed(message(from: db))
        }
        return false
    }

    private func columnText(_ statement: OpaquePointer?, _ index: Int32) -> String {
        assert(index >= 0, "SQLite columns are numbered from zero")
        guard let text = sqlite3_column_text(statement, index) else { return "" }
        return String(cString: text)
    }

    private func columnOptionalText(_ statement: OpaquePointer?, _ index: Int32) -> String? {
        if sqlite3_column_type(statement, index) == SQLITE_NULL {
            return nil
        }
        return columnText(statement, index)
    }

    private func columnDate(_ statement: OpaquePointer?, _ index: Int32) -> Date {
        assert(index >= 0, "SQLite columns are numbered from zero")
        return Date(timeIntervalSince1970: sqlite3_column_double(statement, index))
    }

    private func columnOptionalDate(_ statement: OpaquePointer?, _ index: Int32) -> Date? {
        if sqlite3_column_type(statement, index) == SQLITE_NULL {
            return nil
        }
        return columnDate(statement, index)
    }

    private static func message(from db: OpaquePointer?) -> String {
        guard let message = sqlite3_errmsg(db) else { return "Unknown SQLite error" }
        return String(cString: message)
    }
}
