import XCTest

/// Goal: show that a new person reaches the purchase button without scrolling, and that nothing
/// is chosen for them on the way.
/// Method: launch the app without data and follow the setup screens.
final class OnboardingUITests: XCTestCase {
    private static let timeoutSeconds: TimeInterval = 10

    @MainActor
    func testHostedPlanActionIsVisibleWithoutScrolling() {
        let app = XCUIApplication()
        app.launch()
        defer { app.terminate() }

        let promise = "Nothing leaves your iPhone until you choose where it goes"
        XCTAssertTrue(
            app.staticTexts[promise].waitForExistence(timeout: Self.timeoutSeconds)
        )
        let welcome = app.buttons["onboarding-continue-button"]
        XCTAssertTrue(welcome.isHittable)
        welcome.tap()

        let hosted = app.buttons["onboarding-destination-hosted"]
        XCTAssertTrue(hosted.waitForExistence(timeout: Self.timeoutSeconds))
        let footer = app.buttons["onboarding-destination-continue"]
        XCTAssertFalse(footer.isEnabled)
        hosted.tap()
        XCTAssertTrue(footer.isEnabled)
        footer.tap()

        let action = app.buttons["onboarding-create-hosted-storage"]
        XCTAssertTrue(action.waitForExistence(timeout: Self.timeoutSeconds))
        XCTAssertTrue(action.isHittable)
        XCTAssertTrue(app.frame.contains(action.frame))
    }

    /// The website's link reaches the app, and a link alone never moves uploads away from
    /// someone's own server. The fixture uses its own server and never sends anything.
    @MainActor
    func testPurchaseLinkOpensTheAppAndWaitsForThePersonWithTheirOwnServer() throws {
        let app = XCUIApplication()
        app.launchArguments = ["-HealthSyncDiagnosticsFixture"]
        app.launch()
        defer { app.terminate() }
        XCTAssertTrue(
            app.tabBars.buttons["Activity"].waitForExistence(timeout: Self.timeoutSeconds)
        )

        let link = "com.megabyte0x.healthsync://plus?purchase=synthetic-code"
        app.open(try XCTUnwrap(URL(string: link)))

        let turnOn = app.buttons["web-purchase-turn-on"]
        XCTAssertTrue(turnOn.waitForExistence(timeout: Self.timeoutSeconds))
        XCTAssertTrue(turnOn.isEnabled)
        let failure = app.descendants(matching: .any)["web-purchase-failure"]
        XCTAssertFalse(failure.exists)
        turnOn.tap()
        XCTAssertTrue(failure.waitForExistence(timeout: Self.timeoutSeconds))
    }
}
