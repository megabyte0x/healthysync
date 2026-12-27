import Foundation
import CryptoKit
import BackgroundTasks
import HealthKit
import StoreKit
import SwiftUI
import UIKit

@MainActor
struct BackgroundSyncScheduler {
    static let taskIdentifier = "com.megabyte0x.HealthSync.background-sync"

    func scheduleIfNeeded(for frequency: SyncFrequency, now: Date = Date()) async throws -> Date? {
        let earliestBeginDateOrNil = BackgroundSyncSchedule.earliestBeginDate(
            for: frequency, now: now
        )
        guard let earliestBeginDate = earliestBeginDateOrNil else {
            return nil
        }
        assert(earliestBeginDate > now, "A scheduled refresh must begin after now.")

        let pending = await BGTaskScheduler.shared.pendingTaskRequests()
        try Task.checkCancellation()
        // An earlier pending request already covers this frequency, so keep it rather than
        // postponing the system refresh.
        if let request = pending.first(where: { $0.identifier == Self.taskIdentifier }) {
            if (request.earliestBeginDate ?? .distantPast) <= earliestBeginDate {
                return request.earliestBeginDate
            }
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
            .replacingOccurrences(
                of: "No HealthKit samples found for this date range.",
                with: noSamplesFoundForDateRange
            )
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
        message: "Health access request completed. "
            + "You can change access at any time in iPhone Settings."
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
        message: "Sync stopped. Unsent records wait on this iPhone. "
            + "To pause automatic sync too, turn it off under How often."
    )

    static let purchaseCancelled = HealthActionFeedback(
        kind: .info, message: "Purchase cancelled. You weren’t charged."
    )
    static let purchasePending = HealthActionFeedback(
        kind: .info,
        message: "Your purchase is waiting for approval. "
            + "Tap Restore Apple purchases once it’s approved."
    )
    static let noApplePurchase = HealthActionFeedback(
        kind: .info, message: "No Apple purchase found in this Apple account."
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
            "The workout route selection changed. "
                + "Start a new historical sync with the current settings."
        }
    }
}

enum BackfillSync {
    private static let maxRecordsPerUpload = 100
    /// Each historical chunk covers at most this many local days, about one month.
    private static let chunkDays = 30
    /// A historical range is split into at most this many chunks (more than 800 years of
    /// 30-day chunks), so a corrupt date can never make the split spin without end.
    static let chunkCountMax = 10_000

    static func chunks(start: Date, end: Date, calendar: Calendar = .current) -> [SyncDateRange] {
        guard end > start else { return [] }

        var ranges: [SyncDateRange] = []
        var cursor = start
        while cursor < end {
            guard ranges.count < chunkCountMax else { return [] }
            // Each interior boundary is a local midnight so a daily ID belongs to only one chunk.
            let day = calendar.startOfDay(for: cursor)
            guard let boundary = calendar.date(byAdding: .day, value: chunkDays, to: day) else {
                return []
            }
            guard boundary > cursor else { return [] }
            let next = min(boundary, end)
            assert(next > cursor, "Every chunk must move the cursor forward.")
            ranges.append(SyncDateRange(start: cursor, end: next))
            cursor = next
        }
        assert(ranges.first?.start == start, "The first chunk must start at the range start.")
        assert(ranges.last?.end == end, "The last chunk must end at the range end.")
        return ranges
    }

    static func validateUpload(_ result: SyncRunResult) throws {
        try validateNoUploadFailures(result)
        guard result.uploadedCount > 0 else {
            throw BackfillSyncError.uploadFailed(
                "Upload is still queued. Retry after the current sync finishes."
            )
        }
    }

    static func validateNoUploadFailures(_ result: SyncRunResult) throws {
        guard result.failedCount > 0 else { return }
        if let category = result.failureCategory {
            throw BackfillSyncError.categorizedUploadFailed(category)
        }
        let message = result.lastFailure ?? result.messages.last ?? "Upload failed."
        throw BackfillSyncError.uploadFailed(message)
    }

    static func shouldUpload(_ payload: SyncPayload) -> Bool {
        !payload.isEmpty
    }

    static func uploadPayloads(for payload: SyncPayload) -> [SyncPayload] {
        let payloads = payload.chunked(maxRecords: maxRecordsPerUpload)
        assert(maxRecordsPerUpload > 0, "An upload must hold at least one record.")
        return payloads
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
        assert(
            (outcome == .failed) == (failureCategory != nil),
            "Only a failed sync names a failure category."
        )
    }
}

/// What Sync Now does when it starts while the iPhone is locked.
enum SyncNowLockedPolicy: Equatable {
    /// Report that the iPhone is locked and send nothing.
    case refuse
    /// Send the uploads already queued for the destination. HealthKit can't read while the
    /// iPhone is locked, so new Apple Health data waits for a run after unlock.
    case sendQueuedUploads
}

enum SyncNowOutcome: Equatable {
    case deviceLocked
    /// The iPhone was locked, so only uploads already queued could go out. The values say
    /// whether any upload was sent and how many are still queued for a later retry.
    case readsWaitForUnlock(sentQueuedUploads: Bool, stillQueued: Int)
    /// HealthSync was saving a settings change, so the run did not start.
    case settingsUpdating
    /// The run could not claim the sync, for example because another one started first.
    case couldNotStart
    case healthDataUnavailable
    case permissionsRequired
    case healthTypesRequired
    case initialImportRequired
    case alreadyRunning
    case interrupted
    case completed
    case noNewData
    case uploadsPending(Int)
    /// The destination couldn't be reached this time: the iPhone was offline, or the server timed
    /// out, refused the connection or asked HealthSync to slow down. The uploads stay queued.
    case destinationUnavailable(String)
    case failed(String)

    var dialogMessage: String {
        switch self {
        case .deviceLocked:
            "Unlock your iPhone and run Sync Now again; sync requires access to protected data."
        case let .readsWaitForUnlock(sentQueuedUploads, stillQueued):
            Self.readsWaitForUnlockMessage(sent: sentQueuedUploads, stillQueued: stillQueued)
        case .settingsUpdating:
            "HealthSync is updating its settings. Try Sync Now again shortly."
        case .couldNotStart:
            "Sync couldn't start. Try again."
        case .healthDataUnavailable:
            "Apple Health isn't available on this device. Use a device that supports HealthKit."
        case .permissionsRequired:
            "Open HealthSync, select health data, "
                + "and grant Apple Health access before using Sync Now."
        case .healthTypesRequired:
            "Open HealthSync and choose at least one health data type before using Sync Now."
        case .initialImportRequired:
            "Open HealthSync and finish the initial import before using Sync Now."
        case .alreadyRunning:
            "A sync is already running, so this run was skipped. That sync sends what it found."
        case .interrupted:
            "Sync was stopped before it completed."
        case .completed:
            "Sync completed. The configured destination acknowledged all submitted uploads."
        case .noNewData:
            "Sync checked the selected Apple Health data, but nothing new was available to upload. "
                + "If you expected records, check HealthSync's permissions in iOS Settings."
        case let .uploadsPending(count):
            Self.uploadsPendingMessage(count: count)
        case let .destinationUnavailable(message):
            message
        case let .failed(message):
            message
        }
    }

    private static func readsWaitForUnlockMessage(sent: Bool, stillQueued: Int) -> String {
        assert(stillQueued >= 0, "A queue count never goes negative.")
        let start = sent
            ? "Your iPhone is locked, so HealthSync sent the uploads that were waiting. "
                + "New Apple Health data syncs after you unlock."
            : "Your iPhone is locked, so HealthSync can't read Apple Health yet. "
                + "New data syncs after you unlock."
        guard stillQueued > 0 else { return start }
        let waiting = stillQueued == 1 ? "upload still waits" : "uploads still wait"
        return start + " \(stillQueued) \(waiting) for a retry."
    }

    private static func uploadsPendingMessage(count: Int) -> String {
        let remaining = count == 1 ? "upload remains" : "uploads remain"
        return "Sync is incomplete: \(count) \(remaining) queued for retry."
    }

    static func failureMessage(from error: Error) -> String {
        if let healthError = error as? HealthKitManagerError {
            switch healthError {
            case .healthDataUnavailable:
                return SyncNowOutcome.healthDataUnavailable.dialogMessage
            case .authorizationNotDetermined:
                return SyncNowOutcome.permissionsRequired.dialogMessage
            case .noDataTypesSelected:
                return SyncNowOutcome.healthTypesRequired.dialogMessage
            default:
                break
            }
        }
        if let message = healthKitFailureMessage(from: error as NSError) {
            return message
        }
        if (error as? KeychainError)?.isDeviceLocked == true {
            return "Unlock your iPhone and run Sync Now again to access the saved sync credentials."
        }
        if let apiError = error as? APIClientError {
            return apiClientFailureMessage(from: apiError)
        }
        return error.localizedDescription
    }

    /// Returns the Sync Now message for a HealthKit framework error, or `nil` for other errors.
    private static func healthKitFailureMessage(from error: NSError) -> String? {
        guard error.domain == HKErrorDomain else { return nil }
        if error.code == HKError.Code.errorDatabaseInaccessible.rawValue {
            return "Unlock your iPhone and run Sync Now again; "
                + "Apple Health data is protected while the device is locked."
        }
        if error.code == HKError.Code.errorHealthDataUnavailable.rawValue {
            return "Apple Health isn't available on this device. "
                + "Use a device that supports HealthKit."
        }
        if error.code == HKError.Code.errorHealthDataRestricted.rawValue {
            return "Apple Health access is restricted on this device. "
                + "Check device restrictions and try again."
        }
        return nil
    }

    private static func apiClientFailureMessage(from error: APIClientError) -> String {
        switch error {
        case .noStorageDestination:
            return "Open HealthSync Settings and choose a storage destination "
                + "before using Sync Now."
        case .missingToken:
            return "Open HealthSync Settings and add an auth token before using Sync Now."
        case .missingBackendURL, .invalidBackendURL:
            return "Open HealthSync Settings and set the backend URL before using Sync Now."
        default:
            return error.userMessage
        }
    }
}

/// The values one historical sync run reads but never changes.
private struct BackfillRunContext {
    let types: Set<HealthDataType>
    let mode: BackfillDataMode
    let includeRoutes: Bool
    let configuration: UploadConfiguration
    let calendar: Calendar
    let requestedRange: SyncDateRange
    let scope: String
    /// Chunks times selected types, at least one so that progress never divides by zero.
    let unitCountTotal: Double
}

/// The mutable state of one historical sync run. It is a class because the busy operation,
/// the HealthKit page callback and the diagnostic that finishes the run all share it.
private final class BackfillRunState {
    var uploadedAny = false
    var routeFailure: SyncDiagnosticFailureCategory?
    var checkpoints: [String: HistoryImportCheckpoint] = [:]
    var completedUnitCount = 0
    /// Pages staged per unit within the current chunk; reset at the start of each chunk.
    var pageCounts: [String: Int] = [:]

    func record(_ result: WorkoutRouteUploadResult) {
        assert(result.uploadedCount >= 0, "An upload count cannot be negative.")
        uploadedAny = uploadedAny || result.uploadedCount > 0
        // The first route failure is the one the diagnostic reports.
        routeFailure = routeFailure ?? result.failureCategory
    }

    func apply(_ updates: [HistoryImportCheckpoint]) {
        let completedUnitCountBefore = completedUnitCount
        for update in updates {
            let wasComplete = checkpoints[update.unit]?.isComplete == true
            checkpoints[update.unit] = update
            if update.isComplete && !wasComplete { completedUnitCount += 1 }
        }
        assert(completedUnitCount >= completedUnitCountBefore, "Completed units never decrease.")
        assert(completedUnitCount - completedUnitCountBefore <= updates.count, "One per update.")
    }
}

@MainActor
final class AppState: ObservableObject {
    #if HEALTHSYNC_DEVICE_CHECKS
    // Device checks only: HEALTHSYNC_DC_TIMER_SECONDS shortens the in-app automatic sync interval
    // so the scene-transition behavior can be observed in minutes. Shipping builds never compile
    // this.
    static let shared = AppState(waitForPeriodicSync: { duration in
        let environment = ProcessInfo.processInfo.environment
        if let seconds = environment["HEALTHSYNC_DC_TIMER_SECONDS"].flatMap(Double.init) {
            try await Task.sleep(for: .seconds(seconds))
        } else {
            try await Task.sleep(for: duration)
        }
    })
    #else
    static let shared = AppState()
    #endif
    /// Uploaded batches stay in the local queue this long for the sync log, then are pruned.
    private static let uploadedRetentionSeconds: TimeInterval = 7 * 24 * 60 * 60
    /// Home shows the newest syncs. One sync writes a log entry for every hundred records, so
    /// this many entries are read to join them into a few lines.
    static let recentLogsCountMax = 200
    /// The activity list reads at most this many log entries.
    static let activityLogsCountMax = 2_000
    /// The manual "Sync last 24 hours" action reads this window.
    private static let manualSyncWindowSeconds: TimeInterval = 24 * 60 * 60
    /// A diagnostic detail is stored with at most this many characters.
    private static let diagnosticDetailCharactersMax = 160
    /// Historical sync progress stays below this until the whole range is staged and uploaded.
    private static let backfillProgressBeforeFinishMax = 0.99
    /// Each staged page of an unfinished unit adds this much of a unit to the progress.
    private static let backfillPageProgressStep = 0.1
    /// An unfinished unit adds at most this much of a unit to the progress, however many pages.
    private static let backfillPageProgressMax = 0.9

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
    @Published var backendFeedback: HealthActionFeedback?
    @Published private(set) var isSavingSettings = false
    @Published private(set) var isTestingConnection = false
    @Published private(set) var hostedBillingStatus: HostedBillingStatusResponse?
    @Published private(set) var isBillingBusy = false
    @Published var billingFeedback: HealthActionFeedback?
    /// True while a sync or backfill runs, so the UI offers Stop sync.
    @Published private(set) var canStopSync = false
    @Published private(set) var isStoppingSync = false

    private let storeURL: URL?
    private var store: SQLiteLocalStore?
    private var syncEngine: SyncEngine?
    private var incrementalSyncRunner: IncrementalSyncRunner?
    private var approvedTypes = AppSettings.default.selectedTypes
    private var approvedIncludeWorkoutRoutes = AppSettings.default.includeWorkoutRoutes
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
    /// Incremental sync requests that wait for the busy operation are bounded, so a burst of
    /// HealthKit callbacks cannot grow the queue without end. Requests past the bound are skipped,
    /// because the queued rerun already covers them.
    private static let pendingIncrementalWaitersMax = 1_000
    var hasPendingIncrementalSync: Bool { !pendingIncrementalWaiters.isEmpty }
    private let apiSession: URLSession
    private let incrementalSyncReader: (any HealthKitSyncReading)?
    private let healthDataAvailable: () -> Bool
    private let protectedDataAvailable: @MainActor () -> Bool
    private let setIdleTimerDisabled: @MainActor (Bool) -> Void
    private var scenePhase: ScenePhase = .inactive
    private var keepsScreenAwake = false

    #if DEBUG
    private var isScreenFixture = false
    #endif

    var isSyntheticDiagnosticsFixture: Bool {
        #if DEBUG
        isScreenFixture
            || ProcessInfo.processInfo.arguments.contains("-HealthSyncDiagnosticsFixture")
        #else
        false
        #endif
    }

    init(
        storeURL: URL? = nil,
        keychain: any TokenProviding = KeychainStore(),
        apiSession: URLSession = .shared,
        incrementalSyncReader: (any HealthKitSyncReading)? = nil,
        healthDataAvailable: @escaping () -> Bool = { HKHealthStore.isHealthDataAvailable() },
        protectedDataAvailable: @escaping @MainActor () -> Bool = {
            UIApplication.shared.isProtectedDataAvailable
        },
        setIdleTimerDisabled: @escaping @MainActor (Bool) -> Void = {
            UIApplication.shared.isIdleTimerDisabled = $0
        },
        waitForPeriodicSync: @escaping @Sendable (Duration) async throws -> Void = {
            try await Task.sleep(for: $0)
        }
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
        needsInitialImport
            && settings.hasRequestedHealthPermissions
            && !approvedTypes.isEmpty
            && hasChosenStorageDestination
    }

    var backfillResumeUnavailableReason: String? {
        guard let request = resumableBackfillRequest else { return nil }
        guard hasChosenStorageDestination, request.destination == settings.uploadDestination else {
            return "Choose the storage destination used by this historical sync to resume it."
        }
        guard request.selectedTypes == approvedTypes else {
            return "Restore the selected Health data types "
                + "used by this historical sync to resume it."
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
        assert(keepsScreenAwake == shouldKeepScreenAwake, "The idle timer state must follow.")
    }

    func bootstrap() async {
        if let bootstrapTask {
            await bootstrapTask.value
            return
        }

        let task = Task<Void, Never> { @MainActor [weak self] in
            guard let self else { return }
            await self.performBootstrap()
            // A launch before the first unlock after a restart can't open the local store. Let
            // the next call try again instead of keeping this process without its data.
            if self.store == nil && !self.isSyntheticDiagnosticsFixture {
                self.bootstrapTask = nil
            }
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
            assert(syncEngine != nil, "Bootstrap creates the sync engine with the store.")
            assert(incrementalSyncRunner != nil, "Bootstrap creates the runner with the store.")
            settings = try await localStore.loadSettings()
            approvedTypes = settings.selectedTypes
            approvedIncludeWorkoutRoutes = settings.includeWorkoutRoutes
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
            let pruneCutoff = Date().addingTimeInterval(-Self.uploadedRetentionSeconds)
            try await localStore.pruneUploaded(olderThan: pruneCutoff)
            await refresh()
        } catch {
            lastError = userMessage(from: error)
        }
    }

    func refresh() async {
        guard let store else { return }
        do {
            status = try await store.syncStatus()
            logs = try await store.recentLogs(limit: Self.recentLogsCountMax)
            syncDiagnostics = try await store.recentSyncDiagnostics()
            lastBackgroundWake = try await store.latestBackgroundWake()
            let schedule = try await store.backgroundRefreshSchedule()
            scheduledBackgroundRefreshAt = schedule.requestedAt
            backgroundScheduleError = schedule.error
        } catch {
            lastError = userMessage(from: error)
        }
    }

    /// The log for the activity list, newest first and at most `activityLogsCountMax` entries.
    func activityLogs() async -> [SyncLogEntry] {
        guard let store else { return logs }
        do {
            return try await store.recentLogs(limit: Self.activityLogsCountMax)
        } catch {
            lastError = userMessage(from: error)
            return logs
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
                appState: .foreground, outcome: .noData,
                detail: "No new Apple Health samples were found."
            )
        ]
        lastBackgroundWake = syncDiagnostics.first(where: \.isBackgroundWake)
        assert(lastBackgroundWake != nil, "The full fixture must contain a background wake.")
    }

    #if DEBUG
    /// Shows one fixed state for a test or a picture. From then on nothing is read or sent.
    func show(_ fixture: AppStateFixture) {
        isScreenFixture = true
        shouldShowOnboarding = fixture.isSettingUp
        settings = fixture.settings
        approvedTypes = fixture.approvedTypes
        permissionSummary = fixture.settings.hasRequestedHealthPermissions
            ? "Requested" : "Not requested"
        status = fixture.status
        logs = fixture.logs
        syncDiagnostics = fixture.runs
        lastBackgroundWake = fixture.runs.first(where: \.isBackgroundWake)
        scheduledBackgroundRefreshAt = fixture.nextRefreshAt
        needsInitialImport = fixture.needsInitialImport
        isBusy = fixture.foregroundSync != nil
        canStopSync = fixture.foregroundSync != nil
        foregroundSync = fixture.foregroundSync
        initialImportProgress = fixture.progress
        backfillProgress = fixture.progress
        backfillError = fixture.backfillError
        resumableBackfillRequest = fixture.resumableBackfill
        hostedBillingStatus = fixture.billing
        hostedAgentToken = fixture.agentToken
        billingFeedback = fixture.billingFeedback
        actionFeedback = fixture.actionFeedback
        lastError = fixture.lastError
        assert(isSyntheticDiagnosticsFixture, "A fixture never starts external work.")
    }
    #endif

    /// True once the user explicitly chose a storage destination and its credentials are saved.
    var hasChosenStorageDestination: Bool {
        hasUsableUploadConfiguration()
    }

    /// Asks for the saved types, or for the selection of a setup that isn't finished. Unsaved
    /// edits are dropped, because only the selection screen shows and saves them.
    func askForHealthAccess() async {
        if settings.hasRequestedHealthPermissions {
            settings.selectedTypes = approvedTypes
            settings.includeWorkoutRoutes = approvedIncludeWorkoutRoutes
        }
        await connectAppleHealth()
    }

    /// Runs `work` and returns what it reported, so that the screen that started it can show it.
    /// The report is taken away from Home, where it would describe something else.
    func feedback(from work: () async -> Void) async -> HealthActionFeedback {
        actionFeedback = nil
        await work()
        let feedback = actionFeedback
        actionFeedback = nil
        lastError = nil
        return feedback ?? HealthActionFeedback(
            kind: .info, message: "Another action is running. Try again when it finishes."
        )
    }

    func connectAppleHealth() async {
        guard !isSyntheticDiagnosticsFixture else { return }
        guard !isSavingSettings else { return }
        if canStopSync { await stopSync() }
        await runBusy { [self] in
            guard settings.storageMode != nil else { throw APIClientError.noStorageDestination }
            let types = settings.selectedTypes
            if types.isEmpty {
                guard settings.hasRequestedHealthPermissions else {
                    throw HealthKitManagerError.noDataTypesSelected
                }
            } else {
                let includeRoutes = await shouldRequestWorkoutRoutePermission(
                    destination: settings.uploadDestination,
                    appVersion: Self.routeCapabilityVersion
                )
                try await healthKit.requestReadPermissions(
                    for: types, includeWorkoutRoutes: includeRoutes
                )
            }
            try Task.checkCancellation()
            try await saveHealthSelection(types)
            assert(approvedTypes == types, "Saving the selection must approve exactly its types.")
            shouldShowOnboarding = false
            permissionSummary = "Requested"
            actionFeedback = types.isEmpty
                ? HealthActionFeedback(
                    kind: .info,
                    message: "No health categories selected. Unsent samples were removed."
                )
                : .permissionRequested
            await startObserversIfPossible()
            updateAutomaticSyncScheduling()
            await refresh()
        }
    }

    /// The types that leave this iPhone now. `settings.selectedTypes` can hold unsaved edits.
    var approvedHealthTypes: Set<HealthDataType> { approvedTypes }

    var hasUnsavedHealthSelection: Bool {
        if settings.selectedTypes != approvedTypes { return true }
        return settings.includeWorkoutRoutes != approvedIncludeWorkoutRoutes
    }

    func set(type: HealthDataType, enabled: Bool) {
        if enabled {
            settings.selectedTypes.insert(type)
        } else {
            settings.selectedTypes.remove(type)
        }
    }

    var hasHostedIngestToken: Bool {
        let token = (try? readUploadToken(for: .hostedHealthSync)) ?? ""
        return !token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var hasCustomToken: Bool {
        let token = (try? readUploadToken(for: .customBackend)) ?? ""
        return !token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private func saveDestination(_ save: () async throws -> Bool) async -> Bool {
        guard !isSyntheticDiagnosticsFixture else { return false }
        guard !isSavingSettings else { return false }
        guard !isTestingConnection else { return false }
        // A running sync blocks the save only when the user cannot stop it.
        guard !isBusy || canStopSync else { return false }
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
    func createHostedStorageWithAppleIAP(plan: HostedBillingPlanSlug) async -> Bool {
        await createHostedStorageWithAppleIAP(plan: plan, purchase: purchaseNewHostedPlan)
    }

    struct HostedOnboardingPurchase {
        let signedTransaction: String
        let finish: () async -> Void
    }

    func createHostedStorageWithAppleIAP(
        plan: HostedBillingPlanSlug,
        purchase: (HostedBillingPlanSlug) async throws -> HostedOnboardingPurchase?
    ) async -> Bool {
        guard !isSyntheticDiagnosticsFixture, !isBillingBusy,
              !isSavingSettings, !isTestingConnection, !isBusy || canStopSync else { return false }
        isBillingBusy = true
        billingFeedback = nil
        lastError = nil
        defer { isBillingBusy = false }

        let transaction: HostedOnboardingPurchase
        let pendingWorkspace: HostedWorkspaceProvisioningResponse?
        do {
            let existingToken = try readUploadToken(for: .hostedHealthSync)?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard existingToken?.isEmpty != false else { return false }
            pendingWorkspace = try keychain.readPendingHostedWorkspace()
            guard let result = try await purchase(plan) else { return false }
            transaction = result
        } catch {
            lastError = userMessage(from: error)
            return false
        }

        let saved = await saveDestination {
            let client = APIClient(session: apiSession, maxAttempts: 1)
            let workspace: HostedWorkspaceProvisioningResponse
            if let pendingWorkspace {
                workspace = pendingWorkspace
            } else {
                workspace = try await client.provisionHostedWorkspace(
                    baseURL: AppSettings.hostedBackendURL, label: "Personal Health"
                )
                try keychain.savePendingHostedWorkspace(workspace)
            }
            let verified = try await client.submitAppleBillingTransaction(
                baseURL: AppSettings.hostedBackendURL, token: workspace.ingestToken,
                signedTransaction: transaction.signedTransaction
            )
            guard verified.state == "plus" else { throw APIClientError.invalidResponse }
            let stoppedSync = try await applyHostedWorkspace(workspace)
            await transaction.finish()
            try? keychain.savePendingHostedWorkspace(nil)
            return stoppedSync
        }
        if saved { await refreshHostedBillingStatus() }
        return saved
    }

    private func purchaseNewHostedPlan(
        _ plan: HostedBillingPlanSlug
    ) async throws -> HostedOnboardingPurchase? {
        for await result in Transaction.unfinished {
            if case .verified(let transaction) = result,
               transaction.productID == plan.appleProductID,
               transaction.revocationDate == nil, let expiration = transaction.expirationDate,
               expiration > .now {
                return HostedOnboardingPurchase(signedTransaction: result.jwsRepresentation) {
                    await transaction.finish()
                }
            }
        }
        guard let product = try await Product.products(for: [plan.appleProductID]).first else {
            lastError = "App Store plan \(plan.priceLabel) is not available yet."
            return nil
        }
        switch try await product.purchase() {
        case .success(let result):
            guard case .verified(let transaction) = result else {
                lastError = "Apple could not verify this purchase."
                return nil
            }
            return HostedOnboardingPurchase(signedTransaction: result.jwsRepresentation) {
                await transaction.finish()
            }
        case .userCancelled:
            billingFeedback = .purchaseCancelled
            return nil
        case .pending:
            billingFeedback = .purchasePending
            return nil
        @unknown default:
            return nil
        }
    }

    /// Buys a plan with Apple and makes HealthSync storage the destination. It creates the
    /// storage when this iPhone has none yet.
    func subscribeToPlus(plan: HostedBillingPlanSlug) async -> Bool {
        guard hasHostedIngestToken else { return await createHostedStorageWithAppleIAP(plan: plan) }
        guard await purchaseHostedPlanWithAppleIAP(plan: plan) else { return false }
        return await useHostedStorageIfNeeded()
    }

    /// Finds a plan that was bought with Apple earlier and makes HealthSync storage the
    /// destination. On an iPhone without storage, the purchase creates it.
    func restorePlus() async -> Bool {
        guard hasHostedIngestToken else {
            let restored = await createHostedStorageWithAppleIAP(
                plan: .hostedYearly, purchase: { _ in try await self.restoredHostedPlan() }
            )
            if !restored && lastError == nil && billingFeedback == nil {
                billingFeedback = .noApplePurchase
            }
            return restored
        }
        guard await restoreAppleHostedPurchases() else { return false }
        return await useHostedStorageIfNeeded()
    }

    private func useHostedStorageIfNeeded() async -> Bool {
        guard settings.storageMode != .hostedHealthSync else { return true }
        return await useHostedStorage()
    }

    /// The newest valid subscription in this Apple account, or `nil` when it has none.
    private func restoredHostedPlan() async throws -> HostedOnboardingPurchase? {
        try await AppStore.sync()
        // StoreKit ends this sequence after the account's current entitlements.
        for await result in Transaction.currentEntitlements {
            guard case .verified(let transaction) = result else { continue }
            guard HostedBillingPlanSlug.allAppleProductIDs.contains(transaction.productID) else {
                continue
            }
            return HostedOnboardingPurchase(signedTransaction: result.jwsRepresentation) {
                await transaction.finish()
            }
        }
        return nil
    }

    /// Asks the server for the latest plan and says what it answered.
    func checkHostedPlan() async {
        guard !isSyntheticDiagnosticsFixture else { return }
        guard !isBillingBusy else { return }
        guard let token = hostedIngestTokenForBilling() else { return }
        isBillingBusy = true
        billingFeedback = nil
        defer { isBillingBusy = false }
        do {
            let client = APIClient(session: apiSession, maxAttempts: 1)
            let status = try await client.fetchHostedBillingStatus(
                baseURL: AppSettings.hostedBackendURL, token: token
            )
            hostedBillingStatus = status
            let state = HostedPlanState(status)
            billingFeedback = HealthActionFeedback(
                kind: state.isOn ? .success : .info,
                message: state.isOn ? "The plan is active." : "No active plan found yet."
            )
        } catch {
            billingFeedback = .failure(userMessage(from: error))
        }
    }

    @discardableResult
    func createHostedStorage() async -> Bool {
        let saved = await saveDestination { try await createHostedWorkspace() }
        if saved { await refreshHostedBillingStatus() }
        return saved
    }

    @discardableResult
    func useHostedStorage() async -> Bool {
        let saved = await saveDestination {
            guard hasHostedIngestToken else { throw APIClientError.missingToken }
            var candidate = settings
            candidate.storageMode = .hostedHealthSync
            return try await commitDestination(candidate)
        }
        if saved { await refreshHostedBillingStatus() }
        return saved
    }

    /// Tests the backend URL and token the user entered and, only when the backend accepts the
    /// test upload, saves them as the upload destination. Returns whether the destination was
    /// saved.
    func useOwnBackend(backendURL: String, tokenDraft: String) async -> Bool {
        await saveDestination {
            let configuration = try await customUploadConfiguration(
                backendURL: backendURL, tokenDraft: tokenDraft
            )
            try await sendConnectionTest(configuration: configuration)

            let previousToken = try readUploadToken(for: .customBackend)?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let previousDestination = UploadConfiguration.destinationKey(for: settings.backendURL)
            let credentialsChanged = configuration.destination != previousDestination
                || configuration.token != previousToken
            var candidate = settings
            candidate.backendURL = backendURL
            candidate.storageMode = .customBackend
            return try await commitDestination(
                candidate, uploadToken: credentialsChanged ? configuration.token : nil
            )
        }
    }

    private func customUploadConfiguration(
        backendURL: String, tokenDraft: String
    ) async throws -> UploadConfiguration {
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
            ? (try readUploadToken(for: .customBackend) ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            : draft
        guard !token.isEmpty else { throw APIClientError.missingToken }
        return UploadConfiguration(
            baseURL: baseURL,
            token: token,
            deviceID: try await store.deviceID(),
            appVersion: Self.appVersion
        )
    }

    private func commitDestination(
        _ candidate: AppSettings, uploadToken: String? = nil
    ) async throws -> Bool {
        guard let store else { throw APIClientError.invalidResponse }
        var candidate = candidate
        candidate.migrateHostedEndpoints()
        let draftIncludeWorkoutRoutes = candidate.includeWorkoutRoutes
        let savedSettings = try await store.loadSettings()
        candidate.includeWorkoutRoutes = savedSettings.includeWorkoutRoutes
        candidate.workoutRouteUnsupportedDestinations =
            savedSettings.workoutRouteUnsupportedDestinations
        guard let candidateMode = candidate.storageMode,
              let destination = candidate.uploadDestination,
              let candidateToken = try uploadToken ?? readUploadToken(for: candidateMode) else {
            throw APIClientError.missingToken
        }
        let key = try uploadAuthorizationKey()
        let authorization = Self.uploadAuthorization(
            for: candidateMode, destination: destination, token: candidateToken, key: key
        )
        let previousAuthorization = try currentUploadAuthorization(key: key)
        let replacingAuthorization = uploadToken != nil
            || settings.storageMode != candidate.storageMode
            || settings.uploadDestination != candidate.uploadDestination
        let stoppedSync = replacingAuthorization && canStopSync
        if stoppedSync { await stopSync() }

        let newID = uploadToken.map { _ in UUID() }
        var oldID: UUID?
        if let uploadToken, let newID {
            oldID = try commitDestinationSaveToken(uploadToken, id: newID, into: &candidate)
        }
        candidate.selectedTypes = approvedTypes
        assert(candidate.storageMode == candidateMode, "The saved mode is the checked mode.")
        let discarded: (batches: Int, workoutRouteParts: Int)
        do {
            discarded = try await store.saveDestinationWithDiscardCounts(
                candidate, authorization: authorization,
                previousAuthorization: previousAuthorization
            )
        } catch {
            // The new token was never committed, so remove it; the store error is what matters.
            if let newID { try? keychain.deleteUploadToken(id: newID) }
            throw error
        }
        // A stale token left behind is harmless, so a failed delete must not undo the commit.
        if let oldID { try? keychain.deleteUploadToken(id: oldID) }
        candidate.selectedTypes = settings.selectedTypes // Keep unsaved UI edits as drafts.
        candidate.includeWorkoutRoutes = draftIncludeWorkoutRoutes
        settings = candidate
        resumableBackfillRequest = try await store.resumableBackfillRequest()
        hasStoredToken = try hasTokenForCurrentStorageMode()

        if discarded.batches > 0 || discarded.workoutRouteParts > 0 {
            await commitDestinationLogDiscarded(discarded, destination: candidate.uploadDestination)
        }
        return stoppedSync
    }

    /// The authorization of the destination saved before this change, or `nil` when none is.
    private func currentUploadAuthorization(key: SymmetricKey) throws -> String? {
        try settings.storageMode.flatMap { mode in
            guard let destination = settings.uploadDestination else { return nil }
            guard let token = try readUploadToken(for: mode) else { return nil }
            return Self.uploadAuthorization(
                for: mode, destination: destination, token: token, key: key
            )
        }
    }

    /// Saves a new upload token under `id`, points the candidate's storage mode at it, and
    /// returns the identifier it replaced.
    private func commitDestinationSaveToken(
        _ uploadToken: String, id: UUID, into candidate: inout AppSettings
    ) throws -> UUID? {
        try keychain.saveUploadToken(uploadToken, id: id)
        let replacedID: UUID?
        if candidate.storageMode == .hostedHealthSync {
            replacedID = candidate.hostedIngestTokenID
            candidate.hostedIngestTokenID = id
            assert(candidate.hostedIngestTokenID == id, "The hosted token must use the new id.")
        } else {
            replacedID = candidate.customTokenID
            candidate.customTokenID = id
            assert(candidate.customTokenID == id, "The custom token must point at the new id.")
        }
        assert(replacedID != id, "A freshly generated token id cannot already be saved.")
        return replacedID
    }

    private func commitDestinationLogDiscarded(
        _ discarded: (batches: Int, workoutRouteParts: Int), destination: String?
    ) async {
        assert(discarded.batches >= 0, "A discard count cannot be negative.")
        assert(discarded.workoutRouteParts >= 0, "A discard count cannot be negative.")
        let host = UploadConfiguration.host(of: destination ?? "")
        let message = "Discarded \(discarded.batches) queued uploads and "
            + "\(discarded.workoutRouteParts) workout route parts while configuring \(host). "
            + "They won't be re-sent from the local queue."
        // The log entry is informational; failing to write it must not fail the save.
        try? await store?.appendLog(SyncLogEntry(level: .info, message: message))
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
                    let client = APIClient(session: apiSession, maxAttempts: 1)
                    let response = try await client.resetHostedWorkspace(
                        baseURL: AppSettings.hostedBackendURL,
                        token: ingestToken,
                        label: "Personal Health"
                    )
                    _ = try await applyHostedWorkspace(response)
                } catch APIClientError.authRejected {
                    // The saved ingest token no longer opens a workspace, so start a new one.
                    _ = try await createHostedWorkspace()
                }
            }

            actionFeedback = HealthActionFeedback(
                kind: .success, message: "Your new storage is ready. Give agents the new token."
            )
            await startObserversIfPossible()
            updateAutomaticSyncScheduling()
        }
        await refreshHostedBillingStatus()
    }

    func refreshHostedAgentToken() async {
        guard !isSyntheticDiagnosticsFixture else { return }
        guard !isSavingSettings else { return }
        await runBusy { [self] in
            guard let store else { throw APIClientError.invalidResponse }
            let ingestToken = (try readUploadToken(for: .hostedHealthSync) ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !ingestToken.isEmpty else { throw APIClientError.missingToken }

            let client = APIClient(session: apiSession, maxAttempts: 1)
            let response = try await client.refreshHostedAgentToken(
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
            actionFeedback = HealthActionFeedback(
                kind: .success, message: "Here is the new token. The old one no longer works."
            )
        }
    }

    private func applyHostedWorkspace(
        _ response: HostedWorkspaceProvisioningResponse
    ) async throws -> Bool {
        var candidate = settings
        candidate.storageMode = .hostedHealthSync
        candidate.hostedWorkspaceID = response.workspaceID
        candidate.hostedAgentEndpoint = response.agentEndpoint
        let stoppedSync = try await commitDestination(candidate, uploadToken: response.ingestToken)
        assert(settings.storageMode == .hostedHealthSync, "The hosted destination must be saved.")
        try keychain.saveHostedAgentToken(response.agentToken)
        hostedAgentToken = response.agentToken
        return stoppedSync
    }

    static let appleManageSubscriptionsURL = URL(
        string: "https://apps.apple.com/account/subscriptions"
    )!

    var isHostedStorageEntitled: Bool {
        hostedBillingStatus?.accessAllowed ?? true
    }

    @discardableResult
    func refreshHostedBillingStatus() async -> HostedBillingStatusResponse? {
        guard !isSyntheticDiagnosticsFixture else { return nil }
        guard let token = hostedIngestTokenForBilling() else {
            hostedBillingStatus = nil
            return nil
        }
        let client = APIClient(session: apiSession, maxAttempts: 1)
        do {
            let response = try await client.fetchHostedBillingStatus(
                baseURL: AppSettings.hostedBackendURL, token: token
            )
            hostedBillingStatus = response
            return response
        } catch {
            return hostedBillingStatus
        }
    }

    @discardableResult
    func purchaseHostedPlanWithAppleIAP(plan: HostedBillingPlanSlug) async -> Bool {
        guard !isSyntheticDiagnosticsFixture else { return false }
        guard !isBillingBusy else { return false }
        isBillingBusy = true
        billingFeedback = nil
        lastError = nil
        defer { isBillingBusy = false }

        if !hasHostedIngestToken {
            let created = await createHostedStorage()
            guard created else { return false }
        }
        guard let token = hostedIngestTokenForBilling() else {
            let message = APIClientError.missingToken.userMessage
            lastError = message
            billingFeedback = .failure(message)
            return false
        }

        do {
            let products = try await Product.products(for: [plan.appleProductID])
            guard let product = products.first else {
                let message = "App Store plan \(plan.priceLabel) is not available yet."
                lastError = message
                billingFeedback = .failure(message)
                return false
            }
            let purchaseResult = try await product.purchase()
            return try await handleApplePurchaseResult(purchaseResult, token: token)
        } catch {
            let message = error.localizedDescription
            lastError = message
            billingFeedback = .failure(message)
            return false
        }
    }

    /// Turns on a plan that was bought on the website, and makes storage for it when there is none.
    func turnOnWebPurchase(_ purchase: WebPurchase) async -> Bool {
        guard !isSyntheticDiagnosticsFixture, !isBillingBusy else { return false }
        // The payment provider calls the code of a purchase a license key, and so does the server.
        let key = purchase.code
        isBillingBusy = true
        billingFeedback = nil
        lastError = nil
        defer { isBillingBusy = false }

        let client = APIClient(session: apiSession, maxAttempts: 1)
        do {
            if let token = hostedIngestTokenForBilling() {
                hostedBillingStatus = try await client.redeemHostedLicense(
                    baseURL: AppSettings.hostedBackendURL, token: token, licenseKey: key
                )
                if settings.storageMode != .hostedHealthSync {
                    guard await useHostedStorage() else { return false }
                }
            } else {
                var redemptionError: Error?
                let saved = await saveDestination {
                    let workspace: HostedWorkspaceProvisioningResponse
                    if let pending = try keychain.readPendingHostedWorkspace() {
                        workspace = pending
                    } else {
                        workspace = try await client.provisionHostedWorkspace(
                            baseURL: AppSettings.hostedBackendURL, label: "Personal Health"
                        )
                        try keychain.savePendingHostedWorkspace(workspace)
                    }
                    let status: HostedBillingStatusResponse
                    do {
                        status = try await client.redeemHostedLicense(
                            baseURL: AppSettings.hostedBackendURL,
                            token: workspace.ingestToken, licenseKey: key
                        )
                    } catch {
                        redemptionError = error
                        throw error
                    }
                    let stoppedSync = try await applyHostedWorkspace(workspace)
                    hostedBillingStatus = status
                    try? keychain.savePendingHostedWorkspace(nil)
                    return stoppedSync
                }
                if let redemptionError { throw redemptionError }
                guard saved else { return false }
            }
            billingFeedback = HealthActionFeedback(kind: .success, message: "Plus is on.")
            return true
        } catch APIClientError.serverRejected(422) {
            lastError = "This purchase isn’t active. If you were charged, write to support."
        } catch APIClientError.serverRejected(409) {
            lastError = "This purchase is used elsewhere, or your storage already has a plan."
        } catch {
            lastError = "Plus could not be turned on. Try again."
        }
        return false
    }

    private func handleApplePurchaseResult(
        _ result: Product.PurchaseResult,
        token: String
    ) async throws -> Bool {
        switch result {
        case .success(let verification):
            guard case .verified(let transaction) = verification else {
                let message = "Apple could not verify this purchase."
                lastError = message
                billingFeedback = .failure(message)
                return false
            }
            let client = APIClient(session: apiSession, maxAttempts: 1)
            _ = try await client.submitAppleBillingTransaction(
                baseURL: AppSettings.hostedBackendURL,
                token: token,
                signedTransaction: verification.jwsRepresentation
            )
            await transaction.finish()
            if let status = await refreshHostedBillingStatus() {
                updateBillingFeedback(for: status)
                return status.accessAllowed
            }
            return false
        case .userCancelled:
            billingFeedback = .purchaseCancelled
            return false
        case .pending:
            billingFeedback = .purchasePending
            return false
        @unknown default:
            return false
        }
    }

    @discardableResult
    func restoreAppleHostedPurchases() async -> Bool {
        guard !isSyntheticDiagnosticsFixture else { return false }
        guard !isBillingBusy else { return false }
        guard let token = hostedIngestTokenForBilling() else { return false }
        isBillingBusy = true
        billingFeedback = nil
        lastError = nil
        defer { isBillingBusy = false }

        var failure: String?
        do {
            try await AppStore.sync()
            failure = await submitAppleEntitlements(token: token)
        } catch {
            // The server is still asked below: the plan may be active from a web purchase.
            failure = "Apple couldn’t restore your purchases. Try again."
        }
        guard let status = await refreshHostedBillingStatus() else {
            billingFeedback = .failure(failure ?? "Your plan couldn’t be checked. Try again.")
            return false
        }
        return reportRestore(status: status, failure: failure)
    }

    /// Sends every Apple subscription to the server, and returns why the last refused one failed.
    private func submitAppleEntitlements(token: String) async -> String? {
        let client = APIClient(session: apiSession, maxAttempts: 1)
        var failure: String?
        // StoreKit ends this sequence after the account's current entitlements.
        for await result in Transaction.currentEntitlements {
            guard case .verified(let transaction) = result,
                  HostedBillingPlanSlug.allAppleProductIDs.contains(transaction.productID)
            else { continue }
            do {
                _ = try await client.submitAppleBillingTransaction(
                    baseURL: AppSettings.hostedBackendURL,
                    token: token,
                    signedTransaction: result.jwsRepresentation
                )
            } catch {
                failure = "Your Apple purchase couldn’t be added to this storage. "
                    + userMessage(from: error)
            }
        }
        return failure
    }

    /// Says how a restore ended. Only a plan that is on counts: while the server asks for no
    /// plan it allows access to everyone, which restores nothing.
    func reportRestore(status: HostedBillingStatusResponse, failure: String?) -> Bool {
        guard HostedPlanState(status).isOn else {
            billingFeedback = failure.map(HealthActionFeedback.failure) ?? .noApplePurchase
            return false
        }
        billingFeedback = HealthActionFeedback(kind: .success, message: "The plan is active.")
        return true
    }

    func hostedBillingTokenForCopy() -> String? {
        hostedIngestTokenForBilling()
    }

    private func hostedIngestTokenForBilling() -> String? {
        let token = (try? readUploadToken(for: .hostedHealthSync) ?? "")?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return token.isEmpty ? nil : token
    }

    private func updateBillingFeedback(for status: HostedBillingStatusResponse) {
        if status.accessAllowed {
            billingFeedback = HealthActionFeedback(
                kind: .success,
                message: "The plan is active."
            )
        } else {
            billingFeedback = HealthActionFeedback(
                kind: .info,
                message: "No active plan found yet."
            )
        }
    }

    private func createHostedWorkspace() async throws -> Bool {
        let client = APIClient(session: apiSession, maxAttempts: 1)
        let response = try await client.provisionHostedWorkspace(
            baseURL: AppSettings.hostedBackendURL,
            label: "Personal Health"
        )
        return try await applyHostedWorkspace(response)
    }

    func testConnection(backendURL: String? = nil, tokenDraft: String = "") async {
        guard !isSyntheticDiagnosticsFixture else { return }
        guard !isTestingConnection else { return }
        guard !isSavingSettings else { return }
        isTestingConnection = true
        backendFeedback = nil
        defer { isTestingConnection = false }

        let testedMode = settings.storageMode
        let feedback: HealthActionFeedback
        do {
            let configuration: UploadConfiguration
            if let backendURL {
                configuration = try await customUploadConfiguration(
                    backendURL: backendURL, tokenDraft: tokenDraft
                )
            } else {
                configuration = try await uploadConfiguration()
            }
            try await sendConnectionTest(configuration: configuration)
            feedback = HealthActionFeedback(
                kind: .success, message: "Connection works. The backend accepted a test upload."
            )
        } catch {
            let message = userMessage(from: error)
            feedback = .failure("Connection test failed: \(message)")
            // The feedback already reports the failure; the log entry is best effort.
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
        assert(batch.destination == configuration.destination, "The test batch must target it.")
        let client = APIClient(session: apiSession, maxAttempts: 1)
        let result = try await client.upload(batch: batch, configuration: configuration)
        guard result.ok else { throw APIClientError.invalidResponse }
        let host = UploadConfiguration.host(of: configuration.destination)
        let message = "Connection to \(host) accepted "
            + "(\(result.received) received, \(result.duplicates) duplicates)."
        try await store.appendLog(SyncLogEntry(level: .success, message: message))
    }

    func syncLast24Hours() async {
        guard !isSyntheticDiagnosticsFixture else { return }
        let end = Date()
        let start = end.addingTimeInterval(-Self.manualSyncWindowSeconds)
        assert(start < end, "The manual sync window must not be empty.")
        let diagnostic = await beginSyncDiagnostic(
            source: .manual, occurredAt: end, appState: diagnosticsAppState
        )
        var export = (uploaded: false, routeFailure: Optional<SyncDiagnosticFailureCategory>.none)
        let result = await runBusy(stoppable: true) { [self] in
            export = try await syncDateRangeThrowing(start: start, end: end)
            if export.uploaded {
                actionFeedback = .syncCompleted
            } else {
                actionFeedback = export.routeFailure.map { .failure($0.userMessage) } ?? .noSamples
            }
        }
        await finishManualDiagnostic(
            diagnostic, result: result, noData: !export.uploaded,
            routeFailure: export.routeFailure
        )
    }

    func backfill(start: Date, end: Date, mode: BackfillDataMode = .dailySummary) async {
        guard !isSyntheticDiagnosticsFixture else { return }
        guard end > start else { return }
        await runBackfill(start: start, end: end, mode: mode, resuming: nil)
    }

    func resumeBackfill() async {
        guard let request = resumableBackfillRequest else { return }
        guard let reason = backfillResumeUnavailableReason else {
            await runBackfill(
                start: request.start, end: request.end, mode: request.mode, resuming: request
            )
            return
        }
        backfillError = reason
    }

    private func runBackfill(
        start: Date, end: Date, mode: BackfillDataMode, resuming: ResumableBackfillRequest?
    ) async {
        let diagnostic = await beginSyncDiagnostic(source: .manual, appState: diagnosticsAppState)
        let state = BackfillRunState()
        let result = await runBusy(stoppable: true, foregroundSync: .historical) { [self] in
            try await runBackfillOperation(
                start: start, end: end, mode: mode, resuming: resuming, state: state
            )
        }
        await finishManualDiagnostic(
            diagnostic, result: result, noData: !state.uploadedAny,
            routeFailure: state.routeFailure
        )
    }

    /// The body of a historical sync, run as the busy operation. It keeps the control flow and
    /// the published progress; its helpers validate the request and stage one page each.
    private func runBackfillOperation(
        start: Date, end: Date, mode: BackfillDataMode,
        resuming: ResumableBackfillRequest?, state: BackfillRunState
    ) async throws {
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
        let request = try await runBackfillRequest(
            start: start, end: end, mode: mode, types: types, resuming: resuming,
            configuration: configuration, includeRoutes: includeRoutes, store: store
        )
        assert(request.destination == configuration.destination, "The request must target it.")
        assert(request.selectedTypes == types, "The request must read the selected types.")
        try await store.saveResumableBackfillRequest(request)
        resumableBackfillRequest = request
        let calendar = request.calendar
        let chunks = BackfillSync.chunks(start: start, end: end, calendar: calendar)
        assert(chunks.count <= BackfillSync.chunkCountMax, "Chunks must stay within the bound.")
        let context = BackfillRunContext(
            types: types, mode: mode, includeRoutes: includeRoutes,
            configuration: configuration, calendar: calendar,
            requestedRange: SyncDateRange(start: start, end: end), scope: request.scopeKey,
            unitCountTotal: Double(max(1, chunks.count * types.count))
        )
        state.checkpoints = try await store.historyImportCheckpoints(scopeKey: context.scope)
        let hadExistingCheckpoints = !state.checkpoints.isEmpty
        state.completedUnitCount = state.checkpoints.values.filter(\.isComplete).count
        backfillProgress = min(
            Self.backfillProgressBeforeFinishMax,
            Double(state.completedUnitCount) / context.unitCountTotal
        )
        let pending = await syncEngine.uploadPending(configuration: configuration)
        try BackfillSync.validateNoUploadFailures(pending)
        state.uploadedAny = pending.uploadedCount > 0
        if includeRoutes {
            let routes = try await syncEngine.uploadPendingWorkoutRoutes(
                configuration: configuration
            )
            state.record(routes)
        }
        for (index, chunk) in chunks.enumerated() {
            do {
                try await runBackfillChunk(
                    chunk, index: index, context: context, state: state,
                    store: store, syncEngine: syncEngine
                )
            } catch {
                if !Task.isCancelled {
                    backfillError = userMessage(from: error)
                }
                throw error
            }
        }
        try await runBackfillUploadRemaining(
            context: context, hadExistingCheckpoints: hadExistingCheckpoints, state: state,
            store: store, syncEngine: syncEngine
        )
        try Task.checkCancellation()
        try await store.clearHistoryImportProgress(scopeKey: context.scope)
        resumableBackfillRequest = nil
        backfillProgress = 1
        await refresh()
    }

    /// Returns the request to run: a new one, or the resumed one once it still matches the
    /// current destination, selected types and workout route setting.
    private func runBackfillRequest(
        start: Date, end: Date, mode: BackfillDataMode, types: Set<HealthDataType>,
        resuming: ResumableBackfillRequest?, configuration: UploadConfiguration,
        includeRoutes: Bool, store: SQLiteLocalStore
    ) async throws -> ResumableBackfillRequest {
        guard let resuming else {
            return ResumableBackfillRequest(
                start: start,
                end: end,
                mode: mode,
                selectedTypes: types,
                destination: configuration.destination,
                includeWorkoutRoutes: includeRoutes
            )
        }
        guard resuming.destination == configuration.destination else {
            throw BackfillResumeError.destinationChanged
        }
        guard resuming.selectedTypes == approvedTypes else {
            throw BackfillResumeError.selectedTypesChanged
        }
        if resuming.includeWorkoutRoutes != includeRoutes {
            let routesSuppressed = try await store.areWorkoutRoutesSuppressed(
                destination: configuration.destination,
                appVersion: configuration.workoutRouteCapabilityVersion
            )
            // Only a route upload that the destination suppressed may resume without routes.
            guard resuming.includeWorkoutRoutes else {
                throw BackfillResumeError.workoutRouteSelectionChanged
            }
            guard settings.includeWorkoutRoutes else {
                throw BackfillResumeError.workoutRouteSelectionChanged
            }
            guard routesSuppressed else {
                throw BackfillResumeError.workoutRouteSelectionChanged
            }
        }
        return resuming
    }

    /// Reads and stages every page of one chunk, skipping the types already complete in it.
    private func runBackfillChunk(
        _ chunk: SyncDateRange, index: Int, context: BackfillRunContext,
        state: BackfillRunState, store: SQLiteLocalStore, syncEngine: SyncEngine
    ) async throws {
        assert(index >= 0, "A chunk index cannot be negative.")
        assert(chunk.start < chunk.end, "A chunk must not be empty.")
        let completedTypes = Set(context.types.filter { type in
            let key = Self.backfillUnitKey(chunkIndex: index, type: type)
            return state.checkpoints[key]?.isComplete == true
        })
        if completedTypes.count == context.types.count { return }
        let anchorPairs = context.types.compactMap { type -> (HealthDataType, String)? in
            let key = Self.backfillUnitKey(chunkIndex: index, type: type)
            return state.checkpoints[key]?.anchor.map { (type, $0) }
        }
        let startingAnchors = Dictionary(uniqueKeysWithValues: anchorPairs)
        state.pageCounts = [:]
        try await healthKit.forEachBackfillPage(
            types: context.types, start: chunk.start, end: chunk.end, mode: context.mode,
            includeWorkoutRoutes: context.includeRoutes,
            calendar: context.calendar,
            requestedRange: context.requestedRange,
            startingAnchors: startingAnchors,
            completedTypes: completedTypes
        ) { page in
            try await self.runBackfillPage(
                page, chunk: chunk, chunkIndex: index, context: context, state: state,
                store: store, syncEngine: syncEngine
            )
        }
    }

    /// Stages one HealthKit page with its checkpoints, uploads what is queued, and publishes
    /// the progress.
    private func runBackfillPage(
        _ page: HealthKitHistoryPage, chunk: SyncDateRange, chunkIndex: Int,
        context: BackfillRunContext, state: BackfillRunState,
        store: SQLiteLocalStore, syncEngine: SyncEngine
    ) async throws {
        try Task.checkCancellation()
        let configuration = context.configuration
        let payload = try normalizer.payload(
            deviceID: configuration.deviceID,
            dateRange: SyncDateRange(start: chunk.start, end: chunk.end),
            timezone: context.calendar.timeZone.identifier,
            quantitySamples: page.fetchResult.quantitySamples,
            sleepSamples: page.fetchResult.sleepSamples,
            categorySamples: page.fetchResult.categorySamples,
            workoutSamples: page.fetchResult.workoutSamples,
            deletions: page.deletions
        )
        let units = Set(page.anchors.keys).union(page.completedTypes)
        guard !units.isEmpty else { throw HealthKitManagerError.missingAnchor }
        let updates = Self.backfillCheckpointUpdates(
            page: page, units: units, chunkIndex: chunkIndex, checkpoints: state.checkpoints
        )
        assert(updates.count == units.count, "Every unit on the page needs one checkpoint.")
        let routePayloads = context.includeRoutes
            ? WorkoutRouteUploadPayload.make(
                routes: page.fetchResult.workoutRoutes,
                deletedRouteIDs: [],
                deviceID: configuration.deviceID
            )
            : []
        _ = try await store.stageHistoryImportPage(
            payload,
            destination: configuration.destination,
            scopeKey: context.scope,
            checkpoints: updates,
            routePayloads: routePayloads,
            routeAppVersion: context.includeRoutes
                ? configuration.workoutRouteCapabilityVersion : nil
        )
        for warning in page.fetchResult.workoutRouteWarnings {
            // A route warning is informational; failing to log it must not stop the sync.
            try? await store.appendLog(SyncLogEntry(level: .warning, message: warning))
        }
        state.apply(updates)
        if !payload.isEmpty {
            state.uploadedAny = true
            let message = SyncLogMessages.queued(payload, destination: configuration.destination)
            try await store.appendLog(SyncLogEntry(level: .info, message: message))
        }
        try Task.checkCancellation()
        let result = await syncEngine.uploadPending(configuration: configuration)
        try Task.checkCancellation()
        try BackfillSync.validateNoUploadFailures(result)
        state.uploadedAny = state.uploadedAny || result.uploadedCount > 0
        if context.includeRoutes {
            let routes = try await syncEngine.uploadPendingWorkoutRoutes(
                configuration: configuration
            )
            state.record(routes)
        }
        for type in units {
            let key = Self.backfillUnitKey(chunkIndex: chunkIndex, type: type)
            state.pageCounts[key, default: 0] += 1
        }
        backfillProgress = Self.backfillProgressFraction(
            units: units, chunkIndex: chunkIndex, state: state,
            unitCountTotal: context.unitCountTotal
        )
    }

    /// Uploads what the last chunk left queued and logs when the whole range had no samples.
    private func runBackfillUploadRemaining(
        context: BackfillRunContext, hadExistingCheckpoints: Bool, state: BackfillRunState,
        store: SQLiteLocalStore, syncEngine: SyncEngine
    ) async throws {
        let configuration = context.configuration
        let remaining = await syncEngine.uploadPending(configuration: configuration)
        try BackfillSync.validateNoUploadFailures(remaining)
        state.uploadedAny = state.uploadedAny || remaining.uploadedCount > 0
        if context.includeRoutes {
            let routes = try await syncEngine.uploadPendingWorkoutRoutes(
                configuration: configuration
            )
            state.record(routes)
        }
        guard !state.uploadedAny else { return }
        guard !hadExistingCheckpoints else { return }
        guard state.routeFailure == nil else { return }
        try await store.appendLog(
            SyncLogEntry(level: .info, message: HealthSyncUserMessages.noSamplesFoundForDateRange)
        )
    }

    /// The checkpoint key of one Health data type within one chunk of a historical sync.
    private static func backfillUnitKey(chunkIndex: Int, type: HealthDataType) -> String {
        assert(chunkIndex >= 0, "A chunk index cannot be negative.")
        return "\(chunkIndex):\(type.rawValue)"
    }

    private static func backfillCheckpointUpdates(
        page: HealthKitHistoryPage, units: Set<HealthDataType>, chunkIndex: Int,
        checkpoints: [String: HistoryImportCheckpoint]
    ) -> [HistoryImportCheckpoint] {
        assert(!units.isEmpty, "A page without units has no checkpoints to save.")
        return units.map { type -> HistoryImportCheckpoint in
            let key = Self.backfillUnitKey(chunkIndex: chunkIndex, type: type)
            return HistoryImportCheckpoint(
                unit: key,
                anchor: page.anchors[type] ?? checkpoints[key]?.anchor,
                isComplete: page.completedTypes.contains(type)
            )
        }
    }

    /// The fraction of the historical sync that is done: whole units that are complete, plus a
    /// share of each active unit that grows with its pages but never reaches a whole unit.
    private static func backfillProgressFraction(
        units: Set<HealthDataType>, chunkIndex: Int, state: BackfillRunState,
        unitCountTotal: Double
    ) -> Double {
        assert(unitCountTotal >= 1, "The progress denominator must be at least one unit.")
        let activeFraction = units.reduce(0.0) { (partial: Double, type: HealthDataType) in
            let key = Self.backfillUnitKey(chunkIndex: chunkIndex, type: type)
            guard state.checkpoints[key]?.isComplete != true else { return partial }
            let pageCount = Double(state.pageCounts[key, default: 0])
            let pageFraction = pageCount * Self.backfillPageProgressStep
            return partial + min(Self.backfillPageProgressMax, pageFraction)
        }
        let progress = min(
            Self.backfillProgressBeforeFinishMax,
            (Double(state.completedUnitCount) + activeFraction) / unitCountTotal
        )
        assert(progress >= 0, "Progress cannot be negative.")
        assert(progress <= Self.backfillProgressBeforeFinishMax, "Progress waits for the finish.")
        return progress
    }

    func startInitialImport() async {
        guard !isSyntheticDiagnosticsFixture else { return }
        guard shouldOfferInitialImport else { return }
        let diagnostic = await beginSyncDiagnostic(source: .manual, appState: diagnosticsAppState)
        var foundData = false
        let result = await runBusy(stoppable: true, foregroundSync: .initialImport) { [self] in
            initialImportProgress = 0
            guard let store else { throw APIClientError.invalidResponse }
            try Task.checkCancellation()
            try await store.setInitialImportCompleted(false)
            let importResult = try await syncIncrementalThrowing(
                isInitialImport: true
            ) { [weak self] progress in
                self?.initialImportProgress = progress
            }
            foundData = importResult.foundData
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
            guard pendingIncrementalWaiters.count < Self.pendingIncrementalWaitersMax else {
                return .skipped
            }
            return await withCheckedContinuation { continuation in
                pendingIncrementalWaiters.append(continuation)
                assert(
                    pendingIncrementalWaiters.count <= Self.pendingIncrementalWaitersMax,
                    "The waiter queue must stay within its bound."
                )
            }
        }

        var hasData = false
        let result = await runBusy(stoppable: true) { [self] in
            if needsInitialImport {
                guard let incrementalSyncRunner else { throw APIClientError.invalidResponse }
                let configuration = try await uploadConfiguration()
                guard status.pendingUploadCount > 0 else { return }
                hasData = try await incrementalSyncRunner.retryPendingUploads(
                    configuration: configuration
                )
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

    /// Runs Sync Now for a Shortcuts action and records the run in the sync diagnostics, also
    /// when it stops before syncing, so that every run shows with its reason.
    func syncNow(
        requiresReadableHealthData: Bool = false, whenLocked: SyncNowLockedPolicy = .refuse
    ) async -> SyncNowOutcome {
        let startedAt = Date()
        let appStateAtStart = diagnosticsAppState
        await bootstrap()
        guard let store else {
            // Before the first unlock after a restart, iOS keeps the local data closed, so a
            // background run can't send anything either. It is a wait, not a failure.
            guard protectedDataAvailable() else {
                guard whenLocked == .sendQueuedUploads else { return .deviceLocked }
                return .readsWaitForUnlock(sentQueuedUploads: false, stillQueued: 0)
            }
            return .failed(
                "HealthSync couldn't open its local sync data. Open the app and try again."
            )
        }
        let diagnostic = await beginSyncDiagnostic(
            source: .shortcut, occurredAt: startedAt, appState: appStateAtStart
        )
        let outcome = await syncNowRun(
            store: store, requiresReadableHealthData: requiresReadableHealthData,
            whenLocked: whenLocked
        )
        await finishSyncDiagnostic(
            diagnostic, outcome: Self.syncNowDiagnosticOutcome(outcome),
            detail: Self.syncNowDiagnosticDetail(outcome)
        )
        return outcome
    }

    /// Checks that Sync Now can run, then runs it in the busy operation.
    private func syncNowRun(
        store: SQLiteLocalStore, requiresReadableHealthData: Bool,
        whenLocked: SyncNowLockedPolicy
    ) async -> SyncNowOutcome {
        let isLocked = !protectedDataAvailable()
        if isLocked && whenLocked == .refuse { return .deviceLocked }
        guard healthDataAvailable() else { return .healthDataUnavailable }
        guard settings.hasRequestedHealthPermissions else { return .permissionsRequired }
        guard !approvedTypes.isEmpty else { return .healthTypesRequired }
        guard !isBusy else { return .alreadyRunning }
        guard !isSavingSettings else { return .settingsUpdating }
        if isLocked {
            assert(whenLocked == .sendQueuedUploads, "A refused locked run returned above.")
            return await syncNowSendingQueuedUploads(store: store)
        }

        // Claim the existing busy operation right after the checks, with no suspension in
        // between, so two Shortcuts can't share a result or queue a second foreground sync.
        var outcome: SyncNowOutcome?
        let operation = await runBusy(stoppable: true) { [self] in
            do {
                outcome = try await syncNowOperation(
                    store: store, requiresReadableHealthData: requiresReadableHealthData
                )
            } catch where whenLocked == .sendQueuedUploads && Self.isLockedHealthDataError(error) {
                // The iPhone locked during the read: finish as a locked run would.
                outcome = try await sendQueuedUploadsOutcome(store: store)
            } catch {
                outcome = Self.syncNowFailure(from: error)
                throw error
            }
            if outcome == .deviceLocked && whenLocked == .sendQueuedUploads {
                outcome = try await sendQueuedUploadsOutcome(store: store)
            }
        }
        return Self.syncNowResult(operation: operation, outcome: outcome)
    }

    /// Sync Now on a locked iPhone: HealthKit can't read, so it sends only the uploads already
    /// queued for the destination. New Apple Health data waits for a run after unlock.
    private func syncNowSendingQueuedUploads(store: SQLiteLocalStore) async -> SyncNowOutcome {
        var outcome: SyncNowOutcome?
        let operation = await runBusy(stoppable: true) { [self] in
            do {
                outcome = try await sendQueuedUploadsOutcome(store: store)
            } catch {
                outcome = Self.syncNowFailure(from: error)
                throw error
            }
        }
        return Self.syncNowResult(operation: operation, outcome: outcome)
    }

    /// Sends the queued uploads for a locked Sync Now run inside the busy operation, and
    /// returns its outcome. Uploads left for a later retry (by the retry's cooldown and batch
    /// limits) are part of the outcome, not a failure; an upload the backend rejects throws.
    private func sendQueuedUploadsOutcome(store: SQLiteLocalStore) async throws -> SyncNowOutcome {
        let configuration = try await uploadConfiguration()
        guard !needsInitialImport else { return .initialImportRequired }
        let sent = try await sendQueuedUploadsWhileLocked(configuration: configuration)
        let remaining = try await store.pendingUploadCount(destination: configuration.destination)
        assert(remaining >= 0, "A queue count never goes negative.")
        return .readsWaitForUnlock(sentQueuedUploads: sent, stillQueued: remaining)
    }

    /// Sends the uploads already queued for the destination without reading Apple Health, for
    /// a run that starts while the iPhone is locked. Returns whether any upload was sent. The
    /// retry keeps its usual cooldown and batch limits.
    private func sendQueuedUploadsWhileLocked(
        configuration: UploadConfiguration
    ) async throws -> Bool {
        assert(isBusy, "Queued uploads are sent inside the busy operation.")
        guard let incrementalSyncRunner else { throw APIClientError.invalidResponse }
        let sent = try await incrementalSyncRunner.retryPendingUploads(
            configuration: configuration
        )
        await refresh()
        return sent
    }

    /// The Sync Now work inside the busy operation. It returns the outcome to report, or
    /// throws so that the busy operation records the failure.
    private func syncNowOperation(
        store: SQLiteLocalStore, requiresReadableHealthData: Bool
    ) async throws -> SyncNowOutcome {
        assert(isBusy, "Sync Now must run inside the busy operation.")
        // The device can lock between each await, so protected data is checked again.
        guard protectedDataAvailable() else { return .deviceLocked }
        let configuration = try await uploadConfiguration()
        guard !needsInitialImport else { return .initialImportRequired }
        guard protectedDataAvailable() else { return .deviceLocked }
        let result = try await syncIncrementalThrowing(
            configuration: configuration, requiresReadableHealthData: requiresReadableHealthData
        )
        let pendingCount = try await store.pendingUploadCount(
            destination: configuration.destination
        )
        if pendingCount > 0 {
            return .uploadsPending(pendingCount)
        }
        if result.acknowledgedUpload {
            return .completed
        }
        if result.foundData {
            return .failed(
                "Sync found changes, but no uploads were acknowledged. "
                    + "Check HealthSync for details."
            )
        }
        return .noNewData
    }

    private static func syncNowResult(
        operation: BusyOperation.Result, outcome: SyncNowOutcome?
    ) -> SyncNowOutcome {
        switch operation {
        case .interrupted:
            return .interrupted
        case .skipped:
            assert(outcome == nil, "A skipped operation never ran, so it has no outcome.")
            return .couldNotStart
        case .completed, .failed:
            return outcome ?? .failed("Sync finished without a confirmed result. Try again.")
        }
    }

    private static func syncNowDiagnosticOutcome(
        _ result: SyncNowOutcome
    ) -> SyncDiagnosticOutcome {
        switch result {
        case .completed: .completed
        case .noNewData: .noData
        case .interrupted: .interrupted
        case .uploadsPending: .pending
        case .readsWaitForUnlock(let sent, _): sent ? SyncDiagnosticOutcome.completed : .skipped
        // These runs stopped before they tried to sync.
        case .deviceLocked, .healthDataUnavailable, .permissionsRequired, .healthTypesRequired,
             .initialImportRequired, .alreadyRunning, .settingsUpdating, .couldNotStart:
            .skipped
        case .failed, .destinationUnavailable: .failed
        }
    }

    /// The outcome of a Sync Now run that threw. A failure to reach the destination is told
    /// apart, because a later run retries it on its own and nobody has to act.
    private static func syncNowFailure(from error: Error) -> SyncNowOutcome {
        let message = SyncNowOutcome.failureMessage(from: error)
        assert(!message.isEmpty, "A failed run always explains itself.")
        if diagnosticFailureCategory(from: error) == .network {
            return .destinationUnavailable(message)
        }
        return .failed(message)
    }

    /// The reason a run stopped or what a locked run did, for the diagnostics. A sync that ran
    /// records only its outcome.
    private static func syncNowDiagnosticDetail(_ result: SyncNowOutcome) -> String? {
        switch result {
        case .completed, .noNewData, .interrupted, .uploadsPending, .failed,
             .destinationUnavailable:
            return nil
        case .deviceLocked, .readsWaitForUnlock, .healthDataUnavailable, .permissionsRequired,
             .healthTypesRequired, .initialImportRequired, .alreadyRunning, .settingsUpdating,
             .couldNotStart:
            return result.dialogMessage
        }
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
            let records = PendingQueueLabel.records(cleared.records)
            let batches = PendingQueueLabel.batches(cleared.batches)
            let message = "Cleared pending queue: discarded \(records) in \(batches) "
                + "and \(cleared.workoutRouteParts) workout route parts."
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
            let result = try await incrementalSyncRunner.retryAllPending(
                configuration: configuration
            )
            uploadedCount = result.uploadedCount
            try Task.checkCancellation()
            if result.failedCount > 0 {
                try BackfillSync.validateUpload(result)
            }
            actionFeedback = result.uploadedCount > 0
                ? HealthActionFeedback(kind: .success, message: "Pending uploads completed.")
                : HealthActionFeedback(
                    kind: .info, message: "No pending uploads for this destination."
                )
        }
        await finishManualDiagnostic(diagnostic, result: result, noData: uploadedCount == 0)
    }

    func setSyncFrequency(_ frequency: SyncFrequency) async {
        guard !isSyntheticDiagnosticsFixture else { return }
        guard let store else { return }
        guard !isSavingSettings else { return }
        let changed = settings.syncFrequency != frequency
        isSavingSettings = true
        defer { isSavingSettings = false }
        do {
            try await store.updateSettings { $0.syncFrequency = frequency }
            settings.syncFrequency = frequency
            backendFeedback = HealthActionFeedback(
                kind: .success, message: "Background sync frequency saved."
            )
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
        guard canEditSyncOnOpen else { return }
        guard settings.syncOnOpenEnabled != enabled else { return }
        guard let store else { return }
        let previousValue = settings.syncOnOpenEnabled
        assert(previousValue != enabled, "Only a change is saved.")
        settings.syncOnOpenEnabled = enabled
        isSavingSettings = true
        defer { isSavingSettings = false }
        do {
            try await store.updateSettings { $0.syncOnOpenEnabled = enabled }
            backendFeedback = HealthActionFeedback(
                kind: .success, message: "Open sync preference saved."
            )
        } catch {
            // Restore the toggle so the screen shows the preference that is actually saved.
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
            await finishSyncDiagnostic(
                diagnostic, outcome: .interrupted,
                detail: "The background task ended before sync began."
            )
            return
        }
        await performAutomaticSync(diagnostic)
    }

    func sceneDidBecomeActive() async {
        guard !isSyntheticDiagnosticsFixture else { return }
        let enteredAt = Date()
        let appStateAtEntry = diagnosticsAppState
        await bootstrap()
        if settings.storageMode == .hostedHealthSync && hasHostedIngestToken {
            await refreshHostedBillingStatus()
        }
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
        let diagnostic = await beginSyncDiagnostic(
            source: source, occurredAt: occurredAt, appState: diagnosticsAppState
        )
        await performAutomaticSync(diagnostic)
    }

    private func performAutomaticSync(_ diagnostic: SyncDiagnosticEntry) async {
        if let reason = automaticSyncSkipReason(for: diagnostic.source) {
            await finishSyncDiagnostic(diagnostic, outcome: .skipped, detail: reason)
            return
        }
        guard protectedDataAvailable() else {
            await performLockedAutomaticSync(diagnostic)
            return
        }
        let wasCoalesced = isBusy
        let syncOutcome = await syncIncremental()
        await refresh()
        let completion = SyncDiagnosticCompletion(
            syncOutcome: syncOutcome, wasCoalesced: wasCoalesced
        )
        await finishSyncDiagnostic(
            diagnostic,
            outcome: completion.outcome,
            detail: completion.detail,
            failureCategory: completion.failureCategory
        )
    }

    /// An automatic sync that starts while the iPhone is locked can't read Apple Health, so it
    /// sends only the uploads already queued and records the run as skipped, not failed.
    private func performLockedAutomaticSync(_ diagnostic: SyncDiagnosticEntry) async {
        var sent = false
        let result = await runBusy(stoppable: true) { [self] in
            let configuration = try await uploadConfiguration()
            sent = try await sendQueuedUploadsWhileLocked(configuration: configuration)
        }
        switch result {
        case .completed:
            let detail = sent
                ? "iPhone was locked: sent queued uploads. New Apple Health data waits for unlock."
                : "iPhone was locked, so Apple Health couldn't be read. New data waits for unlock."
            await finishSyncDiagnostic(
                diagnostic, outcome: sent ? .completed : .skipped, detail: detail
            )
        case .skipped:
            await finishSyncDiagnostic(
                diagnostic, outcome: .skipped,
                detail: "Another sync or settings change is in progress."
            )
        case .interrupted:
            await finishSyncDiagnostic(diagnostic, outcome: .interrupted)
        case .failed(let category):
            await finishSyncDiagnostic(diagnostic, outcome: .failed, failureCategory: category)
        }
    }

    private func automaticSyncSkipReason(for source: SyncDiagnosticSource) -> String? {
        guard settings.hasRequestedHealthPermissions else {
            return "Health access has not been requested."
        }
        if source == .appOpen {
            guard settings.syncOnOpenEnabled else { return "Sync when I open the app is off." }
        } else {
            guard settings.syncFrequency != .manualOnly else { return "Background sync is off." }
        }
        guard hasUsableUploadConfiguration() else {
            return "A valid backend and saved credential are required."
        }
        guard !isSavingSettings else { return "Settings are being updated." }
        if needsInitialImport {
            // Before the initial import, automatic sync only retries uploads already queued.
            guard status.pendingUploadCount > 0 else {
                return "Initial import is pending; there are no queued uploads to retry."
            }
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
        if !result.uploaded {
            if result.routeFailure == nil {
                let message = HealthSyncUserMessages.noSamplesFoundForDateRange
                try await store.appendLog(SyncLogEntry(level: .info, message: message))
            }
        }
        await refresh()
        return result
    }

    func uploadFetchResult(
        _ fetchResult: HealthKitFetchResult, deviceID: String, start: Date, end: Date,
        configuration: UploadConfiguration
    ) async throws -> (uploaded: Bool, routeFailure: SyncDiagnosticFailureCategory?) {
        guard let syncEngine, let store else { throw APIClientError.invalidResponse }
        assert(start <= end, "The fetched range must not run backwards.")
        for warning in fetchResult.workoutRouteWarnings {
            // A route warning is informational; failing to log it must not stop the upload.
            try? await store.appendLog(SyncLogEntry(level: .warning, message: warning))
        }
        try Task.checkCancellation()
        let includeRoutes = await shouldReadWorkoutRoutes(
            destination: configuration.destination,
            appVersion: configuration.workoutRouteCapabilityVersion
        )
        var routes = WorkoutRouteUploadResult(uploadedCount: 0, failureCategory: nil)
        if includeRoutes, !fetchResult.workoutRoutes.isEmpty {
            try await syncEngine.queueWorkoutRoutes(
                fetchResult.workoutRoutes, configuration: configuration
            )
            try Task.checkCancellation()
            // Settings can change while the routes are queued, so read the route setting again.
            let stillIncludeRoutes = await shouldReadWorkoutRoutes(
                destination: configuration.destination,
                appVersion: configuration.workoutRouteCapabilityVersion
            )
            if stillIncludeRoutes {
                routes = try await syncEngine.uploadPendingWorkoutRoutes(
                    configuration: configuration
                )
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
        guard BackfillSync.shouldUpload(payload) else {
            return (routes.uploadedCount > 0, routes.failureCategory)
        }
        let uploadPayloads = BackfillSync.uploadPayloads(for: payload)
        assert(!uploadPayloads.isEmpty, "A non-empty payload must produce an upload.")
        for uploadPayload in uploadPayloads {
            try Task.checkCancellation()
            let batch = try await syncEngine.queue(
                payload: uploadPayload, destination: configuration.destination
            )
            assert(batch.destination == configuration.destination, "Batches stay with it.")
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
        approvedIncludeWorkoutRoutes = settings.includeWorkoutRoutes
        settings.hasRequestedHealthPermissions = true
        assert(approvedTypes == types, "The saved selection is the approved selection.")
    }

    private func ensureHealthPermissionsRequested() async throws {
        guard !settings.hasRequestedHealthPermissions else { return }
        let includeRoutes = await shouldRequestWorkoutRoutePermission(
            destination: settings.uploadDestination,
            appVersion: Self.routeCapabilityVersion
        )
        try await healthKit.requestReadPermissions(
            for: approvedTypes, includeWorkoutRoutes: includeRoutes
        )
        try Task.checkCancellation()
        try await saveHealthSelection(approvedTypes)
        assert(settings.hasRequestedHealthPermissions, "Saving marks permissions requested.")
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
            let message = "Workout route sync was skipped because saved route settings "
                + "could not be read: \(error.localizedDescription)"
            // Skipping routes is the safe fallback; failing to log it must not stop the sync.
            try? await store.appendLog(SyncLogEntry(level: .warning, message: message))
            return false
        }
    }

    private func shouldRequestWorkoutRoutePermission(
        destination: String?, appVersion: String
    ) async -> Bool {
        guard settings.shouldSyncWorkoutRoutes(destination: destination, appVersion: appVersion),
              let destination, let store else { return false }
        do {
            let suppressed = try await store.areWorkoutRoutesSuppressed(
                destination: destination,
                appVersion: appVersion
            )
            return !suppressed
        } catch {
            let message = "Workout route permission was skipped because saved route settings "
                + "could not be read: \(error.localizedDescription)"
            // Skipping routes is the safe fallback; failing to log it must not stop the request.
            try? await store.appendLog(SyncLogEntry(level: .warning, message: message))
            return false
        }
    }

    private func uploadConfiguration() async throws -> UploadConfiguration {
        guard let store else { throw APIClientError.invalidResponse }
        guard let mode = settings.storageMode else { throw APIClientError.noStorageDestination }
        let baseURL = settings.effectiveBackendURL
        _ = try APIClient.validatedRootURL(from: baseURL)
        guard let token = try readUploadToken(for: mode) else {
            throw APIClientError.missingToken
        }
        guard !token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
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

    /// The upload authorization key is a 256-bit HMAC key, stored base64 encoded.
    private static let uploadAuthorizationKeyBytes = 32

    private func uploadAuthorizationKey() throws -> SymmetricKey {
        // A missing or malformed stored key is replaced, because it only binds local queues.
        if let stored = try keychain.readUploadAuthorizationKey() {
            if let data = Data(base64Encoded: stored) {
                if data.count == Self.uploadAuthorizationKeyBytes {
                    return SymmetricKey(data: data)
                }
            }
        }
        let key = SymmetricKey(size: .bits256)
        assert(key.bitCount == Self.uploadAuthorizationKeyBytes * 8, "The key must be 256 bits.")
        let encoded = key.withUnsafeBytes { Data($0).base64EncodedString() }
        try keychain.saveUploadAuthorizationKey(encoded)
        return key
    }

    private static func uploadAuthorization(
        for mode: StorageMode, destination: String, token: String, key: SymmetricKey
    ) -> String {
        let token = token.trimmingCharacters(in: .whitespacesAndNewlines)
        // The destination length prefix keeps the identity unambiguous for any destination.
        let identityText = "\(mode.rawValue):\(destination.utf8.count):\(destination):\(token)"
        let identity = Data(identityText.utf8)
        let code = HMAC<SHA256>.authenticationCode(for: identity, using: key)
        return Data(code).base64EncodedString()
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
                    detail: "HealthKit background delivery was unavailable "
                        + "for some selected types.",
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
                // A newer scheduling request superseded this one, so its error does not matter.
            }
        }
    }

    private func updatePeriodicSyncTimer(frequency: SyncFrequency?) {
        // Re-requesting a system refresh must not postpone an unchanged in-app timer.
        guard frequency != periodicSyncFrequency else { return }
        periodicSyncTask?.cancel()
        periodicSyncTask = nil
        periodicSyncFrequency = frequency
        assert(periodicSyncTask == nil, "A new frequency starts without a timer.")
        guard let interval = frequency?.intervalSeconds else { return }
        assert(interval > 0, "A periodic sync interval must be positive.")
        periodicSyncTask = Task { [weak self, waitForPeriodicSync] in
            // This loop runs until the task is cancelled, when the frequency changes or the
            // app state goes away; each iteration waits a whole interval before it syncs.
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
        assert(entry.finishedAt == nil, "A sync diagnostic begins unfinished.")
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
        finished.detail = detail.map { String($0.prefix(Self.diagnosticDetailCharactersMax)) }
        finished.failureCategory = failureCategory
        assert(finished.id == entry.id, "Finishing a diagnostic must update the same entry.")
        assert(
            (finished.detail?.count ?? 0) <= Self.diagnosticDetailCharactersMax,
            "A diagnostic detail must stay within its bound."
        )
        await persistDiagnostic(finished)
        // The plan ended since it was last checked, and Home explains that by the plan's state.
        if failureCategory == .payment { await refreshHostedBillingStatus() }
    }

    private func finishManualDiagnostic(
        _ entry: SyncDiagnosticEntry, result: BusyOperation.Result, noData: Bool,
        routeFailure: SyncDiagnosticFailureCategory? = nil
    ) async {
        switch result {
        case .skipped:
            await finishSyncDiagnostic(
                entry, outcome: .skipped, detail: "Another sync or settings change is in progress."
            )
        case .interrupted:
            await finishSyncDiagnostic(
                entry, outcome: .interrupted, detail: "Sync was stopped before completion."
            )
        case .failed(let category):
            await finishSyncDiagnostic(entry, outcome: .failed, failureCategory: category)
        case .completed where routeFailure != nil:
            await finishSyncDiagnostic(entry, outcome: .failed, failureCategory: routeFailure)
        case .completed where noData:
            await finishSyncDiagnostic(
                entry, outcome: .noData, detail: "No new Apple Health samples were found."
            )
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
        assert(entry.kind != .sync, "Sync diagnostics begin and finish separately.")
        assert(entry.finishedAt != nil, "A recorded diagnostic is already finished.")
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
        // The published values already show the schedule; persisting it is best effort.
        try? await store?.setBackgroundRefreshSchedule(at: date, error: error)
    }

    private func hasUsableUploadConfiguration() -> Bool {
        guard settings.storageMode != nil else { return false }
        // An invalid URL or an unreadable token both mean the configuration is not usable.
        let rootURL = try? APIClient.validatedRootURL(from: settings.effectiveBackendURL)
        guard rootURL != nil else { return false }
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
        guard !isSyntheticDiagnosticsFixture else { return .skipped }
        guard !isSavingSettings else { return .skipped }
        guard BusyOperation.canStart(isBusy: isBusy) else { return .skipped }
        // The previous operation clears its handle in the same step that clears `isBusy`.
        assert(busyOperation == nil, "An idle app state holds no busy operation.")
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

    private func performBusyOperation(
        _ operation: () async throws -> Void
    ) async -> BusyOperation.Result {
        assert(isBusy, "The busy operation runs only after runBusy claimed it.")
        defer {
            let shouldRerun = BusyOperation.shouldRerunPendingSync(
                hasWaiters: hasPendingIncrementalSync, stopRequested: isStoppingSync
            )
            let waiters = pendingIncrementalWaiters
            assert(waiters.count <= Self.pendingIncrementalWaitersMax, "Waiters stay bounded.")
            pendingIncrementalWaiters.removeAll()
            foregroundSync = nil
            updateIdleTimer()
            isBusy = false
            busyOperation = nil
            canStopSync = false
            isStoppingSync = false
            // A rerun on a locked iPhone would only fail its HealthKit read, so the waiting
            // syncs are skipped and the next wake after unlock reads the data.
            if shouldRerun && protectedDataAvailable() {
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
            // A read refused because the iPhone locked is expected and retried after unlock.
            let level: SyncLogLevel = Self.isLockedHealthDataError(error) ? .info : .error
            // The failure is already published; the log entry is best effort.
            try? await store?.appendLog(SyncLogEntry(level: level, message: message))
        } catch {
            result = .interrupted
        }
        await refresh()
        if isStoppingSync {
            actionFeedback = .syncStopped
            // The stop is already published; the log entry is best effort.
            try? await store?.appendLog(SyncLogEntry(level: .info, message: "Sync stopped."))
            await refresh()
        }
        return Task.isCancelled ? .interrupted : result
    }

    private static func diagnosticFailureCategory(
        from error: Error
    ) -> SyncDiagnosticFailureCategory {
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

    private func userMessage(from error: Error) -> String {
        if let apiError = error as? APIClientError {
            return apiError.userMessage
        }
        if Self.isLockedHealthDataError(error) {
            return Self.lockedHealthDataMessage
        }
        return error.localizedDescription
    }

    static let lockedHealthDataMessage =
        "Your iPhone was locked, so Apple Health data couldn't be read. "
            + "HealthSync syncs it after you unlock."

    /// HealthKit refuses reads while the iPhone is locked, because Apple Health data is
    /// protected. That refusal is expected for background work, not a failure to report.
    static func isLockedHealthDataError(_ error: Error) -> Bool {
        let nsError = error as NSError
        guard nsError.domain == HKErrorDomain else { return false }
        return nsError.code == HKError.Code.errorDatabaseInaccessible.rawValue
    }
}
