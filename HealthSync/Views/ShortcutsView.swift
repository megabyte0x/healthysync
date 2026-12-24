import SwiftUI

struct ShortcutsView: View {
    private struct Action: Identifiable {
        let title: String
        let detail: String
        var id: String { title }
    }

    /// The four actions that `SyncNowIntent.swift` and `DailyHealthStatisticsIntent.swift` offer.
    private static let actions = [
        Action(title: "Sync Now", detail: "Opens HealthSync and sends anything new."),
        Action(
            title: "Sync Now in Background",
            detail: "Doesn’t open the app. On a locked iPhone it sends what’s already waiting "
                + "and reads new data after you unlock."
        ),
        Action(
            title: "Get Last Sync Status", detail: "Gives the time and result of the last sync."
        ),
        Action(
            title: "Get Daily Health Statistics",
            detail: "Gives steps, active energy or resting energy by day as JSON. "
                + "Nothing is uploaded."
        )
    ]

    @Environment(\.openURL) private var openURL

    var body: some View {
        HealthPage {
            HealthHeadline(
                title: "Sync from Shortcuts",
                detail: "Add these to an automation, or ask Siri: "
                    + "“Sync my health with HealthSync.”"
            )
        } content: {
            HealthSection {
                HealthRowGroup {
                    ForEach(Self.actions) { action in
                        if action.id != Self.actions.first?.id { HealthRowDivider() }
                        HealthRow(
                            title: action.title, detail: action.detail, icon: "bolt",
                            accessory: nil
                        )
                    }
                }
            }
            // The answers come from the actions themselves, so the page can't drift from them.
            HealthSection(title: "What you’ll hear back") {
                HealthNotice(kind: .good, message: SyncNowOutcome.completed.dialogMessage)
                HealthNotice(
                    kind: .caution,
                    message: SyncNowOutcome.readsWaitForUnlock(
                        sentQueuedUploads: true, stillQueued: 0
                    ).dialogMessage,
                    icon: "lock"
                )
                HealthNotice(
                    kind: .failure, message: SyncNowOutcome.initialImportRequired.dialogMessage
                )
            }
        } footer: {
            HealthFooter {
                Button { openURL(HealthSyncLinks.shortcutsApp) } label: {
                    Label("Open Shortcuts", systemImage: "arrow.up.right")
                }
                .buttonStyle(.health)
            }
        }
        .healthScreenTitle("Shortcuts")
    }
}
