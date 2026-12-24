import XCTest

/// Goal: show that the iOS wake-ups list reports synthetic fixture state correctly, without any
/// network, HealthKit or background work.
/// Method: launch the app with a DEBUG-only fixture argument, open the list from Settings, and
/// read the rows by their accessibility identifiers.
final class SyncDiagnosticsUITests: XCTestCase {
    /// Settings is scrolled at most this many times to reach the wake-ups row.
    private static let scrollAttemptsMax = 8
    private static let timeoutSeconds: TimeInterval = 10

    @MainActor
    private func launch(_ arguments: [String] = []) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["-HealthSyncDiagnosticsFixture", "-HealthSyncOpenSettings"]
            + arguments
        app.launch()
        let link = app.buttons["settings-wake-ups"]
        XCTAssertTrue(link.waitForExistence(timeout: Self.timeoutSeconds))
        for _ in 0..<Self.scrollAttemptsMax where !link.isHittable {
            app.swipeUp()
        }
        link.tap()
        XCTAssertTrue(
            app.staticTexts["Last wake-up"].exists
                || row("sync-diagnostics-last-background-wake", in: app)
                    .waitForExistence(timeout: Self.timeoutSeconds)
        )
        return app
    }

    @MainActor
    private func row(_ identifier: String, in app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: identifier).firstMatch
    }

    @MainActor
    func testSyntheticDiagnosticsLaunchShowsWakeAndUploadStateWithoutExternalWork() {
        let app = launch()
        defer { app.terminate() }

        XCTAssertTrue(row("sync-diagnostics-notice", in: app).label.contains("custom-backend"))
        let wake = row("sync-diagnostics-last-background-wake", in: app).label
        XCTAssertTrue(wake.contains("Scheduled check, failed"), wake)
        let attempt = row("sync-diagnostics-last-upload-attempt", in: app).label
        XCTAssertFalse(attempt.contains("Never"), attempt)
        let success = row("sync-diagnostics-last-upload-success", in: app).label
        XCTAssertFalse(success.contains("Never"), success)
        let next = row("sync-diagnostics-next-refresh", in: app).label
        XCTAssertTrue(next.contains("No earlier than this"), next)
        let newest = row("sync-diagnostics-history-0", in: app).label
        XCTAssertTrue(newest.contains("rejected the saved credential"), newest)
        let older = row("sync-diagnostics-history-1", in: app).label
        XCTAssertTrue(older.contains("New Apple Health data"), older)
        XCTAssertTrue(older.contains("On screen"), older)
        XCTAssertEqual(app.alerts.count, 0)
    }

    @MainActor
    func testSyntheticDiagnosticsWithoutHistoryShowsNeverRecorded() {
        let app = launch(["-HealthSyncDiagnosticsNeverRecorded"])
        defer { app.terminate() }

        XCTAssertTrue(row("sync-diagnostics-notice", in: app).exists)
        for name in ["last-background-wake", "last-upload-attempt", "last-upload-success"] {
            let label = row("sync-diagnostics-\(name)", in: app).label
            XCTAssertTrue(label.contains("Never"), label)
        }
        let next = row("sync-diagnostics-next-refresh", in: app).label
        XCTAssertTrue(next.contains("None"), next)
        XCTAssertFalse(row("sync-diagnostics-history-0", in: app).exists)
        XCTAssertEqual(app.alerts.count, 0)
    }

    @MainActor
    func testForegroundObserverFixtureDoesNotCountAsBackgroundWake() {
        let app = launch(["-HealthSyncDiagnosticsForegroundOnly"])
        defer { app.terminate() }

        XCTAssertTrue(row("sync-diagnostics-notice", in: app).label.contains("custom-backend"))
        let wake = row("sync-diagnostics-last-background-wake", in: app).label
        XCTAssertTrue(wake.contains("Never"), wake)
        let newest = row("sync-diagnostics-history-0", in: app).label
        XCTAssertTrue(newest.contains("New Apple Health data"), newest)
        XCTAssertTrue(newest.contains("On screen"), newest)
        XCTAssertEqual(app.alerts.count, 0)
    }
}
