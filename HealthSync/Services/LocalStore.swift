import Foundation
import SQLite3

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
    func markWorkoutRouteBatchFailed(id: UUID, errorMessage: String) async throws
    func clearWorkoutRouteBatches(destination: String?) async throws -> Int
    func shouldSyncWorkoutRoutes(destination: String, appVersion: String) async throws -> Bool
    func areWorkoutRoutesSuppressed(destination: String, appVersion: String) async throws -> Bool
    func suppressWorkoutRoutes(destination: String, appVersion: String) async throws
    func loadWorkoutRouteAnchor(destination: String, appVersion: String) async throws -> String?
    func saveWorkoutRouteAnchor(_ anchor: String, destination: String, appVersion: String) async throws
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
        HistoryImportScope.key(
            destination: destination,
            types: selectedTypes,
            start: start,
            end: end,
            mode: "backfill:\(mode.rawValue):\(calendar.identifier):\(calendar.timeZone.identifier)",
            includeWorkoutRoutes: includeWorkoutRoutes
        )
    }
}

actor SQLiteLocalStore: BatchPersisting, WorkoutRouteBatchPersisting {
    private var db: OpaquePointer?

    init(url: URL? = nil) throws {
        let databaseURL = try url ?? Self.defaultDatabaseURL()
        if sqlite3_open(databaseURL.path, &db) != SQLITE_OK {
            throw SQLiteStoreError.openFailed(Self.message(from: db))
        }
        try Self.migrate(db: db)
    }

    deinit {
        sqlite3_close(db)
    }

    func loadSettings() throws -> AppSettings {
        guard let value = try selectSetting("app_settings"), let data = value.data(using: .utf8) else {
            return .default
        }
        var settings = try JSONDecoder().decode(AppSettings.self, from: data)
        if settings.migrateHostedEndpoints() {
            // Keep loaded credentials usable if the local write fails; the next load retries persistence.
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
        let data = try JSONEncoder().encode(settings)
        guard let value = String(data: data, encoding: .utf8) else {
            throw SQLiteStoreError.encodingFailed
        }
        try upsertSetting(key: "app_settings", value: value)
    }

    func saveDestinationWithDiscardCounts(
        _ settings: AppSettings,
        authorization: String,
        previousAuthorization: String?
    ) throws -> (batches: Int, workoutRouteParts: Int) {
        let previousDestination = try loadSettings().uploadDestination
        return try settingsTransaction {
            if let previousDestination, let previousAuthorization,
               try selectSetting("upload_authorization:\(previousDestination)") == nil {
                try upsertSetting(key: "upload_authorization:\(previousDestination)", value: previousAuthorization)
            }
            var discarded = (batches: 0, workoutRouteParts: 0)
            if let destination = settings.uploadDestination {
                let key = "upload_authorization:\(destination)"
                if try selectSetting(key) != authorization {
                    discarded.batches = try clearPendingBatches(destination: destination).batches
                    discarded.workoutRouteParts = try clearWorkoutRouteBatchesSync(destination: destination)
                    try deleteWorkoutRouteAnchors(destination: destination)
                    try deleteHistoryImportState(destination: destination)
                }
                try upsertSetting(key: key, value: authorization)
            }
            try saveSettings(settings)
            return discarded
        }
    }

    func saveHealthSelection(
        _ types: Set<HealthDataType>,
        includeWorkoutRoutes: Bool? = nil,
        destination: String? = nil,
        appVersion: String? = nil
    ) throws {
        try settingsTransaction {
            for batch in try readPendingBatches() {
                let retained = batch.payload.retainingSelectedTypes(types)
                guard retained != batch.payload else { continue }
                if retained.isEmpty {
                    try deleteBatch(id: batch.id)
                } else {
                    let statement = try prepare("UPDATE batches SET payload_json = ? WHERE id = ?")
                    defer { sqlite3_finalize(statement) }
                    try bindText(try payloadJSON(retained), to: statement, at: 1)
                    try bindText(batch.id.uuidString, to: statement, at: 2)
                    try stepDone(statement)
                }
            }
            try updateSettings {
                $0.hasRequestedHealthPermissions = true
                $0.selectedTypes = types
                if let includeWorkoutRoutes {
                    $0.includeWorkoutRoutes = includeWorkoutRoutes
                }
            }
            if let destination, let appVersion,
               includeWorkoutRoutes != true || !types.contains(.workouts) {
                _ = try clearWorkoutRouteBatchesSync(destination: destination)
                try deleteWorkoutRouteAnchor(destination: destination, appVersion: appVersion)
            }
        }
    }

    private func settingsTransaction<T>(_ change: () throws -> T) throws -> T {
        try Self.execute("BEGIN IMMEDIATE", db: db)
        do {
            let result = try change()
            try Self.execute("COMMIT", db: db)
            return result
        } catch {
            try? Self.execute("ROLLBACK", db: db)
            throw error
        }
    }

    func deviceID() async throws -> String {
        if let existing = try selectSetting("device_id"), !existing.isEmpty {
            return existing
        }
        let id = UUID().uuidString
        try upsertSetting(key: "device_id", value: id)
        return id
    }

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
        defer { sqlite3_finalize(statement) }
        try bindText(destination, to: statement, at: 1)
        try stepDone(statement)
    }

    func requiresInitialImport() throws -> Bool {
        if let completed = try selectSetting("initial_import_completed") {
            return completed != "1"
        }
        let statement = try prepare("SELECT EXISTS(SELECT 1 FROM anchors)")
        defer { sqlite3_finalize(statement) }
        guard sqlite3_step(statement) == SQLITE_ROW else {
            throw SQLiteStoreError.statementFailed(Self.message(from: db))
        }
        return sqlite3_column_int(statement, 0) == 0
    }

    func setInitialImportCompleted(_ completed: Bool) throws {
        try upsertSetting(key: "initial_import_completed", value: completed ? "1" : "0")
    }

    func saveAnchor(_ anchor: String, for type: HealthDataType) async throws {
        try settingsTransaction {
            try upsertAnchor(key: type.rawValue, value: anchor)
            let statement = try prepare("DELETE FROM anchor_destinations WHERE type = ?")
            defer { sqlite3_finalize(statement) }
            try bindText(type.rawValue, to: statement, at: 1)
            try stepDone(statement)
        }
    }

    func saveAnchor(_ anchor: String, for type: HealthDataType, destination: String) async throws {
        try settingsTransaction {
            try upsertAnchor(key: type.rawValue, value: anchor)
            let statement = try prepare("""
            INSERT INTO anchor_destinations (type, destination) VALUES (?, ?)
            ON CONFLICT(type) DO UPDATE SET destination = excluded.destination
            """)
            defer { sqlite3_finalize(statement) }
            try bindText(type.rawValue, to: statement, at: 1)
            try bindText(destination, to: statement, at: 2)
            try stepDone(statement)
        }
    }

    func historyImportCheckpoints(scopeKey: String) async throws -> [String: HistoryImportCheckpoint] {
        let statement = try prepare("SELECT unit_key, anchor, is_complete FROM history_import_progress WHERE scope_key = ?")
        defer { sqlite3_finalize(statement) }
        try bindText(scopeKey, to: statement, at: 1)
        var checkpoints: [String: HistoryImportCheckpoint] = [:]
        var step = sqlite3_step(statement)
        while step == SQLITE_ROW {
            let unit = columnText(statement, 0)
            checkpoints[unit] = HistoryImportCheckpoint(
                unit: unit,
                anchor: sqlite3_column_type(statement, 1) == SQLITE_NULL ? nil : columnText(statement, 1),
                isComplete: sqlite3_column_int(statement, 2) != 0
            )
            step = sqlite3_step(statement)
        }
        guard step == SQLITE_DONE else { throw SQLiteStoreError.statementFailed(Self.message(from: db)) }
        return checkpoints
    }

    func saveResumableBackfillRequest(_ request: ResumableBackfillRequest) async throws {
        let typeNames = request.selectedTypes.map(\.rawValue).sorted()
        let typeData = try JSONEncoder().encode(typeNames)
        let calendarData = try JSONEncoder().encode(request.calendar)
        guard let encodedTypes = String(data: typeData, encoding: .utf8),
              let encodedCalendar = String(data: calendarData, encoding: .utf8) else {
            throw SQLiteStoreError.encodingFailed
        }
        try settingsTransaction {
            let previous = try prepare("DELETE FROM history_import_requests WHERE scope_key != ?")
            defer { sqlite3_finalize(previous) }
            try bindText(request.scopeKey, to: previous, at: 1)
            try stepDone(previous)

            let statement = try prepare("""
            INSERT INTO history_import_requests (scope_key, destination, start_date, end_date, mode, selected_types, include_routes, calendar_json, updated_at)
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
            defer { sqlite3_finalize(statement) }
            try bindText(request.scopeKey, to: statement, at: 1)
            try bindText(request.destination, to: statement, at: 2)
            sqlite3_bind_double(statement, 3, request.start.timeIntervalSince1970)
            sqlite3_bind_double(statement, 4, request.end.timeIntervalSince1970)
            try bindText(request.mode.rawValue, to: statement, at: 5)
            try bindText(encodedTypes, to: statement, at: 6)
            sqlite3_bind_int(statement, 7, request.includeWorkoutRoutes ? 1 : 0)
            try bindText(encodedCalendar, to: statement, at: 8)
            sqlite3_bind_double(statement, 9, Date().timeIntervalSince1970)
            try stepDone(statement)
        }
    }

    func resumableBackfillRequest() async throws -> ResumableBackfillRequest? {
        let statement = try prepare("""
        SELECT scope_key, destination, start_date, end_date, mode, selected_types, include_routes, calendar_json
        FROM history_import_requests ORDER BY updated_at DESC LIMIT 1
        """)
        defer { sqlite3_finalize(statement) }
        guard sqlite3_step(statement) == SQLITE_ROW else { return nil }
        let typeData = Data(columnText(statement, 5).utf8)
        let typeNames = try JSONDecoder().decode([String].self, from: typeData)
        let types = Set(typeNames.compactMap(HealthDataType.init(rawValue:)))
        guard types.count == typeNames.count,
              let mode = BackfillDataMode(rawValue: columnText(statement, 4)) else {
            throw SQLiteStoreError.encodingFailed
        }
        let request = ResumableBackfillRequest(
            start: Date(timeIntervalSince1970: sqlite3_column_double(statement, 2)),
            end: Date(timeIntervalSince1970: sqlite3_column_double(statement, 3)),
            mode: mode,
            selectedTypes: types,
            destination: columnText(statement, 1),
            includeWorkoutRoutes: sqlite3_column_int(statement, 6) != 0,
            calendar: try JSONDecoder().decode(Calendar.self, from: Data(columnText(statement, 7).utf8))
        )
        guard request.end > request.start, request.scopeKey == columnText(statement, 0) else {
            throw SQLiteStoreError.encodingFailed
        }
        return request
    }

    func stageHistoryImportPage(
        _ payload: SyncPayload, destination: String, scopeKey: String, checkpoints: [HistoryImportCheckpoint],
        routePayloads: [WorkoutRouteUploadPayload] = [], routeAppVersion: String? = nil
    ) async throws -> [SyncBatch] {
        let batches = payload.isEmpty
            ? []
            : payload.chunked(maxRecords: 100).map { SyncBatch(payload: $0, destination: destination) }
        try Self.execute("BEGIN IMMEDIATE", db: db)
        do {
            try replaceSupersededRecordsInCurrentTransaction(with: payload, destination: destination, batches: batches)
            if let routeAppVersion {
                try enqueueWorkoutRouteUploadsInCurrentTransaction(routePayloads, destination: destination, appVersion: routeAppVersion)
            }
            for checkpoint in checkpoints {
                try saveHistoryImportCheckpoint(checkpoint, scopeKey: scopeKey, destination: destination)
            }
            try Self.execute("COMMIT", db: db)
        } catch {
            try? Self.execute("ROLLBACK", db: db)
            throw error
        }
        return batches
    }

    func clearHistoryImportProgress(scopeKey: String) async throws {
        try settingsTransaction {
            let progress = try prepare("DELETE FROM history_import_progress WHERE scope_key = ?")
            defer { sqlite3_finalize(progress) }
            try bindText(scopeKey, to: progress, at: 1)
            try stepDone(progress)

            let request = try prepare("DELETE FROM history_import_requests WHERE scope_key = ?")
            defer { sqlite3_finalize(request) }
            try bindText(scopeKey, to: request, at: 1)
            try stepDone(request)
        }
    }

    private func deleteHistoryImportState(destination: String) throws {
        for table in ["history_import_requests", "history_import_progress"] {
            let statement = try prepare("DELETE FROM \(table) WHERE destination = ?")
            defer { sqlite3_finalize(statement) }
            try bindText(destination, to: statement, at: 1)
            try stepDone(statement)
        }
    }

    private func saveHistoryImportCheckpoint(_ checkpoint: HistoryImportCheckpoint, scopeKey: String, destination: String) throws {
        let statement = try prepare("""
        INSERT INTO history_import_progress (scope_key, unit_key, anchor, is_complete, updated_at, destination)
        VALUES (?, ?, ?, ?, ?, ?)
        ON CONFLICT(scope_key, unit_key) DO UPDATE SET
            anchor = excluded.anchor,
            is_complete = excluded.is_complete,
            updated_at = excluded.updated_at
        """)
        defer { sqlite3_finalize(statement) }
        try bindText(scopeKey, to: statement, at: 1)
        try bindText(checkpoint.unit, to: statement, at: 2)
        if let anchor = checkpoint.anchor {
            try bindText(anchor, to: statement, at: 3)
        } else {
            sqlite3_bind_null(statement, 3)
        }
        sqlite3_bind_int(statement, 4, checkpoint.isComplete ? 1 : 0)
        sqlite3_bind_double(statement, 5, Date().timeIntervalSince1970)
        try bindText(destination, to: statement, at: 6)
        try stepDone(statement)
    }

    func enqueueWorkoutRouteUploads(
        _ payloads: [WorkoutRouteUploadPayload], destination: String, appVersion: String
    ) async throws {
        try enqueueWorkoutRouteUploadsInCurrentTransaction(payloads, destination: destination, appVersion: appVersion)
    }

    private func enqueueWorkoutRouteUploadsInCurrentTransaction(
        _ payloads: [WorkoutRouteUploadPayload], destination: String, appVersion: String
    ) throws {
        guard !destination.isEmpty,
              try loadSettings().shouldSyncWorkoutRoutes(destination: destination, appVersion: appVersion) else { return }
        for payload in payloads {
            let batch = WorkoutRouteBatch(payload: payload, destination: destination)
            let statement = try prepare("INSERT OR IGNORE INTO workout_route_batches (id, batch_json, destination, created_at, attempt_count, last_error) VALUES (?, ?, ?, ?, ?, ?)")
            defer { sqlite3_finalize(statement) }
            try bindText(batch.id.uuidString, to: statement, at: 1)
            try bindText(try routeBatchJSON(batch), to: statement, at: 2)
            try bindText(destination, to: statement, at: 3)
            sqlite3_bind_double(statement, 4, batch.createdAt.timeIntervalSince1970)
            sqlite3_bind_int(statement, 5, Int32(batch.attemptCount))
            sqlite3_bind_null(statement, 6)
            try stepDone(statement)
        }
    }

    func pendingWorkoutRouteBatches(destination: String) async throws -> [WorkoutRouteBatch] {
        let statement = try prepare("SELECT batch_json FROM workout_route_batches WHERE destination = ? ORDER BY created_at, id")
        defer { sqlite3_finalize(statement) }
        try bindText(destination, to: statement, at: 1)
        var batches: [WorkoutRouteBatch] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            guard let data = columnText(statement, 0).data(using: .utf8) else {
                throw SQLiteStoreError.encodingFailed
            }
            batches.append(try PayloadJSON.decoder.decode(WorkoutRouteBatch.self, from: data))
        }
        return batches
    }

    func markWorkoutRouteBatchUploaded(id: UUID) async throws {
        let statement = try prepare("DELETE FROM workout_route_batches WHERE id = ?")
        defer { sqlite3_finalize(statement) }
        try bindText(id.uuidString, to: statement, at: 1)
        try stepDone(statement)
    }

    func markWorkoutRouteBatchFailed(id: UUID, errorMessage: String) async throws {
        guard var batch = try readWorkoutRouteBatch(id: id) else { return }
        batch.attemptCount += 1
        batch.lastError = errorMessage
        let statement = try prepare("UPDATE workout_route_batches SET batch_json = ?, attempt_count = ?, last_error = ? WHERE id = ?")
        defer { sqlite3_finalize(statement) }
        try bindText(try routeBatchJSON(batch), to: statement, at: 1)
        sqlite3_bind_int(statement, 2, Int32(batch.attemptCount))
        try bindText(errorMessage, to: statement, at: 3)
        try bindText(id.uuidString, to: statement, at: 4)
        try stepDone(statement)
    }

    func clearWorkoutRouteBatches(destination: String?) async throws -> Int {
        try clearWorkoutRouteBatchesSync(destination: destination)
    }

    private func clearWorkoutRouteBatchesSync(destination: String?) throws -> Int {
        let statement = try prepare(destination == nil
            ? "DELETE FROM workout_route_batches"
            : "DELETE FROM workout_route_batches WHERE destination = ?")
        defer { sqlite3_finalize(statement) }
        if let destination { try bindText(destination, to: statement, at: 1) }
        try stepDone(statement)
        return Int(sqlite3_changes(db))
    }

    func areWorkoutRoutesSuppressed(destination: String, appVersion: String) async throws -> Bool {
        try loadSettings().workoutRouteUnsupportedDestinations[destination] == appVersion
    }

    func shouldSyncWorkoutRoutes(destination: String, appVersion: String) async throws -> Bool {
        try loadSettings().shouldSyncWorkoutRoutes(destination: destination, appVersion: appVersion)
    }

    func suppressWorkoutRoutes(destination: String, appVersion: String) async throws {
        try settingsTransaction {
            try updateSettings { $0.markWorkoutRoutesUnsupported(destination: destination, appVersion: appVersion) }
            _ = try clearWorkoutRouteBatchesSync(destination: destination)
        }
    }

    func loadWorkoutRouteAnchor(destination: String, appVersion: String) async throws -> String? {
        let statement = try prepare("SELECT value FROM workout_route_anchors WHERE destination = ? AND app_version = ?")
        defer { sqlite3_finalize(statement) }
        try bindText(destination, to: statement, at: 1)
        try bindText(appVersion, to: statement, at: 2)
        guard sqlite3_step(statement) == SQLITE_ROW else { return nil }
        return columnText(statement, 0)
    }

    func saveWorkoutRouteAnchor(_ anchor: String, destination: String, appVersion: String) async throws {
        guard try loadSettings().shouldSyncWorkoutRoutes(
            destination: destination,
            appVersion: appVersion
        ) else { return }
        let statement = try prepare("INSERT INTO workout_route_anchors (destination, app_version, value) VALUES (?, ?, ?) ON CONFLICT(destination, app_version) DO UPDATE SET value = excluded.value")
        defer { sqlite3_finalize(statement) }
        try bindText(destination, to: statement, at: 1)
        try bindText(appVersion, to: statement, at: 2)
        try bindText(anchor, to: statement, at: 3)
        try stepDone(statement)
    }

    func clearWorkoutRouteAnchor(destination: String, appVersion: String) async throws {
        try deleteWorkoutRouteAnchor(destination: destination, appVersion: appVersion)
    }

    func enqueueBatch(_ batch: SyncBatch) async throws {
        try replaceSupersededRecords(with: batch.payload, destination: batch.destination, batches: [batch])
    }

    func enqueuePayloadChunks(_ payload: SyncPayload, destination: String, maxRecords: Int) throws -> [SyncBatch] {
        let batches = payload.chunked(maxRecords: maxRecords).map { SyncBatch(payload: $0, destination: destination) }
        try replaceSupersededRecords(with: payload, destination: destination, batches: batches)
        return batches
    }

    private func replaceSupersededRecords(with payload: SyncPayload, destination: String, batches: [SyncBatch]) throws {
        try Self.execute("BEGIN IMMEDIATE", db: db)
        do {
            try replaceSupersededRecordsInCurrentTransaction(with: payload, destination: destination, batches: batches)
            try Self.execute("COMMIT", db: db)
        } catch {
            try? Self.execute("ROLLBACK", db: db)
            throw error
        }
    }

    private func replaceSupersededRecordsInCurrentTransaction(
        with payload: SyncPayload, destination: String, batches: [SyncBatch]
    ) throws {
        let metricIDs = Set(payload.metrics.map(\.id))
            .union(payload.deletions.filter { $0.kind == .metric }.map(\.id))
        let workoutIDs = Set(payload.workouts.map(\.id))
            .union(payload.deletions.filter { $0.kind == .workout }.map(\.id))
        for pending in try readPendingBatches()
        where pending.payload.deviceID == payload.deviceID && pending.destination == destination {
            let remaining = pending.payload.excludingRecords(metricIDs: metricIDs, workoutIDs: workoutIDs)
            guard remaining != pending.payload else { continue }
            try deleteBatch(id: pending.id)
            if !remaining.isEmpty {
                try insertBatch(SyncBatch(payload: remaining, destination: pending.destination, createdAt: pending.createdAt))
            }
        }
        for batch in batches {
            try insertBatch(batch)
        }
    }

    private func payloadJSON(_ payload: SyncPayload) throws -> String {
        String(decoding: try PayloadJSON.encoder.encode(payload), as: UTF8.self)
    }

    private func insertBatch(_ batch: SyncBatch) throws {
        let sql = """
        INSERT INTO batches (id, payload_json, created_at, uploaded_at, attempt_count, last_error, destination)
        VALUES (?, ?, ?, ?, ?, ?, ?)
        """
        let statement = try prepare(sql)
        defer { sqlite3_finalize(statement) }
        try bindText(batch.id.uuidString, to: statement, at: 1)
        try bindText(try payloadJSON(batch.payload), to: statement, at: 2)
        sqlite3_bind_double(statement, 3, batch.createdAt.timeIntervalSince1970)
        if let uploadedAt = batch.uploadedAt {
            sqlite3_bind_double(statement, 4, uploadedAt.timeIntervalSince1970)
        } else {
            sqlite3_bind_null(statement, 4)
        }
        sqlite3_bind_int(statement, 5, Int32(batch.attemptCount))
        if let lastError = batch.lastError {
            try bindText(lastError, to: statement, at: 6)
        } else {
            sqlite3_bind_null(statement, 6)
        }
        try bindText(batch.destination, to: statement, at: 7)
        try stepDone(statement)
    }

    func pendingBatches() async throws -> [SyncBatch] {
        try readPendingBatches()
    }

    func pendingRetries(destination: String, failed: Bool, now: Date, createdBefore: Date?, limit: Int) throws -> [SyncBatch] {
        let eligibility = failed
            ? "attempt_count > 0 AND (last_attempt_at IS NULL OR last_attempt_at <= ?)"
            : "attempt_count = 0"
        let statement = try prepare("""
        SELECT id, payload_json, created_at, uploaded_at, attempt_count, last_error, destination
        FROM batches WHERE uploaded_at IS NULL AND destination = ? AND created_at < ? AND \(eligibility)
        ORDER BY attempt_count ASC, created_at ASC, rowid ASC LIMIT ?
        """)
        defer { sqlite3_finalize(statement) }
        try bindText(destination, to: statement, at: 1)
        sqlite3_bind_double(statement, 2, createdBefore?.timeIntervalSince1970 ?? .infinity)
        if failed {
            sqlite3_bind_double(statement, 3, now.addingTimeInterval(-15 * 60).timeIntervalSince1970)
        }
        sqlite3_bind_int(statement, failed ? 4 : 3, Int32(limit))
        return try readBatches(from: statement)
    }

    private func readPendingBatches(oldestFirst: Bool = false) throws -> [SyncBatch] {
        let sql = """
        SELECT id, payload_json, created_at, uploaded_at, attempt_count, last_error, destination
        FROM batches
        WHERE uploaded_at IS NULL
        ORDER BY \(oldestFirst ? "created_at ASC, rowid ASC" : "attempt_count ASC, created_at ASC, rowid ASC")
        """
        let statement = try prepare(sql)
        defer { sqlite3_finalize(statement) }
        return try readBatches(from: statement)
    }

    private func readBatches(from statement: OpaquePointer?) throws -> [SyncBatch] {
        var batches: [SyncBatch] = []
        var step = sqlite3_step(statement)
        while step == SQLITE_ROW {
            batches.append(try readBatch(from: statement))
            step = sqlite3_step(statement)
        }
        guard step == SQLITE_DONE else { throw SQLiteStoreError.statementFailed(Self.message(from: db)) }
        return batches
    }

    func splitOversizedPendingBatches(maxRecords: Int) throws {
        try normalizePendingRecords()
        for batch in try readPendingBatches() {
            let chunks = batch.payload.chunked(maxRecords: maxRecords)
            guard chunks.count > 1 else { continue }
            try Self.execute("BEGIN IMMEDIATE", db: db)
            do {
                for payload in chunks {
                    try insertBatch(SyncBatch(payload: payload, destination: batch.destination, createdAt: batch.createdAt))
                }
                try deleteBatch(id: batch.id)
                try Self.execute("COMMIT", db: db)
            } catch {
                try? Self.execute("ROLLBACK", db: db)
                throw error
            }
        }
    }

    private func normalizePendingRecords() throws {
        try Self.execute("BEGIN IMMEDIATE", db: db)
        do {
            var metricIDs: [String: Set<String>] = [:]
            var workoutIDs: [String: Set<String>] = [:]
            for batch in try readPendingBatches(oldestFirst: true).reversed() {
                // Newer records only supersede older ones bound for the same destination.
                let device = batch.payload.deviceID + "\n" + batch.destination
                let remaining = batch.payload.excludingRecords(metricIDs: metricIDs[device, default: []], workoutIDs: workoutIDs[device, default: []])
                metricIDs[device, default: []].formUnion(batch.payload.metrics.map(\.id))
                workoutIDs[device, default: []].formUnion(batch.payload.workouts.map(\.id))
                for deletion in batch.payload.deletions {
                    if deletion.kind == .metric {
                        metricIDs[device, default: []].insert(deletion.id)
                    } else {
                        workoutIDs[device, default: []].insert(deletion.id)
                    }
                }
                guard remaining != batch.payload else { continue }
                try deleteBatch(id: batch.id)
                if !remaining.isEmpty {
                    try insertBatch(SyncBatch(payload: remaining, destination: batch.destination, createdAt: batch.createdAt))
                }
            }
            try Self.execute("COMMIT", db: db)
        } catch {
            try? Self.execute("ROLLBACK", db: db)
            throw error
        }
    }

    func claimDailyMaintenance(_ key: String, now: Date, calendar: Calendar) throws -> Bool {
        let settingKey = "maintenance_\(key)_attempted_at"
        if let previous = try dateSetting(settingKey), previous >= calendar.startOfDay(for: now) {
            return false
        }
        try upsertSetting(key: settingKey, value: String(now.timeIntervalSince1970))
        return true
    }

    private func deleteBatch(id: UUID) throws {
        let statement = try prepare("DELETE FROM batches WHERE id = ?")
        defer { sqlite3_finalize(statement) }
        try bindText(id.uuidString, to: statement, at: 1)
        try stepDone(statement)
    }

    private func readWorkoutRouteBatch(id: UUID) throws -> WorkoutRouteBatch? {
        let statement = try prepare("SELECT batch_json FROM workout_route_batches WHERE id = ?")
        defer { sqlite3_finalize(statement) }
        try bindText(id.uuidString, to: statement, at: 1)
        guard sqlite3_step(statement) == SQLITE_ROW,
              let data = columnText(statement, 0).data(using: .utf8) else { return nil }
        return try PayloadJSON.decoder.decode(WorkoutRouteBatch.self, from: data)
    }

    private func routeBatchJSON(_ batch: WorkoutRouteBatch) throws -> String {
        let data = try PayloadJSON.encoder.encode(batch)
        guard let value = String(data: data, encoding: .utf8) else { throw SQLiteStoreError.encodingFailed }
        return value
    }

    private func deleteWorkoutRouteAnchor(destination: String, appVersion: String) throws {
        let statement = try prepare("DELETE FROM workout_route_anchors WHERE destination = ? AND app_version = ?")
        defer { sqlite3_finalize(statement) }
        try bindText(destination, to: statement, at: 1)
        try bindText(appVersion, to: statement, at: 2)
        try stepDone(statement)
    }

    private func deleteWorkoutRouteAnchors(destination: String) throws {
        let statement = try prepare("DELETE FROM workout_route_anchors WHERE destination = ?")
        defer { sqlite3_finalize(statement) }
        try bindText(destination, to: statement, at: 1)
        try stepDone(statement)
    }

    func markBatchUploaded(id: UUID, result: UploadResult) async throws {
        let sql = "UPDATE batches SET uploaded_at = ?, last_error = NULL WHERE id = ?"
        let statement = try prepare(sql)
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_double(statement, 1, Date().timeIntervalSince1970)
        try bindText(id.uuidString, to: statement, at: 2)
        try stepDone(statement)
    }

    func markBatchFailed(id: UUID, errorMessage: String, attemptedAt: Date) async throws {
        let sql = "UPDATE batches SET attempt_count = attempt_count + 1, last_error = ?, last_attempt_at = ? WHERE id = ?"
        let statement = try prepare(sql)
        defer { sqlite3_finalize(statement) }
        try bindText(errorMessage, to: statement, at: 1)
        sqlite3_bind_double(statement, 2, attemptedAt.timeIntervalSince1970)
        try bindText(id.uuidString, to: statement, at: 3)
        try stepDone(statement)
    }

    func appendLog(_ log: SyncLogEntry) async throws {
        let sql = "INSERT INTO logs (id, created_at, level, message) VALUES (?, ?, ?, ?)"
        let statement = try prepare(sql)
        defer { sqlite3_finalize(statement) }
        try bindText(log.id.uuidString, to: statement, at: 1)
        sqlite3_bind_double(statement, 2, log.createdAt.timeIntervalSince1970)
        try bindText(log.level.rawValue, to: statement, at: 3)
        try bindText(log.message, to: statement, at: 4)
        try stepDone(statement)
    }

    func recentLogs(limit: Int = 25) async throws -> [SyncLogEntry] {
        let sql = "SELECT id, created_at, level, message FROM logs ORDER BY created_at DESC LIMIT ?"
        let statement = try prepare(sql)
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_int(statement, 1, Int32(limit))

        var logs: [SyncLogEntry] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            guard
                let id = UUID(uuidString: columnText(statement, 0)),
                let level = SyncLogLevel(rawValue: columnText(statement, 2))
            else { continue }
            logs.append(
                SyncLogEntry(
                    id: id,
                    createdAt: Date(timeIntervalSince1970: sqlite3_column_double(statement, 1)),
                    level: level,
                    message: columnText(statement, 3)
                )
            )
        }
        return logs
    }

    func saveSyncDiagnostic(_ entry: SyncDiagnosticEntry) async throws {
        let statement = try prepare("""
        INSERT INTO sync_diagnostics (id, occurred_at, finished_at, kind, source, app_state, outcome, detail, failure_category)
        VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
        ON CONFLICT(id) DO UPDATE SET
            finished_at = excluded.finished_at,
            outcome = excluded.outcome,
            detail = excluded.detail,
            failure_category = excluded.failure_category
        """)
        defer { sqlite3_finalize(statement) }
        try bindText(entry.id.uuidString, to: statement, at: 1)
        sqlite3_bind_double(statement, 2, entry.occurredAt.timeIntervalSince1970)
        if let finishedAt = entry.finishedAt {
            sqlite3_bind_double(statement, 3, finishedAt.timeIntervalSince1970)
        } else {
            sqlite3_bind_null(statement, 3)
        }
        try bindText(entry.kind.rawValue, to: statement, at: 4)
        try bindText(entry.source.rawValue, to: statement, at: 5)
        try bindText(entry.appState.rawValue, to: statement, at: 6)
        try bindText(entry.outcome.rawValue, to: statement, at: 7)
        if let detail = entry.detail {
            try bindText(String(detail.prefix(160)), to: statement, at: 8)
        } else {
            sqlite3_bind_null(statement, 8)
        }
        if let failureCategory = entry.failureCategory {
            try bindText(failureCategory.rawValue, to: statement, at: 9)
        } else {
            sqlite3_bind_null(statement, 9)
        }
        try stepDone(statement)
        try Self.execute("""
        DELETE FROM sync_diagnostics WHERE id NOT IN (
            SELECT id FROM sync_diagnostics ORDER BY occurred_at DESC, rowid DESC LIMIT 20
        )
        """, db: db)
        if entry.isBackgroundWake,
           try latestBackgroundWakeSnapshot().map({ entry.id == $0.id || entry.occurredAt > $0.occurredAt }) ?? true {
            try saveLatestBackgroundWakeSnapshot(entry)
        }
        if let status = LastSyncStatus(entry: entry) {
            try saveLastSyncStatus(status)
        }
    }

    func latestBackgroundWake() async throws -> SyncDiagnosticEntry? {
        try latestBackgroundWakeSnapshot()
    }

    func latestFinishedSync() throws -> LastSyncStatus? {
        if let snapshot = try lastSyncStatusSnapshot() { return snapshot }
        return try recentSyncDiagnostics()
            .compactMap(LastSyncStatus.init(entry:))
            .max { $0.finishedAt < $1.finishedAt }
    }

    func recentSyncDiagnostics(limit: Int = 20) throws -> [SyncDiagnosticEntry] {
        let statement = try prepare("""
        SELECT id, occurred_at, finished_at, kind, source, app_state, outcome, detail, failure_category
        FROM sync_diagnostics ORDER BY occurred_at DESC, rowid DESC LIMIT ?
        """)
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_int(statement, 1, Int32(min(max(limit, 0), 20)))

        var entries: [SyncDiagnosticEntry] = []
        while true {
            let result = sqlite3_step(statement)
            if result == SQLITE_DONE { break }
            guard result == SQLITE_ROW else { throw SQLiteStoreError.statementFailed(Self.message(from: db)) }
            guard
                let id = UUID(uuidString: columnText(statement, 0)),
                let kind = SyncDiagnosticKind(rawValue: columnText(statement, 3)),
                let source = SyncDiagnosticSource(rawValue: columnText(statement, 4)),
                let appState = SyncDiagnosticAppState(rawValue: columnText(statement, 5)),
                let outcome = SyncDiagnosticOutcome(rawValue: columnText(statement, 6))
            else { continue }
            let finishedAt = sqlite3_column_type(statement, 2) == SQLITE_NULL
                ? nil : Date(timeIntervalSince1970: sqlite3_column_double(statement, 2))
            let detail = sqlite3_column_type(statement, 7) == SQLITE_NULL ? nil : columnText(statement, 7)
            let failureCategory = sqlite3_column_type(statement, 8) == SQLITE_NULL
                ? nil : SyncDiagnosticFailureCategory(rawValue: columnText(statement, 8))
            entries.append(SyncDiagnosticEntry(
                id: id,
                occurredAt: Date(timeIntervalSince1970: sqlite3_column_double(statement, 1)),
                finishedAt: finishedAt,
                kind: kind,
                source: source,
                appState: appState,
                outcome: outcome,
                detail: detail,
                failureCategory: failureCategory
            ))
        }
        return entries
    }

    func markUnfinishedSyncDiagnosticsInterrupted(at date: Date = Date()) async throws {
        let interruptedSync = try recentSyncDiagnostics().first { $0.kind == .sync && $0.outcome == .started }
        let statement = try prepare("""
        UPDATE sync_diagnostics SET finished_at = ?, outcome = ?, detail = ? WHERE outcome = ?
        """)
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_double(statement, 1, date.timeIntervalSince1970)
        try bindText(SyncDiagnosticOutcome.interrupted.rawValue, to: statement, at: 2)
        try bindText("App stopped before this callback finished.", to: statement, at: 3)
        try bindText(SyncDiagnosticOutcome.started.rawValue, to: statement, at: 4)
        try stepDone(statement)
        if var interruptedSync {
            interruptedSync.finishedAt = date
            interruptedSync.outcome = .interrupted
            if let status = LastSyncStatus(entry: interruptedSync) { try saveLastSyncStatus(status) }
        }
        if var latestWake = try latestBackgroundWakeSnapshot(), latestWake.outcome == .started {
            latestWake.finishedAt = date
            latestWake.outcome = .interrupted
            latestWake.detail = "App stopped before this callback finished."
            try saveLatestBackgroundWakeSnapshot(latestWake)
        }
    }

    private func lastSyncStatusSnapshot() throws -> LastSyncStatus? {
        guard let value = try selectSetting("last_sync_status") else { return nil }
        return try JSONDecoder().decode(LastSyncStatus.self, from: Data(value.utf8))
    }

    private func saveLastSyncStatus(_ status: LastSyncStatus) throws {
        if let saved = try lastSyncStatusSnapshot(), saved.finishedAt > status.finishedAt { return }
        let encoded = try JSONEncoder().encode(status)
        try upsertSetting(key: "last_sync_status", value: String(decoding: encoded, as: UTF8.self))
    }

    private func latestBackgroundWakeSnapshot() throws -> SyncDiagnosticEntry? {
        guard let value = try selectSetting("latest_background_wake"),
              let data = value.data(using: .utf8) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        return try decoder.decode(SyncDiagnosticEntry.self, from: data)
    }

    private func saveLatestBackgroundWakeSnapshot(_ entry: SyncDiagnosticEntry) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        let data = try encoder.encode(entry)
        guard let value = String(data: data, encoding: .utf8) else { throw SQLiteStoreError.encodingFailed }
        try upsertSetting(key: "latest_background_wake", value: value)
    }

    func setBackgroundRefreshSchedule(at date: Date?, error: String?) throws {
        if let date {
            try upsertSetting(key: "background_refresh_requested_at", value: String(date.timeIntervalSince1970))
        } else {
            try deleteSetting("background_refresh_requested_at")
        }
        if let error {
            try upsertSetting(key: "background_refresh_error", value: String(error.prefix(160)))
        } else {
            try deleteSetting("background_refresh_error")
        }
    }

    func backgroundRefreshSchedule() throws -> (requestedAt: Date?, error: String?) {
        (try dateSetting("background_refresh_requested_at"), try selectSetting("background_refresh_error"))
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
        return SyncStatus(
            lastSuccessfulSyncAt: try dateSetting("last_successful_sync_at"),
            lastAttemptedSyncAt: try dateSetting("last_attempted_sync_at"),
            pendingUploadCount: pending.batches + pendingRoutes.batches,
            pendingRecordCount: pending.records + pendingRoutes.records,
            lastError: try latestError()
        )
    }

    func pendingUploadCount(destination: String) throws -> Int {
        try pendingQueueCounts(destination: destination).batches + pendingWorkoutRouteQueueCounts(destination: destination).batches
    }

    /// Discards pending uploads and resets history cursors that may depend on them.
    @discardableResult
    func clearPendingBatches() throws -> (batches: Int, records: Int, workoutRouteParts: Int) {
        try settingsTransaction {
            let cleared = try pendingQueueCounts()
            try Self.execute("""
            DELETE FROM history_import_progress WHERE destination IN (
                SELECT destination FROM batches WHERE uploaded_at IS NULL
                UNION SELECT destination FROM workout_route_batches
            )
            """, db: db)
            try Self.execute("DELETE FROM batches WHERE uploaded_at IS NULL", db: db)
            let routes = try clearWorkoutRouteBatchesSync(destination: nil)
            return (cleared.batches, cleared.records, routes)
        }
    }

    private func clearPendingBatches(destination: String) throws -> (batches: Int, records: Int) {
        let cleared = try pendingQueueCounts(destination: destination)
        let statement = try prepare("DELETE FROM batches WHERE uploaded_at IS NULL AND destination = ?")
        defer { sqlite3_finalize(statement) }
        try bindText(destination, to: statement, at: 1)
        try stepDone(statement)
        return cleared
    }

    func pruneUploaded(olderThan cutoff: Date) async throws {
        let sql = "DELETE FROM batches WHERE uploaded_at IS NOT NULL AND uploaded_at < ?"
        let statement = try prepare(sql)
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_double(statement, 1, cutoff.timeIntervalSince1970)
        try stepDone(statement)
    }

    private static func defaultDatabaseURL() throws -> URL {
        let root = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("HealthSync", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root.appendingPathComponent("HealthSync.sqlite")
    }

    private static func migrate(db: OpaquePointer?) throws {
        try execute("PRAGMA journal_mode = WAL", db: db)
        try execute("CREATE TABLE IF NOT EXISTS settings (key TEXT PRIMARY KEY, value TEXT NOT NULL)", db: db)
        try execute("CREATE TABLE IF NOT EXISTS anchors (type TEXT PRIMARY KEY, value TEXT NOT NULL)", db: db)
        try execute("CREATE TABLE IF NOT EXISTS anchor_destinations (type TEXT PRIMARY KEY, destination TEXT NOT NULL)", db: db)
        try execute("""
        CREATE TABLE IF NOT EXISTS workout_route_anchors (
            destination TEXT NOT NULL,
            app_version TEXT NOT NULL,
            value TEXT NOT NULL,
            PRIMARY KEY (destination, app_version)
        )
        """, db: db)
        try execute("DELETE FROM anchors WHERE type LIKE 'workout_routes:%'", db: db)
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
        try migrateQueue(db: db)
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
        let hasFailureCategory = try tableHasColumn("sync_diagnostics", name: "failure_category", db: db)
        if !hasFailureCategory {
            try execute("ALTER TABLE sync_diagnostics ADD COLUMN failure_category TEXT", db: db)
        }
    }

    private static func tableHasColumn(_ table: String, name: String, db: OpaquePointer?) throws -> Bool {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, "PRAGMA table_info(\(table))", -1, &statement, nil) == SQLITE_OK else {
            throw SQLiteStoreError.statementFailed(message(from: db))
        }
        defer { sqlite3_finalize(statement) }
        while sqlite3_step(statement) == SQLITE_ROW {
            guard let columnName = sqlite3_column_text(statement, 1) else { continue }
            if String(cString: columnName) == name { return true }
        }
        return false
    }

    private static func migrateQueue(db: OpaquePointer?) throws {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT user_version FROM pragma_user_version", -1, &statement, nil) == SQLITE_OK,
              sqlite3_step(statement) == SQLITE_ROW else {
            sqlite3_finalize(statement)
            throw SQLiteStoreError.statementFailed(message(from: db))
        }
        let version = sqlite3_column_int(statement, 0)
        sqlite3_finalize(statement)
        guard version < 2 else { return }

        try execute("BEGIN IMMEDIATE", db: db)
        do {
            if version < 1 {
                guard sqlite3_prepare_v2(db, "SELECT 1 FROM pragma_table_info('batches') WHERE name = 'destination'", -1, &statement, nil) == SQLITE_OK else {
                    throw SQLiteStoreError.statementFailed(message(from: db))
                }
                let hasColumn = sqlite3_step(statement) == SQLITE_ROW
                sqlite3_finalize(statement)
                if !hasColumn {
                    try execute("ALTER TABLE batches ADD COLUMN destination TEXT NOT NULL DEFAULT ''", db: db)
                }
                // Queues from version zero cannot prove which credential was approved.
                try execute("DELETE FROM batches WHERE uploaded_at IS NULL", db: db)
            }
            try execute("ALTER TABLE batches ADD COLUMN last_attempt_at REAL", db: db)
            try execute("PRAGMA user_version = 2", db: db)
            try execute("COMMIT", db: db)
        } catch {
            try? execute("ROLLBACK", db: db)
            throw error
        }
    }

    private static func execute(_ sql: String, db: OpaquePointer?) throws {
        var error: UnsafeMutablePointer<Int8>?
        let status = sqlite3_exec(db, sql, nil, nil, &error)
        if status != SQLITE_OK {
            let message = error.map { String(cString: $0) } ?? message(from: db)
            sqlite3_free(error)
            throw SQLiteStoreError.statementFailed(message)
        }
    }

    private func upsertSetting(key: String, value: String) throws {
        let statement = try prepare("INSERT INTO settings (key, value) VALUES (?, ?) ON CONFLICT(key) DO UPDATE SET value = excluded.value")
        defer { sqlite3_finalize(statement) }
        try bindText(key, to: statement, at: 1)
        try bindText(value, to: statement, at: 2)
        try stepDone(statement)
    }

    private func selectSetting(_ key: String) throws -> String? {
        let statement = try prepare("SELECT value FROM settings WHERE key = ?")
        defer { sqlite3_finalize(statement) }
        try bindText(key, to: statement, at: 1)
        guard sqlite3_step(statement) == SQLITE_ROW else { return nil }
        return columnText(statement, 0)
    }

    private func deleteSetting(_ key: String) throws {
        let statement = try prepare("DELETE FROM settings WHERE key = ?")
        defer { sqlite3_finalize(statement) }
        try bindText(key, to: statement, at: 1)
        try stepDone(statement)
    }

    private func upsertAnchor(key: String, value: String) throws {
        let statement = try prepare("INSERT INTO anchors (type, value) VALUES (?, ?) ON CONFLICT(type) DO UPDATE SET value = excluded.value")
        defer { sqlite3_finalize(statement) }
        try bindText(key, to: statement, at: 1)
        try bindText(value, to: statement, at: 2)
        try stepDone(statement)
    }

    private func selectAnchor(_ key: String) throws -> String? {
        let statement = try prepare("SELECT value FROM anchors WHERE type = ?")
        defer { sqlite3_finalize(statement) }
        try bindText(key, to: statement, at: 1)
        guard sqlite3_step(statement) == SQLITE_ROW else { return nil }
        return columnText(statement, 0)
    }

    private func selectAnchorDestination(_ key: String) throws -> String? {
        let statement = try prepare("SELECT destination FROM anchor_destinations WHERE type = ?")
        defer { sqlite3_finalize(statement) }
        try bindText(key, to: statement, at: 1)
        guard sqlite3_step(statement) == SQLITE_ROW else { return nil }
        return columnText(statement, 0)
    }

    private func dateSetting(_ key: String) throws -> Date? {
        guard let value = try selectSetting(key), let interval = TimeInterval(value) else { return nil }
        return Date(timeIntervalSince1970: interval)
    }

    private func pendingQueueCounts(destination: String? = nil) throws -> (batches: Int, records: Int) {
        let destinationClause = destination == nil ? "" : " AND destination = ?"
        let statement = try prepare("""
        SELECT COUNT(*), COALESCE(SUM(
            COALESCE(json_array_length(payload_json, '$.metrics'), 0)
            + COALESCE(json_array_length(payload_json, '$.workouts'), 0)
            + COALESCE(json_array_length(payload_json, '$.deletions'), 0)
        ), 0)
        FROM batches WHERE uploaded_at IS NULL\(destinationClause)
        """)
        defer { sqlite3_finalize(statement) }
        if let destination { try bindText(destination, to: statement, at: 1) }
        guard sqlite3_step(statement) == SQLITE_ROW else {
            throw SQLiteStoreError.statementFailed(Self.message(from: db))
        }
        return (Int(sqlite3_column_int64(statement, 0)), Int(sqlite3_column_int64(statement, 1)))
    }

    private func pendingWorkoutRouteQueueCounts(destination: String? = nil) throws -> (batches: Int, records: Int) {
        let destinationClause = destination == nil ? "" : " WHERE destination = ?"
        let statement = try prepare("""
        SELECT COUNT(*), COALESCE(SUM(
            COALESCE(json_array_length(batch_json, '$.payload.points'), 0)
            + COALESCE(json_array_length(batch_json, '$.payload.deleted_route_ids'), 0)
        ), 0)
        FROM workout_route_batches\(destinationClause)
        """)
        defer { sqlite3_finalize(statement) }
        if let destination { try bindText(destination, to: statement, at: 1) }
        guard sqlite3_step(statement) == SQLITE_ROW else {
            throw SQLiteStoreError.statementFailed(Self.message(from: db))
        }
        return (Int(sqlite3_column_int64(statement, 0)), Int(sqlite3_column_int64(statement, 1)))
    }

    private func latestError() throws -> String? {
        let statement = try prepare("SELECT level, message FROM logs ORDER BY created_at DESC LIMIT 1")
        defer { sqlite3_finalize(statement) }
        guard sqlite3_step(statement) == SQLITE_ROW else { return nil }
        guard columnText(statement, 0) == SyncLogLevel.error.rawValue else { return nil }
        return columnText(statement, 1)
    }

    private func readBatch(from statement: OpaquePointer?) throws -> SyncBatch {
        let id = UUID(uuidString: columnText(statement, 0)) ?? UUID()
        let payloadData = Data(columnText(statement, 1).utf8)
        let payload = try PayloadJSON.decoder.decode(SyncPayload.self, from: payloadData)
        let createdAt = Date(timeIntervalSince1970: sqlite3_column_double(statement, 2))
        let uploadedAt = sqlite3_column_type(statement, 3) == SQLITE_NULL ? nil : Date(timeIntervalSince1970: sqlite3_column_double(statement, 3))
        let attemptCount = Int(sqlite3_column_int(statement, 4))
        let lastError = sqlite3_column_type(statement, 5) == SQLITE_NULL ? nil : columnText(statement, 5)
        return SyncBatch(
            id: id,
            payload: payload,
            destination: columnText(statement, 6),
            createdAt: createdAt,
            uploadedAt: uploadedAt,
            attemptCount: attemptCount,
            lastError: lastError
        )
    }

    private func prepare(_ sql: String) throws -> OpaquePointer? {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            throw SQLiteStoreError.statementFailed(Self.message(from: db))
        }
        return statement
    }

    private func bindText(_ value: String, to statement: OpaquePointer?, at index: Int32) throws {
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        guard sqlite3_bind_text(statement, index, value, -1, transient) == SQLITE_OK else {
            throw SQLiteStoreError.statementFailed(Self.message(from: db))
        }
    }

    private func stepDone(_ statement: OpaquePointer?) throws {
        guard sqlite3_step(statement) == SQLITE_DONE else {
            throw SQLiteStoreError.statementFailed(Self.message(from: db))
        }
    }

    private func columnText(_ statement: OpaquePointer?, _ index: Int32) -> String {
        guard let text = sqlite3_column_text(statement, index) else { return "" }
        return String(cString: text)
    }

    private static func message(from db: OpaquePointer?) -> String {
        guard let message = sqlite3_errmsg(db) else { return "Unknown SQLite error" }
        return String(cString: message)
    }
}
