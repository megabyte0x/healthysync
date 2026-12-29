@testable import HealthSync
import SwiftUI
import XCTest

/// Goal: draw every screen with fixed data, so that a crash or a page that runs off the side is
/// found here, and keep the pictures for a look by eye.
/// Method: host the real app shell in a window, once in light, in dark and in a large text size.
@MainActor
final class ScreenGalleryTests: XCTestCase {
    /// One look at the app: its data, the tab and the open screens.
    private struct Scene {
        let name: String
        var fixture = AppStateFixture()
        var tab = AppTab.home
        var path: [AppRoute] = []
        var activityMode = AppNavigator.ActivityMode.sent
        var countryCode: String? = "USA"
        var prices: [HostedBillingPlanSlug: String] = [:]
        var hostedToken: String? = "sample-ingest-token"
        var customToken: String? = "sample-upload-token"
    }

    private struct Style {
        let name: String
        let scheme: UIUserInterfaceStyle
        let textSize: UIContentSizeCategory
        var width: CGFloat = 402
        let height: CGFloat
    }

    private static let styles = [
        Style(name: "light", scheme: .light, textSize: .large, height: 874),
        Style(name: "dark", scheme: .dark, textSize: .large, height: 874),
        // Tall enough to show a whole page at a text size that breaks most fixed layouts.
        Style(name: "large-text", scheme: .light, textSize: .accessibilityLarge, height: 2_400),
        // The largest text size on the narrowest iPhone that the app supports.
        Style(
            name: "largest-text", scheme: .light,
            textSize: .accessibilityExtraExtraExtraLarge, width: 375, height: 3_200
        )
    ]
    /// A line is drawn with soft edges, so its layer can be a little wider than what shows.
    private static let sideTolerance: CGFloat = 1
    /// Navigation and the App Store answer settle well within this time.
    private static let settleTime = Duration.milliseconds(700)

    private var window: UIWindow!

    override func setUp() async throws {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        window = UIWindow(windowScene: try XCTUnwrap(scenes.first))
    }

    override func tearDown() async throws {
        window.isHidden = true
        window = nil
    }

    func testSetupScreensFit() async throws { try await draw(Self.setupScenes) }
    func testHomeScreensFit() async throws { try await draw(Self.homeScenes) }
    func testActivityAndSettingsFit() async throws { try await draw(Self.tabScenes) }
    func testLineScreensFit() async throws { try await draw(Self.lineScenes) }
    func testPlanScreensFit() async throws { try await draw(Self.planScenes) }

    // MARK: Drawing

    private func draw(_ scenes: [Scene]) async throws {
        for scene in scenes {
            for style in Self.styles { try await draw(scene, style: style) }
        }
    }

    private func draw(_ scene: Scene, style: Style) async throws {
        let keychain = MemoryKeychain()
        keychain.hostedIngestToken = scene.hostedToken
        keychain.tokens[AppStateFixture.tokenID] = scene.fixture.settings.storageMode
            == .customBackend ? scene.customToken : scene.hostedToken
        let appState = AppState(keychain: keychain, setIdleTimerDisabled: { _ in })
        appState.show(scene.fixture)
        let navigator = AppNavigator(tab: scene.tab)
        navigator.activityMode = scene.activityMode
        if scene.fixture.isSettingUp {
            navigator.setupPath = scene.path
        } else if scene.tab == .settings {
            navigator.settingsPath = scene.path
        } else {
            navigator.homePath = scene.path
        }
        let shell = AppShell()
            .environmentObject(appState)
            .environmentObject(navigator)
            .environmentObject(
                HostedPlanCatalog(fixedCountryCode: scene.countryCode, prices: scene.prices)
            )

        window.frame = CGRect(x: 0, y: 0, width: style.width, height: style.height)
        window.overrideUserInterfaceStyle = style.scheme
        window.traitOverrides.preferredContentSizeCategory = style.textSize
        window.rootViewController = UIHostingController(rootView: shell)
        window.isHidden = false
        window.layoutIfNeeded()
        try await Task.sleep(for: Self.settleTime)

        for scrollView in Self.scrollViews(in: window) {
            XCTAssertLessThanOrEqual(
                scrollView.contentSize.width, scrollView.bounds.width + 0.5,
                "\(scene.name) runs off the side in \(style.name)"
            )
            // SwiftUI centers content that is wider than the page and cuts it off on both sides,
            // and the content size doesn't show it.
            for frame in Self.cutOffFrames(in: scrollView, window: window) {
                XCTFail("\(scene.name) is cut off at the side in \(style.name): \(frame)")
            }
            // A bottom inset as tall as the screen lets the page scroll on to an empty one.
            XCTAssertLessThan(
                scrollView.adjustedContentInset.bottom, scrollView.bounds.height / 2,
                "\(scene.name) scrolls past its end in \(style.name)"
            )
        }
        let name = "\(scene.name)--\(style.name)"
        keepPicture(named: name)
    }

    private func keepPicture(named name: String) {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 2
        let renderer = UIGraphicsImageRenderer(bounds: window.bounds, format: format)
        let picture = renderer.image { _ in
            window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
        }
        let attachment = XCTAttachment(image: picture, quality: .medium)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    /// What is drawn in `scrollView` past the left or the right side of the window.
    private static func cutOffFrames(in scrollView: UIScrollView, window: UIWindow) -> [CGRect] {
        var found: [CGRect] = []
        var remaining = scrollView.layer.sublayers ?? []
        // The layer tree is finite, and every layer is visited once.
        while let layer = remaining.popLast() {
            // A text field scrolls its own long text sideways, which is how it should be.
            if layer.isHidden || layer.opacity == 0 || layer.delegate is UITextField { continue }
            let frame = layer.convert(layer.bounds, to: window.layer)
            let isInside = frame.minX >= window.bounds.minX - sideTolerance
                && frame.maxX <= window.bounds.maxX + sideTolerance
            // The blur behind the tab bar is wider than the window and has no contents of its own.
            if layer.contents != nil, !isInside { found.append(frame) }
            remaining.append(contentsOf: layer.sublayers ?? [])
        }
        return found
    }

    private static func scrollViews(in root: UIView) -> [UIScrollView] {
        var found: [UIScrollView] = []
        var remaining = [root]
        // The view tree is finite, and every view is visited once.
        while let view = remaining.popLast() {
            // A text field scrolls its own long text sideways, which is how it should be.
            if view is UITextField { continue }
            if let scrollView = view as? UIScrollView, !(view is UITextView) {
                found.append(scrollView)
            }
            remaining.append(contentsOf: view.subviews)
        }
        return found
    }
}

// MARK: - The scenes

extension ScreenGalleryTests {
    private static let now = Date()

    private static func ago(minutes: Double) -> Date { now.addingTimeInterval(-minutes * 60) }

    private static let setupFixture = AppStateFixture(
        isSettingUp: true, settings: AppStateFixture.setupSettings
    )

    private static let purchase = WebPurchase(
        url: URL(string: "com.megabyte0x.healthsync://plus?purchase=sample")!
    )!

    private static let setupScenes = [
        Scene(name: "setup-1-welcome", fixture: setupFixture, hostedToken: nil),
        Scene(
            name: "setup-2-where", fixture: setupFixture, path: [.destination], hostedToken: nil
        ),
        Scene(
            name: "setup-3-plans-us", fixture: setupFixture, path: [.destination, .plans],
            hostedToken: nil
        ),
        Scene(
            name: "setup-3-plans-elsewhere", fixture: setupFixture,
            path: [.destination, .plans], countryCode: "IND",
            // Longer than the US prices, so they show first where a price has too little room.
            prices: [.hostedMonthly: "₹499.00", .hostedYearly: "₹1,499.00"], hostedToken: nil
        ),
        Scene(
            name: "setup-4-web-purchase", fixture: setupFixture,
            path: [.destination, .webPurchase(purchase)], hostedToken: nil
        ),
        Scene(
            name: "setup-5-own-server", fixture: setupFixture,
            path: [.destination, .ownServer], hostedToken: nil
        ),
        Scene(
            name: "setup-6-what-leaves",
            fixture: AppStateFixture(isSettingUp: true, settings: {
                var settings = AppStateFixture.hostedSettings
                settings.hasRequestedHealthPermissions = false
                return settings
            }()),
            path: [.destination, .whatLeaves]
        )
    ]

    private static var sentLogs: [SyncLogEntry] {
        let batch = SyncBatch(
            payload: .empty(
                deviceID: "device",
                dateRange: SyncDateRange(start: .distantPast, end: .distantPast), timezone: "UTC"
            ),
            destination: AppSettings.hostedBackendURL
        )
        func upload(_ received: Int, _ minutes: Double) -> SyncLogEntry {
            let result = UploadResult(ok: true, received: received, duplicates: 0)
            return SyncLogEntry(
                createdAt: ago(minutes: minutes), level: .success,
                message: SyncLogMessages.uploaded(batch, result: result)
            )
        }
        return [
            upload(12, 4), upload(100, 5), upload(48, 70),
            SyncLogEntry(
                createdAt: ago(minutes: 100), level: .error,
                message: "Network unavailable or server temporarily unavailable."
            ),
            upload(96, 1_500), upload(204, 1_560)
        ]
    }

    private static let runs = [
        SyncDiagnosticEntry(
            occurredAt: ago(minutes: 6), finishedAt: ago(minutes: 3), kind: .sync,
            source: .healthKitObserver, appState: .background, outcome: .completed
        ),
        SyncDiagnosticEntry(
            occurredAt: ago(minutes: 71), finishedAt: ago(minutes: 69), kind: .sync,
            source: .manual, appState: .foreground, outcome: .completed
        ),
        SyncDiagnosticEntry(
            occurredAt: ago(minutes: 101), finishedAt: ago(minutes: 99), kind: .sync,
            source: .bgAppRefresh, appState: .background, outcome: .failed,
            failureCategory: .network
        ),
        // From another day, so that its line shows the date and the time.
        SyncDiagnosticEntry(
            occurredAt: ago(minutes: 2_900), finishedAt: ago(minutes: 2_899), kind: .sync,
            source: .bgAppRefresh, appState: .background, outcome: .completed
        )
    ]

    private static func billing(
        _ status: HostedBillingStatusValue, allowed: Bool, provider: String? = nil,
        plan: HostedBillingPlanSlug? = nil, graceDays: Double? = nil
    ) -> HostedBillingStatusResponse {
        let dayMinutes = 1_440.0
        return HostedBillingStatusResponse(
            workspaceID: "wk_sample_4f7c", enforcementMode: "enforced", accessAllowed: allowed,
            billingStatus: status, billingProvider: provider, planSlug: plan,
            graceEndsAt: graceDays.map { ago(minutes: -$0 * dayMinutes).ISO8601Format() },
            currentPeriodEnd: plan == nil
                ? nil : ago(minutes: -300 * dayMinutes).ISO8601Format(),
            cancelAtPeriodEnd: false, hasCustomerPortal: false, plans: []
        )
    }

    private static let sentFixture = AppStateFixture(
        status: SyncStatus(
            lastSuccessfulSyncAt: ago(minutes: 4), lastAttemptedSyncAt: ago(minutes: 4),
            pendingUploadCount: 0
        ),
        logs: sentLogs, runs: runs, nextRefreshAt: ago(minutes: -50),
        billing: billing(.active, allowed: true, provider: "apple", plan: .hostedYearly),
        agentToken: "hs_agent_sample"
    )

    private static func changed(
        _ fixture: AppStateFixture, _ change: (inout AppStateFixture) -> Void
    ) -> AppStateFixture {
        var fixture = fixture
        change(&fixture)
        return fixture
    }

    private static let waitingStatus = SyncStatus(
        lastSuccessfulSyncAt: ago(minutes: 300), lastAttemptedSyncAt: ago(minutes: 20),
        pendingUploadCount: 13, pendingRecordCount: 1_204
    )

    private static let homeScenes = [
        Scene(name: "home-1-sent", fixture: sentFixture),
        Scene(name: "home-2-waiting", fixture: changed(sentFixture) { $0.status = waitingStatus }),
        Scene(name: "home-3-first-sync", fixture: changed(sentFixture) {
            $0.status = .empty
            $0.logs = []
            $0.needsInitialImport = true
        }),
        Scene(name: "home-4-sending", fixture: changed(sentFixture) {
            $0.foregroundSync = .initialImport
            $0.progress = 0.42
        }),
        Scene(name: "home-5-rejected", fixture: changed(sentFixture) {
            $0.settings = AppStateFixture.ownServerSettings
            $0.status = waitingStatus
            $0.status.lastError = APIClientError.authRejected.userMessage
            $0.billing = nil
        }),
        Scene(name: "home-6-needs-plan", fixture: changed(sentFixture) {
            $0.status = waitingStatus
            $0.billing = billing(.expired, allowed: false)
        }),
        Scene(name: "home-7-grace", fixture: changed(sentFixture) {
            $0.billing = billing(.grace, allowed: true, graceDays: 14)
        }),
        Scene(name: "home-8-no-access", fixture: changed(sentFixture) {
            $0.settings.hasRequestedHealthPermissions = false
        })
    ]

    private static let tabScenes = [
        Scene(name: "activity-1-sent", fixture: sentFixture, tab: .activity),
        Scene(
            name: "activity-2-wake-ups", fixture: sentFixture, tab: .activity,
            activityMode: .wakeUps
        ),
        Scene(name: "activity-3-empty", fixture: AppStateFixture(), tab: .activity),
        Scene(name: "settings-1", fixture: sentFixture, tab: .settings),
        Scene(
            name: "settings-2-own-server",
            fixture: AppStateFixture(settings: AppStateFixture.ownServerSettings), tab: .settings,
            hostedToken: nil
        ),
        Scene(
            name: "settings-3-shortcuts", fixture: sentFixture, tab: .settings, path: [.shortcuts]
        ),
        Scene(
            name: "settings-4-access", fixture: sentFixture, tab: .settings, path: [.healthAccess]
        )
    ]

    private static let lineScenes = [
        Scene(name: "line-1-what-leaves", fixture: sentFixture, path: [.whatLeaves]),
        Scene(
            name: "line-2-category", fixture: sentFixture, path: [.whatLeaves, .category(.heart)]
        ),
        Scene(name: "line-3-how-often", fixture: sentFixture, path: [.howOften]),
        Scene(name: "line-4-storage", fixture: sentFixture, path: [.destination]),
        Scene(
            name: "line-5-own-server",
            fixture: AppStateFixture(settings: AppStateFixture.ownServerSettings),
            path: [.destination]
        ),
        Scene(
            name: "line-5-own-server-web-purchase",
            fixture: AppStateFixture(settings: AppStateFixture.ownServerSettings),
            tab: .settings, path: [.webPurchase(purchase)]
        ),
        Scene(
            name: "line-6-agent", fixture: sentFixture, path: [.destination, .agentAccess]
        ),
        Scene(
            name: "line-6-agent-old-storage",
            fixture: changed(sentFixture) {
                $0.settings.hostedAgentEndpoint = nil
                $0.settings.hostedWorkspaceID = nil
                $0.agentToken = ""
            },
            path: [.destination, .agentAccess]
        ),
        Scene(name: "line-7-older-history", fixture: sentFixture, path: [.olderHistory]),
        Scene(
            name: "line-8-older-history-running",
            fixture: changed(sentFixture) {
                $0.foregroundSync = .historical
                $0.progress = 0.3
                $0.resumableBackfill = ResumableBackfillRequest(
                    start: ago(minutes: 500_000), end: now, mode: .dailySummary,
                    selectedTypes: $0.approvedTypes, destination: AppSettings.hostedBackendURL,
                    includeWorkoutRoutes: false
                )
            },
            path: [.olderHistory]
        )
    ]

    private static let planScenes = [
        Scene(name: "plan-1-active", fixture: sentFixture, path: [.destination, .plan]),
        Scene(
            name: "plan-2-not-needed",
            fixture: changed(sentFixture) { $0.billing = billing(.unpaid, allowed: true) },
            path: [.destination, .plan]
        ),
        Scene(
            name: "plan-3-ended",
            fixture: changed(sentFixture) { $0.billing = billing(.expired, allowed: false) },
            path: [.destination, .plan]
        ),
        Scene(
            name: "plan-4-grace",
            fixture: changed(sentFixture) {
                $0.billing = billing(.grace, allowed: true, graceDays: 14)
            },
            path: [.destination, .plan]
        )
    ]
}
