import AppIntents

struct SyncNowIntent: AppIntent {
    static var title: LocalizedStringResource = "Sync Now"
    static var description = IntentDescription("Open HealthSync and run an incremental Apple Health sync. Unlock your iPhone first.")
    static var openAppWhenRun = true

    func perform() async throws -> some ReturnsValue<String> & ProvidesDialog {
        let message = await AppState.shared.syncNow().dialogMessage
        return .result(value: message, dialog: IntentDialog(stringLiteral: message))
    }
}

struct HealthSyncAppShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: SyncNowIntent(),
            phrases: [
                "Sync my health with \(.applicationName)",
                "Run an incremental sync with \(.applicationName)"
            ],
            shortTitle: "Sync Now",
            systemImageName: "arrow.triangle.2.circlepath"
        )
    }
}
