import XCTest

/// Taps the one-time consent prompts for physical-iPhone device checks: the HealthKit sheet
/// ("Turn On All" → "Allow") and the Local Network alert. Run only by
/// scripts/device-checks/healthsync_device_checks.py, which passes HEALTHSYNC_DC_* through
/// TEST_RUNNER_ variables. Skips unless HEALTHSYNC_DC_ACTIONS is set.
///
/// Goal: grant every consent the device checks need without an operator at the phone.
/// Method: launch the app with the script's environment, then poll the app and SpringBoard for
/// known consent buttons until none has appeared for a while or the deadline passes.
final class DeviceCheckConsentUITests: XCTestCase {
    /// Seconds without a new prompt after which the test stops looking for more.
    private static let quietSecondsMax: TimeInterval = 25
    /// Seconds the whole consent pass may take unless HEALTHSYNC_DC_CONSENT_SECONDS says else.
    private static let consentSecondsDefault: TimeInterval = 90

    @MainActor
    func testGrantDeviceCheckConsent() throws {
        let environment = ProcessInfo.processInfo.environment
        guard environment["HEALTHSYNC_DC_ACTIONS"] != nil else {
            throw XCTSkip("Run through scripts/device-checks/healthsync_device_checks.py")
        }
        let app = XCUIApplication()
        app.launchEnvironment = environment.filter { $0.key.hasPrefix("HEALTHSYNC_DC_") }
        app.launch()

        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        let consentSeconds = Double(environment["HEALTHSYNC_DC_CONSENT_SECONDS"] ?? "90")
            ?? Self.consentSecondsDefault
        let deadline = Date().addingTimeInterval(consentSeconds)
        var tapped: [String] = []
        // Stop once no prompt has appeared for a while; HealthKit shows nothing for types
        // already decided.
        var lastActivity = Date()
        while Date() < deadline, Date().timeIntervalSince(lastActivity) < Self.quietSecondsMax {
            if let name = tapNextPrompt(app: app, springboard: springboard) {
                tapped.append(name)
                lastActivity = Date()
                continue
            }
            sleep(1)
        }
        if tapped.isEmpty || environment["HEALTHSYNC_DC_CONSENT_DEBUG"] == "1" {
            attachDebugState(app: app, springboard: springboard)
        }
        let summary = XCTAttachment(string: "Tapped: \(tapped.joined(separator: ", "))")
        summary.lifetime = .keepAlways
        add(summary)
    }

    /// Taps the first consent prompt that is showing and returns its name, or `nil` when no
    /// prompt is showing.
    private func tapNextPrompt(app: XCUIApplication, springboard: XCUIApplication) -> String? {
        if tapFirst(in: app, labels: ["Turn On All", "Turn On All Categories"]) {
            return "turn-on-all"
        }
        let allow = app.navigationBars.buttons["Allow"]
        if allow.exists, allow.isEnabled {
            allow.tap()
            return "healthkit-allow"
        }
        if tapFirst(in: app, labels: ["Allow"]) {
            return "allow"
        }
        let alert = springboard.alerts.firstMatch
        if alert.exists {
            if tapFirst(in: alert, labels: ["Allow", "OK"]) {
                return "springboard-alert"
            }
        }
        return nil
    }

    private func attachDebugState(app: XCUIApplication, springboard: XCUIApplication) {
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

    private func tapFirst(in element: XCUIElement, labels: [String]) -> Bool {
        for label in labels {
            let candidates = [
                element.buttons[label], element.staticTexts[label], element.cells.staticTexts[label]
            ]
            for candidate in candidates {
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
