import Foundation
import CryptoKit
import BackgroundTasks
import HealthKit
import SwiftUI
import UIKit

@MainActor
struct BackgroundSyncScheduler {
    static let taskIdentifier = "com.megabyte0x.HealthSync.background-sync"

    func scheduleIfNeeded(for frequency: SyncFrequency, now: Date = Date()) async throws -> Date? {
        guard let earliestBeginDate = BackgroundSyncSchedule.earliestBeginDate(for: frequency, now: now) else {
            return nil
        }

        let pending = await BGTaskScheduler.shared.pendingTaskRequests()
        try Task.checkCancellation()
        if let request = pending.first(where: { $0.identifier == Self.taskIdentifier }),
           (request.earliestBeginDate ?? .distantPast) <= earliestBeginDate {
            return request.earliestBeginDate
        }

        let request = BGAppRefreshTaskRequest(identifier: Self.taskIdentifier)
        request.earliestBeginDate = earliestBeginDate
        try BGTaskScheduler.shared.submit(request)
        return earliestBeginDate
    }

    func pendingRequestDate() async -> Date? {
        let pending = await BGTaskScheduler.shared.pendingTaskRequests()
        return pending.first(where: { $0.identifier == Self.taskIdentifier })?.earliestBeginDate
    }

    func cancel() {
        BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: Self.taskIdentifier)
    }
}

enum HealthSyncUserMessages {
    static let noNewSamplesFound = "No new Apple Health samples found."
    static let noSamplesFoundForDateRange = "No Apple Health samples found for this date range."

    static func displayLogMessage(_ message: String) -> String {
        message
            .replacingOccurrences(of: "No new HealthKit samples found.", with: noNewSamplesFound)
            .replacingOccurrences(of: "No HealthKit samples found for this date range.", with: noSamplesFoundForDateRange)
    }
}

struct HealthActionFeedback: Equatable {
    enum Kind: Equatable {
        case success
        case info
        case error
    }

    let kind: Kind
    let message: String

    static let permissionRequested = HealthActionFeedback(
        kind: .success,
        message: "Health access request completed. You can change access at any time in iPhone Settings."
    )
    static let noSamples = HealthActionFeedback(
        kind: .info,
        message: "No health samples were found for the last 24 hours."
    )
    static let syncCompleted = HealthActionFeedback(
        kind: .success,
        message: "The last 24 hours were synced successfully."
    )
    static let syncStopped = HealthActionFeedback(
        kind: .info,
        message: "Sync stopped. Unsent records stay in the pending queue. To pause all automatic sync, turn off Background Sync and Sync when I open the app separately in Settings."
    )

    static func failure(_ message: String) -> HealthActionFeedback {
        HealthActionFeedback(kind: .error, message: message)
    }
}

enum DevelopmentKeychainBypass {
    static var isEnabled: Bool {
        #if DEBUG
        true
        #else
        false
        #endif
    }

    static func hasStoredToken(readProductionTokenState: () throws -> Bool) throws -> Bool {
        guard !isEnabled else { return true }
        return try readProductionTokenState()
    }

    static func hostedAgentToken(readProductionToken: () throws -> String?) throws -> String {
        guard !isEnabled else { return "" }
        return try readProductionToken() ?? ""
    }
}

enum BusyOperation {
    enum Result: Equatable {
        case skipped
        case completed
        case failed(SyncDiagnosticFailureCategory)
        case interrupted
    }

    static func canStart(isBusy: Bool) -> Bool {
        !isBusy
    }

    static func shouldRerunPendingSync(hasWaiters: Bool, stopRequested: Bool) -> Bool {
        hasWaiters && !stopRequested
    }
}

enum BackfillSyncError: LocalizedError, Equatable {
    case uploadFailed(String)
    case categorizedUploadFailed(SyncDiagnosticFailureCategory)

    var errorDescription: String? {
        switch self {
        case let .uploadFailed(message):
            message
        case let .categorizedUploadFailed(category):
            category.userMessage
        }
    }
}

enum BackfillResumeError: LocalizedError {
    case destinationChanged
    case selectedTypesChanged
    case workoutRouteSelectionChanged

    var errorDescription: String? {
        switch self {
        case .destinationChanged:
            "Restore the storage destination used by this historical sync before resuming."
        case .selectedTypesChanged:
            "Restore the selected Health data types used by this historical sync before resuming."
        case .workoutRouteSelectionChanged:
            "The workout route selection changed. Start a new historical sync with the current settings."
        }
    }
}

enum BackfillSync {
    private static let maxRecordsPerUpload = 100

    static func chunks(start: Date, end: Date, calendar: Calendar = .current) -> [SyncDateRange] {
        guard end > start else { return [] }

        var ranges: [SyncDateRange] = []
        var cursor = start
        while cursor < end {
            // Each interior boundary is a local midnight so a daily ID belongs to only one chunk.
            let day = calendar.startOfDay(for: cursor)
            guard let boundary = calendar.date(byAdding: .day, value: 30, to: day), boundary > cursor else { return [] }
            let next = min(boundary, end)
            ranges.append(SyncDateRange(start: cursor, end: next))
            cursor = next
        }
        return ranges
    }

    static func validateUpload(_ result: SyncRunResult) throws {
        try validateNoUploadFailures(result)
        guard result.uploadedCount > 0 else {
            throw BackfillSyncError.uploadFailed("Upload is still queued. Retry after the current sync finishes.")
        }
    }

    static func validateNoUploadFailures(_ result: SyncRunResult) throws {
        guard result.failedCount > 0 else { return }
        if let category = result.failureCategory {
            throw BackfillSyncError.categorizedUploadFailed(category)
        }
        throw BackfillSyncError.uploadFailed(result.lastFailure ?? result.messages.last ?? "Upload failed.")
    }

    static func shouldUpload(_ payload: SyncPayload) -> Bool {
        !payload.isEmpty
    }

    static func uploadPayloads(for payload: SyncPayload) -> [SyncPayload] {
        payload.chunked(maxRecords: maxRecordsPerUpload)
    }
}

enum ForegroundSyncKind {
    case historical
    case initialImport
}

enum SyncIncrementalOutcome: Equatable {
    case completed(hasData: Bool)
    case failed(SyncDiagnosticFailureCategory)
    case interrupted
    case skipped

    var succeeded: Bool {
        if case .completed = self { return true }
        return false
    }
}

struct SyncDiagnosticCompletion: Equatable {
    let outcome: SyncDiagnosticOutcome
    let detail: String?
    let failureCategory: SyncDiagnosticFailureCategory?

    init(syncOutcome: SyncIncrementalOutcome, wasCoalesced: Bool) {
        let coalescedDetail = "This callback was coalesced with an active sync."
        switch syncOutcome {
        case .completed(hasData: true):
            outcome = .completed
            detail = wasCoalesced ? coalescedDetail : nil
            failureCategory = nil
        case .completed(hasData: false):
            outcome = .noData
            detail = wasCoalesced
                ? "No new Apple Health samples were found. \(coalescedDetail)"
                : "No new Apple Health samples were found."
            failureCategory = nil
        case let .failed(category):
            outcome = .failed
            detail = nil
            failureCategory = category
        case .interrupted:
            outcome = .interrupted
            detail = wasCoalesced
                ? "The coalesced sync was stopped before completion."
                : "Sync was stopped before completion."
            failureCategory = nil
        case .skipped:
            outcome = .skipped
            detail = wasCoalesced
                ? "This callback was coalesced, but the follow-up sync could not start."
                : "Another sync or settings change is in progress."
            failureCategory = nil
        }
    }
}

enum SyncNowOutcome: Equatable {
    case deviceLocked
    case healthDataUnavailable
    case permissionsRequired
    case healthTypesRequired
    case initialImportRequired
    case alreadyRunning
    case interrupted
    case completed
    case noNewData
    case uploadsPending(Int)
    case failed(String)

    var dialogMessage: String {
        switch self {
        case .deviceLocked:
            "Unlock your iPhone and run Sync Now again; sync requires access to protected data."
        case .healthDataUnavailable:
            "Apple Health isn't available on this device. Use a device that supports HealthKit."
        case .permissionsRequired:
            "Open HealthSync, select health data, and grant Apple Health access before using Sync Now."
        case .healthTypesRequired:
            "Open HealthSync and choose at least one health data type before using Sync Now."
        case .initialImportRequired:
            "Open HealthSync and finish the initial import before using Sync Now."
        case .alreadyRunning:
            "A sync is already running. Try Sync Now again after it finishes."
        case .interrupted:
            "Sync was stopped before it completed."
        case .completed:
            "Sync completed. The configured destination acknowledged all submitted uploads."
        case .noNewData:
            "Sync checked the selected Apple Health data, but nothing new was available to upload. If you expected records, check HealthSync's permissions in iOS Settings."
        case let .uploadsPending(count):
            "Sync is incomplete: \(count) \(count == 1 ? "upload remains" : "uploads remain") queued for retry."
        case let .failed(message):
            message
        }
    }

    static func failureMessage(from error: Error) -> String {
        if let healthError = error as? HealthKitManagerError {
            switch healthError {
            case .healthDataUnavailable: return SyncNowOutcome.healthDataUnavailable.dialogMessage
            case .authorizationNotDetermined: return SyncNowOutcome.permissionsRequired.dialogMessage
            case .noDataTypesSelected: return SyncNowOutcome.healthTypesRequired.dialogMessage
            default: break
            }
        }
        let nsError = error as NSError
        if nsError.domain == HKErrorDomain {
            if nsError.code == HKError.Code.errorDatabaseInaccessible.rawValue {
                return "Unlock your iPhone and run Sync Now again; Apple Health data is protected while the device is locked."
            }
            if nsError.code == HKError.Code.errorHealthDataUnavailable.rawValue {
                return "Apple Health isn't available on this device. Use a device that supports HealthKit."
            }
            if nsError.code == HKError.Code.errorHealthDataRestricted.rawValue {
                return "Apple Health access is restricted on this device. Check device restrictions and try again."
            }
        }
        if (error as? KeychainError)?.isDeviceLocked == true {
            return "Unlock your iPhone and run Sync Now again to access the saved sync credentials."
        }
        if let apiError = error as? APIClientError {
            switch apiError {
            case .noStorageDestination:
                return "Open HealthSync Settings and choose a storage destination before using Sync Now."
            case .missingToken:
                return "Open HealthSync Settings and add an auth token before using Sync Now."
            case .missingBackendURL, .invalidBackendURL:
                return "Open HealthSync Settings and set the backend URL before using Sync Now."
            default:
                return apiError.userMessage
            }
        }
        return error.localizedDescription
    }
}

@MainActor
final class AppState: ObservableObject {
    #if HEALTHSYNC_DEVICE_CHECKS
    // Device checks only: HEALTHSYNC_DC_TIMER_SECONDS shortens the in-app automatic sync interval so the
    // scene-transition behavior can be observed in minutes. Shipping builds never compile this.
    static let shared = AppState(waitForPeriodicSync: { duration in
        if let seconds = ProcessInfo.processInfo.environment["HEALTHSYNC_DC_TIMER_SECONDS"].flatMap(Double.init) {
            try await Task.sleep(for: .seconds(seconds))
        } else {
            try await Task.sleep(for: duration)
        }
    })
    #else
    static let shared = AppState()
    #endif
    @Published var shouldShowOnboarding = true
    @Published var settings = AppSettings.default
    @Published var status = SyncStatus.empty
    @Published var logs: [SyncLogEntry] = []
    @Published private(set) var syncDiagnostics: [SyncDiagnosticEntry] = []
    @Published private(set) var lastBackgroundWake: SyncDiagnosticEntry?
    @Published private(set) var scheduledBackgroundRefreshAt: Date?
    @Published private(set) var backgroundScheduleError: String?
    @Published private(set) var isDiagnosticsFixture = false
    @Published var permissionSummary = "Not requested"
    @Published var hostedAgentToken = ""
    @Published var hasStoredToken = false
    @Published var isBusy = false
    @Published var backfillProgress = 0.0
    @Published var backfillError: String?
    @Published private(set) var foregroundSync: ForegroundSyncKind?
    @Published private(set) var initialImportProgress = 0.0
    @Published private(set) var needsInitialImport = true
    @Published private(set) var resumableBackfillRequest: ResumableBackfillRequest?
    @Published var lastError: String?
    @Published var actionFeedback: HealthActionFeedback?
    @Published private(set) var backendFeedback: HealthActionFeedback?
    @Published private(set) var isSavingSettings = false
    @Published private(set) var isTestingConnection = false
    /// True while a sync or backfill runs, so the UI offers Stop sync.
    @Published private(set) var canStopSync = false
    @Published private(set) var isStoppingSync = false

    private let storeURL: URL?
    private var store: SQLiteLocalStore?
    private var syncEngine: SyncEngine?
    private var incrementalSyncRunner: IncrementalSyncRunner?
    private var approvedTypes = AppSettings.default.selectedTypes
    private let healthKit = HealthKitManager()
    private let normalizer = HealthNormalizer()
    private let keychain: any TokenProviding
    private let backgroundSyncScheduler = BackgroundSyncScheduler()
    private let waitForPeriodicSync: @Sendable (Duration) async throws -> Void
    private var periodicSyncTask: Task<Void, Never>?
    private var periodicSyncFrequency: SyncFrequency?
    private var backgroundSchedulingTask: Task<Void, Never>?
    /// The one handle for the current busy operation; `stopSync()` cancels it.
    private var busyOperation: Task<BusyOperation.Result, Never>?
    private var bootstrapTask: Task<Void, Never>?
    private var pendingIncrementalWaiters: [CheckedContinuation<SyncIncrementalOutcome, Never>] = []
    var hasPendingIncrementalSync: Bool { !pendingIncrementalWaiters.isEmpty }
    private let apiSession: URLSession
    private let incrementalSyncReader: (any HealthKitSyncReading)?
    private let healthDataAvailable: () -> Bool
    private let protectedDataAvailable: @MainActor () -> Bool
    private let setIdleTimerDisabled: @MainActor (Bool) -> Void
    private var scenePhase: ScenePhase = .inactive
    private var keepsScreenAwake = false

    private var isSyntheticDiagnosticsFixture: Bool {
        #if DEBUG
        ProcessInfo.processInfo.arguments.contains("-HealthSyncDiagnosticsFixture")
        #else
        false
        #endif
    }

    init(
        storeURL: URL? = nil, keychain: any TokenProviding = KeychainStore(), apiSession: URLSession = .shared,
        incrementalSyncReader: (any HealthKitSyncReading)? = nil,
        healthDataAvailable: @escaping () -> Bool = { HKHealthStore.isHealthDataAvailable() },
        protectedDataAvailable: @escaping @MainActor () -> Bool = { UIApplication.shared.isProtectedDataAvailable },
        setIdleTimerDisabled: @escaping @MainActor (Bool) -> Void = { UIApplication.shared.isIdleTimerDisabled = $0 },
        waitForPeriodicSync: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    ) {
        self.storeURL = storeURL
        self.keychain = keychain
        self.apiSession = apiSession
        self.incrementalSyncReader = incrementalSyncReader
        self.healthDataAvailable = healthDataAvailable
        self.protectedDataAvailable = protectedDataAvailable
        self.setIdleTimerDisabled = setIdleTimerDisabled
        self.waitForPeriodicSync = waitForPeriodicSync
    }

    var shouldOfferInitialImport: Bool {
        needsInitialImport && settings.hasRequestedHealthPermissions && !approvedTypes.isEmpty && hasChosenStorageDestination
    }

    var backfillResumeUnavailableReason: String? {
        guard let request = resumableBackfillRequest else { return nil }
        guard hasChosenStorageDestination, request.destination == settings.uploadDestination else {
            return "Choose the storage destination used by this historical sync to resume it."
        }
        guard request.selectedTypes == approvedTypes else {
            return "Restore the selected Health data types used by this historical sync to resume it."
        }
        return nil
    }

    var canResumeBackfill: Bool {
        resumableBackfillRequest != nil && backfillResumeUnavailableReason == nil
    }

    func setScenePhase(_ phase: ScenePhase) {
        scenePhase = phase
        updateIdleTimer()
    }

    private func updateIdleTimer() {
        let shouldKeepScreenAwake = foregroundSync != nil && scenePhase == .active
        guard shouldKeepScreenAwake != keepsScreenAwake else { return }
        keepsScreenAwake = shouldKeepScreenAwake
        setIdleTimerDisabled(shouldKeepScreenAwake)
    }

    func bootstrap() async {
        if let bootstrapTask {
            await bootstrapTask.value
            return
        }

        let task = Task<Void, Never> { @MainActor [weak self] in
            guard let self else { return }
            await self.performBootstrap()
        }
        bootstrapTask = task
        await task.value
    }

    private func performBootstrap() async {
        if isSyntheticDiagnosticsFixture {
            loadSyntheticDiagnosticsFixture()
            return
        }
        do {
            let localStore = try SQLiteLocalStore(url: storeURL)
            store = localStore
            let apiClient = APIClient(session: apiSession)
            syncEngine = SyncEngine(
                store: localStore,
                uploader: apiClient,
                routeStore: localStore,
                routeUploader: apiClient
            )
            incrementalSyncRunner = IncrementalSyncRunner(
                store: localStore,
                reader: incrementalSyncReader ?? healthKit,
                uploader: APIClient(session: apiSession, maxAttempts: 1),
                routeUploader: APIClient(session: apiSession, maxAttempts: 1)
            )
            settings = try await localStore.loadSettings()
            approvedTypes = settings.selectedTypes
            if let destination = settings.uploadDestination {
                try await localStore.associateUnownedAnchors(destination: destination)
            }
            resumableBackfillRequest = try await localStore.resumableBackfillRequest()
            needsInitialImport = try await localStore.requiresInitialImport()
            hasStoredToken = try DevelopmentKeychainBypass.hasStoredToken {
                try hasTokenForCurrentStorageMode()
            }
            hostedAgentToken = try DevelopmentKeychainBypass.hostedAgentToken {
                try keychain.readHostedAgentToken()
            }
            shouldShowOnboarding = !settings.hasRequestedHealthPermissions
            permissionSummary = healthKit.isHealthDataAvailable
                ? (settings.hasRequestedHealthPermissions ? "Requested" : "Not requested")
                : "Unavailable"
            // Register observers as soon as settings and credentials are known, before unrelated
            // cleanup: a background launch for HealthKit delivery must not depend on later work.
            // Callbacks that arrive early wait for bootstrap to finish before syncing.
            await startObserversIfPossible()
            // A diagnostics write must not prevent automatic sync from starting.
            try? await localStore.markUnfinishedSyncDiagnosticsInterrupted()
            if let pendingDate = await backgroundSyncScheduler.pendingRequestDate() {
                try? await localStore.setBackgroundRefreshSchedule(at: pendingDate, error: nil)
            } else if let schedule = try? await localStore.backgroundRefreshSchedule() {
                try? await localStore.setBackgroundRefreshSchedule(at: nil, error: schedule.error)
            }
            updateAutomaticSyncScheduling()
            try await localStore.pruneUploaded(olderThan: Date().addingTimeInterval(-7 * 24 * 60 * 60))
            await refresh()
        } catch {
            lastError = userMessage(from: error)
        }
    }

    func refresh() async {
        guard let store else { return }
        do {
            status = try await store.syncStatus()
            logs = try await store.recentLogs()
            syncDiagnostics = try await store.recentSyncDiagnostics()
            lastBackgroundWake = try await store.latestBackgroundWake()
            let schedule = try await store.backgroundRefreshSchedule()
            scheduledBackgroundRefreshAt = schedule.requestedAt
            backgroundScheduleError = schedule.error
        } catch {
            lastError = userMessage(from: error)
        }
    }

    private func loadSyntheticDiagnosticsFixture() {
        isDiagnosticsFixture = true
        shouldShowOnboarding = false
        settings.storageMode = .customBackend
        settings.backendURL = "https://custom-backend.example.invalid"
        settings.hasRequestedHealthPermissions = true
        settings.syncFrequency = .dailyBestEffort
        permissionSummary = "Requested"
        if ProcessInfo.processInfo.arguments.contains("-HealthSyncDiagnosticsNeverRecorded") {
            status = .empty
            scheduledBackgroundRefreshAt = nil
            syncDiagnostics = []
            lastBackgroundWake = nil
            return
        }
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        if ProcessInfo.processInfo.arguments.contains("-HealthSyncDiagnosticsForegroundOnly") {
            status = .empty
            scheduledBackgroundRefreshAt = nil
            syncDiagnostics = [
                SyncDiagnosticEntry(
                    occurredAt: now, kind: .sync, source: .healthKitObserver,
                    appState: .foreground, outcome: .noData,
                    detail: "No new Apple Health samples were found."
                )
            ]
            lastBackgroundWake = nil
            return
        }
        status = SyncStatus(
            lastSuccessfulSyncAt: now.addingTimeInterval(-86_400),
            lastAttemptedSyncAt: now.addingTimeInterval(-3_600),
            pendingUploadCount: 0,
            pendingRecordCount: 0,
            lastError: nil
        )
        scheduledBackgroundRefreshAt = now.addingTimeInterval(86_400)
        syncDiagnostics = [
            SyncDiagnosticEntry(
                occurredAt: now.addingTimeInterval(-1_800), kind: .sync, source: .bgAppRefresh,
                appState: .background, outcome: .failed, failureCategory: .authentication
            ),
            SyncDiagnosticEntry(
                occurredAt: now.addingTimeInterval(-7_200), kind: .sync, source: .healthKitObserver,
                appState: .foreground, outcome: .noData, detail: "No new Apple Health samples were found."
            )
        ]
        lastBackgroundWake = syncDiagnostics.first(where: \.isBackgroundWake)
    }

    /// True once the user explicitly chose a storage destination and its credentials are saved.
    var hasChosenStorageDestination: Bool {
        hasUsableUploadConfiguration()
    }

    func connectAppleHealth() async {
        guard !isSyntheticDiagnosticsFixture else { return }
        guard !isSavingSettings else { return }
        if canStopSync { await stopSync() }
        await runBusy { [self] in
            guard settings.storageMode != nil else { throw APIClientError.noStorageDestination }
            let types = settings.selectedTypes
            if types.isEmpty {
                guard settings.hasRequestedHealthPermissions else { throw HealthKitManagerError.noDataTypesSelected }
            } else {
                let includeRoutes = await shouldRequestWorkoutRoutePermission(
                    destination: settings.uploadDestination,
                    appVersion: Self.routeCapabilityVersion
                )
                try await healthKit.requestReadPermissions(for: types, includeWorkoutRoutes: includeRoutes)
            }
            try Task.checkCancellation()
            try await saveHealthSelection(types)
            shouldShowOnboarding = false
            permissionSummary = "Requested"
            actionFeedback = types.isEmpty
                ? HealthActionFeedback(kind: .info, message: "No health categories selected. Unsent samples were removed.")
                : .permissionRequested
            await startObserversIfPossible()
            updateAutomaticSyncScheduling()
            await refresh()
        }
    }

    func set(type: HealthDataType, enabled: Bool) {
        if enabled {
            settings.selectedTypes.insert(type)
        } else {
            settings.selectedTypes.remove(type)
        }
    }

    var hasHostedIngestToken: Bool {
        !((try? readUploadToken(for: .hostedHealthSync)) ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var hasCustomToken: Bool {
        !((try? readUploadToken(for: .customBackend)) ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private func saveDestination(_ save: () async throws -> Bool) async -> Bool {
        guard !isSyntheticDiagnosticsFixture,
              !isSavingSettings, !isTestingConnection, !isBusy || canStopSync else { return false }
        isSavingSettings = true
        backendFeedback = nil
        lastError = nil
        defer { isSavingSettings = false }

        do {
            let stoppedSync = try await save()
            var message = "Settings saved."
            if stoppedSync {
                message += " The running sync was stopped so new uploads use this destination."
            }
            backendFeedback = HealthActionFeedback(kind: .success, message: message)
            await startObserversIfPossible()
            updateAutomaticSyncScheduling()
            await refresh()
            return true
        } catch {
            let message = userMessage(from: error)
            lastError = message
            backendFeedback = .failure("Could not save the destination: \(message)")
            return false
        }
    }

    @discardableResult
    func createHostedStorage() async -> Bool {
        await saveDestination { try await createHostedWorkspace() }
    }

    @discardableResult
    func useHostedStorage() async -> Bool {
        await saveDestination {
            guard hasHostedIngestToken else { throw APIClientError.missingToken }
            var candidate = settings
            candidate.storageMode = .hostedHealthSync
            return try await commitDestination(candidate)
        }
    }

    /// Tests the backend URL and token the user entered and, only when the backend accepts the test upload,
    /// saves them as the upload destination. Returns whether the destination was saved.
    func useOwnBackend(backendURL: String, tokenDraft: String) async -> Bool {
        await saveDestination {
            let configuration = try await customUploadConfiguration(backendURL: backendURL, tokenDraft: tokenDraft)
            try await sendConnectionTest(configuration: configuration)

            let previousToken = try readUploadToken(for: .customBackend)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let credentialsChanged = configuration.destination != UploadConfiguration.destinationKey(for: settings.backendURL)
                || configuration.token != previousToken
            var candidate = settings
            candidate.backendURL = backendURL
            candidate.storageMode = .customBackend
            return try await commitDestination(candidate, uploadToken: credentialsChanged ? configuration.token : nil)
        }
    }

    private func customUploadConfiguration(backendURL: String, tokenDraft: String) async throws -> UploadConfiguration {
        guard let store else { throw APIClientError.invalidResponse }
        var candidate = settings
        candidate.storageMode = .customBackend
        candidate.backendURL = backendURL
        let baseURL = candidate.effectiveBackendURL
        _ = try APIClient.validatedRootURL(from: baseURL)
        let draft = tokenDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        // A different backend must not receive the token saved for the current endpoint.
        let sameEndpoint = UploadConfiguration.destinationKey(for: baseURL)
            == UploadConfiguration.destinationKey(for: settings.backendURL)
        let token = draft.isEmpty && sameEndpoint
            ? (try readUploadToken(for: .customBackend) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            : draft
        guard !token.isEmpty else { throw APIClientError.missingToken }
        return UploadConfiguration(baseURL: baseURL, token: token, deviceID: try await store.deviceID(), appVersion: Self.appVersion)
    }

    private func commitDestination(_ candidate: AppSettings, uploadToken: String? = nil) async throws -> Bool {
        guard let store else { throw APIClientError.invalidResponse }
        var candidate = candidate
        candidate.migrateHostedEndpoints()
        let draftIncludeWorkoutRoutes = candidate.includeWorkoutRoutes
        let savedSettings = try await store.loadSettings()
        candidate.includeWorkoutRoutes = savedSettings.includeWorkoutRoutes
        candidate.workoutRouteUnsupportedDestinations = savedSettings.workoutRouteUnsupportedDestinations
        guard let candidateMode = candidate.storageMode, let destination = candidate.uploadDestination,
              let candidateToken = try uploadToken ?? readUploadToken(for: candidateMode) else {
            throw APIClientError.missingToken
        }
        let key = try uploadAuthorizationKey()
        let authorization = Self.uploadAuthorization(for: candidateMode, destination: destination, token: candidateToken, key: key)
        let previousAuthorization: String? = try settings.storageMode.flatMap { mode in
            guard let destination = settings.uploadDestination, let token = try readUploadToken(for: mode) else { return nil }
            return Self.uploadAuthorization(for: mode, destination: destination, token: token, key: key)
        }
        let replacingAuthorization = uploadToken != nil || settings.storageMode != candidate.storageMode
            || settings.uploadDestination != candidate.uploadDestination
        let stoppedSync = replacingAuthorization && canStopSync
        if stoppedSync { await stopSync() }

        let newID = uploadToken.map { _ in UUID() }
        var oldID: UUID?
        if let uploadToken, let newID {
            try keychain.saveUploadToken(uploadToken, id: newID)
            if candidate.storageMode == .hostedHealthSync {
                oldID = candidate.hostedIngestTokenID
                candidate.hostedIngestTokenID = newID
            } else {
                oldID = candidate.customTokenID
                candidate.customTokenID = newID
            }
        }
        candidate.selectedTypes = approvedTypes
        let discarded: (batches: Int, workoutRouteParts: Int)
        do {
            discarded = try await store.saveDestinationWithDiscardCounts(
                candidate, authorization: authorization, previousAuthorization: previousAuthorization
            )
        } catch {
            if let newID { try? keychain.deleteUploadToken(id: newID) }
            throw error
        }
        if let oldID { try? keychain.deleteUploadToken(id: oldID) }
        candidate.selectedTypes = settings.selectedTypes // Keep unsaved UI edits as drafts.
        candidate.includeWorkoutRoutes = draftIncludeWorkoutRoutes
        settings = candidate
        resumableBackfillRequest = try await store.resumableBackfillRequest()
        hasStoredToken = try hasTokenForCurrentStorageMode()

        if discarded.batches > 0 || discarded.workoutRouteParts > 0 {
            let host = UploadConfiguration.host(of: candidate.uploadDestination ?? "")
            try? await store.appendLog(SyncLogEntry(
                level: .info,
                message: "Discarded \(discarded.batches) queued uploads and \(discarded.workoutRouteParts) workout route parts while configuring \(host). They won't be re-sent from the local queue."
            ))
        }
        return stoppedSync
    }

    func resetHostedStorage() async {
        guard !isSyntheticDiagnosticsFixture else { return }
        guard !isSavingSettings else { return }
        await runBusy { [self] in
            let ingestToken = (try readUploadToken(for: .hostedHealthSync) ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)

            if ingestToken.isEmpty {
                _ = try await createHostedWorkspace()
            } else {
                do {
                    let response = try await APIClient(session: apiSession, maxAttempts: 1).resetHostedWorkspace(
                        baseURL: AppSettings.hostedBackendURL,
                        token: ingestToken,
                        label: "Personal Health"
                    )
                    _ = try await applyHostedWorkspace(response)
                } catch APIClientError.authRejected {
                    _ = try await createHostedWorkspace()
                }
            }

            await startObserversIfPossible()
            updateAutomaticSyncScheduling()
        }
    }

    func refreshHostedAgentToken() async {
        guard !isSyntheticDiagnosticsFixture else { return }
        guard !isSavingSettings else { return }
        await runBusy { [self] in
            guard let store else { throw APIClientError.invalidResponse }
            let ingestToken = (try readUploadToken(for: .hostedHealthSync) ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !ingestToken.isEmpty else { throw APIClientError.missingToken }

            let response = try await APIClient(session: apiSession, maxAttempts: 1).refreshHostedAgentToken(
                baseURL: AppSettings.hostedBackendURL,
                token: ingestToken
            )
            settings.hostedWorkspaceID = response.workspaceID
            settings.hostedAgentEndpoint = response.agentEndpoint
            try keychain.saveHostedAgentToken(response.agentToken)
            hostedAgentToken = response.agentToken
            try await store.updateSettings {
                $0.hostedWorkspaceID = response.workspaceID
                $0.hostedAgentEndpoint = response.agentEndpoint
            }
        }
    }

    private func applyHostedWorkspace(_ response: HostedWorkspaceProvisioningResponse) async throws -> Bool {
        var candidate = settings
        candidate.storageMode = .hostedHealthSync
        candidate.hostedWorkspaceID = response.workspaceID
        candidate.hostedAgentEndpoint = response.agentEndpoint
        let stoppedSync = try await commitDestination(candidate, uploadToken: response.ingestToken)
        try keychain.saveHostedAgentToken(response.agentToken)
        hostedAgentToken = response.agentToken
        return stoppedSync
    }

    private func createHostedWorkspace() async throws -> Bool {
        let response = try await APIClient(session: apiSession, maxAttempts: 1).provisionHostedWorkspace(
            baseURL: AppSettings.hostedBackendURL,
            label: "Personal Health"
        )
        return try await applyHostedWorkspace(response)
    }

    func testConnection(backendURL: String? = nil, tokenDraft: String = "") async {
        guard !isSyntheticDiagnosticsFixture else { return }
        guard !isTestingConnection, !isSavingSettings else { return }
        isTestingConnection = true
        backendFeedback = nil
        defer { isTestingConnection = false }

        let testedMode = settings.storageMode
        let feedback: HealthActionFeedback
        do {
            let configuration: UploadConfiguration
            if let backendURL {
                configuration = try await customUploadConfiguration(backendURL: backendURL, tokenDraft: tokenDraft)
            } else {
                configuration = try await uploadConfiguration()
            }
            try await sendConnectionTest(configuration: configuration)
            feedback = HealthActionFeedback(kind: .success, message: "Connection works. The backend accepted a test upload.")
        } catch {
            let message = userMessage(from: error)
            feedback = .failure("Connection test failed: \(message)")
            try? await store?.appendLog(SyncLogEntry(level: .error, message: message))
        }
        if settings.storageMode == testedMode {
            backendFeedback = feedback
        }
        await refresh()
    }

    private func sendConnectionTest(configuration: UploadConfiguration) async throws {
        guard let store else { throw APIClientError.invalidResponse }
        let now = Date()
        let payload = SyncPayload.empty(
            deviceID: configuration.deviceID,
            dateRange: SyncDateRange(start: now, end: now),
            timezone: TimeZone.current.identifier
        )
        let batch = SyncBatch(payload: payload, destination: configuration.destination)
        let result = try await APIClient(session: apiSession, maxAttempts: 1).upload(batch: batch, configuration: configuration)
        guard result.ok else { throw APIClientError.invalidResponse }
        let host = UploadConfiguration.host(of: configuration.destination)
        try await store.appendLog(
            SyncLogEntry(level: .success, message: "Connection to \(host) accepted (\(result.received) received, \(result.duplicates) duplicates).")
        )
    }

    func syncLast24Hours() async {
        guard !isSyntheticDiagnosticsFixture else { return }
        let end = Date()
        let start = end.addingTimeInterval(-24 * 60 * 60)
        let diagnostic = await beginSyncDiagnostic(source: .manual, occurredAt: end, appState: diagnosticsAppState)
        var export = (uploaded: false, routeFailure: Optional<SyncDiagnosticFailureCategory>.none)
        let result = await runBusy(stoppable: true) { [self] in
            export = try await syncDateRangeThrowing(start: start, end: end)
            if export.uploaded {
                actionFeedback = .syncCompleted
            } else {
                actionFeedback = export.routeFailure.map { .failure($0.userMessage) } ?? .noSamples
            }
        }
        await finishManualDiagnostic(diagnostic, result: result, noData: !export.uploaded, routeFailure: export.routeFailure)
    }

    func backfill(start: Date, end: Date, mode: BackfillDataMode = .dailySummary) async {
        guard !isSyntheticDiagnosticsFixture, end > start else { return }
        await runBackfill(start: start, end: end, mode: mode, resuming: nil)
    }

    func resumeBackfill() async {
        guard let request = resumableBackfillRequest else { return }
        guard let reason = backfillResumeUnavailableReason else {
            await runBackfill(start: request.start, end: request.end, mode: request.mode, resuming: request)
            return
        }
        backfillError = reason
    }

    private func runBackfill(
        start: Date, end: Date, mode: BackfillDataMode, resuming: ResumableBackfillRequest?
    ) async {
        let diagnostic = await beginSyncDiagnostic(source: .manual, appState: diagnosticsAppState)
        var uploadedAny = false
        var routeFailure: SyncDiagnosticFailureCategory?
        func recordRouteResult(_ result: WorkoutRouteUploadResult) {
            uploadedAny = uploadedAny || result.uploadedCount > 0
            routeFailure = routeFailure ?? result.failureCategory
        }
        let result = await runBusy(stoppable: true, foregroundSync: .historical) { [self] in
            backfillProgress = 0
            backfillError = nil
            let types = resuming?.selectedTypes ?? approvedTypes
            guard let store, let syncEngine else { throw APIClientError.invalidResponse }
            let configuration = try await uploadConfiguration()
            try await ensureHealthPermissionsRequested()
            let includeRoutes = await shouldReadWorkoutRoutes(
                destination: configuration.destination,
                appVersion: configuration.workoutRouteCapabilityVersion
            )
            let request: ResumableBackfillRequest
            if let resuming {
                guard resuming.destination == configuration.destination else { throw BackfillResumeError.destinationChanged }
                guard resuming.selectedTypes == approvedTypes else { throw BackfillResumeError.selectedTypesChanged }
                if resuming.includeWorkoutRoutes != includeRoutes {
                    let routesSuppressed = try await store.areWorkoutRoutesSuppressed(
                        destination: configuration.destination, appVersion: configuration.workoutRouteCapabilityVersion
                    )
                    guard resuming.includeWorkoutRoutes, settings.includeWorkoutRoutes, routesSuppressed else {
                        throw BackfillResumeError.workoutRouteSelectionChanged
                    }
                }
                request = resuming
            } else {
                request = ResumableBackfillRequest(
                    start: start,
                    end: end,
                    mode: mode,
                    selectedTypes: types,
                    destination: configuration.destination,
                    includeWorkoutRoutes: includeRoutes
                )
            }
            try await store.saveResumableBackfillRequest(request)
            resumableBackfillRequest = request
            let calendar = request.calendar
            let requestedRange = SyncDateRange(start: start, end: end)
            let chunks = BackfillSync.chunks(start: start, end: end, calendar: calendar)
            let scope = request.scopeKey
            var checkpoints = try await store.historyImportCheckpoints(scopeKey: scope)
            let hadExistingCheckpoints = !checkpoints.isEmpty
            let totalUnits = Double(max(1, chunks.count * types.count))
            var completedUnits = checkpoints.values.filter(\.isComplete).count
            backfillProgress = min(0.99, Double(completedUnits) / totalUnits)
            let pending = await syncEngine.uploadPending(configuration: configuration)
            try BackfillSync.validateNoUploadFailures(pending)
            uploadedAny = pending.uploadedCount > 0
            if includeRoutes {
                recordRouteResult(try await syncEngine.uploadPendingWorkoutRoutes(configuration: configuration))
            }
            for (index, chunk) in chunks.enumerated() {
                do {
                    let unitKey: (HealthDataType) -> String = { "\(index):\($0.rawValue)" }
                    let completedTypes = Set(types.filter { checkpoints[unitKey($0)]?.isComplete == true })
                    if completedTypes.count == types.count { continue }
                    let startingAnchors = Dictionary(uniqueKeysWithValues: types.compactMap { type in
                        checkpoints[unitKey(type)]?.anchor.map { (type, $0) }
                    })
                    var pageCounts: [String: Int] = [:]
                    try await healthKit.forEachBackfillPage(
                        types: types, start: chunk.start, end: chunk.end, mode: mode,
                        includeWorkoutRoutes: includeRoutes,
                        calendar: calendar,
                        requestedRange: requestedRange,
                        startingAnchors: startingAnchors,
                        completedTypes: completedTypes
                    ) { page in
                        try Task.checkCancellation()
                        let payload = try self.normalizer.payload(
                            deviceID: configuration.deviceID,
                            dateRange: SyncDateRange(start: chunk.start, end: chunk.end),
                            timezone: calendar.timeZone.identifier,
                            quantitySamples: page.fetchResult.quantitySamples,
                            sleepSamples: page.fetchResult.sleepSamples,
                            categorySamples: page.fetchResult.categorySamples,
                            workoutSamples: page.fetchResult.workoutSamples,
                            deletions: page.deletions
                        )
                        let units = Set(page.anchors.keys).union(page.completedTypes)
                        guard !units.isEmpty else { throw HealthKitManagerError.missingAnchor }
                        let updates = units.map { type in
                            HistoryImportCheckpoint(
                                unit: unitKey(type),
                                anchor: page.anchors[type] ?? checkpoints[unitKey(type)]?.anchor,
                                isComplete: page.completedTypes.contains(type)
                            )
                        }
                        let routePayloads = includeRoutes
                            ? WorkoutRouteUploadPayload.make(
                                routes: page.fetchResult.workoutRoutes,
                                deletedRouteIDs: [],
                                deviceID: configuration.deviceID
                            )
                            : []
                        _ = try await store.stageHistoryImportPage(
                            payload,
                            destination: configuration.destination,
                            scopeKey: scope,
                            checkpoints: updates,
                            routePayloads: routePayloads,
                            routeAppVersion: includeRoutes ? configuration.workoutRouteCapabilityVersion : nil
                        )
                        for warning in page.fetchResult.workoutRouteWarnings {
                            try? await store.appendLog(SyncLogEntry(level: .warning, message: warning))
                        }
                        for update in updates {
                            let wasComplete = checkpoints[update.unit]?.isComplete == true
                            checkpoints[update.unit] = update
                            if update.isComplete && !wasComplete { completedUnits += 1 }
                        }
                        if !payload.isEmpty {
                            uploadedAny = true
                            try await store.appendLog(SyncLogEntry(level: .info, message: SyncLogMessages.queued(payload, destination: configuration.destination)))
                        }
                        try Task.checkCancellation()
                        let result = await syncEngine.uploadPending(configuration: configuration)
                        try Task.checkCancellation()
                        try BackfillSync.validateNoUploadFailures(result)
                        uploadedAny = uploadedAny || result.uploadedCount > 0
                        if includeRoutes {
                            recordRouteResult(try await syncEngine.uploadPendingWorkoutRoutes(configuration: configuration))
                        }

                        for type in units {
                            let key = unitKey(type)
                            pageCounts[key, default: 0] += 1
                        }
                        let activeFraction = units.reduce(0.0) { partial, type in
                            let key = unitKey(type)
                            guard checkpoints[key]?.isComplete != true else { return partial }
                            return partial + min(0.9, Double(pageCounts[key, default: 0]) * 0.1)
                        }
                        backfillProgress = min(0.99, (Double(completedUnits) + activeFraction) / totalUnits)
                    }
                } catch {
                    if !Task.isCancelled {
                        backfillError = userMessage(from: error)
                    }
                    throw error
                }
            }
            let remaining = await syncEngine.uploadPending(configuration: configuration)
            try BackfillSync.validateNoUploadFailures(remaining)
            uploadedAny = uploadedAny || remaining.uploadedCount > 0
            if includeRoutes {
                recordRouteResult(try await syncEngine.uploadPendingWorkoutRoutes(configuration: configuration))
            }
            if !uploadedAny && !hadExistingCheckpoints && routeFailure == nil {
                try await store.appendLog(SyncLogEntry(level: .info, message: HealthSyncUserMessages.noSamplesFoundForDateRange))
            }
            try Task.checkCancellation()
            try await store.clearHistoryImportProgress(scopeKey: scope)
            resumableBackfillRequest = nil
            backfillProgress = 1
            await refresh()
        }
        await finishManualDiagnostic(diagnostic, result: result, noData: !uploadedAny, routeFailure: routeFailure)
    }

    func startInitialImport() async {
        guard !isSyntheticDiagnosticsFixture, shouldOfferInitialImport else { return }
        let diagnostic = await beginSyncDiagnostic(source: .manual, appState: diagnosticsAppState)
        var foundData = false
        let result = await runBusy(stoppable: true, foregroundSync: .initialImport) { [self] in
            initialImportProgress = 0
            guard let store else { throw APIClientError.invalidResponse }
            try Task.checkCancellation()
            try await store.setInitialImportCompleted(false)
            foundData = try await syncIncrementalThrowing(isInitialImport: true) { [weak self] progress in
                self?.initialImportProgress = progress
            }.foundData
            try Task.checkCancellation()
            try await store.setInitialImportCompleted(true)
            needsInitialImport = false
            actionFeedback = HealthActionFeedback(kind: .success, message: "Initial sync finished.")
        }
        await finishManualDiagnostic(
            diagnostic, result: result,
            noData: !foundData
        )
    }

    @discardableResult
    func syncIncremental() async -> SyncIncrementalOutcome {
        guard !isSyntheticDiagnosticsFixture else { return .skipped }
        guard !isSavingSettings else { return .skipped }
        guard BusyOperation.canStart(isBusy: isBusy) else {
            return await withCheckedContinuation { continuation in
                pendingIncrementalWaiters.append(continuation)
            }
        }

        var hasData = false
        let result = await runBusy(stoppable: true) { [self] in
            if needsInitialImport {
                guard let incrementalSyncRunner else { throw APIClientError.invalidResponse }
                let configuration = try await uploadConfiguration()
                guard status.pendingUploadCount > 0 else { return }
                hasData = try await incrementalSyncRunner.retryPendingUploads(configuration: configuration)
            } else {
                hasData = try await syncIncrementalThrowing().foundData
            }
        }
        switch result {
        case .skipped: return .skipped
        case .interrupted: return .interrupted
        case .failed(let category): return .failed(category)
        case .completed: return .completed(hasData: hasData)
        }
    }

    func syncNow(requiresReadableHealthData: Bool = false) async -> SyncNowOutcome {
        guard protectedDataAvailable() else { return .deviceLocked }
        await bootstrap()
        guard protectedDataAvailable() else { return .deviceLocked }
        guard let store else {
            return .failed("HealthSync couldn't open its local sync data. Open the app and try again.")
        }
        guard healthDataAvailable() else { return .healthDataUnavailable }
        guard settings.hasRequestedHealthPermissions else { return .permissionsRequired }
        guard !approvedTypes.isEmpty else { return .healthTypesRequired }
        guard !isBusy else { return .alreadyRunning }
        guard !isSavingSettings else {
            return .failed("HealthSync is updating its settings. Try Sync Now again shortly.")
        }

        // Claim the existing busy operation before any asynchronous preflight so two
        // Shortcuts can't share a result or queue a second foreground sync.
        var outcome: SyncNowOutcome?
        var diagnostic: SyncDiagnosticEntry?
        let operation = await runBusy(stoppable: true) { [self] in
            diagnostic = await beginSyncDiagnostic(source: .shortcut, appState: diagnosticsAppState)
            do {
                guard protectedDataAvailable() else {
                    outcome = .deviceLocked
                    return
                }
                let configuration = try await uploadConfiguration()
                guard !needsInitialImport else {
                    outcome = .initialImportRequired
                    return
                }
                guard protectedDataAvailable() else {
                    outcome = .deviceLocked
                    return
                }
                let result = try await syncIncrementalThrowing(
                    configuration: configuration, requiresReadableHealthData: requiresReadableHealthData
                )
                let pendingCount = try await store.pendingUploadCount(destination: configuration.destination)
                if pendingCount > 0 {
                    outcome = .uploadsPending(pendingCount)
                } else if result.acknowledgedUpload {
                    outcome = .completed
                } else if result.foundData {
                    outcome = .failed("Sync found changes, but no uploads were acknowledged. Check HealthSync for details.")
                } else {
                    outcome = .noNewData
                }
            } catch {
                outcome = .failed(SyncNowOutcome.failureMessage(from: error))
                throw error
            }
        }
        let result: SyncNowOutcome
        switch operation {
        case .interrupted: result = .interrupted
        case .skipped: result = .failed("Sync couldn't start. Try again.")
        case .completed, .failed:
            result = outcome ?? .failed("Sync finished without a confirmed result. Try again.")
        }
        if let diagnostic {
            let diagnosticOutcome: SyncDiagnosticOutcome = switch result {
            case .completed: .completed
            case .noNewData: .noData
            case .interrupted: .interrupted
            case .uploadsPending: .pending
            default: .failed
            }
            await finishSyncDiagnostic(diagnostic, outcome: diagnosticOutcome)
        }
        return result
    }

    func lastSyncStatus() async throws -> LastSyncStatus? {
        guard protectedDataAvailable() else { throw LastSyncStatusError.deviceLocked }
        let status: LastSyncStatus?
        do {
            let localStore = try store ?? SQLiteLocalStore(url: storeURL)
            status = try await localStore.latestFinishedSync()
        } catch {
            throw LastSyncStatusError.unavailable
        }
        guard protectedDataAvailable() else { throw LastSyncStatusError.deviceLocked }
        return status
    }

    /// Cancels the current sync or backfill and waits for it to end. Already queued batches
    /// stay in the pending queue, and incremental sync requests waiting on this run are dropped.
    func stopSync() async {
        guard canStopSync, let busyOperation else { return }
        isStoppingSync = true
        busyOperation.cancel()
        _ = await busyOperation.value
    }

    /// Discards queued batches that have not been uploaded, for example after
    /// changing destination or narrowing the selected data types.
    func clearPendingQueue() async {
        await runBusy { [self] in
            guard let store else { throw APIClientError.invalidResponse }
            let cleared = try await store.clearPendingBatches()
            let message = "Cleared pending queue: discarded \(PendingQueueLabel.records(cleared.records)) in \(PendingQueueLabel.batches(cleared.batches)) and \(cleared.workoutRouteParts) workout route parts."
            try await store.appendLog(SyncLogEntry(level: .info, message: message))
            actionFeedback = HealthActionFeedback(kind: .info, message: message)
        }
    }

    func retryPendingQueue() async {
        guard !isSyntheticDiagnosticsFixture else { return }
        let diagnostic = await beginSyncDiagnostic(source: .manual, appState: diagnosticsAppState)
        var uploadedCount = 0
        let result = await runBusy(stoppable: true) { [self] in
            guard let incrementalSyncRunner else { throw APIClientError.invalidResponse }
            let configuration = try await uploadConfiguration()
            let result = try await incrementalSyncRunner.retryAllPending(configuration: configuration)
            uploadedCount = result.uploadedCount
            try Task.checkCancellation()
            if result.failedCount > 0 {
                try BackfillSync.validateUpload(result)
            }
            actionFeedback = result.uploadedCount > 0
                ? HealthActionFeedback(kind: .success, message: "Pending uploads completed.")
                : HealthActionFeedback(kind: .info, message: "No pending uploads for this destination.")
        }
        await finishManualDiagnostic(diagnostic, result: result, noData: uploadedCount == 0)
    }

    func setSyncFrequency(_ frequency: SyncFrequency) async {
        guard !isSyntheticDiagnosticsFixture else { return }
        guard let store, !isSavingSettings else { return }
        let changed = settings.syncFrequency != frequency
        isSavingSettings = true
        defer { isSavingSettings = false }
        do {
            try await store.updateSettings { $0.syncFrequency = frequency }
            settings.syncFrequency = frequency
            backendFeedback = HealthActionFeedback(kind: .success, message: "Background sync frequency saved.")
            if changed {
                backgroundSchedulingTask?.cancel()
                backgroundSyncScheduler.cancel()
            }
            updateAutomaticSyncScheduling()
            await startObserversIfPossible()
        } catch {
            backendFeedback = .failure(userMessage(from: error))
        }
    }

    var canEditSyncOnOpen: Bool {
        !isSavingSettings && (!isBusy || canStopSync)
    }

    func setSyncOnOpenEnabled(_ enabled: Bool) async {
        guard !isSyntheticDiagnosticsFixture else { return }
        guard canEditSyncOnOpen, settings.syncOnOpenEnabled != enabled, let store else { return }
        let previousValue = settings.syncOnOpenEnabled
        settings.syncOnOpenEnabled = enabled
        isSavingSettings = true
        defer { isSavingSettings = false }
        do {
            try await store.updateSettings { $0.syncOnOpenEnabled = enabled }
            backendFeedback = HealthActionFeedback(kind: .success, message: "Open sync preference saved.")
        } catch {
            settings.syncOnOpenEnabled = previousValue
            backendFeedback = .failure(userMessage(from: error))
        }
    }

    func performBackgroundSync() async {
        guard !isSyntheticDiagnosticsFixture else { return }
        let enteredAt = Date()
        let appStateAtEntry = currentApplicationDiagnosticsState
        await bootstrap()
        let diagnostic = await beginSyncDiagnostic(
            source: .bgAppRefresh, occurredAt: enteredAt, appState: appStateAtEntry
        )
        updateAutomaticSyncScheduling()
        await backgroundSchedulingTask?.value
        guard !Task.isCancelled else {
            await finishSyncDiagnostic(diagnostic, outcome: .interrupted, detail: "The background task ended before sync began.")
            return
        }
        await performAutomaticSync(diagnostic)
    }

    func sceneDidBecomeActive() async {
        guard !isSyntheticDiagnosticsFixture else { return }
        let enteredAt = Date()
        let appStateAtEntry = diagnosticsAppState
        await bootstrap()
        updateAutomaticSyncScheduling()
        let diagnostic = await beginSyncDiagnostic(
            source: .appOpen, occurredAt: enteredAt, appState: appStateAtEntry
        )
        await performAutomaticSync(diagnostic)
    }

    func sceneDidEnterBackground() {
        guard !isSyntheticDiagnosticsFixture else { return }
        updateAutomaticSyncScheduling()
    }

    private func runAutomaticSync(source: SyncDiagnosticSource, occurredAt: Date = Date()) async {
        guard !isSyntheticDiagnosticsFixture else { return }
        let diagnostic = await beginSyncDiagnostic(source: source, occurredAt: occurredAt, appState: diagnosticsAppState)
        await performAutomaticSync(diagnostic)
    }

    private func performAutomaticSync(_ diagnostic: SyncDiagnosticEntry) async {
        if let reason = automaticSyncSkipReason(for: diagnostic.source) {
            await finishSyncDiagnostic(diagnostic, outcome: .skipped, detail: reason)
            return
        }
        let wasCoalesced = isBusy
        let syncOutcome = await syncIncremental()
        await refresh()
        let completion = SyncDiagnosticCompletion(syncOutcome: syncOutcome, wasCoalesced: wasCoalesced)
        await finishSyncDiagnostic(
            diagnostic,
            outcome: completion.outcome,
            detail: completion.detail,
            failureCategory: completion.failureCategory
        )
    }

    private func automaticSyncSkipReason(for source: SyncDiagnosticSource) -> String? {
        guard settings.hasRequestedHealthPermissions else { return "Health access has not been requested." }
        if source == .appOpen {
            guard settings.syncOnOpenEnabled else { return "Sync when I open the app is off." }
        } else {
            guard settings.syncFrequency != .manualOnly else { return "Background sync is off." }
        }
        guard hasUsableUploadConfiguration() else { return "A valid backend and saved credential are required." }
        guard !isSavingSettings else { return "Settings are being updated." }
        guard !needsInitialImport || status.pendingUploadCount > 0 else {
            return "Initial import is pending; there are no queued uploads to retry."
        }
        return nil
    }

    func handleHealthKitObserverCallback(
        at occurredAt: Date, appState: SyncDiagnosticAppState, failed: Bool
    ) async {
        // Keep the event timestamp and state from callback entry, but wait for the
        // app-launch task to load persisted settings before recording or syncing.
        await bootstrap()
        let diagnostic = await beginSyncDiagnostic(
            source: .healthKitObserver, occurredAt: occurredAt, appState: appState
        )
        guard !failed else {
            await finishSyncDiagnostic(diagnostic, outcome: .failed, failureCategory: .healthKit)
            return
        }
        await performAutomaticSync(diagnostic)
    }

    private func syncIncrementalThrowing(
        configuration providedConfiguration: UploadConfiguration? = nil,
        isInitialImport: Bool = false, requiresReadableHealthData: Bool = false,
        onProgress: (@MainActor @Sendable (Double) -> Void)? = nil
    ) async throws -> IncrementalSyncResult {
        guard let incrementalSyncRunner else { throw APIClientError.invalidResponse }
        try Task.checkCancellation()
        let configuration: UploadConfiguration
        if let providedConfiguration {
            configuration = providedConfiguration
        } else {
            configuration = try await uploadConfiguration()
        }
        try await ensureHealthPermissionsRequested()
        let result = try await incrementalSyncRunner.run(
            types: approvedTypes,
            configuration: configuration,
            includeWorkoutRoutes: await shouldReadWorkoutRoutes(
                destination: configuration.destination,
                appVersion: configuration.workoutRouteCapabilityVersion
            ),
            isInitialImport: isInitialImport,
            requiresReadableHealthData: requiresReadableHealthData,
            onProgress: onProgress
        )
        await refresh()
        return result
    }

    private func syncDateRangeThrowing(
        start: Date,
        end: Date
    ) async throws -> (uploaded: Bool, routeFailure: SyncDiagnosticFailureCategory?) {
        guard let store else { throw APIClientError.invalidResponse }
        let configuration = try await uploadConfiguration()
        try await ensureHealthPermissionsRequested()
        let includeRoutes = await shouldReadWorkoutRoutes(
            destination: configuration.destination,
            appVersion: configuration.workoutRouteCapabilityVersion
        )
        let fetchResult = try await healthKit.fetchSamples(
            types: approvedTypes,
            start: start,
            end: end,
            includeWorkoutRoutes: includeRoutes
        )
        let result = try await uploadFetchResult(
            fetchResult, deviceID: try await store.deviceID(), start: start, end: end,
            configuration: configuration
        )
        if !result.uploaded && result.routeFailure == nil {
            try await store.appendLog(SyncLogEntry(level: .info, message: HealthSyncUserMessages.noSamplesFoundForDateRange))
        }
        await refresh()
        return result
    }

    func uploadFetchResult(
        _ fetchResult: HealthKitFetchResult, deviceID: String, start: Date, end: Date,
        configuration: UploadConfiguration
    ) async throws -> (uploaded: Bool, routeFailure: SyncDiagnosticFailureCategory?) {
        guard let syncEngine, let store else { throw APIClientError.invalidResponse }
        for warning in fetchResult.workoutRouteWarnings {
            try? await store.appendLog(SyncLogEntry(level: .warning, message: warning))
        }
        try Task.checkCancellation()
        let includeRoutes = await shouldReadWorkoutRoutes(
            destination: configuration.destination,
            appVersion: configuration.workoutRouteCapabilityVersion
        )
        var routes = WorkoutRouteUploadResult(uploadedCount: 0, failureCategory: nil)
        if includeRoutes, !fetchResult.workoutRoutes.isEmpty {
            try await syncEngine.queueWorkoutRoutes(fetchResult.workoutRoutes, configuration: configuration)
            try Task.checkCancellation()
            if await shouldReadWorkoutRoutes(
                destination: configuration.destination,
                appVersion: configuration.workoutRouteCapabilityVersion
            ) {
                routes = try await syncEngine.uploadPendingWorkoutRoutes(configuration: configuration)
            }
        }
        let payload = try normalizer.payload(
            deviceID: deviceID,
            dateRange: SyncDateRange(start: start, end: end),
            timezone: TimeZone.current.identifier,
            quantitySamples: fetchResult.quantitySamples,
            sleepSamples: fetchResult.sleepSamples,
            categorySamples: fetchResult.categorySamples,
            workoutSamples: fetchResult.workoutSamples
        )
        guard BackfillSync.shouldUpload(payload) else { return (routes.uploadedCount > 0, routes.failureCategory) }
        for uploadPayload in BackfillSync.uploadPayloads(for: payload) {
            try Task.checkCancellation()
            let batch = try await syncEngine.queue(payload: uploadPayload, destination: configuration.destination)
            let result = await syncEngine.uploadQueuedBatch(batch, configuration: configuration)
            try BackfillSync.validateUpload(result)
        }
        return (true, routes.failureCategory)
    }

    private func saveHealthSelection(_ types: Set<HealthDataType>) async throws {
        guard let store else { throw APIClientError.invalidResponse }
        try await store.saveHealthSelection(
            types,
            includeWorkoutRoutes: settings.includeWorkoutRoutes,
            destination: settings.uploadDestination,
            appVersion: Self.routeCapabilityVersion
        )
        approvedTypes = types
        settings.hasRequestedHealthPermissions = true
    }

    private func ensureHealthPermissionsRequested() async throws {
        guard !settings.hasRequestedHealthPermissions else { return }
        let includeRoutes = await shouldRequestWorkoutRoutePermission(
            destination: settings.uploadDestination,
            appVersion: Self.routeCapabilityVersion
        )
        try await healthKit.requestReadPermissions(for: approvedTypes, includeWorkoutRoutes: includeRoutes)
        try Task.checkCancellation()
        try await saveHealthSelection(approvedTypes)
        shouldShowOnboarding = false
        permissionSummary = "Requested"
        await startObserversIfPossible()
        updateAutomaticSyncScheduling()
    }

    private func shouldReadWorkoutRoutes(destination: String?, appVersion: String) async -> Bool {
        guard settings.shouldSyncWorkoutRoutes(destination: destination, appVersion: appVersion),
              let destination, let store else { return false }
        do {
            return try await store.shouldSyncWorkoutRoutes(
                destination: destination,
                appVersion: appVersion
            )
        } catch {
            try? await store.appendLog(SyncLogEntry(
                level: .warning,
                message: "Workout route sync was skipped because saved route settings could not be read: \(error.localizedDescription)"
            ))
            return false
        }
    }

    private func shouldRequestWorkoutRoutePermission(destination: String?, appVersion: String) async -> Bool {
        guard settings.shouldSyncWorkoutRoutes(destination: destination, appVersion: appVersion),
              let destination, let store else { return false }
        do {
            let suppressed = try await store.areWorkoutRoutesSuppressed(
                destination: destination,
                appVersion: appVersion
            )
            return !suppressed
        } catch {
            try? await store.appendLog(SyncLogEntry(
                level: .warning,
                message: "Workout route permission was skipped because saved route settings could not be read: \(error.localizedDescription)"
            ))
            return false
        }
    }

    private func uploadConfiguration() async throws -> UploadConfiguration {
        guard let store else { throw APIClientError.invalidResponse }
        guard let mode = settings.storageMode else { throw APIClientError.noStorageDestination }
        let baseURL = settings.effectiveBackendURL
        _ = try APIClient.validatedRootURL(from: baseURL)
        guard let token = try readUploadToken(for: mode), !token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw APIClientError.missingToken
        }
        return UploadConfiguration(
            baseURL: baseURL,
            token: token,
            deviceID: try await store.deviceID(),
            appVersion: Self.appVersion
        )
    }

    private static var appVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0"
    }

    private static var routeCapabilityVersion: String {
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "0"
        return "\(appVersion)+\(build)"
    }

    private func readUploadToken(for mode: StorageMode) throws -> String? {
        let id = mode == .customBackend ? settings.customTokenID : settings.hostedIngestTokenID
        if let id { return try keychain.readUploadToken(id: id) }
        // The old custom credential had no trustworthy binding to its separately saved URL.
        return mode == .hostedHealthSync ? try keychain.readHostedIngestToken() : nil
    }

    private func uploadAuthorizationKey() throws -> SymmetricKey {
        if let stored = try keychain.readUploadAuthorizationKey(), let data = Data(base64Encoded: stored), data.count == 32 {
            return SymmetricKey(data: data)
        }
        let key = SymmetricKey(size: .bits256)
        try keychain.saveUploadAuthorizationKey(key.withUnsafeBytes { Data($0).base64EncodedString() })
        return key
    }

    private static func uploadAuthorization(for mode: StorageMode, destination: String, token: String, key: SymmetricKey) -> String {
        let token = token.trimmingCharacters(in: .whitespacesAndNewlines)
        let identity = Data("\(mode.rawValue):\(destination.utf8.count):\(destination):\(token)".utf8)
        return Data(HMAC<SHA256>.authenticationCode(for: identity, using: key)).base64EncodedString()
    }

    private func hasTokenForCurrentStorageMode() throws -> Bool {
        guard let mode = settings.storageMode else { return false }
        let token = try readUploadToken(for: mode)
        return !(token ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private func startObserversIfPossible() async {
        guard settings.hasRequestedHealthPermissions else {
            await healthKit.stopObserverQueries()
            return
        }
        guard canRunBackgroundSync else {
            await healthKit.stopObserverQueries(disabling: Set(HealthDataType.allCases))
            return
        }
        do {
            let skippedSetupType = try await healthKit.startObserverQueries(
                types: approvedTypes,
                frequency: settings.syncFrequency,
                includeWorkoutRoutes: await shouldReadWorkoutRoutes(
                    destination: settings.uploadDestination,
                    appVersion: Self.routeCapabilityVersion
                )
            ) { [weak self] _, occurredAt, appState, failed in
                await self?.handleHealthKitObserverCallback(
                    at: occurredAt, appState: appState, failed: failed
                )
            }
            if skippedSetupType {
                await recordDiagnostic(
                    kind: .observerSetup,
                    source: .healthKitObserver,
                    outcome: .failed,
                    detail: "HealthKit background delivery was unavailable for some selected types.",
                    failureCategory: .healthKit
                )
            }
        } catch {
            lastError = userMessage(from: error)
            await recordDiagnostic(
                kind: .observerSetup,
                source: .healthKitObserver,
                outcome: .failed,
                detail: "HealthKit background delivery setup failed.",
                failureCategory: .healthKit
            )
        }
    }

    private func updateAutomaticSyncScheduling() {
        let frequency = canRunBackgroundSync ? settings.syncFrequency : nil
        updatePeriodicSyncTimer(frequency: frequency)
        backgroundSchedulingTask?.cancel()
        guard let frequency else {
            backgroundSyncScheduler.cancel()
            Task { @MainActor [weak self] in
                await self?.persistBackgroundSchedule(at: nil, error: nil)
            }
            return
        }
        backgroundSchedulingTask = Task { [weak self] in
            guard let self else { return }
            do {
                let requestedAt = try await backgroundSyncScheduler.scheduleIfNeeded(for: frequency)
                await persistBackgroundSchedule(at: requestedAt, error: nil)
            } catch where !Task.isCancelled {
                let message = "iOS could not schedule a future background refresh."
                await persistBackgroundSchedule(at: nil, error: message)
                await recordDiagnostic(
                    kind: .backgroundSchedule,
                    source: .bgAppRefresh,
                    outcome: .failed,
                    detail: message
                )
            } catch {
                // A newer scheduling request superseded this one.
            }
        }
    }

    private func updatePeriodicSyncTimer(frequency: SyncFrequency?) {
        // Re-requesting a system refresh must not postpone an unchanged in-app timer.
        guard frequency != periodicSyncFrequency else { return }
        periodicSyncTask?.cancel()
        periodicSyncTask = nil
        periodicSyncFrequency = frequency
        guard let interval = frequency?.intervalSeconds else { return }
        periodicSyncTask = Task { [weak self, waitForPeriodicSync] in
            while !Task.isCancelled {
                do {
                    try await waitForPeriodicSync(.seconds(interval))
                } catch {
                    return
                }
                guard !Task.isCancelled, let self else { return }
                // Changing the cadence must not cancel a sync the timer already started.
                await Task { await self.runAutomaticSync(source: .periodicTimer) }.value
            }
        }
    }

    private var diagnosticsAppState: SyncDiagnosticAppState {
        switch scenePhase {
        case .active: .foreground
        case .background: .background
        case .inactive: .inactive
        @unknown default: .inactive
        }
    }

    private var currentApplicationDiagnosticsState: SyncDiagnosticAppState {
        switch UIApplication.shared.applicationState {
        case .active: .foreground
        case .background: .background
        case .inactive: .inactive
        @unknown default: .inactive
        }
    }

    private func beginSyncDiagnostic(
        source: SyncDiagnosticSource,
        occurredAt: Date = Date(),
        appState: SyncDiagnosticAppState
    ) async -> SyncDiagnosticEntry {
        let entry = SyncDiagnosticEntry(
            occurredAt: occurredAt, kind: .sync, source: source, appState: appState
        )
        await persistDiagnostic(entry)
        return entry
    }

    private func finishSyncDiagnostic(
        _ entry: SyncDiagnosticEntry,
        outcome: SyncDiagnosticOutcome,
        detail: String? = nil,
        failureCategory: SyncDiagnosticFailureCategory? = nil
    ) async {
        var finished = entry
        finished.finishedAt = Date()
        finished.outcome = outcome
        finished.detail = detail.map { String($0.prefix(160)) }
        finished.failureCategory = failureCategory
        await persistDiagnostic(finished)
    }

    private func finishManualDiagnostic(
        _ entry: SyncDiagnosticEntry, result: BusyOperation.Result, noData: Bool,
        routeFailure: SyncDiagnosticFailureCategory? = nil
    ) async {
        switch result {
        case .skipped:
            await finishSyncDiagnostic(entry, outcome: .skipped, detail: "Another sync or settings change is in progress.")
        case .interrupted:
            await finishSyncDiagnostic(entry, outcome: .interrupted, detail: "Sync was stopped before completion.")
        case .failed(let category):
            await finishSyncDiagnostic(entry, outcome: .failed, failureCategory: category)
        case .completed where routeFailure != nil:
            await finishSyncDiagnostic(entry, outcome: .failed, failureCategory: routeFailure)
        case .completed where noData:
            await finishSyncDiagnostic(entry, outcome: .noData, detail: "No new Apple Health samples were found.")
        case .completed:
            await finishSyncDiagnostic(entry, outcome: .completed)
        }
    }

    private func recordDiagnostic(
        kind: SyncDiagnosticKind,
        source: SyncDiagnosticSource,
        outcome: SyncDiagnosticOutcome,
        detail: String,
        failureCategory: SyncDiagnosticFailureCategory? = nil
    ) async {
        let now = Date()
        let entry = SyncDiagnosticEntry(
            occurredAt: now, finishedAt: now, kind: kind, source: source,
            appState: diagnosticsAppState, outcome: outcome, detail: detail,
            failureCategory: failureCategory
        )
        await persistDiagnostic(entry)
    }

    private func persistDiagnostic(_ entry: SyncDiagnosticEntry) async {
        guard let store else { return }
        do {
            try await store.saveSyncDiagnostic(entry)
            syncDiagnostics = try await store.recentSyncDiagnostics()
            lastBackgroundWake = try await store.latestBackgroundWake()
        } catch {
            lastError = userMessage(from: error)
        }
    }

    private func persistBackgroundSchedule(at date: Date?, error: String?) async {
        scheduledBackgroundRefreshAt = date
        backgroundScheduleError = error
        try? await store?.setBackgroundRefreshSchedule(at: date, error: error)
    }

    private func hasUsableUploadConfiguration() -> Bool {
        guard settings.storageMode != nil,
              (try? APIClient.validatedRootURL(from: settings.effectiveBackendURL)) != nil else {
            return false
        }
        return (try? hasTokenForCurrentStorageMode()) == true
    }

    private var canRunBackgroundSync: Bool {
        settings.hasRequestedHealthPermissions
            && settings.syncFrequency != .manualOnly
            && hasUsableUploadConfiguration()
    }

    /// Runs `operation` as the busy operation in a stored task so `stopSync()` can cancel it.
    /// Cancelling the calling task (for example, at background task expiry) cancels it quietly.
    /// `stoppable` marks a sync or backfill that the user can stop.
    @discardableResult
    private func runBusy(
        stoppable: Bool = false, foregroundSync: ForegroundSyncKind? = nil,
        _ operation: @escaping @MainActor () async throws -> Void
    ) async -> BusyOperation.Result {
        guard !isSyntheticDiagnosticsFixture,
              !isSavingSettings, BusyOperation.canStart(isBusy: isBusy) else { return .skipped }
        isBusy = true
        self.foregroundSync = foregroundSync
        updateIdleTimer()
        canStopSync = stoppable
        lastError = nil
        actionFeedback = nil
        let task = Task { @MainActor in
            await self.performBusyOperation(operation)
        }
        busyOperation = task
        return await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
    }

    private func performBusyOperation(_ operation: () async throws -> Void) async -> BusyOperation.Result {
        defer {
            let shouldRerun = BusyOperation.shouldRerunPendingSync(
                hasWaiters: hasPendingIncrementalSync, stopRequested: isStoppingSync
            )
            let waiters = pendingIncrementalWaiters
            pendingIncrementalWaiters.removeAll()
            foregroundSync = nil
            updateIdleTimer()
            isBusy = false
            busyOperation = nil
            canStopSync = false
            isStoppingSync = false
            if shouldRerun {
                Task { @MainActor [weak self] in
                    let result = await self?.syncIncremental() ?? .skipped
                    waiters.forEach { $0.resume(returning: result) }
                }
            } else {
                waiters.forEach { $0.resume(returning: .skipped) }
            }
        }
        let result: BusyOperation.Result
        do {
            try await operation()
            result = .completed
        } catch where !Task.isCancelled && !(error is CancellationError) {
            let message = userMessage(from: error)
            result = .failed(Self.diagnosticFailureCategory(from: error))
            lastError = message
            if let foregroundSync, case .historical = foregroundSync { backfillError = message }
            actionFeedback = .failure(message)
            try? await store?.appendLog(SyncLogEntry(level: .error, message: message))
        } catch {
            result = .interrupted
        }
        await refresh()
        if isStoppingSync {
            actionFeedback = .syncStopped
            try? await store?.appendLog(SyncLogEntry(level: .info, message: "Sync stopped."))
            await refresh()
        }
        return Task.isCancelled ? .interrupted : result
    }

    private static func diagnosticFailureCategory(from error: Error) -> SyncDiagnosticFailureCategory {
        if let backfillError = error as? BackfillSyncError,
           case let .categorizedUploadFailed(category) = backfillError {
            return category
        }
        if error is HealthKitManagerError || error is HKError {
            return .healthKit
        }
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

    private func userMessage(from error: Error) -> String {
        if let apiError = error as? APIClientError {
            return apiError.userMessage
        }
        return error.localizedDescription
    }
}
