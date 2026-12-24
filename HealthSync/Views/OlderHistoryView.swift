import SwiftUI

struct OlderHistoryView: View {
    @EnvironmentObject private var appState: AppState
    @State private var choice: OlderHistoryChoice
    @State private var firstDay: Date
    @State private var lastDay: Date
    @State private var mode = BackfillDataMode.dailySummary
    /// The range of the sync that this screen started, to name it once it is done.
    @State private var startedRange: SyncDateRange?

    init(
        choice: OlderHistoryChoice = .last30Days, firstDay: Date? = nil, lastDay: Date = Date(),
        startedRange: SyncDateRange? = nil
    ) {
        let weekAgo = Calendar.current.date(byAdding: .day, value: -7, to: lastDay) ?? lastDay
        _choice = State(initialValue: choice)
        _firstDay = State(initialValue: firstDay ?? weekAgo)
        _lastDay = State(initialValue: lastDay)
        _startedRange = State(initialValue: startedRange)
    }

    private var isRunning: Bool { appState.foregroundSync == .historical }

    private var range: SyncDateRange? {
        OlderHistoryRange.range(choice: choice, firstDay: firstDay, lastDay: lastDay, now: Date())
    }

    var body: some View {
        HealthPage(field: isRunning ? .sent : .paper) {
            if isRunning { runningHeader } else { idleHeader }
        } content: {
            if isRunning {
                runningDetails
            } else {
                result
                dates
                detail
            }
        } footer: {
            if !isRunning { footer }
        }
        .healthScreenTitle("Older history")
        .task { adoptInterruptedRequest() }
    }

    // MARK: Running

    private var runningHeader: some View {
        VStack(alignment: .leading, spacing: 0) {
            HealthHeadline(
                title: "Sending older history",
                detail: "Keep HealthSync open. Your screen is staying on."
            )
            HealthProgress(
                title: runningTitle,
                fraction: appState.backfillProgress
            )
            Button(appState.isStoppingSync ? "Stopping…" : "Stop") {
                Task { await appState.stopSync() }
            }
            .buttonStyle(.health(.outline))
            .disabled(appState.isStoppingSync)
            .accessibilityIdentifier("stop-sync-button")
            .padding(.horizontal, 20)
            .padding(.bottom, 22)
        }
    }

    private var runningTitle: String {
        appState.resumableBackfillRequest.map {
            OlderHistoryRange.title(start: $0.start, end: $0.end)
        } ?? "Reading Apple Health"
    }

    @ViewBuilder
    private var runningDetails: some View {
        if let request = appState.resumableBackfillRequest {
            HealthSection(title: "What’s being sent") {
                HealthRowGroup {
                    HealthRow(title: "Range", value: runningTitle, accessory: nil)
                    HealthRowDivider()
                    HealthRow(title: "Detail", value: request.mode.title, accessory: nil)
                    HealthRowDivider()
                    HealthRow(
                        title: "Types", value: HealthTypeCount.label(request.selectedTypes.count),
                        accessory: nil
                    )
                }
            }
        }
    }

    // MARK: Before and after

    private var idleHeader: some View {
        HealthHeadline(
            title: "Send older history",
            detail: "Pick a range. HealthSync reads your selected types for those dates "
                + "and sends them."
        )
    }

    /// Every result describes a finished sync, so none shows while other work is running.
    @ViewBuilder
    private var result: some View {
        if !appState.isBusy {
            if let request = appState.resumableBackfillRequest {
                HealthSection { interruptedResult(request) }
            } else if let message = appState.backfillError {
                HealthSection { HealthNotice(kind: .failure, message: message) }
            } else if appState.backfillProgress == 1 {
                HealthSection { HealthNotice(kind: .good, message: doneMessage) }
            }
        }
    }

    private var doneMessage: String {
        let range = startedRange.map { OlderHistoryRange.title(start: $0.start, end: $0.end) }
        let place = appState.settings.storageMode == .hostedHealthSync
            ? "HealthSync storage" : "your server"
        return "All sent. \(range ?? "The range you picked") is at \(place)."
    }

    @ViewBuilder
    private func interruptedResult(_ request: ResumableBackfillRequest) -> some View {
        let range = OlderHistoryRange.title(start: request.start, end: request.end)
        let percent = appState.backfillProgress.formatted(
            .percent.precision(.fractionLength(0)).rounded(rule: .down)
        )
        let types = HealthTypeCount.label(request.selectedTypes.count)
        let what = "\(range), \(request.mode.title.lowercased()), \(types)."
        if let message = appState.backfillError {
            HealthNotice(
                kind: .failure,
                message: "It stopped at \(percent). \(message) What was sent is safe, "
                    + "and you can carry on from there. \(what)"
            )
        } else {
            HealthNotice(kind: .caution, message: "This isn’t finished yet: \(what)")
        }
        Button("Carry on from there") { Task { await appState.resumeBackfill() } }
            .buttonStyle(.health)
            .disabled(!appState.canResumeBackfill)
            .accessibilityIdentifier("older-history-resume")
        if let reason = appState.backfillResumeUnavailableReason {
            HealthFinePrint(text: reason)
        }
    }

    private var dates: some View {
        HealthSection(title: "Dates") {
            HealthRowGroup {
                ForEach(OlderHistoryChoice.allCases) { option in
                    if option != OlderHistoryChoice.allCases.first { HealthRowDivider() }
                    HealthChoiceRow(title: option.title, isSelected: choice == option) {
                        choice = option
                    }
                    .accessibilityIdentifier("older-history-\(option.rawValue)")
                }
            }
            if choice == .ownDates {
                VStack(spacing: 12) {
                    DatePicker(
                        "From", selection: $firstDay, in: ...Date(), displayedComponents: .date
                    )
                    DatePicker(
                        "To", selection: $lastDay, in: ...Date(), displayedComponents: .date
                    )
                }
                .font(.callout.weight(.semibold))
                if range == nil {
                    HealthNotice(kind: .failure, message: "The end has to be after the start.")
                        .accessibilityIdentifier("older-history-dates-failure")
                }
            }
        }
    }

    private var detail: some View {
        HealthSection(title: "Detail") {
            HealthRowGroup {
                ForEach(BackfillDataMode.allCases) { option in
                    if option != BackfillDataMode.allCases.first { HealthRowDivider() }
                    HealthChoiceRow(
                        title: option.title, detail: option.detail, isSelected: mode == option
                    ) { mode = option }
                    .accessibilityIdentifier("older-history-\(option.rawValue)")
                }
            }
        }
    }

    private var footer: some View {
        let hasInterrupted = appState.resumableBackfillRequest != nil

        return HealthFooter {
            if appState.canStopSync {
                HealthNotice(kind: .plain, message: "Another sync is running. Stop it to start.")
                Button(appState.isStoppingSync ? "Stopping…" : "Stop that sync") {
                    Task { await appState.stopSync() }
                }
                .buttonStyle(.health(.outline))
                .disabled(appState.isStoppingSync)
                .accessibilityIdentifier("stop-sync-button")
            }
            Button(hasInterrupted ? "Start a new range" : "Keep screen on and send") { start() }
                .buttonStyle(.health(hasInterrupted ? .outline : .primary))
                .disabled(range == nil || appState.isBusy || appState.isSavingSettings)
                .accessibilityIdentifier("older-history-start")
        }
    }

    private func start() {
        guard let range else { return }
        startedRange = range
        Task { await appState.backfill(start: range.start, end: range.end, mode: mode) }
    }

    /// Shows the dates and the detail of a sync that was interrupted, as a start for a new one.
    private func adoptInterruptedRequest() {
        guard let request = appState.resumableBackfillRequest else { return }
        choice = .ownDates
        firstDay = request.start
        lastDay = request.end.addingTimeInterval(-1)
        mode = request.mode
        startedRange = SyncDateRange(start: request.start, end: request.end)
    }
}

extension BackfillDataMode {
    var title: String {
        switch self {
        case .dailySummary: "Daily summaries"
        case .rawSamples: "Original blood oxygen and HRV"
        }
    }

    var detail: String {
        switch self {
        case .dailySummary:
            "One total or average a day. Sleep, symptoms and workouts keep their full detail."
        case .rawSamples:
            "Every reading with its time and source. Other types stay as daily summaries."
        }
    }
}
