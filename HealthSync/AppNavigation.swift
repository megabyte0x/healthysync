import SwiftUI

enum AppTab: Hashable {
    case home
    case activity
    case settings
}

enum InitialAppTab {
    static func resolve(arguments: [String] = ProcessInfo.processInfo.arguments) -> AppTab {
        #if DEBUG
        if arguments.contains("-HealthSyncOpenSettings") { return .settings }
        if arguments.contains("-HealthSyncOpenActivity") { return .activity }
        #endif

        return .home
    }
}

/// Every screen that opens on top of a tab or of the welcome screen.
enum AppRoute: Hashable {
    case destination
    case ownServer
    case plans
    case plan
    case licenseKey
    case whatLeaves
    case category(HealthMetricCategory)
    case howOften
    case agentAccess
    case shortcuts
    case healthAccess
    case olderHistory

    @MainActor @ViewBuilder
    var screen: some View {
        switch self {
        case .destination: DestinationView()
        case .ownServer: OwnServerView()
        case .plans: PlansView()
        case .plan: PlanView()
        case .licenseKey: LicenseKeyView()
        case .whatLeaves: WhatLeavesView()
        case .category(let category): HealthCategoryView(category: category)
        case .howOften: HowOftenView()
        case .agentAccess: AgentAccessView()
        case .shortcuts: ShortcutsView()
        case .healthAccess: HealthAccessView()
        case .olderHistory: OlderHistoryView()
        }
    }
}

/// Holds the open tab and the open screens, so that one screen can lead to another one.
@MainActor
final class AppNavigator: ObservableObject {
    enum ActivityMode: Hashable {
        case sent
        case wakeUps
    }

    @Published var tab: AppTab
    @Published var activityMode = ActivityMode.sent
    @Published var homePath: [AppRoute] = []
    @Published var settingsPath: [AppRoute] = []
    @Published var setupPath: [AppRoute] = []

    init(tab: AppTab = InitialAppTab.resolve()) {
        self.tab = tab
    }

    func push(_ route: AppRoute, isSettingUp: Bool) {
        if isSettingUp {
            setupPath.append(route)
        } else if tab == .settings {
            settingsPath.append(route)
        } else {
            tab = .home
            homePath.append(route)
        }
    }

    /// Leaves the screens that sold the plan: setup goes on, and the app shows the plan.
    func planTurnedOn(isSettingUp: Bool) {
        if isSettingUp {
            setupPath = [.destination, .whatLeaves]
        } else if tab == .settings {
            settingsPath = [.plan]
        } else {
            homePath = [.plan]
        }
    }

    func showActivity(_ mode: ActivityMode) {
        activityMode = mode
        tab = .activity
    }

    func finishSetup() {
        setupPath = []
        homePath = []
        tab = .home
    }
}

/// The app's own pages outside the app.
enum HealthSyncLinks {
    static let privacyPolicy = URL(string: "https://healthysync.app/privacy")!
    static let support = URL(string: "https://healthysync.app/support")!
    static let ownServerGuide = URL(string: "https://healthysync.app/docs/self-hosting")!
    static let webPlans = URL(string: "https://healthysync.app/billing")!
    static let sourceCode = URL(string: "https://github.com/megabyte0x/healthysync")!
    static let shortcutsApp = URL(string: "shortcuts://")!
    /// The website has no terms page yet. Apple asks for a link to one beside a subscription,
    /// so set this once the page exists: the plans screen then shows the link.
    static let termsOfUse: URL? = nil
}
