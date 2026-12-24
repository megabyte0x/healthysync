#if DEBUG
import Foundation

/// One fixed state of the app, for tests and pictures. Shipping builds never compile this.
struct AppStateFixture {
    var isSettingUp = false
    var settings = AppStateFixture.hostedSettings
    var approvedTypes = HealthDataPreset.core.types
    var status = SyncStatus.empty
    var logs: [SyncLogEntry] = []
    var runs: [SyncDiagnosticEntry] = []
    var nextRefreshAt: Date?
    var needsInitialImport = false
    var foregroundSync: ForegroundSyncKind?
    var progress = 0.0
    var backfillError: String?
    var resumableBackfill: ResumableBackfillRequest?
    var billing: HostedBillingStatusResponse?
    var agentToken = ""
    var billingFeedback: HealthActionFeedback?
    var actionFeedback: HealthActionFeedback?
    var lastError: String?

    static let tokenID = UUID(uuidString: "00000000-0000-4000-8000-000000000001")!

    static var setupSettings: AppSettings { .default }

    static var hostedSettings: AppSettings {
        var settings = AppSettings.default
        settings.storageMode = .hostedHealthSync
        settings.hasRequestedHealthPermissions = true
        settings.hostedIngestTokenID = tokenID
        settings.hostedWorkspaceID = "wk_sample_4f7c"
        settings.hostedAgentEndpoint = "https://api.healthysync.app/api/agent/health-data"
        return settings
    }

    static var ownServerSettings: AppSettings {
        var settings = AppSettings.default
        settings.storageMode = .customBackend
        settings.backendURL = "https://api.example.com"
        settings.hasRequestedHealthPermissions = true
        settings.customTokenID = tokenID
        return settings
    }
}
#endif
