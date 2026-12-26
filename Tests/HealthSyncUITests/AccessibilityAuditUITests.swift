import XCTest

/// Goal: find cut-off text, weak contrast, small touch targets and missing names on the screens
/// that people see most.
/// Method: open each screen and run Apple's own accessibility audit on it, in light and in dark.
final class AccessibilityAuditUITests: XCTestCase {
    private static let timeoutSeconds: TimeInterval = 10
    /// A page is scrolled at most this many times to reach a row.
    private static let scrollAttemptsMax = 8
    /// The tab bar and a pinned button above it, on every iPhone.
    private static let bottomBarsHeight: CGFloat = 200
    /// XCTest's code for "Audit failed to complete in time".
    private static let auditTimeoutCode = -56

    @MainActor
    override func setUp() async throws {
        continueAfterFailure = true
    }

    @MainActor
    override func tearDown() async throws {
        XCUIDevice.shared.appearance = .light
    }

    @MainActor
    func testSetupScreensInLight() throws { try auditSetup(.light) }

    @MainActor
    func testSetupScreensInDark() throws { try auditSetup(.dark) }

    @MainActor
    func testMainScreensInLight() throws { try auditMainScreens(.light) }

    @MainActor
    func testMainScreensInDark() throws { try auditMainScreens(.dark) }

    @MainActor
    private func auditSetup(_ appearance: XCUIDevice.Appearance) throws {
        let app = launch([], appearance)
        defer { app.terminate() }

        XCTAssertTrue(
            app.buttons["onboarding-continue-button"]
                .waitForExistence(timeout: Self.timeoutSeconds)
        )
        try audit(app, screen: "Welcome")
        open("onboarding-continue-button", in: app)
        try audit(app, screen: "Where it goes")
        open("onboarding-destination-hosted", in: app)
        open("onboarding-destination-continue", in: app)
        try audit(app, screen: "Plans")
    }

    @MainActor
    private func auditMainScreens(_ appearance: XCUIDevice.Appearance) throws {
        let app = launch(["-HealthSyncDiagnosticsFixture"], appearance)
        defer { app.terminate() }

        XCTAssertTrue(
            app.tabBars.buttons["Activity"].waitForExistence(timeout: Self.timeoutSeconds)
        )
        try audit(app, screen: "Home")
        app.tabBars.buttons["Activity"].tap()
        app.buttons["iOS wake-ups"].tap()
        try audit(app, screen: "iOS wake-ups")
        app.tabBars.buttons["Settings"].tap()
        try audit(app, screen: "Settings")
        for name in ["what-leaves", "how-often", "destination", "shortcuts", "older-history"] {
            open("settings-\(name)", in: app)
            try audit(app, screen: name)
            app.navigationBars.buttons.firstMatch.tap()
        }
        let link = "com.megabyte0x.healthsync://plus?purchase=synthetic-code"
        app.open(try XCTUnwrap(URL(string: link)))
        XCTAssertTrue(
            app.buttons["web-purchase-turn-on"].waitForExistence(timeout: Self.timeoutSeconds)
        )
        try audit(app, screen: "Web purchase")
    }

    @MainActor
    private func launch(
        _ arguments: [String], _ appearance: XCUIDevice.Appearance
    ) -> XCUIApplication {
        XCUIDevice.shared.appearance = appearance
        let app = XCUIApplication()
        app.launchArguments = arguments
        app.launch()
        return app
    }

    @MainActor
    private func open(_ identifier: String, in app: XCUIApplication) {
        let button = app.buttons[identifier]
        XCTAssertTrue(button.waitForExistence(timeout: Self.timeoutSeconds), identifier)
        for _ in 0..<Self.scrollAttemptsMax where !button.isHittable {
            app.swipeUp()
        }
        button.tap()
    }

    @MainActor
    private func audit(_ app: XCUIApplication, screen: String) throws {
        // The push and the tab change finish before the audit looks at the page.
        sleep(1)
        do {
            try runAudit(app, screen: screen)
        } catch let error as NSError where Self.isUnfinished(error) {
            // A simulator that just started can take longer than the audit waits. No answer is
            // not a pass, so the same page is audited again, and a second one fails the test.
            try runAudit(app, screen: screen)
        }
    }

    private static func isUnfinished(_ error: NSError) -> Bool {
        error.domain == "com.apple.xcode.xctest.accessibilityAudit"
            && error.code == auditTimeoutCode
    }

    @MainActor
    private func runAudit(_ app: XCUIApplication, screen: String) throws {
        try app.performAccessibilityAudit { issue in
            if self.isExpected(issue, in: app) { return true }
            let element = issue.element.map { "\($0.label) \($0.frame)" } ?? "no element"
            XCTFail("\(screen): \(issue.compactDescription) [\(element)]")
            return true
        }
    }

    /// Findings that are not about the app's own design.
    @MainActor
    private func isExpected(
        _ issue: XCUIAccessibilityAuditIssue, in app: XCUIApplication
    ) -> Bool {
        // Nothing can be looked up or fixed without an element; these come from system bars.
        guard let element = issue.element else { return true }
        switch issue.auditType {
        case .contrast:
            // Rows that scroll under the glass tab bar or a pinned button look faint until they
            // are scrolled up. `HealthPaletteTests` checks the contrast of every color pair.
            return element.frame.maxY > app.frame.maxY - Self.bottomBarsHeight
        case .textClipped:
            // A one-line field scrolls its own text sideways.
            return element.elementType == .textField || element.elementType == .secureTextField
        default:
            return false
        }
    }
}
