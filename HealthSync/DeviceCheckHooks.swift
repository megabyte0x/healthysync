#if HEALTHSYNC_DEVICE_CHECKS
// Physical-iPhone release checks driven by scripts/device-checks/healthsync_device_checks.py.
//
// Compiled only when the build sets the HEALTHSYNC_DEVICE_CHECKS Swift condition, which the
// device-check script passes on the xcodebuild command line. App Store and TestFlight builds
// never contain this file's code.
//
// The script launches the app with HEALTHSYNC_DC_* environment variables. Each action writes a
// sanitized JSON result to Documents/DeviceChecks/<run>/<index>-<action>.json, which the script
// copies off the device. Results never contain health values other than synthetic fixture totals,
// tokens, endpoints, coordinates, or HealthKit identifiers.
import CoreLocation
import Foundation
import HealthKit

@MainActor
enum DeviceCheckHooks {
    static let tagKey = "HealthSyncDeviceCheck"

    static func runIfRequested(_ appState: AppState) {
        let env = ProcessInfo.processInfo.environment
        guard let list = env["HEALTHSYNC_DC_ACTIONS"], !list.isEmpty else { return }
        let runID = env["HEALTHSYNC_DC_RUN_ID"] ?? "adhoc"
        let actions = list.split(separator: ",").map { String($0).trimmingCharacters(in: .whitespaces) }
        Task { @MainActor in
            await appState.bootstrap()
            for (index, action) in actions.enumerated() {
                let name = "\(index)-\(action)"
                let started = Date()
                write(runID: runID, name: name, ["action": action, "status": "running", "started_at": iso(started)])
                var result: [String: Any]
                do {
                    result = try await perform(action, env: env, appState: appState)
                    result["status"] = "passed"
                } catch {
                    result = ["status": "failed", "error": String(describing: error)]
                }
                result["action"] = action
                result["started_at"] = iso(started)
                result["finished_at"] = iso(Date())
                write(runID: runID, name: name, result)
                await post(result, env: env)
                if result["status"] as? String != "passed" { break }
            }
        }
    }

    // MARK: - Actions

    private static func perform(_ action: String, env: [String: String], appState: AppState) async throws -> [String: Any] {
        switch action {
        case "grant-fixture-access": return try await grantFixtureAccess()
        case "configure": return try await configure(env: env, appState: appState)
        case "initial-import": return try await initialImport(appState: appState)
        case "seed-step-sample": return try await seedStepSample(env: env)
        case "daily-stats": return try await dailyStatistics(appState: appState)
        case "seed-route-fixture": return try await seedRouteFixture()
        case "historical-sync": return try await historicalSync(env: env, appState: appState)
        case "sync-now-in-process": return await syncNowInProcess(appState: appState)
        case "remove-fixtures": return try await removeFixtures()
        case "report-state": return await reportState(appState: appState)
        default: throw DeviceCheckError("Unknown action \(action)")
        }
    }

    private static let healthStore = HKHealthStore()
    private static let fixtureShareTypes: Set<HKSampleType> = [
        HKQuantityType(.stepCount), HKQuantityType(.activeEnergyBurned), HKQuantityType(.basalEnergyBurned),
        HKObjectType.workoutType(), HKSeriesType.workoutRoute()
    ]

    /// Requests write access for synthetic fixtures plus read access for the checked types, routes included.
    /// HealthKit shows its sheet only for undetermined types; the consent UI test or the operator taps it.
    private static func grantFixtureAccess() async throws -> [String: Any] {
        let read = HealthKitTypeRegistry.readTypes(
            for: [.stepCount, .activeEnergy, .basalEnergy, .workouts], includeWorkoutRoutes: true
        ).union(fixtureShareTypes)
        try await healthStore.requestAuthorization(toShare: fixtureShareTypes, read: read)
        let denied = fixtureShareTypes.filter { healthStore.authorizationStatus(for: $0) != .sharingAuthorized }
        guard denied.isEmpty else {
            throw DeviceCheckError("Fixture write access is not granted for \(denied.map(\.identifier).sorted())")
        }
        return ["fixture_write_types": fixtureShareTypes.count]
    }

    private static func configure(env: [String: String], appState: AppState) async throws -> [String: Any] {
        guard let url = env["HEALTHSYNC_DC_BACKEND_URL"], let token = env["HEALTHSYNC_DC_TOKEN"] else {
            throw DeviceCheckError("HEALTHSYNC_DC_BACKEND_URL and HEALTHSYNC_DC_TOKEN are required")
        }
        let types = Set((env["HEALTHSYNC_DC_TYPES"] ?? "step_count").split(separator: ",").compactMap {
            HealthDataType(rawValue: String($0))
        })
        guard let frequency = SyncFrequency(rawValue: env["HEALTHSYNC_DC_FREQUENCY"] ?? "manualOnly") else {
            throw DeviceCheckError("Unknown HEALTHSYNC_DC_FREQUENCY")
        }
        let routes = env["HEALTHSYNC_DC_ROUTES"] == "1"
        let syncOnOpen = env["HEALTHSYNC_DC_SYNC_ON_OPEN"] == "1"

        appState.lastError = nil
        // The same entry point as Settings > Use my backend: it sends one zero-record connection test.
        guard await appState.useOwnBackend(backendURL: url, tokenDraft: token) else {
            throw DeviceCheckError("Destination was not saved: \(appState.lastError ?? "unknown error")")
        }
        for type in HealthDataType.allCases { appState.set(type: type, enabled: types.contains(type)) }
        appState.settings.includeWorkoutRoutes = routes
        // The same entry point as Settings > Save selection.
        await appState.connectAppleHealth()
        if let error = appState.lastError { throw DeviceCheckError("Save selection failed: \(error)") }
        await appState.setSyncFrequency(frequency)
        await appState.setSyncOnOpenEnabled(syncOnOpen)

        let settings = appState.settings
        guard settings.storageMode == .customBackend, settings.selectedTypes == types,
              settings.includeWorkoutRoutes == routes, settings.syncFrequency == frequency,
              settings.syncOnOpenEnabled == syncOnOpen else {
            throw DeviceCheckError("Saved settings do not match the requested configuration")
        }
        return [
            "types": types.map(\.rawValue).sorted(), "routes": routes,
            "frequency": frequency.rawValue, "sync_on_open": syncOnOpen
        ]
    }

    private static func initialImport(appState: AppState) async throws -> [String: Any] {
        let offered = appState.shouldOfferInitialImport
        if offered { await appState.startInitialImport() }
        if appState.shouldOfferInitialImport {
            throw DeviceCheckError("Initial import did not finish: \(appState.lastError ?? "unknown error")")
        }
        return ["ran": offered, "pending_batches": appState.status.pendingUploadCount]
    }

    private static func seedStepSample(env: [String: String]) async throws -> [String: Any] {
        let delay = Double(env["HEALTHSYNC_DC_SEED_DELAY"] ?? "0") ?? 0
        if delay > 0 { try await Task.sleep(for: .seconds(delay)) }
        let end = Date()
        let sample = quantity(.stepCount, .count(), 17, start: end.addingTimeInterval(-60), end: end)
        try await healthStore.save(sample)
        return ["seeded_at": iso(end), "steps": 17]
    }

    // MARK: MEG-80 daily statistics

    private static func dailyStatistics(appState: AppState) async throws -> [String: Any] {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        let now = Date()
        let today = calendar.startOfDay(for: now)
        guard now.timeIntervalSince(today) >= 60 * 60 else {
            throw DeviceCheckError("Run after 01:00 local time so every fixture lands on the intended day")
        }
        let yesterday = calendar.date(byAdding: .day, value: -1, to: today)!
        let tomorrow = calendar.date(byAdding: .day, value: 1, to: today)!
        let metrics: [DailyHealthMetric] = [.steps, .activeEnergy, .restingEnergy]
        await appState.refresh()
        let uploadStateBefore = uploadState(appState)

        func read() async throws -> DailyHealthStatisticsExport {
            let manager = HealthKitManager()
            return try await DailyHealthStatisticsExport.read(
                metrics: metrics, start: yesterday, end: tomorrow, timezone: TimeZone.current.identifier
            ) { types, start, end, calendar, dataThrough in
                try await manager.dailyStatistics(types: types, start: start, end: end, calendar: calendar, dataThrough: dataThrough)
            }
        }
        func totals(_ export: DailyHealthStatisticsExport) -> [String: Double] {
            var out: [String: Double] = [:]
            for metric in export.metrics {
                for sample in metric.samples {
                    let day = sample.startAt == yesterday ? "yesterday" : (sample.startAt == today ? "today" : "other")
                    out["\(metric.metric).\(day)", default: 0] += sample.value
                }
            }
            return out
        }

        let before = totals(try await read())
        // Synthetic fixtures. B ends after the read cutoff and must be excluded; G crosses midnight.
        let fixtures: [(String, HKQuantitySample)] = [
            ("A", quantity(.stepCount, .count(), 100, start: now.addingTimeInterval(-50 * 60), end: now.addingTimeInterval(-40 * 60))),
            ("B", quantity(.stepCount, .count(), 50, start: now.addingTimeInterval(-5 * 60), end: now.addingTimeInterval(30 * 60))),
            ("D", quantity(.stepCount, .count(), 70, start: yesterday.addingTimeInterval(12 * 3600), end: yesterday.addingTimeInterval(12 * 3600 + 600))),
            ("G", quantity(.stepCount, .count(), 20, start: today.addingTimeInterval(-300), end: today.addingTimeInterval(300))),
            ("E", quantity(.activeEnergyBurned, .kilocalorie(), 25, start: now.addingTimeInterval(-50 * 60), end: now.addingTimeInterval(-45 * 60))),
            ("F", quantity(.basalEnergyBurned, .kilocalorie(), 60, start: now.addingTimeInterval(-50 * 60), end: now.addingTimeInterval(-20 * 60)))
        ]
        var saved: [String] = []
        for (label, sample) in fixtures {
            do {
                try await healthStore.save(sample)
                saved.append(label)
            } catch {
                if label != "B" { throw error } // HealthKit may refuse a future end date; that skips only the cutoff probe.
            }
        }
        do {
            var result = try await verifyDailyStatistics(
                appState: appState, read: read, totals: totals, before: before,
                now: now, yesterday: yesterday, today: today, tomorrow: tomorrow,
                metrics: metrics, uploadStateBefore: uploadStateBefore
            )
            result["fixtures_saved"] = saved
            result["cutoff_probe"] = saved.contains("B") ? "saved and excluded" : "HealthKit refused a future-ending sample"
            result["fixtures_removed"] = try await removeFixtures()["removed"]
            return result
        } catch {
            _ = try? await removeFixtures()
            throw error
        }
    }

    private static func verifyDailyStatistics(
        appState: AppState,
        read: () async throws -> DailyHealthStatisticsExport,
        totals: (DailyHealthStatisticsExport) -> [String: Double],
        before: [String: Double], now: Date, yesterday: Date, today: Date, tomorrow: Date,
        metrics: [DailyHealthMetric], uploadStateBefore: [String]
    ) async throws -> [String: Any] {
        let export = try await read()
        let after = totals(export)
        func delta(_ key: String) -> Double { (after[key] ?? 0) - (before[key] ?? 0) }
        let stepsToday = delta("step_count.today"), stepsYesterday = delta("step_count.yesterday")
        var failures: [String] = []
        func expect(_ ok: Bool, _ message: String) { if !ok { failures.append(message) } }
        expect(abs(stepsToday + stepsYesterday - 190) < 0.5,
               "Steps across both days changed by \(stepsToday + stepsYesterday), expected 190 (B excluded, G counted once)")
        expect(stepsToday >= 99.5 && stepsToday <= 120.5, "Today's steps changed by \(stepsToday), expected 100...120")
        expect(stepsYesterday >= 69.5 && stepsYesterday <= 90.5, "Yesterday's steps changed by \(stepsYesterday), expected 70...90")
        expect(abs(delta("active_energy.today") - 25) < 0.5, "Today's active energy changed by \(delta("active_energy.today")), expected 25")
        expect(abs(delta("basal_energy.today") - 60) < 0.5, "Today's resting energy changed by \(delta("basal_energy.today")), expected 60")
        expect(delta("step_count.other") == 0, "Steps appeared outside the requested days")
        expect(export.dataThrough <= Date() && export.dataThrough > now.addingTimeInterval(-60), "data_through is not the read cutoff")
        expect(export.timezone == TimeZone.current.identifier, "Time zone was not preserved")

        // Health-app-equivalent totals: HealthKit's merged statistic for the complete day (all sources).
        let healthYesterday = try await statisticSum(.stepCount, unit: .count(), start: yesterday, end: today)
        let intentYesterday = after["step_count.yesterday"] ?? 0
        expect(abs(healthYesterday - intentYesterday) < 0.5,
               "Yesterday's intent steps \(intentYesterday) differ from HealthKit's merged total \(healthYesterday)")

        // The Shortcuts action itself must run without touching upload state.
        var intent = ExportDailyHealthStatisticsIntent()
        intent.metrics = metrics
        intent.start = yesterday
        intent.end = tomorrow
        intent.timezone = ""
        _ = try await intent.perform()

        await appState.refresh()
        expect(uploadState(appState) == uploadStateBefore, "Upload state changed while reading statistics")

        if !failures.isEmpty { throw DeviceCheckError(failures.joined(separator: "; ")) }
        return [
            "steps_delta": ["yesterday": stepsYesterday, "today": stepsToday],
            "energy_delta": ["active_today": delta("active_energy.today"), "resting_today": delta("basal_energy.today")],
            "yesterday_steps": ["intent": intentYesterday, "healthkit_merged": healthYesterday],
            "timezone": export.timezone
        ]
    }

    private static func uploadState(_ appState: AppState) -> [String] {
        [
            "\(appState.status.pendingUploadCount)", "\(appState.status.pendingRecordCount)",
            "\(appState.status.lastSuccessfulSyncAt?.timeIntervalSince1970 ?? 0)",
            "\(appState.status.lastAttemptedSyncAt?.timeIntervalSince1970 ?? 0)",
            "\(appState.syncDiagnostics.first?.id.uuidString ?? "none")"
        ]
    }

    /// The Health app's daily total: HealthKit's merged, source-deduplicated statistic for one day bucket,
    /// with samples that cross midnight split across days.
    private static func statisticSum(_ id: HKQuantityTypeIdentifier, unit: HKUnit, start: Date, end: Date) async throws -> Double {
        try await withCheckedThrowingContinuation { continuation in
            let query = HKStatisticsCollectionQuery(
                quantityType: HKQuantityType(id), quantitySamplePredicate: nil, options: .cumulativeSum,
                anchorDate: start, intervalComponents: DateComponents(day: 1)
            )
            query.initialResultsHandler = { _, collection, error in
                if let error {
                    continuation.resume(throwing: error)
                } else {
                    let stats = collection?.statistics(for: start)
                    continuation.resume(returning: stats?.sumQuantity()?.doubleValue(for: unit) ?? 0)
                }
            }
            healthStore.execute(query)
        }
    }

    // MARK: MEG-84 route fixture

    private static func seedRouteFixture() async throws -> [String: Any] {
        guard try await taggedWorkouts().isEmpty else {
            throw DeviceCheckError("A fixture workout already exists. Remove fixtures before seeding again.")
        }
        let now = Date()
        let calendar = Calendar.current
        var start = now.addingTimeInterval(-2 * 3600)
        if !calendar.isDate(start, inSameDayAs: now) { start = now.addingTimeInterval(-10 * 60) }
        let end = start.addingTimeInterval(90)

        let configuration = HKWorkoutConfiguration()
        configuration.activityType = .walking
        configuration.locationType = .outdoor
        let builder = HKWorkoutBuilder(healthStore: healthStore, configuration: configuration, device: .local())
        try await builder.beginCollection(at: start)
        try await builder.addMetadata([tagKey: "route-fixture"])
        try await builder.endCollection(at: end)
        guard let workout = try await builder.finishWorkout() else { throw DeviceCheckError("Workout was not saved") }

        // Synthetic points near 0°N 0°E at 20-second intervals: never a real location.
        let routeBuilder = HKWorkoutRouteBuilder(healthStore: healthStore, device: .local())
        let points = (0..<4).map { index in
            CLLocation(
                coordinate: CLLocationCoordinate2D(latitude: 0.0001 * Double(index), longitude: 0.0001 * Double(index)),
                altitude: 0, horizontalAccuracy: 5, verticalAccuracy: 5,
                timestamp: start.addingTimeInterval(20 * Double(index))
            )
        }
        try await routeBuilder.insertRouteData(points)
        _ = try await routeBuilder.finishRoute(with: workout, metadata: [tagKey: "route-fixture"])

        let workouts = try await taggedWorkouts()
        let routes = try await routes(for: workout)
        var pointCount = 0
        if let route = routes.first { pointCount = try await routePointCount(route) }
        guard workouts.count == 1, routes.count == 1, pointCount == 4 else {
            throw DeviceCheckError("Fixture readback found \(workouts.count) workouts, \(routes.count) routes, \(pointCount) points")
        }
        let day = calendar.startOfDay(for: start)
        return [
            "workouts": 1, "routes": 1, "points": 4,
            "local_day_start": iso(day), "local_day_end": iso(calendar.date(byAdding: .day, value: 1, to: day)!)
        ]
    }

    private static func taggedWorkouts() async throws -> [HKWorkout] {
        try await samples(of: .workoutType(), predicate: HKQuery.predicateForObjects(withMetadataKey: tagKey)) as? [HKWorkout] ?? []
    }

    private static func routes(for workout: HKWorkout) async throws -> [HKWorkoutRoute] {
        try await samples(of: HKSeriesType.workoutRoute(), predicate: HKQuery.predicateForObjects(from: workout)) as? [HKWorkoutRoute] ?? []
    }

    private static func samples(of type: HKSampleType, predicate: NSPredicate) async throws -> [HKSample] {
        try await withCheckedThrowingContinuation { continuation in
            let query = HKSampleQuery(sampleType: type, predicate: predicate, limit: HKObjectQueryNoLimit, sortDescriptors: nil) { _, samples, error in
                if let error { continuation.resume(throwing: error) } else { continuation.resume(returning: samples ?? []) }
            }
            healthStore.execute(query)
        }
    }

    private static func routePointCount(_ route: HKWorkoutRoute) async throws -> Int {
        try await withCheckedThrowingContinuation { continuation in
            var count = 0
            let query = HKWorkoutRouteQuery(route: route) { _, locations, done, error in
                if let error { continuation.resume(throwing: error); return }
                count += locations?.count ?? 0
                if done { continuation.resume(returning: count) }
            }
            healthStore.execute(query)
        }
    }

    private static func historicalSync(env: [String: String], appState: AppState) async throws -> [String: Any] {
        let formatter = ISO8601DateFormatter()
        guard let start = env["HEALTHSYNC_DC_RANGE_START"].flatMap(formatter.date(from:)),
              let end = env["HEALTHSYNC_DC_RANGE_END"].flatMap(formatter.date(from:)) else {
            throw DeviceCheckError("HEALTHSYNC_DC_RANGE_START and HEALTHSYNC_DC_RANGE_END are required")
        }
        appState.lastError = nil
        await appState.backfill(start: start, end: end)
        if let error = appState.backfillError ?? appState.lastError {
            throw DeviceCheckError("Historical sync failed: \(error)")
        }
        return ["feedback": appState.actionFeedback?.message ?? "", "includes_routes": appState.settings.includeWorkoutRoutes]
    }

    private static func syncNowInProcess(appState: AppState) async -> [String: Any] {
        let outcome = await appState.syncNow(requiresReadableHealthData: true)
        return ["outcome": outcome.dialogMessage, "note": "In-process call, not a Shortcuts invocation"]
    }

    private static func removeFixtures() async throws -> [String: Any] {
        var removed: [String: Int] = [:]
        let predicate = HKQuery.predicateForObjects(withMetadataKey: tagKey)
        // Routes first: deleting a workout leaves its route orphaned otherwise.
        for type in [HKSeriesType.workoutRoute(), .workoutType(), HKQuantityType(.stepCount),
                     HKQuantityType(.activeEnergyBurned), HKQuantityType(.basalEnergyBurned)] as [HKObjectType] {
            let count: Int = try await withCheckedThrowingContinuation { continuation in
                healthStore.deleteObjects(of: type, predicate: predicate) { _, count, error in
                    if let error { continuation.resume(throwing: error) } else { continuation.resume(returning: count) }
                }
            }
            removed[type.identifier.replacingOccurrences(of: "HKQuantityTypeIdentifier", with: "")
                .replacingOccurrences(of: "HKWorkoutTypeIdentifier", with: "Workout")
                .replacingOccurrences(of: "HKWorkoutRouteTypeIdentifier", with: "WorkoutRoute")] = count
        }
        return ["removed": removed]
    }

    // MARK: State report

    private static func reportState(appState: AppState) async -> [String: Any] {
        await appState.refresh()
        let settings = appState.settings
        let lastStatus = try? await appState.lastSyncStatus()
        return [
            "settings": [
                "storage_mode": settings.storageMode.map { "\($0)" } ?? "none",
                "types": settings.selectedTypes.map(\.rawValue).sorted(),
                "frequency": settings.syncFrequency.rawValue,
                "sync_on_open": settings.syncOnOpenEnabled,
                "routes": settings.includeWorkoutRoutes
            ],
            "status": [
                "pending_batches": appState.status.pendingUploadCount,
                "last_success": appState.status.lastSuccessfulSyncAt.map(iso) ?? NSNull(),
                "last_attempt": appState.status.lastAttemptedSyncAt.map(iso) ?? NSNull()
            ],
            "last_background_wake": appState.lastBackgroundWake.map(describe) ?? NSNull(),
            "scheduled_background_refresh_at": appState.scheduledBackgroundRefreshAt.map(iso) ?? NSNull(),
            "background_schedule_error": appState.backgroundScheduleError ?? NSNull(),
            "last_sync_status": lastStatus.map { ["finished_at": iso($0.finishedAt), "outcome": $0.outcome.rawValue] } ?? NSNull(),
            "last_sync_status_message": LastSyncStatusIntent.statusMessage(for: lastStatus),
            "diagnostics": appState.syncDiagnostics.prefix(30).map(describe)
        ]
    }

    private static func describe(_ entry: SyncDiagnosticEntry) -> [String: Any] {
        [
            "occurred_at": iso(entry.occurredAt), "finished_at": entry.finishedAt.map(iso) ?? NSNull(),
            "kind": "\(entry.kind)", "source": entry.source.rawValue, "app_state": "\(entry.appState)",
            "outcome": entry.outcome.rawValue, "failure": entry.failureCategory.map { "\($0)" } ?? NSNull()
        ]
    }

    // MARK: Helpers

    private static func quantity(_ id: HKQuantityTypeIdentifier, _ unit: HKUnit, _ value: Double, start: Date, end: Date) -> HKQuantitySample {
        HKQuantitySample(type: HKQuantityType(id), quantity: HKQuantity(unit: unit, doubleValue: value),
                         start: start, end: end, metadata: [tagKey: "fixture"])
    }

    private static func iso(_ date: Date) -> String {
        ISO8601DateFormatter().string(from: date)
    }

    /// Sends the sanitized result to the device-check receiver on the Mac, when one is configured.
    private static func post(_ object: [String: Any], env: [String: String]) async {
        guard let url = env["HEALTHSYNC_DC_RESULT_URL"].flatMap(URL.init(string:)),
              let body = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]) else { return }
        var request = URLRequest(url: url, timeoutInterval: 15)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        for _ in 0..<5 {
            if let (_, response) = try? await URLSession.shared.upload(for: request, from: body),
               (response as? HTTPURLResponse)?.statusCode == 200 { return }
            try? await Task.sleep(for: .seconds(3))
        }
    }

    private static func write(runID: String, name: String, _ object: [String: Any]) {
        let fileManager = FileManager.default
        guard let documents = fileManager.urls(for: .documentDirectory, in: .userDomainMask).first else { return }
        let directory = documents.appendingPathComponent("DeviceChecks").appendingPathComponent(runID)
        try? fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys]) else { return }
        try? data.write(to: directory.appendingPathComponent("\(name).json"), options: .atomic)
    }
}

struct DeviceCheckError: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}
#endif
