import XCTest

/// Taps the one-time consent prompts for physical-iPhone device checks: the HealthKit sheet
/// ("Turn On All" → "Allow") and the Local Network alert. Run only by
/// scripts/device-checks/healthsync_device_checks.py, which passes HEALTHSYNC_DC_* through
/// TEST_RUNNER_ variables. Skips unless HEALTHSYNC_DC_ACTIONS is set.
final class DeviceCheckConsentUITests: XCTestCase {
    @MainActor
    func testGrantDeviceCheckConsent() throws {
        let env = ProcessInfo.processInfo.environment
        guard env["HEALTHSYNC_DC_ACTIONS"] != nil else {
            throw XCTSkip("Run through scripts/device-checks/healthsync_device_checks.py")
        }
        let app = XCUIApplication()
        app.launchEnvironment = env.filter { $0.key.hasPrefix("HEALTHSYNC_DC_") }
        app.launch()

        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        let deadline = Date().addingTimeInterval(Double(env["HEALTHSYNC_DC_CONSENT_SECONDS"] ?? "90") ?? 90)
        var tapped: [String] = []
        // Stop once no prompt has appeared for a while; HealthKit shows nothing for types already decided.
        var lastActivity = Date()
        while Date() < deadline, Date().timeIntervalSince(lastActivity) < 25 {
            let before = tapped.count
            defer { if tapped.count != before { lastActivity = Date() } }
            if tapFirst(in: app, labels: ["Turn On All", "Turn On All Categories"]) { tapped.append("turn-on-all"); continue }
            let allow = app.navigationBars.buttons["Allow"]
            if allow.exists, allow.isEnabled { allow.tap(); tapped.append("healthkit-allow"); continue }
            if tapFirst(in: app, labels: ["Allow"]) { tapped.append("allow"); continue }
            let alert = springboard.alerts.firstMatch
            if alert.exists {
                if tapFirst(in: alert, labels: ["Allow", "OK"]) { tapped.append("springboard-alert"); continue }
            }
            sleep(1)
        }
        if tapped.isEmpty || env["HEALTHSYNC_DC_CONSENT_DEBUG"] == "1" {
            for (name, attachment) in [
                ("app-tree", XCTAttachment(string: app.debugDescription)),
                ("springboard-tree", XCTAttachment(string: springboard.debugDescription)),
                ("screen", XCTAttachment(screenshot: XCUIScreen.main.screenshot()))
            ] {
                attachment.name = name
                attachment.lifetime = .keepAlways
                add(attachment)
            }
        }
        let summary = XCTAttachment(string: "Tapped: \(tapped.joined(separator: ", "))")
        summary.lifetime = .keepAlways
        add(summary)
    }

    private func tapFirst(in element: XCUIElement, labels: [String]) -> Bool {
        for label in labels {
            for candidate in [element.buttons[label], element.staticTexts[label], element.cells.staticTexts[label]] {
                if candidate.exists, candidate.isHittable {
                    candidate.tap()
                    sleep(1)
                    return true
                }
            }
        }
        return false
    }
}
