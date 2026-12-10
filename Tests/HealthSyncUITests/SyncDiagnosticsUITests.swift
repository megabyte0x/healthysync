import XCTest

/// Goal: show that the Background Wake Diagnostics section reports synthetic fixture state
/// correctly, without any network, HealthKit or background work.
/// Method: launch the app with a DEBUG-only fixture argument, scroll Settings to the section,
/// and read the labels by their accessibility identifiers.
final class SyncDiagnosticsUITests: XCTestCase {
    /// Settings is scrolled at most this many times to reach the diagnostics section.
    private static let scrollAttemptsMax = 8

    @MainActor
    func testSyntheticDiagnosticsLaunchShowsWakeAndUploadStateWithoutExternalWork() {
        let app = XCUIApplication()
        app.launchArguments = ["-HealthSyncDiagnosticsFixture", "-HealthSyncOpenSettings"]
        app.launch()
        defer { app.terminate() }

        let title = app.staticTexts["Background Wake Diagnostics"]
        for _ in 0..<Self.scrollAttemptsMax where !title.isHittable {
            app.swipeUp()
        }

        XCTAssertTrue(title.waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["sync-diagnostics-fixture-banner"].exists)
        XCTAssertTrue(
            app.staticTexts["sync-diagnostics-fixture-banner"].label.contains("custom-backend")
        )
        XCTAssertTrue(
            app.staticTexts["sync-diagnostics-last-background-wake"].label.contains("BGAppRefresh")
        )
        XCTAssertTrue(
            app.staticTexts["sync-diagnostics-last-background-wake"].label.contains("Failed")
        )
        XCTAssertTrue(
            app.staticTexts["sync-diagnostics-detail-0"].label
                .contains("rejected the saved credential")
        )
        XCTAssertNotEqual(
            app.staticTexts["sync-diagnostics-last-upload-attempt"].label,
            "Never recorded"
        )
        XCTAssertNotEqual(
            app.staticTexts["sync-diagnostics-last-upload-success"].label,
            "Never recorded"
        )
        XCTAssertTrue(
            app.staticTexts["sync-diagnostics-next-refresh"].label.contains("not a confirmed wake")
        )
        XCTAssertTrue(
            app.staticTexts["sync-diagnostics-history-1"].label
                .contains("HealthKit observer · Foreground")
        )
        XCTAssertEqual(app.alerts.count, 0)
    }

    @MainActor
    func testSyntheticDiagnosticsWithoutHistoryShowsNeverRecorded() {
        let app = XCUIApplication()
        app.launchArguments = [
            "-HealthSyncDiagnosticsFixture",
            "-HealthSyncDiagnosticsNeverRecorded",
            "-HealthSyncOpenSettings"
        ]
        app.launch()
        defer { app.terminate() }

        let title = app.staticTexts["Background Wake Diagnostics"]
        for _ in 0..<Self.scrollAttemptsMax where !title.isHittable {
            app.swipeUp()
        }

        XCTAssertTrue(title.waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["sync-diagnostics-fixture-banner"].exists)
        XCTAssertEqual(
            app.staticTexts["sync-diagnostics-last-background-wake"].label,
            "Never recorded"
        )
        XCTAssertEqual(
            app.staticTexts["sync-diagnostics-last-upload-attempt"].label,
            "Never recorded"
        )
        XCTAssertEqual(
            app.staticTexts["sync-diagnostics-last-upload-success"].label,
            "Never recorded"
        )
        XCTAssertEqual(
            app.staticTexts["sync-diagnostics-next-refresh"].label,
            "No future request recorded."
        )
        XCTAssertEqual(app.alerts.count, 0)
    }

    @MainActor
    func testForegroundObserverFixtureDoesNotCountAsBackgroundWake() {
        let app = XCUIApplication()
        app.launchArguments = [
            "-HealthSyncDiagnosticsFixture",
            "-HealthSyncDiagnosticsForegroundOnly",
            "-HealthSyncOpenSettings"
        ]
        app.launch()
        defer { app.terminate() }

        let title = app.staticTexts["Background Wake Diagnostics"]
        for _ in 0..<Self.scrollAttemptsMax where !title.isHittable {
            app.swipeUp()
        }

        XCTAssertTrue(title.waitForExistence(timeout: 5))
        XCTAssertTrue(
            app.staticTexts["sync-diagnostics-fixture-banner"].label.contains("custom-backend")
        )
        XCTAssertEqual(
            app.staticTexts["sync-diagnostics-last-background-wake"].label,
            "Never recorded"
        )
        XCTAssertTrue(
            app.staticTexts["sync-diagnostics-history-0"].label
                .contains("HealthKit observer · Foreground")
        )
        XCTAssertEqual(app.alerts.count, 0)
    }
}
