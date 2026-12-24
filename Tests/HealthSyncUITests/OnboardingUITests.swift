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

    @MainActor
    func testLicenseKeyIsReachableFromSetup() {
        let app = XCUIApplication()
        app.launch()
        defer { app.terminate() }

        let welcome = app.buttons["onboarding-continue-button"]
        XCTAssertTrue(welcome.waitForExistence(timeout: Self.timeoutSeconds))
        welcome.tap()
        let hosted = app.buttons["onboarding-destination-hosted"]
        XCTAssertTrue(hosted.waitForExistence(timeout: Self.timeoutSeconds))
        hosted.tap()
        app.buttons["Have a license key?"].tap()

        let field = app.textFields["license-key-field"]
        XCTAssertTrue(field.waitForExistence(timeout: Self.timeoutSeconds))
        app.buttons["license-key-redeem"].tap()
        XCTAssertTrue(
            app.descendants(matching: .any)["license-key-failure"]
                .waitForExistence(timeout: Self.timeoutSeconds)
        )
    }
}
