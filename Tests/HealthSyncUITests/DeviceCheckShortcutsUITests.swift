import XCTest

/// Creates the helper shortcuts used by the MEG-81 device check by driving the Shortcuts app:
/// one single-action shortcut per HealthSync App Intent. Already-present shortcuts are left alone.
/// Run only by scripts/device-checks/healthsync_device_checks.py (skips unless HEALTHSYNC_DC_SHORTCUTS is set).
final class DeviceCheckShortcutsUITests: XCTestCase {
    private let shortcuts = XCUIApplication(bundleIdentifier: "com.apple.shortcuts")

    @MainActor
    func testCreateHelperShortcuts() throws {
        let env = ProcessInfo.processInfo.environment
        if let names = env["HEALTHSYNC_DC_SHORTCUTS_DELETE"] {
            for name in names.split(separator: ";").map(String.init) { try deleteShortcuts(named: name) }
            return
        }
        guard let spec = env["HEALTHSYNC_DC_SHORTCUTS"] else {
            throw XCTSkip("Run through scripts/device-checks/healthsync_device_checks.py")
        }
        continueAfterFailure = false
        // "Name=Action Title;Name=Action Title"
        for pair in spec.split(separator: ";") {
            let parts = pair.split(separator: "=", maxSplits: 1).map(String.init)
            try createShortcut(named: parts[0], action: parts[1])
        }
    }

    private func createShortcut(named name: String, action: String) throws {
        shortcuts.terminate()
        shortcuts.launch()
        try step("open library") {
            let tab = shortcuts.tabBars.buttons["Shortcuts"]
            if tab.waitForExistence(timeout: 5) { tab.tap() }
            return true
        }
        let existing = shortcuts.descendants(matching: .any).matching(NSPredicate(format: "label == %@", name)).firstMatch
        if existing.waitForExistence(timeout: 3) {
            guard ProcessInfo.processInfo.environment["HEALTHSYNC_DC_SHORTCUTS_REPLACE"] == "1" else {
                note("\(name): already exists")
                return
            }
            try step("delete existing \(name)") {
                existing.press(forDuration: 1.5)
                snapshot("context-menu")
                guard tapFirst(["Delete"], in: shortcuts) else { return false }
                _ = tapFirst(["Delete Shortcut", "Delete"], in: shortcuts)
                sleep(1)
                return true
            }
        }
        try step("new shortcut") {
            let button = shortcuts.buttons["main.button.newshortcut"]
            guard button.waitForExistence(timeout: 5) else { return tapFirst(["New Shortcut"], in: shortcuts) }
            button.tap()
            sleep(2)
            return true
        }
        snapshot("editor")
        try step("search actions") {
            let field = [shortcuts.searchFields.firstMatch, shortcuts.textFields.firstMatch]
                .first { $0.waitForExistence(timeout: 5) }
            if field == nil { _ = tapFirst(["Add Action", "Search for apps and actions", "Search Actions"], in: shortcuts) }
            guard let search = [shortcuts.searchFields.firstMatch, shortcuts.textFields.firstMatch]
                .first(where: { $0.waitForExistence(timeout: 5) }) else { return false }
            search.tap()
            search.typeText(action)
            return true
        }
        try step("pick action \(action)") {
            let result = shortcuts.descendants(matching: .any)
                .matching(NSPredicate(format: "label == %@ AND elementType != %d", action, XCUIElement.ElementType.searchField.rawValue))
            for index in 0..<result.count {
                let candidate = result.element(boundBy: index)
                if candidate.isHittable { candidate.tap(); return true }
            }
            return false
        }
        if action == "Log Health Sample" { try configureLogSteps() }
        try step("rename to \(name)") {
            let title = shortcuts.buttons.matching(NSPredicate(format: "label ENDSWITH ', Actions Menu'")).firstMatch
            guard title.waitForExistence(timeout: 5) else { return false }
            title.tap()
            snapshot("title-menu")
            if !tapFirst(["Rename"], in: shortcuts) { return false }
            snapshot("rename")
            let field = shortcuts.textFields.firstMatch
            guard field.waitForExistence(timeout: 5) else { return false }
            field.tap()
            if let current = field.value as? String, !current.isEmpty {
                field.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: current.count + 5))
            }
            field.typeText(name + "\n")
            return true
        }
        try step("done") {
            sleep(1)
            let back = shortcuts.buttons["BackButton"]
            if back.waitForExistence(timeout: 3) { back.tap(); sleep(2); return true }
            return tapFirst(["Done", "Close"], in: shortcuts)
        }
        try step("verify \(name)") {
            shortcuts.descendants(matching: .any).matching(NSPredicate(format: "label == %@", name)).firstMatch
                .waitForExistence(timeout: 5)
        }
        note("\(name): created with \(action)")
    }

    /// Deletes every shortcut whose name equals `name` or starts with "`name` " (Shortcuts' numbered copies).
    private func deleteShortcuts(named name: String) throws {
        shortcuts.terminate()
        shortcuts.launch()
        let tab = shortcuts.tabBars.buttons["Shortcuts"]
        if tab.waitForExistence(timeout: 5) { tab.tap() }
        var deleted = 0
        for _ in 0..<10 {
            let match = shortcuts.cells.matching(NSPredicate(format: "label == %@ OR label BEGINSWITH %@", name, name + " ")).firstMatch
            guard match.waitForExistence(timeout: 3) else { break }
            match.press(forDuration: 1.5)
            guard tapFirst(["Delete"], in: shortcuts) else { break }
            _ = tapFirst(["Delete Shortcut", "Delete"], in: shortcuts)
            deleted += 1
            sleep(1)
        }
        note("Deleted \(deleted) shortcut(s) named \(name)")
    }

    /// Log Health Sample → Type: Steps, Value: 13 (date defaults to now).
    private func configureLogSteps() throws {
        try step("choose sample type") {
            let row = shortcuts.otherElements.matching(NSPredicate(format: "identifier ENDSWITH 'WFQuantitySampleType'")).firstMatch
            guard row.waitForExistence(timeout: 5) else { return false }
            let choose = row.buttons.firstMatch
            (choose.exists ? choose : row).tap()
            sleep(2)
            snapshot("type-picker")
            // The picker is a long alphabetical list; scroll until the exact "Steps" row is tappable.
            let cell = shortcuts.cells.containing(NSPredicate(format: "label == 'Steps'")).firstMatch
            let list = shortcuts.tables.firstMatch.exists ? shortcuts.tables.firstMatch : shortcuts.collectionViews.firstMatch
            for _ in 0..<60 {
                // Rows under the floating search bar report hittable but the tap lands on the bar.
                if cell.exists, cell.frame.minY > 160, cell.frame.maxY < 620 {
                    cell.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
                    sleep(1)
                    return !shortcuts.navigationBars["What type of health sample are you logging?"].exists
                }
                if cell.exists, cell.frame.maxY >= 620, cell.frame.minY < 1000 {
                    list.swipeUp(velocity: 200)
                } else if cell.exists, cell.frame.minY <= 160, cell.frame.minY > -400 {
                    list.swipeDown(velocity: 200)
                } else {
                    list.swipeUp(velocity: .default)
                }
            }
            return false
        }
        snapshot("after-type")
        let allowAccess = shortcuts.buttons["Allow Access"]
        if allowAccess.waitForExistence(timeout: 3) {
            try step("allow Shortcuts to write Steps") {
                allowAccess.tap()
                sleep(2)
                snapshot("health-sheet")
                // HealthKit sheet: "Turn On All" (or the Steps switch), then "Allow".
                var acted = false
                for _ in 0..<15 {
                    if tapFirst(["Turn On All", "Turn On All Categories"], in: shortcuts) { acted = true; continue }
                    let allow = shortcuts.navigationBars.buttons["Allow"]
                    if allow.exists, allow.isEnabled { allow.tap(); sleep(2); return true }
                    if tapFirst(["Allow"], in: shortcuts) { sleep(2); return true }
                    sleep(1)
                }
                return acted && !allowAccess.exists
            }
            snapshot("after-allow")
        }
        try step("enter value") {
            let row = shortcuts.otherElements.matching(NSPredicate(format: "identifier ENDSWITH 'WFQuantitySampleQuantity'")).firstMatch
            guard row.waitForExistence(timeout: 5) else { return false }
            row.tap()
            sleep(1)
            let field = [row.textFields.firstMatch, shortcuts.textFields.firstMatch].first { $0.exists }
            guard let field else { return false }
            field.typeText("13")
            snapshot("value")
            _ = tapFirst(["Done"], in: shortcuts)
            return true
        }
    }

    // MARK: Helpers

    private func step(_ name: String, _ body: () throws -> Bool) throws {
        if try body() { return }
        let tree = XCTAttachment(string: shortcuts.debugDescription)
        tree.name = "tree-\(name)"
        tree.lifetime = .keepAlways
        let screen = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        screen.name = "screen-\(name)"
        screen.lifetime = .keepAlways
        add(tree)
        add(screen)
        XCTFail("Shortcuts automation failed at step: \(name)")
        throw XCTSkip("stopped")
    }

    @discardableResult
    private func tapFirst(_ labels: [String], in app: XCUIApplication) -> Bool {
        for label in labels {
            for element in [app.buttons[label], app.navigationBars.buttons[label], app.staticTexts[label],
                            app.cells[label], app.menuItems[label]] where element.waitForExistence(timeout: 1.5) {
                if element.isHittable {
                    element.tap()
                    sleep(1)
                    return true
                }
            }
        }
        return false
    }

    private func snapshot(_ name: String) {
        guard ProcessInfo.processInfo.environment["HEALTHSYNC_DC_SHORTCUTS_DEBUG"] == "1" else { return }
        for attachment in [XCTAttachment(string: shortcuts.debugDescription), XCTAttachment(screenshot: XCUIScreen.main.screenshot())] {
            attachment.name = "debug-\(name)"
            attachment.lifetime = .keepAlways
            add(attachment)
        }
    }

    private func note(_ text: String) {
        let attachment = XCTAttachment(string: text)
        attachment.name = "result"
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
