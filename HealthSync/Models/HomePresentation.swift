import Foundation

/// The button a Home state offers.
enum HomeAction: String, Equatable, CaseIterable {
    case connectHealth
    case chooseDestination
    case startInitialImport
    case stop
    case seePlans
    case useOwnServer
    case sendQueue
    case tryAgain
    case clearQueue
    case updateToken
    case openDestination
    case changeFrequency
    case checkAccess
    case syncLastDay
}

/// Everything Home needs to know to pick its state. It holds values only, so that every state
/// can be tested without a store, a network or HealthKit.
struct HomeSnapshot: Equatable {
    var hasHealthAccess = true
    var isHealthAvailable = true
    var hasDestination = true
    var storageMode: StorageMode? = .hostedHealthSync
    var needsInitialImport = false
    /// A sync that the person can stop is running.
    var isSending = false
    /// The running sync keeps the screen on and reports its progress.
    var keepsScreenOn = false
    /// HealthSync storage refuses new records until a plan is on.
    var needsPlan = false
    var pendingRecordCount = 0
    var pendingBatchCount = 0
    var errorMessage: String?
    var failureCategory: SyncDiagnosticFailureCategory?
    var lastAttemptAt: Date?
    var lastSuccessAt: Date?
    /// The newest upload in the activity list, for example "312 records sent".
    var lastSentTitle: String?
    /// The person stopped the last sync.
    var wasStopped = false
    /// The last sync looked and found nothing.
    var foundNothing = false
}

/// What Home shows. The headline, the color and the line all come from here, so that they
/// always say the same thing.
struct HomePresentation: Equatable {
    let field: HealthField
    let title: String
    let detail: String
    let firstStretch: RouteStretch
    let secondStretch: RouteStretch
    var firstNote: String?
    var secondNote: String?
    let actions: [HomeAction]
    /// The headline already tells what went wrong, so no second message is needed.
    var explainsFailure = false

    init(_ snapshot: HomeSnapshot, now: Date = Date(), calendar: Calendar = .current) {
        assert(snapshot.pendingRecordCount >= 0, "A queue never holds a negative count.")
        assert(snapshot.pendingBatchCount >= 0, "A queue never holds a negative count.")
        let clock = HomeClock(now: now, calendar: calendar)
        if let setup = Self.setupState(snapshot) {
            self = setup
        } else if snapshot.isSending {
            self = Self.sendingState(snapshot)
        } else if snapshot.needsPlan {
            self = Self.planState(snapshot)
            explainsFailure = true
        } else if let message = snapshot.errorMessage {
            self = Self.failureState(snapshot, message: message, clock: clock)
            explainsFailure = true
        } else if snapshot.needsInitialImport {
            self = Self.initialImportState(snapshot)
        } else if snapshot.pendingBatchCount > 0 {
            self = Self.queueState(snapshot)
        } else {
            self = Self.finishedState(snapshot, clock: clock)
        }
        assert(!actions.isEmpty, "Every Home state offers a next step.")
    }

    private init(
        field: HealthField, title: String, detail: String,
        stretches: (RouteStretch, RouteStretch), firstNote: String? = nil,
        secondNote: String? = nil, actions: [HomeAction]
    ) {
        self.field = field
        self.title = title
        self.detail = detail
        firstStretch = stretches.0
        secondStretch = stretches.1
        self.firstNote = firstNote
        self.secondNote = secondNote
        self.actions = actions
    }

    /// The state while a part of setup is missing, or `nil` once all of it is there.
    private static func setupState(_ snapshot: HomeSnapshot) -> HomePresentation? {
        guard snapshot.isHealthAvailable else {
            return HomePresentation(
                field: .unset, title: "Apple Health isn’t available here",
                detail: "This device has no Apple Health data for HealthSync to read.",
                stretches: (.broken, .unset), firstNote: "Nothing can be read",
                actions: [.checkAccess]
            )
        }
        guard snapshot.hasHealthAccess else {
            return HomePresentation(
                field: .unset, title: "Apple Health isn’t connected",
                detail: "Allow HealthSync to read the types you picked. "
                    + "You can change this in iPhone Settings at any time.",
                stretches: (.broken, .unset), firstNote: "Nothing can be read yet",
                actions: [.connectHealth]
            )
        }
        guard snapshot.hasDestination else {
            return HomePresentation(
                field: .unset, title: "Nothing leaves this iPhone yet",
                detail: "Choose where your health data should go. "
                    + "Nothing is uploaded until you do.",
                stretches: (.flowing, .unset), actions: [.chooseDestination]
            )
        }
        return nil
    }

    private static func sendingState(_ snapshot: HomeSnapshot) -> HomePresentation {
        let start = snapshot.keepsScreenOn ? "Your screen is staying on. " : ""
        return HomePresentation(
            field: .sent, title: "Sending now",
            detail: start + "If you stop, unsent records wait on this iPhone.",
            stretches: (.sending, .sending), actions: [.stop]
        )
    }

    private static func initialImportState(_ snapshot: HomeSnapshot) -> HomePresentation {
        guard snapshot.pendingBatchCount > 0 else {
            return HomePresentation(
                field: .sent, title: "Ready for the first sync",
                detail: "It sends the older records too, so it can take a while. "
                    + "Keep HealthSync open and your screen will stay on.",
                stretches: (.flowing, .unset), actions: [.startInitialImport]
            )
        }
        return HomePresentation(
            field: .waiting, title: "The first sync isn’t finished",
            detail: "Carry on and HealthSync sends what’s waiting, then reads the rest. "
                + "Keep it open and your screen will stay on.",
            stretches: (.flowing, .waiting), secondNote: queueNote(snapshot),
            actions: [.startInitialImport, .clearQueue]
        )
    }

    private static func planState(_ snapshot: HomeSnapshot) -> HomePresentation {
        assert(snapshot.storageMode == .hostedHealthSync, "Only HealthSync storage has a plan.")
        return HomePresentation(
            field: .stopped, title: "HealthSync storage needs Plus",
            detail: "New records wait on this iPhone until you have a plan "
                + "or use your own server.",
            stretches: (.flowing, .broken),
            secondNote: snapshot.pendingRecordCount > 0
                ? "\(PendingQueueLabel.records(snapshot.pendingRecordCount)) waiting" : nil,
            actions: [.seePlans, .useOwnServer]
                + (snapshot.pendingBatchCount > 0 ? [.clearQueue] : [])
        )
    }

    private static func queueState(_ snapshot: HomeSnapshot) -> HomePresentation {
        let title: String
        let detail: String
        let actions: [HomeAction]
        if snapshot.wasStopped {
            title = "You stopped the sync"
            detail = "Unsent records wait on this iPhone. "
                + "To pause automatic sync too, turn it off under How often."
            actions = [.sendQueue, .changeFrequency, .clearQueue]
        } else {
            title = waitingTitle(snapshot)
            detail = "They stay on this iPhone until they’re sent."
            actions = [.sendQueue, .clearQueue]
        }
        return HomePresentation(
            field: .waiting, title: title, detail: detail, stretches: (.flowing, .waiting),
            secondNote: queueNote(snapshot), actions: actions
        )
    }

    private static func finishedState(
        _ snapshot: HomeSnapshot, clock: HomeClock
    ) -> HomePresentation {
        if snapshot.wasStopped {
            return HomePresentation(
                field: .waiting, title: "You stopped the sync",
                detail: "Nothing is waiting to be sent. "
                    + "To pause automatic sync too, turn it off under How often.",
                stretches: (.flowing, .flowing), actions: [.syncLastDay, .changeFrequency]
            )
        }
        if snapshot.foundNothing {
            return HomePresentation(
                field: .sent, title: "Nothing new to send",
                detail: "No health records were found for the last 24 hours. "
                    + "If you expected some, check Apple Health access.",
                stretches: (.flowing, .flowing), actions: [.checkAccess, .syncLastDay]
            )
        }
        guard let lastSuccessAt = snapshot.lastSuccessAt else {
            return HomePresentation(
                field: .sent, title: "Ready to send",
                detail: "Nothing has been sent from this iPhone yet.",
                stretches: (.flowing, .unset), actions: [.syncLastDay]
            )
        }
        let time = clock.sentence(for: lastSuccessAt)
        return HomePresentation(
            field: .sent, title: "Everything is sent",
            detail: snapshot.lastSentTitle.map { "\($0) \(time)." } ?? "Last sent \(time).",
            stretches: (.flowing, .flowing), actions: [.syncLastDay]
        )
    }

    private static func waitingTitle(_ snapshot: HomeSnapshot) -> String {
        let verb = snapshot.pendingRecordCount == 1 ? "is" : "are"
        return "\(PendingQueueLabel.records(snapshot.pendingRecordCount)) \(verb) waiting"
    }

    private static func queueNote(_ snapshot: HomeSnapshot) -> String? {
        guard snapshot.pendingBatchCount > 0 else { return nil }
        return "\(PendingQueueLabel.records(snapshot.pendingRecordCount)) in "
            + PendingQueueLabel.batches(snapshot.pendingBatchCount)
    }
}

// MARK: - Failures

extension HomePresentation {
    private static func failureState(
        _ snapshot: HomeSnapshot, message: String, clock: HomeClock
    ) -> HomePresentation {
        assert(!message.isEmpty, "A failure explains itself.")
        let hasQueue = snapshot.pendingBatchCount > 0
        // The first sync also reads the older records, so it is what a new try has to run.
        let retry: HomeAction = snapshot.needsInitialImport ? .startInitialImport : .tryAgain
        switch snapshot.failureCategory {
        case .network where hasQueue:
            let time = snapshot.lastAttemptAt.map { " \(clock.sentence(for: $0))" } ?? ""
            return HomePresentation(
                field: .waiting, title: waitingTitle(snapshot),
                detail: "The network dropped\(time). "
                    + "They stay on this iPhone until they’re sent.",
                stretches: (.flowing, .waiting), secondNote: queueNote(snapshot),
                actions: [snapshot.needsInitialImport ? retry : .sendQueue, .clearQueue]
            )
        case .authentication:
            return tokenFailureState(snapshot, retry: retry, clock: clock)
        case .healthKit:
            return HomePresentation(
                field: .stopped, title: "Apple Health couldn’t be read", detail: message,
                stretches: (.broken, hasQueue ? .waiting : .flowing),
                secondNote: queueNote(snapshot),
                actions: [.checkAccess, retry] + (hasQueue ? [.clearQueue] : [])
            )
        case .network, .backend, .payment, .unknown, nil:
            return HomePresentation(
                field: .stopped, title: "The last try didn’t go through", detail: message,
                stretches: (.flowing, .broken), secondNote: queueNote(snapshot),
                actions: hasQueue ? [retry, .clearQueue] : [retry]
            )
        }
    }

    private static func tokenFailureState(
        _ snapshot: HomeSnapshot, retry: HomeAction, clock: HomeClock
    ) -> HomePresentation {
        let isHosted = snapshot.storageMode == .hostedHealthSync
        let time = snapshot.lastAttemptAt.map { " \(clock.sentence(for: $0))" } ?? ""
        let nextStep = isHosted
            ? "Open HealthSync storage to set it up again."
            : "Update the token, then send again."
        var actions: [HomeAction] = [isHosted ? .openDestination : .updateToken, retry]
        if snapshot.pendingBatchCount > 0 { actions.append(.clearQueue) }
        return HomePresentation(
            field: .stopped,
            title: isHosted
                ? "HealthSync storage turned the upload away"
                : "Your server turned the upload away",
            detail: "It rejected the saved token\(time). \(nextStep)",
            stretches: (.flowing, .broken), secondNote: queueNote(snapshot), actions: actions
        )
    }
}

/// Says when something happened, as the end of a sentence: "at 9:40 AM today".
struct HomeClock: Equatable {
    let now: Date
    let calendar: Calendar

    func sentence(for date: Date) -> String {
        let time = date.formatted(.dateTime.hour().minute())
        if calendar.isDate(date, inSameDayAs: now) { return "at \(time) today" }
        let yesterday = calendar.date(byAdding: .day, value: -1, to: now)
        if let yesterday, calendar.isDate(date, inSameDayAs: yesterday) {
            return "at \(time) yesterday"
        }
        return "on \(date.formatted(.dateTime.month(.abbreviated).day())) at \(time)"
    }
}

enum PendingQueueLabel {
    static func records(_ count: Int) -> String {
        "\(count.formatted()) \(count == 1 ? "record" : "records")"
    }

    static func batches(_ count: Int) -> String {
        "\(count.formatted()) \(count == 1 ? "batch" : "batches")"
    }
}
