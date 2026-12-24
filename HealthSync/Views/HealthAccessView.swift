import SwiftUI
import UIKit

struct HealthAccessView: View {
    @Environment(\.openURL) private var openURL
    @EnvironmentObject private var appState: AppState
    @State private var feedback: HealthActionFeedback?

    private var isAvailable: Bool { appState.permissionSummary != "Unavailable" }
    private var hasAccess: Bool { appState.hasAppleHealthAccess }

    /// Asking stops a running sync, so only work that can't be stopped blocks it.
    private var canAsk: Bool {
        guard isAvailable, !appState.approvedHealthTypes.isEmpty else { return false }
        guard !appState.isSavingSettings else { return false }
        return !appState.isBusy || appState.canStopSync
    }

    var body: some View {
        HealthPage(field: hasAccess ? .paper : .unset) {
            HealthHeadline(title: "Apple Health access", detail: headlineDetail)
            if !hasAccess && isAvailable {
                Button("Continue") { ask() }
                    .buttonStyle(.health)
                    .disabled(!canAsk)
                    .accessibilityIdentifier("request-apple-health-approval-button")
                    .padding(.horizontal, 20)
                    .padding(.bottom, 22)
            }
        } content: {
            HealthSection {
                if hasAccess { controls }
                if let feedback {
                    HealthNotice(feedback: feedback)
                        .accessibilityIdentifier("health-action-feedback")
                }
                HealthPoints(
                    points: [
                        "Read only. HealthSync never writes to Apple Health",
                        "No analytics and no third-party health code"
                    ],
                    icon: "lock"
                )
                HealthFinePrint(
                    text: "If an expected type never arrives, it’s usually turned off in iPhone "
                        + "Settings, under Health, Data Access."
                )
            }
        }
        .healthScreenTitle("Apple Health access")
    }

    private var headlineDetail: String {
        if !isAvailable { return "This device has no Apple Health data to read." }
        if !hasAccess { return "HealthSync hasn’t been allowed to read anything yet." }
        return "HealthSync has asked to read the types you picked. "
            + "Apple doesn’t tell apps which ones you allowed."
    }

    private var controls: some View {
        HealthRowGroup {
            Button { openAppSettings() } label: {
                HealthRow(
                    title: "Open iPhone Settings", detail: "Allow or turn off single types",
                    icon: "gearshape", accessory: "arrow.up.right"
                )
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("open-app-settings-health-permissions-button")
            HealthRowDivider()
            Button { ask() } label: {
                HealthRow(
                    title: "Ask again", detail: "For types you’ve added since",
                    icon: "arrow.clockwise", accessory: nil
                )
            }
            .buttonStyle(.plain)
            .disabled(!canAsk)
            .accessibilityIdentifier("request-apple-health-approval-button")
        }
    }

    private func ask() {
        Task { feedback = await appState.feedback { await appState.askForHealthAccess() } }
    }

    private func openAppSettings() {
        guard let url = URL(string: UIApplication.openSettingsURLString) else {
            assertionFailure("The settings address is a constant of iOS.")
            return
        }
        openURL(url)
    }
}
