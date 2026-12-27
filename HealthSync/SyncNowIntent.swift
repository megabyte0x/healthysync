import AppIntents
import Foundation

// App Intents titles, descriptions and phrases are extracted at build time and were reviewed for
// the App Store, so each stays one unchanged string literal, even where a line runs long.
// Apple refuses an upload whose texts here name its products, such as "iPhone" (error 90626);
// scripts/app_intent_words_check.py catches that before a build.

struct SyncNowIntent: AppIntent {
    static var title: LocalizedStringResource = "Sync Now"
    static var description = IntentDescription(
        "Open HealthSync and sync new health data. Unlock your device first."
    )
    static var openAppWhenRun = true
    #if compiler(>=6.2)
    @available(iOS 26.0, *)
    static var supportedModes: IntentModes { .foreground(.immediate) }
    #endif

    func perform() async throws -> some ReturnsValue<String> & ProvidesDialog {
        let outcome = await AppState.shared.syncNow()
        let message = try Self.successMessage(for: outcome)
        return .result(value: message, dialog: IntentDialog(stringLiteral: message))
    }

    /// The result of a foreground Sync Now run. A run that finds another sync already running
    /// returns, because that sync is doing the work; every other incomplete run throws.
    static func successMessage(for outcome: SyncNowOutcome) throws -> String {
        switch outcome {
        case .completed, .noNewData, .readsWaitForUnlock, .alreadyRunning:
            return resultMessage(for: outcome)
        case .deviceLocked, .healthDataUnavailable, .permissionsRequired, .healthTypesRequired,
             .initialImportRequired, .settingsUpdating, .couldNotStart, .interrupted,
             .uploadsPending, .destinationUnavailable, .failed:
            throw SyncNowIntentFailure(message: outcome.dialogMessage)
        }
    }

    /// The result of a background Sync Now run, which an automation may start many times an
    /// hour. It throws, and so notifies, only when the person has to act: finish setup, grant
    /// access or fix the destination. A run that couldn't sync this time returns its reason,
    /// and the sync diagnostics record it, because a later run syncs on its own.
    static func backgroundMessage(for outcome: SyncNowOutcome) throws -> String {
        switch outcome {
        case .completed, .noNewData, .readsWaitForUnlock, .alreadyRunning, .settingsUpdating,
             .couldNotStart, .interrupted, .uploadsPending, .destinationUnavailable:
            return resultMessage(for: outcome)
        case .deviceLocked, .healthDataUnavailable, .permissionsRequired, .healthTypesRequired,
             .initialImportRequired, .failed:
            throw SyncNowIntentFailure(message: outcome.dialogMessage)
        }
    }

    private static func resultMessage(for outcome: SyncNowOutcome) -> String {
        let message = outcome.dialogMessage
        assert(!message.isEmpty, "A returned outcome must explain itself.")
        return message
    }
}

struct BackgroundSyncNowIntent: AppIntent {
    static var title: LocalizedStringResource = "Sync Now in Background"
    static var description = IntentDescription(
        """
        Sync new health data in the background. While your device is locked, HealthSync sends \
        uploads that are waiting and reads new data after you unlock. Complete setup first.
        """
    )
    /// The action runs without an unlock, so a Shortcuts automation can fire on a locked iPhone.
    /// HealthKit can't read while the iPhone is locked, so a locked run sends only the uploads
    /// already queued and leaves new Apple Health data for a run after unlock.
    static var authenticationPolicy: IntentAuthenticationPolicy { .alwaysAllowed }
    #if compiler(>=6.2)
    @available(iOS 26.0, *)
    static var supportedModes: IntentModes { .background }
    #endif

    func perform() async throws -> some ReturnsValue<String> & ProvidesDialog {
        let outcome = await AppState.shared.syncNow(
            requiresReadableHealthData: true, whenLocked: .sendQueuedUploads
        )
        #if HEALTHSYNC_DEVICE_CHECKS
        await DeviceCheckHooks.reportIntent(
            "sync-now-in-background", message: outcome.dialogMessage
        )
        #endif
        let message = try SyncNowIntent.backgroundMessage(for: outcome)
        return .result(value: message, dialog: IntentDialog(stringLiteral: message))
    }
}

struct LastSyncStatusIntent: AppIntent {
    static var title: LocalizedStringResource = "Get Last Sync Status"
    static var description = IntentDescription(
        "Get the timestamp and result of the most recent recorded sync. Does not start a sync."
    )
    static var authenticationPolicy: IntentAuthenticationPolicy {
        .requiresLocalDeviceAuthentication
    }
    #if compiler(>=6.2)
    @available(iOS 26.0, *)
    static var supportedModes: IntentModes { .background }
    #endif

    func perform() async throws -> some ReturnsValue<String> & ProvidesDialog {
        let message = Self.statusMessage(for: try await AppState.shared.lastSyncStatus())
        #if HEALTHSYNC_DEVICE_CHECKS
        await DeviceCheckHooks.reportIntent("get-last-sync-status", message: message)
        #endif
        return .result(value: message, dialog: IntentDialog(stringLiteral: message))
    }

    static func statusMessage(for status: LastSyncStatus?) -> String {
        guard let status else { return "No finished sync has been recorded yet." }
        let date = status.finishedAt.formatted(date: .abbreviated, time: .standard)
        return "\(status.outcome.label) — \(date)"
    }
}

enum LastSyncStatusError: LocalizedError, CustomLocalizedStringResourceConvertible {
    case deviceLocked
    case unavailable

    var errorDescription: String? {
        switch self {
        case .deviceLocked:
            "Unlock your iPhone to read the last sync status."
        case .unavailable:
            "HealthSync couldn't read the last sync status. Open the app and try again."
        }
    }

    var localizedStringResource: LocalizedStringResource {
        LocalizedStringResource(stringLiteral: errorDescription ?? "")
    }
}

private struct SyncNowIntentFailure: LocalizedError, CustomLocalizedStringResourceConvertible {
    let message: String
    var errorDescription: String? { message }
    var localizedStringResource: LocalizedStringResource {
        LocalizedStringResource(stringLiteral: message)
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
        AppShortcut(
            intent: BackgroundSyncNowIntent(),
            phrases: ["Sync in the background with \(.applicationName)"],
            shortTitle: "Sync Now in Background",
            systemImageName: "arrow.clockwise"
        )
        AppShortcut(
            intent: LastSyncStatusIntent(),
            phrases: ["Get the last sync status from \(.applicationName)"],
            shortTitle: "Get Last Sync Status",
            systemImageName: "clock"
        )
    }
}
