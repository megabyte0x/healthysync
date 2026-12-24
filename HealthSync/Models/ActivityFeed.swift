import Foundation

/// One line of the activity list. A sync writes one log entry for every hundred records; the
/// list joins the entries of one sync into one line.
struct ActivityItem: Identifiable, Equatable {
    let id: UUID
    let level: SyncLogLevel
    let title: String
    let detail: String?
    /// When the newest joined entry was written.
    let date: Date
    /// The line counts records that a destination accepted.
    let isUpload: Bool
}

/// Builds the activity list from the stored log and the recorded sync runs.
struct ActivityFeed: Equatable {
    /// Uploads that belong to no recorded run join when they are at most this far apart.
    private static let joinSecondsMax: TimeInterval = 5 * 60
    /// A run's last log entry can be written just before the run is marked finished.
    private static let runEdgeSeconds: TimeInterval = 2

    /// Newest first.
    let items: [ActivityItem]

    /// Joins `logs` into lines. `logs` and `runs` are newest first, as the store returns them.
    /// `isComplete` is false when the store holds older entries than the oldest of `logs`, so
    /// that the oldest upload line can say that it counts only a part.
    init(logs: [SyncLogEntry], runs: [SyncDiagnosticEntry], isComplete: Bool = true) {
        var groups: [Group] = []
        // One pass over a list that the caller already bounded.
        for log in logs {
            guard !SyncLogMessages.isQueued(log.message) else { continue }
            let run = Self.run(at: log.createdAt, in: runs)
            let next = Group(log: log, run: run)
            if let last = groups.last, last.canJoin(next) {
                groups[groups.count - 1].join(next)
            } else {
                groups.append(next)
            }
        }
        if !isComplete, let last = groups.last, last.recordCount != nil {
            groups[groups.count - 1].isPartial = true
        }
        items = groups.map(\.item)
        assert(items.count <= logs.count, "Joining never adds lines.")
    }

    /// The run that was active when an entry was written.
    private static func run(at date: Date, in runs: [SyncDiagnosticEntry]) -> SyncDiagnosticEntry? {
        runs.first { run in
            guard run.kind == .sync else { return false }
            guard run.occurredAt <= date else { return false }
            guard let finishedAt = run.finishedAt else { return run.outcome == .started }
            return date <= finishedAt.addingTimeInterval(runEdgeSeconds)
        }
    }

    /// The entries that become one line.
    private struct Group {
        let newest: SyncLogEntry
        let run: SyncDiagnosticEntry?
        var oldestDate: Date
        /// The records of the joined uploads, or `nil` for entries that are not uploads.
        var recordCount: Int?
        var entryCount = 1
        var isPartial = false

        init(log: SyncLogEntry, run: SyncDiagnosticEntry?) {
            newest = log
            self.run = run
            oldestDate = log.createdAt
            recordCount = SyncLogMessages.uploadedRecordCount(in: log.message)
        }

        func canJoin(_ older: Group) -> Bool {
            guard newest.level == older.newest.level else { return false }
            guard run?.id == older.run?.id else { return false }
            if run == nil {
                let gap = oldestDate.timeIntervalSince(older.newest.createdAt)
                guard gap <= ActivityFeed.joinSecondsMax else { return false }
            }
            if recordCount != nil { return older.recordCount != nil }
            return newest.message == older.newest.message
        }

        mutating func join(_ older: Group) {
            assert(canJoin(older), "Only entries of one kind join.")
            oldestDate = older.oldestDate
            entryCount += older.entryCount
            if let count = recordCount, let olderCount = older.recordCount {
                recordCount = count + olderCount
            }
        }

        var item: ActivityItem {
            ActivityItem(
                id: newest.id, level: newest.level, title: title,
                detail: run.map { $0.source.reason(appState: $0.appState) },
                date: newest.createdAt, isUpload: recordCount != nil
            )
        }

        private var title: String {
            guard let recordCount else {
                let message = HealthSyncUserMessages.displayLogMessage(newest.message)
                return entryCount > 1 ? "\(message) (\(entryCount) times)" : message
            }
            guard recordCount > 0 else { return "Upload accepted, nothing new in it" }
            let records = "\(PendingQueueLabel.records(recordCount)) sent"
            return isPartial ? "More than \(records)" : records
        }
    }
}

/// Today's syncs, placed along the line from midnight until now.
struct ActivityDay: Equatable {
    struct Mark: Equatable, Identifiable {
        let id: UUID
        /// From 0 at midnight to 1 now.
        let position: Double
        let isFailure: Bool
    }

    let title: String
    let marks: [Mark]

    init(
        logs: [SyncLogEntry], items: [ActivityItem], isComplete: Bool, now: Date,
        calendar: Calendar = .current
    ) {
        let start = calendar.startOfDay(for: now)
        let elapsedSeconds = max(1, now.timeIntervalSince(start))
        let today = items.filter { $0.date >= start && $0.date <= now }
        marks = today
            .filter { $0.level == .success || $0.level == .error }
            .map { item in
                Mark(
                    id: item.id,
                    position: item.date.timeIntervalSince(start) / elapsedSeconds,
                    isFailure: item.level == .error
                )
            }
        assert(marks.allSatisfy { $0.position >= 0 && $0.position <= 1 }, "Marks stay in the day.")
        let recordCount = logs
            .filter { $0.createdAt >= start }
            .compactMap { SyncLogMessages.uploadedRecordCount(in: $0.message) }
            .reduce(0, +)
        // The count is a minimum when the log was cut off before midnight.
        let isCutOff = !isComplete && (logs.last?.createdAt ?? start) >= start
        if recordCount == 0 {
            title = "Nothing sent yet today"
        } else {
            let records = PendingQueueLabel.records(recordCount)
            title = isCutOff ? "More than \(records) so far today" : "\(records) so far today"
        }
    }

    var spokenSummary: String {
        let failureCount = marks.filter(\.isFailure).count
        let sentCount = marks.count - failureCount
        assert(sentCount >= 0, "Failures are a part of the marks.")
        return "\(title). \(sentCount) that went through, \(failureCount) that didn’t."
    }
}

/// The items of one calendar day.
struct ActivitySection: Identifiable, Equatable {
    let id: Date
    let title: String
    let items: [ActivityItem]

    /// Splits newest-first items into days, newest day first.
    static func sections(
        of items: [ActivityItem], now: Date, calendar: Calendar = .current
    ) -> [ActivitySection] {
        let days = Dictionary(grouping: items) { calendar.startOfDay(for: $0.date) }
        let yesterday = calendar.date(byAdding: .day, value: -1, to: now)
        return days.keys.sorted(by: >).map { day in
            let title: String
            if calendar.isDate(day, inSameDayAs: now) {
                title = "Today"
            } else if let yesterday, calendar.isDate(day, inSameDayAs: yesterday) {
                title = "Yesterday"
            } else {
                title = day.formatted(.dateTime.weekday(.wide).month(.abbreviated).day())
            }
            return ActivitySection(id: day, title: title, items: days[day] ?? [])
        }
    }
}

extension SyncDiagnosticSource {
    /// Why a sync ran, in the words of the person who reads it.
    func reason(appState: SyncDiagnosticAppState) -> String {
        switch self {
        case .healthKitObserver:
            appState == .background
                ? "iOS woke the app after new Apple Health data"
                : "New Apple Health data while the app was open"
        case .bgAppRefresh: "Scheduled background check"
        case .appOpen: "You opened the app"
        case .manual: "You started it"
        case .shortcut: "A shortcut started it"
        case .periodicTimer: "Automatic check while the app was open"
        }
    }

    /// The name of a wake-up in the iOS wake-ups list.
    var wakeTitle: String {
        switch self {
        case .healthKitObserver: "New Apple Health data"
        case .bgAppRefresh: "Scheduled check"
        case .appOpen: "App opened"
        case .manual: "Started by you"
        case .shortcut: "Shortcut"
        case .periodicTimer: "Automatic check"
        }
    }
}

extension SyncDiagnosticAppState {
    var wakePlace: String {
        switch self {
        case .foreground: "On screen"
        case .background: "In the background"
        case .inactive: "While opening or closing"
        }
    }
}

extension SyncDiagnosticEntry {
    var wakeTitle: String {
        switch kind {
        case .sync: source.wakeTitle
        case .observerSetup: "Asking for Apple Health wake-ups"
        case .backgroundSchedule: "Asking for a scheduled check"
        }
    }

    /// Where the app was, how the run ended and why.
    var wakeDetail: String {
        let result = "\(appState.wakePlace). \(outcome.label)"
        guard let diagnosticDetail else { return result }
        return "\(result). \(diagnosticDetail)"
    }

    var wakeLevel: SyncLogLevel {
        switch outcome {
        case .completed: .success
        case .failed: .error
        case .pending, .interrupted: .warning
        case .started, .noData, .skipped: .info
        }
    }
}
