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
import UIKit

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
        // HealthKit presents its sheet over the active window; asking during launch can leave it unshown.
        for _ in 0..<60 where !UIApplication.shared.connectedScenes.contains(where: { $0.activationState == .foregroundActive }) {
            try await Task.sleep(for: .milliseconds(500))
        }
        try await Task.sleep(for: .seconds(1))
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

        if let shortcutURL = env["HEALTHSYNC_DC_SHORTCUT_URL"] {
            UserDefaults.standard.set(shortcutURL, forKey: intentReportURLKey)
        }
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

    private struct DayTotals {
        var values: [String: Double] = [:]
        subscript(_ metric: String, _ day: Date) -> Double { values["\(metric)@\(day.timeIntervalSince1970)"] ?? 0 }
    }

    private static let dailyMetrics: [DailyHealthMetric] = [.steps, .activeEnergy, .restingEnergy]
    private static let metricTypes: [(String, HKQuantityTypeIdentifier, HKUnit)] = [
        ("step_count", .stepCount, .count()), ("active_energy", .activeEnergyBurned, .kilocalorie()),
        ("basal_energy", .basalEnergyBurned, .kilocalorie())
    ]

    /// Reads through the same code path as the Get Daily Health Statistics action.
    private static func intentTotals(start: Date, end: Date) async throws -> (DailyHealthStatisticsExport, DayTotals) {
        let manager = HealthKitManager()
        let export = try await DailyHealthStatisticsExport.read(
            metrics: dailyMetrics, start: start, end: end, timezone: TimeZone.current.identifier
        ) { types, start, end, calendar, dataThrough in
            try await manager.dailyStatistics(types: types, start: start, end: end, calendar: calendar, dataThrough: dataThrough)
        }
        var totals = DayTotals()
        for metric in export.metrics {
            for sample in metric.samples { totals.values["\(metric.metric)@\(sample.startAt.timeIntervalSince1970)", default: 0] += sample.value }
        }
        return (export, totals)
    }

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
        // Let launch-time work (the app-open diagnostic) finish so it isn't mistaken for a change.
        try await Task.sleep(for: .seconds(8))
        await appState.refresh()
        let uploadStateBefore = uploadState(appState)

        // 1. Exact arithmetic on two historical days that hold no data from any source.
        var quiet: (Date, Date, Date)?
        for offset in [400, 1000, 2000, 3650, 4380, 5000] {  // up to ~2012, before HealthKit existed
            let day1 = calendar.date(byAdding: .day, value: -offset, to: today)!
            let day2 = calendar.date(byAdding: .day, value: 1, to: day1)!
            let day3 = calendar.date(byAdding: .day, value: 1, to: day2)!
            if try await intentTotals(start: day1, end: day3).1.values.values.allSatisfy({ $0 == 0 }) {
                quiet = (day1, day2, day3); break
            }
        }
        guard let (day1, day2, day3) = quiet else { throw DeviceCheckError("No empty historical day pair found") }

        let fixtures: [(String, HKQuantitySample)] = [
            ("D", quantity(.stepCount, .count(), 70, start: day1.addingTimeInterval(12 * 3600), end: day1.addingTimeInterval(12 * 3600 + 600))),
            ("G", quantity(.stepCount, .count(), 20, start: day2.addingTimeInterval(-300), end: day2.addingTimeInterval(300))),
            ("A", quantity(.stepCount, .count(), 100, start: day2.addingTimeInterval(12 * 3600), end: day2.addingTimeInterval(12 * 3600 + 600))),
            ("E", quantity(.activeEnergyBurned, .kilocalorie(), 25, start: day2.addingTimeInterval(13 * 3600), end: day2.addingTimeInterval(13 * 3600 + 300))),
            ("F", quantity(.basalEnergyBurned, .kilocalorie(), 60, start: day2.addingTimeInterval(13 * 3600), end: day2.addingTimeInterval(14 * 3600))),
            // Today and yesterday: real multi-source data. B ends after the read cutoff.
            ("Y", quantity(.stepCount, .count(), 70, start: yesterday.addingTimeInterval(12 * 3600), end: yesterday.addingTimeInterval(12 * 3600 + 600))),
            ("C", quantity(.stepCount, .count(), 100, start: now.addingTimeInterval(-50 * 60), end: now.addingTimeInterval(-40 * 60))),
            ("B", quantity(.stepCount, .count(), 50, start: now.addingTimeInterval(-5 * 60), end: now.addingTimeInterval(30 * 60)))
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
            var failures: [String] = []
            func expect(_ ok: Bool, _ message: String) { if !ok { failures.append(message) } }
            func near(_ a: Double, _ b: Double) -> Bool { abs(a - b) < 0.5 }

            let (_, historical) = try await intentTotals(start: day1, end: day3)
            expect(near(historical["step_count", day1], 80), "Empty day 1 steps \(historical["step_count", day1]), expected 80 (70 + half of the midnight sample)")
            expect(near(historical["step_count", day2], 110), "Empty day 2 steps \(historical["step_count", day2]), expected 110")
            expect(near(historical["active_energy", day2], 25), "Empty day 2 active energy \(historical["active_energy", day2]), expected 25")
            expect(near(historical["basal_energy", day2], 60), "Empty day 2 resting energy \(historical["basal_energy", day2]), expected 60")

            let (export, recent) = try await intentTotals(start: yesterday, end: tomorrow)
            expect(export.dataThrough <= Date() && export.dataThrough > now.addingTimeInterval(-60), "data_through is not the read cutoff")
            expect(export.timezone == TimeZone.current.identifier, "Time zone was not preserved")
            var merged: [String: [String: Bool]] = [:]
            for (metric, id, unit) in metricTypes {
                let healthYesterday = try await mergedSum(id, unit: unit, start: yesterday, end: today, cutoff: nil)
                let healthToday = try await mergedSum(id, unit: unit, start: today, end: tomorrow, cutoff: export.dataThrough)
                let uncut = try await mergedSum(id, unit: unit, start: today, end: tomorrow, cutoff: nil)
                // Real totals are personal data: record only whether they match, never the values.
                let yesterdayMatches = near(recent[metric, yesterday], healthYesterday)
                let todayMatches = near(recent[metric, today], healthToday)
                merged[metric] = ["yesterday_matches_health": yesterdayMatches, "today_matches_health_through_cutoff": todayMatches,
                                  "future_ending_sample_excluded": uncut >= recent[metric, today] - 0.5]
                expect(yesterdayMatches, "\(metric) yesterday: intent differs from HealthKit's merged total by \(recent[metric, yesterday] - healthYesterday)")
                expect(todayMatches, "\(metric) today: intent differs from HealthKit's merged total through the cutoff by \(recent[metric, today] - healthToday)")
            }

            // The Shortcuts action itself must run without touching upload state.
            var intent = ExportDailyHealthStatisticsIntent()
            intent.metrics = dailyMetrics
            intent.start = yesterday
            intent.end = tomorrow
            intent.timezone = ""
            _ = try await intent.perform()
            await appState.refresh()
            let uploadStateAfter = uploadState(appState)
            let changed = uploadStateAfter.keys.filter { uploadStateAfter[$0] != uploadStateBefore[$0] }.sorted()
            expect(changed.isEmpty, "Upload state changed while reading statistics: \(changed.map { "\($0): \(uploadStateBefore[$0] ?? "") → \(uploadStateAfter[$0] ?? "")" })")

            let removed = try await removeFixtures()["removed"]
            if !failures.isEmpty { throw DeviceCheckError(failures.joined(separator: "; ")) }
            return [
                "fixtures_saved": saved, "fixtures_removed": removed ?? NSNull(),
                "cutoff_probe": saved.contains("B") ? "saved; excluded from today's total" : "HealthKit refused a future-ending sample",
                "empty_days": ["day1_steps": historical["step_count", day1], "day2_steps": historical["step_count", day2],
                               "day2_active": historical["active_energy", day2], "day2_resting": historical["basal_energy", day2]],
                "merged_comparison": merged, "timezone": export.timezone
            ]
        } catch {
            _ = try? await removeFixtures()
            throw error
        }
    }

    private static func uploadState(_ appState: AppState) -> [String: String] {
        [
            "pending_batches": "\(appState.status.pendingUploadCount)",
            "pending_records": "\(appState.status.pendingRecordCount)",
            "last_success": "\(appState.status.lastSuccessfulSyncAt?.timeIntervalSince1970 ?? 0)",
            "last_attempt": "\(appState.status.lastAttemptedSyncAt?.timeIntervalSince1970 ?? 0)",
            "latest_sync_diagnostic": appState.syncDiagnostics.first { $0.kind == .sync }
                .map { "\($0.id.uuidString.prefix(8)) source=\($0.source.rawValue) outcome=\($0.outcome.rawValue)" } ?? "none"
        ]
    }

    /// HealthKit's merged (source-deduplicated) total for one local day, as the Health app shows it.
    /// With a cutoff, only samples that end by the cutoff count, matching the action's "data through" rule.
    private static func mergedSum(_ id: HKQuantityTypeIdentifier, unit: HKUnit, start: Date, end: Date, cutoff: Date?) async throws -> Double {
        var predicate: NSPredicate?
        if let cutoff {
            predicate = NSCompoundPredicate(andPredicateWithSubpredicates: [
                HKQuery.predicateForSamples(withStart: start, end: cutoff, options: []),
                HKQuery.predicateForSamples(withStart: nil, end: cutoff, options: [.strictEndDate])
            ])
        }
        return try await withCheckedThrowingContinuation { continuation in
            let query = HKStatisticsCollectionQuery(
                quantityType: HKQuantityType(id), quantitySamplePredicate: predicate, options: .cumulativeSum,
                anchorDate: start, intervalComponents: DateComponents(day: 1)
            )
            query.initialResultsHandler = { _, collection, error in
                if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume(returning: collection?.statistics(for: start)?.sumQuantity()?.doubleValue(for: unit) ?? 0)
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

    private static let intentReportURLKey = "HealthSyncDeviceCheckIntentReportURL"

    /// Shortcuts runs App Intents without the script's launch environment, so `configure` stores where
    /// intent outcomes go. Reports the outcome text and whether HealthSync was in the foreground.
    static func reportIntent(_ intent: String, message: String) async {
        guard let url = UserDefaults.standard.string(forKey: intentReportURLKey) else { return }
        let appState: String = switch UIApplication.shared.applicationState {
        case .active: "foreground"
        case .inactive: "inactive"
        case .background: "background"
        @unknown default: "unknown"
        }
        await post(["intent": intent, "message": message, "app_state": appState, "at": iso(Date())],
                   env: ["HEALTHSYNC_DC_RESULT_URL": url])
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
