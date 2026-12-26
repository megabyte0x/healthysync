import SwiftUI

struct HowOftenView: View {
    @EnvironmentObject private var appState: AppState
    @EnvironmentObject private var navigator: AppNavigator

    var body: some View {
        HealthPage {
            HealthHeadline(
                title: "How often should it send?",
                detail: "iOS decides the exact moment, so these are targets and not a timetable."
            )
        } content: {
            HealthSection {
                HealthRowGroup {
                    ForEach(Self.frequencies) { frequency in
                        if frequency != Self.frequencies.first { HealthRowDivider() }
                        HealthChoiceRow(
                            title: frequency.title, detail: frequency.detail,
                            isSelected: appState.settings.syncFrequency == frequency
                        ) { Task { await appState.setSyncFrequency(frequency) } }
                        .accessibilityIdentifier("sync-frequency-\(frequency.rawValue)")
                    }
                }
                .disabled(appState.isSavingSettings)
                HealthRowGroup {
                    HealthToggleRow(
                        title: "Also when I open the app",
                        detail: "Sends anything new each time HealthSync comes to the front",
                        isOn: Binding(
                            get: { appState.settings.syncOnOpenEnabled },
                            set: { isOn in Task { await appState.setSyncOnOpenEnabled(isOn) } }
                        )
                    )
                }
                .disabled(!appState.canEditSyncOnOpen)
                if let feedback = appState.backendFeedback, feedback.kind == .error {
                    HealthNotice(feedback: feedback)
                }
            }
            HealthSection(title: "Run it yourself") { shortcuts }
        }
        .healthScreenTitle("How often")
    }

    /// The order on screen, from most to least often.
    private static let frequencies: [SyncFrequency] = [
        .hourlyBestEffort, .dailyBestEffort, .manualOnly
    ]

    private var shortcuts: some View {
        HealthRowGroup {
            NavigationLink(value: AppRoute.shortcuts) {
                HealthRow(
                    title: "Shortcuts", detail: "Start a sync from an automation or Siri",
                    icon: "bolt"
                )
            }
            .buttonStyle(.plain)
            HealthRowDivider()
            NavigationLink(value: AppRoute.olderHistory) {
                HealthRow(
                    title: "Send older history", detail: "Pick a date range", icon: "calendar"
                )
            }
            .buttonStyle(.plain)
            HealthRowDivider()
            Button { navigator.showActivity(.wakeUps) } label: {
                HealthRow(
                    title: "iOS wake-ups", detail: "See when iOS let the app run", icon: "clock"
                )
            }
            .buttonStyle(.plain)
        }
    }
}
