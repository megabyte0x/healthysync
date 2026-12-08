import AppIntents

struct SyncNowIntent: AppIntent {
    static var title: LocalizedStringResource = "Sync Now"
    static var description = IntentDescription("Open HealthSync and run an incremental Apple Health sync. Unlock your iPhone first.")
    static var openAppWhenRun = true

    func perform() async throws -> some ReturnsValue<String> & ProvidesDialog {
        let outcome = await AppState.shared.syncNow()
        let message = try Self.successMessage(for: outcome)
        return .result(value: message, dialog: IntentDialog(stringLiteral: message))
    }

    static func successMessage(for outcome: SyncNowOutcome) throws -> String {
        switch outcome {
        case .completed, .noNewData:
            return outcome.dialogMessage
        case .healthDataUnavailable, .permissionsRequired, .healthTypesRequired, .initialImportRequired,
             .alreadyRunning, .uploadsPending, .failed:
            throw SyncNowIntentFailure(message: outcome.dialogMessage)
        }
    }
}

private struct SyncNowIntentFailure: LocalizedError, CustomLocalizedStringResourceConvertible {
    let message: String
    var errorDescription: String? { message }
    var localizedStringResource: LocalizedStringResource { LocalizedStringResource(stringLiteral: message) }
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
