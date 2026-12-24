import Foundation

enum SyncLogLevel: String, Codable, Equatable {
    case info
    case success
    case warning
    case error
}

struct SyncLogEntry: Codable, Identifiable, Equatable {
    let id: UUID
    let createdAt: Date
    let level: SyncLogLevel
    let message: String

    init(id: UUID = UUID(), createdAt: Date = Date(), level: SyncLogLevel, message: String) {
        self.id = id
        self.createdAt = createdAt
        self.level = level
        self.message = message
    }
}

enum SyncDiagnosticKind: String, Codable, Equatable {
    case sync
    case observerSetup
    case backgroundSchedule
}

enum SyncDiagnosticSource: String, Codable, CaseIterable, Equatable {
    case healthKitObserver
    case bgAppRefresh
    case appOpen
    case manual
    case shortcut
    case periodicTimer

    var label: String {
        switch self {
        case .healthKitObserver: "HealthKit observer"
        case .bgAppRefresh: "BGAppRefresh"
        case .appOpen: "App open"
        case .manual: "Manual"
        case .shortcut: "Shortcuts"
        case .periodicTimer: "Automatic timer"
        }
    }
}

enum SyncDiagnosticAppState: String, Codable, Equatable, Sendable {
    case foreground
    case background
    case inactive

    var label: String { rawValue.capitalized }
}

enum SyncDiagnosticFailureCategory: String, Codable, CaseIterable, Equatable {
    case network
    case authentication
    case backend
    /// HealthSync storage asked for a plan.
    case payment
    case healthKit
    case unknown

    var label: String {
        switch self {
        case .network: "Network"
        case .authentication: "Authentication"
        case .backend: "Backend"
        case .payment: "Plan"
        case .healthKit: "HealthKit"
        case .unknown: "Unknown"
        }
    }

    var userMessage: String {
        switch self {
        case .network: "Network unavailable. Check the connection and try again."
        case .authentication:
            "The backend rejected the saved credential. Update it in Settings and retry."
        case .backend:
            "The backend could not process the upload. Check its configuration or server logs."
        case .payment:
            APIClientError.paymentRequired.userMessage
        case .healthKit:
            "HealthKit could not read the selected data. Check Apple Health permissions."
        case .unknown: "Sync stopped unexpectedly. Try again; no error details were saved."
        }
    }
}

enum SyncDiagnosticOutcome: String, Codable, Equatable {
    case started
    case completed
    case noData
    case pending
    case skipped
    case failed
    case interrupted

    var label: String {
        switch self {
        case .started: "In progress"
        case .completed: "Completed"
        case .noData: "No data"
        case .pending: "Uploads pending"
        case .skipped: "Skipped"
        case .failed: "Failed"
        case .interrupted: "Interrupted"
        }
    }
}

struct LastSyncStatus: Codable, Equatable {
    let finishedAt: Date
    let outcome: SyncDiagnosticOutcome

    /// Returns the status of a finished sync run, or nil for anything else: other kinds of
    /// diagnostics, runs still in progress, and skipped runs, which did not try to sync.
    init?(entry: SyncDiagnosticEntry) {
        guard entry.kind == .sync else { return nil }
        guard let finishedAt = entry.finishedAt else { return nil }
        guard entry.outcome != .started else { return nil }
        guard entry.outcome != .skipped else { return nil }
        self.finishedAt = finishedAt
        self.outcome = entry.outcome
        assert(self.outcome != .started, "A finished run is not in progress")
    }
}

struct SyncDiagnosticEntry: Codable, Identifiable, Equatable {
    /// A diagnostic's free-text detail is cut to this many characters, so that a long error
    /// cannot grow the stored history.
    static let detailCharactersMax = 160

    let id: UUID
    let occurredAt: Date
    var finishedAt: Date?
    let kind: SyncDiagnosticKind
    let source: SyncDiagnosticSource
    let appState: SyncDiagnosticAppState
    var outcome: SyncDiagnosticOutcome
    var detail: String?
    var failureCategory: SyncDiagnosticFailureCategory?

    init(
        id: UUID = UUID(), occurredAt: Date = Date(), finishedAt: Date? = nil,
        kind: SyncDiagnosticKind = .sync, source: SyncDiagnosticSource,
        appState: SyncDiagnosticAppState, outcome: SyncDiagnosticOutcome = .started,
        detail: String? = nil, failureCategory: SyncDiagnosticFailureCategory? = nil
    ) {
        self.id = id
        self.occurredAt = occurredAt
        self.finishedAt = finishedAt
        self.kind = kind
        self.source = source
        self.appState = appState
        self.outcome = outcome
        self.detail = detail.map { String($0.prefix(Self.detailCharactersMax)) }
        self.failureCategory = failureCategory
        assert(
            (self.detail?.count ?? 0) <= Self.detailCharactersMax,
            "A stored detail is within its limit"
        )
    }

    var diagnosticDetail: String? { failureCategory?.userMessage ?? detail }

    /// A background wake is a sync that iOS started while the app was not in use: a background
    /// refresh, or a HealthKit observer callback delivered in the background.
    var isBackgroundWake: Bool {
        guard kind == .sync else { return false }
        if source == .bgAppRefresh { return true }
        guard source == .healthKitObserver else { return false }
        return appState == .background
    }
}
