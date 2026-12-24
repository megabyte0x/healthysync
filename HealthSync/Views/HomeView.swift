import SwiftUI

struct HomeView: View {
    @EnvironmentObject private var appState: AppState
    @EnvironmentObject private var navigator: AppNavigator

    var body: some View {
        NavigationStack(path: $navigator.homePath) {
            HomePage(presentation: HomePresentation(appState.homeSnapshot))
                .toolbar(.hidden, for: .navigationBar)
                .navigationTitle("Home")
                .navigationDestination(for: AppRoute.self) { $0.screen }
        }
    }
}

private struct HomePage: View {
    /// Home previews only the newest lines; the whole list is in Activity.
    private static let latestCountMax = 3

    @EnvironmentObject private var appState: AppState
    @EnvironmentObject private var navigator: AppNavigator
    @State private var isConfirmingClearQueue = false
    @State private var isClearQueueBlocked = false

    let presentation: HomePresentation

    var body: some View {
        HealthPage(field: presentation.field) {
            HealthHeadline(title: presentation.title, detail: presentation.detail)
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("home-status")
                .padding(.top, 12)
            progress
            route
            actions
        } content: {
            notices
            graceSection
            if presentation.showsHistory { latestSection }
        }
        .refreshable { await appState.refresh() }
        .alert(
            "Clear \(PendingQueueLabel.records(appState.status.pendingRecordCount)) "
                + "from the queue?",
            isPresented: $isConfirmingClearQueue
        ) {
            Button(
                "Discard \(PendingQueueLabel.records(appState.status.pendingRecordCount))",
                role: .destructive
            ) { clearQueue() }
            Button("Keep them", role: .cancel) {}
        } message: {
            Text("""
                This only clears this iPhone. Automatic sync won’t pick them up again. \
                Older history can send new daily summaries, but not the original samples. \
                Deletions waiting here are lost too, so those records stay on the server.
                """)
        }
        .alert("The queue can’t be cleared now", isPresented: $isClearQueueBlocked) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("A sync or another action started. Try again when it finishes.")
        }
    }

    @ViewBuilder
    private var progress: some View {
        if appState.canStopSync {
            switch appState.foregroundSync {
            case .initialImport:
                HealthProgress(
                    title: appState.initialImportProgress > 0 ? "Sending" : "Reading Apple Health",
                    fraction: appState.initialImportProgress > 0
                        ? appState.initialImportProgress : nil
                )
            case .historical:
                HealthProgress(
                    title: "Sending older history", fraction: appState.backfillProgress
                )
            case nil:
                HealthProgress(title: "Reading and sending", fraction: nil)
            }
        }
    }

    private var route: some View {
        VStack(spacing: 0) {
            stopLink(appState.whatLeavesStop, route: appState.hasAppleHealthAccess
                ? .whatLeaves : .healthAccess)
            RouteStretchView(stretch: presentation.firstStretch, note: presentation.firstNote)
            stopLink(appState.howOftenStop, route: .howOften)
            RouteStretchView(stretch: presentation.secondStretch, note: presentation.secondNote)
            stopLink(appState.destinationStop, route: .destination)
        }
        .padding(.horizontal, 12)
        .padding(.bottom, 14)
    }

    private func stopLink(_ stop: RouteStop, route: AppRoute) -> some View {
        NavigationLink(value: route) { RouteStopLabel(stop: stop) }
            .buttonStyle(.plain)
    }

    private var actions: some View {
        VStack(spacing: 9) {
            ForEach(Array(presentation.actions.enumerated()), id: \.element) { index, action in
                Button { perform(action) } label: {
                    if action == .stop && appState.isStoppingSync {
                        Text("Stopping…")
                    } else {
                        Text(action.title)
                    }
                }
                .buttonStyle(.health(kind(of: action, at: index)))
                .disabled(isDisabled(action))
                .accessibilityIdentifier(action.accessibilityIdentifier)
            }
        }
        .padding(.horizontal, 20)
        .padding(.top, 6)
        .padding(.bottom, 22)
    }

    private func kind(of action: HomeAction, at index: Int) -> HealthButtonStyle.Kind {
        if action == .stop { return .outline }
        return index == 0 ? .primary : .text
    }

    private func isDisabled(_ action: HomeAction) -> Bool {
        switch action {
        case .stop: appState.isStoppingSync
        case .chooseDestination, .seePlans, .useOwnServer, .updateToken, .openDestination,
             .changeFrequency, .checkAccess: false
        case .connectHealth, .startInitialImport, .sendQueue, .tryAgain, .clearQueue,
             .syncLastDay: appState.isBusy || appState.isSavingSettings
        }
    }

    private func perform(_ action: HomeAction) {
        switch action {
        case .chooseDestination, .updateToken, .openDestination: open(.destination)
        case .seePlans: open(.plans)
        case .useOwnServer: open(.ownServer)
        case .changeFrequency: open(.howOften)
        case .checkAccess: open(.healthAccess)
        case .clearQueue: isConfirmingClearQueue = true
        case .connectHealth: Task { await appState.askForHealthAccess() }
        case .startInitialImport: Task { await appState.startInitialImport() }
        case .stop: Task { await appState.stopSync() }
        case .sendQueue: Task { await appState.retryPendingQueue() }
        case .syncLastDay: Task { await appState.syncLast24Hours() }
        case .tryAgain:
            Task {
                if appState.status.pendingUploadCount > 0 {
                    await appState.retryPendingQueue()
                } else {
                    await appState.syncLast24Hours()
                }
            }
        }
    }

    private func open(_ route: AppRoute) {
        navigator.push(route, isSettingUp: false)
    }

    private func clearQueue() {
        Task { @MainActor in
            // A sync can start while the question is on screen.
            guard !appState.isBusy else {
                isClearQueueBlocked = true
                return
            }
            await appState.clearPendingQueue()
        }
    }

    /// Messages that the headline doesn't already tell.
    @ViewBuilder
    private var notices: some View {
        if let feedback = appState.homeNotice(under: presentation) {
            HealthSection { HealthNotice(feedback: feedback) }
                .accessibilityIdentifier("health-action-feedback")
        }
    }

    @ViewBuilder
    private var graceSection: some View {
        if appState.settings.storageMode == .hostedHealthSync, case .grace = appState.planState {
            let plan = PlanPresentation(state: appState.planState)
            HealthSection {
                HealthNotice(kind: .caution, message: "\(plan.title). \(plan.detail)")
                Button("See plans") { open(.plans) }
                    .buttonStyle(.health)
            }
        }
    }

    private var latestSection: some View {
        let feed = appState.recentActivity
        let latest = Array(feed.items.prefix(Self.latestCountMax))
        assert(latest.count <= Self.latestCountMax, "Home shows a short preview.")

        return HealthSection(title: "Latest") {
            if latest.isEmpty {
                Text("Syncs appear here once HealthSync starts sending.")
                    .font(.callout)
                    .foregroundStyle(HealthPalette.dim)
            } else {
                ActivityList(items: latest, namesDay: true)
            }
            HealthRowGroup {
                Button { navigator.showActivity(.sent) } label: {
                    HealthRow(title: "All activity", icon: "list.bullet")
                }
                .buttonStyle(.plain)
                HealthRowDivider()
                NavigationLink(value: AppRoute.olderHistory) {
                    HealthRow(
                        title: "Send older history", detail: "Pick a date range", icon: "calendar"
                    )
                }
                .buttonStyle(.plain)
            }
        }
    }
}

extension HomePresentation {
    /// History only helps once every part of setup is done.
    fileprivate var showsHistory: Bool {
        !actions.contains(.connectHealth) && !actions.contains(.chooseDestination)
            && actions.first != .startInitialImport
    }
}

extension HomeAction {
    var title: String {
        switch self {
        case .connectHealth: "Continue"
        case .chooseDestination: "Choose where it goes"
        case .startInitialImport: "Keep screen on and sync"
        case .stop: "Stop"
        case .seePlans: "See plans"
        case .useOwnServer: "Use your own server"
        case .sendQueue: "Send them now"
        case .tryAgain: "Try again"
        case .clearQueue: "Clear the queue"
        case .updateToken: "Update the token"
        case .openDestination: "Open HealthSync storage"
        case .changeFrequency: "Change how often"
        case .checkAccess: "Check access"
        case .syncLastDay: "Sync the last 24 hours"
        }
    }

    /// UI tests and the device checks find these buttons by names that never change.
    var accessibilityIdentifier: String {
        switch self {
        case .connectHealth: "connect-apple-health-sync-button"
        case .stop: "stop-sync-button"
        case .sendQueue, .tryAgain: "retry-pending-queue-button"
        case .clearQueue: "clear-pending-queue-button"
        case .chooseDestination, .startInitialImport, .seePlans, .useOwnServer, .updateToken,
             .openDestination, .changeFrequency, .checkAccess, .syncLastDay: "home-\(rawValue)"
        }
    }
}

// MARK: - What the app state means for Home

extension AppState {
    var hasAppleHealthAccess: Bool {
        guard permissionSummary == "Requested" else { return false }
        return currentErrorMessage != HealthKitManagerError.authorizationNotDetermined
            .errorDescription
    }

    var planState: HostedPlanState { HostedPlanState(hostedBillingStatus) }

    /// The newest problem with a sync: the latest log entry when it is an error, or the failure
    /// that the last action reported.
    private var currentErrorMessage: String? {
        if let message = status.lastError { return message }
        guard let actionFeedback, actionFeedback.kind == .error else { return nil }
        return actionFeedback.message
    }

    /// Why the newest sync failed, when that sync is the one that reported the current error.
    private var currentFailureCategory: SyncDiagnosticFailureCategory? {
        if currentErrorMessage == APIClientError.authRejected.userMessage { return .authentication }
        guard let run = syncDiagnostics.first(where: { $0.kind == .sync }) else { return nil }
        guard run.outcome == .failed else { return nil }
        if status.lastError != nil, let entry = logs.first {
            guard entry.createdAt >= run.occurredAt else { return nil }
        }
        return run.failureCategory
    }

    var homeSnapshot: HomeSnapshot {
        let isHosted = settings.storageMode == .hostedHealthSync
        let isRefused = isHosted
            && currentErrorMessage == APIClientError.paymentRequired.userMessage
        // The server's answer about the plan is newer than a refusal in the log.
        let needsPlan = hostedBillingStatus.map { !$0.accessAllowed } ?? isRefused
        return HomeSnapshot(
            hasHealthAccess: hasAppleHealthAccess,
            isHealthAvailable: permissionSummary != "Unavailable",
            hasDestination: hasChosenStorageDestination,
            storageMode: settings.storageMode,
            needsInitialImport: shouldOfferInitialImport,
            isSending: canStopSync,
            keepsScreenOn: foregroundSync != nil,
            needsPlan: isHosted && needsPlan,
            pendingRecordCount: status.pendingRecordCount,
            pendingBatchCount: status.pendingUploadCount,
            errorMessage: isRefused ? nil : currentErrorMessage,
            failureCategory: currentFailureCategory,
            lastAttemptAt: status.lastAttemptedSyncAt,
            lastSuccessAt: status.lastSuccessfulSyncAt,
            lastSentTitle: lastSentTitle,
            wasStopped: actionFeedback == .syncStopped,
            foundNothing: actionFeedback == .noSamples
        )
    }

    var recentActivity: ActivityFeed {
        ActivityFeed(
            logs: logs, runs: syncDiagnostics, isComplete: logs.count < Self.recentLogsCountMax
        )
    }

    /// The newest upload line, when it is the one that `lastSuccessfulSyncAt` stands for.
    private var lastSentTitle: String? {
        guard let lastSuccessAt = status.lastSuccessfulSyncAt else { return nil }
        guard let item = recentActivity.items.first(where: { $0.level == .success }) else {
            return nil
        }
        guard item.isUpload else { return nil }
        // The entry and the time of one upload are written right after each other.
        let gap = abs(item.date.timeIntervalSince(lastSuccessAt))
        return gap < 60 ? item.title : nil
    }

    /// Feedback that Home shows under its headline: whatever the headline doesn't say already.
    func homeNotice(under presentation: HomePresentation) -> HealthActionFeedback? {
        if let actionFeedback {
            if actionFeedback.kind == .error {
                return presentation.explainsFailure ? nil : actionFeedback
            }
            let isInHeadline = actionFeedback == .syncStopped || actionFeedback == .noSamples
                || actionFeedback == .syncCompleted
            return isInHeadline ? nil : actionFeedback
        }
        guard let lastError, lastError != status.lastError else { return nil }
        return .failure(lastError)
    }

    var whatLeavesStop: RouteStop {
        let count = approvedHealthTypes.count
        return RouteStop(
            position: .first, label: "What leaves",
            title: hasAppleHealthAccess ? HealthTypeCount.label(count) : "Apple Health",
            detail: hasAppleHealthAccess ? "from Apple Health" : "Access not set",
            isSet: hasAppleHealthAccess
        )
    }

    var howOftenStop: RouteStop {
        RouteStop(
            position: .middle, label: "How often", title: settings.syncFrequency.title,
            detail: settings.syncOnOpenEnabled ? "and when you open the app" : nil, isSet: true
        )
    }

    var destinationStop: RouteStop {
        guard hasChosenStorageDestination, let destination = settings.uploadDestination else {
            return RouteStop(
                position: .last, label: "Where it goes", title: "Nowhere yet",
                detail: "Choose a place", isSet: false
            )
        }
        return RouteStop(
            position: .last, label: "Where it goes",
            title: settings.storageMode?.title ?? "Nowhere yet",
            detail: UploadConfiguration.host(of: destination), isSet: true
        )
    }
}

enum HealthTypeCount {
    static func label(_ count: Int) -> String {
        assert(count >= 0, "A selection never holds a negative count.")
        switch count {
        case 0: return "Nothing selected"
        case 1: return "1 type"
        default: return "\(count) types"
        }
    }
}

extension SyncFrequency {
    /// The name in the app. iOS picks the moment, so the background ones say "about".
    var title: String {
        switch self {
        case .hourlyBestEffort: "About every hour"
        case .dailyBestEffort: "About once a day"
        case .manualOnly: "Only when you ask"
        }
    }

    var detail: String {
        switch self {
        case .hourlyBestEffort, .dailyBestEffort: "In the background, when iOS allows it"
        case .manualOnly: "Background sync is off"
        }
    }
}

extension StorageMode {
    var title: String {
        switch self {
        case .customBackend: "Your own server"
        case .hostedHealthSync: "HealthSync storage"
        }
    }
}
