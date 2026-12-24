import SwiftUI

/// The storage that HealthSync runs, once it is the chosen place.
struct HostedStorageView: View {
    @EnvironmentObject private var appState: AppState
    @State private var isConfirmingReset = false
    @State private var isResetting = false
    @State private var resetFeedback: HealthActionFeedback?

    /// The upload token is gone, for example after the Keychain was cleared.
    private var needsNewStorage: Bool { !appState.hasHostedIngestToken }

    var body: some View {
        HealthPage(field: field) {
            HealthHeadline(title: "HealthSync storage", detail: headlineDetail)
            if needsNewStorage {
                Button { isConfirmingReset = true } label: {
                    HealthBusyLabel(
                        title: "Set up storage again", busyTitle: "Setting up…",
                        isBusy: isResetting
                    )
                }
                    .buttonStyle(.health)
                    .disabled(appState.isBusy)
                    .padding(.horizontal, 20)
                    .padding(.bottom, 22)
            }
        } content: {
            if let resetFeedback {
                HealthSection { HealthNotice(feedback: resetFeedback) }
                    .accessibilityIdentifier("reset-hosted-storage-feedback")
            }
            storage
            change
        }
        .healthScreenTitle("HealthSync storage")
        .alert(
            needsNewStorage ? "Set up new storage?" : "Reset HealthSync storage?",
            isPresented: $isConfirmingReset
        ) {
            if needsNewStorage {
                Button("Set up new storage") { reset() }
            } else {
                Button("Delete and start again", role: .destructive) { reset() }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(resetWarning)
        }
        .onAppear { appState.backendFeedback = nil }
        .onDisappear { appState.backendFeedback = nil }
        .task { await appState.refreshHostedBillingStatus() }
    }

    private var resetWarning: String {
        guard needsNewStorage else {
            return "This deletes the health data in your workspace, makes a new one with a new "
                + "agent token, and discards anything still waiting on this iPhone."
        }
        return "This makes a new, empty workspace with a new agent token, and discards anything "
            + "still waiting on this iPhone. This iPhone can no longer reach the old workspace."
    }

    private func reset() {
        Task {
            isResetting = true
            resetFeedback = await appState.feedback { await appState.resetHostedStorage() }
            isResetting = false
        }
    }

    private var field: HealthField {
        if needsNewStorage { return .unset }
        return appState.isHostedStorageEntitled ? .sent : .stopped
    }

    private var headlineDetail: String {
        if needsNewStorage {
            return "This iPhone lost its access to your workspace. Set up storage again."
        }
        let host = UploadConfiguration.host(of: AppSettings.hostedBackendURL)
        guard appState.isHostedStorageEntitled else {
            return "Your workspace at \(host) needs a plan before it takes new records."
        }
        return "Your workspace is ready at \(host)."
    }

    private var storage: some View {
        HealthSection {
            HealthRowGroup {
                NavigationLink(value: AppRoute.plan) {
                    HealthRow(
                        title: "Plan",
                        value: PlanPresentation(state: appState.planState).summary, icon: "key"
                    )
                }
                .buttonStyle(.plain)
                HealthRowDivider()
                if !appState.planState.isOn {
                    NavigationLink(value: AppRoute.licenseKey) {
                        HealthRow(title: "Have a license key?", icon: "ticket")
                    }
                    .buttonStyle(.plain)
                    HealthRowDivider()
                }
                NavigationLink(value: AppRoute.agentAccess) {
                    HealthRow(
                        title: "Give an agent access", detail: "Read-only address and token",
                        icon: "bolt"
                    )
                }
                .buttonStyle(.plain)
                HealthRowDivider()
                Button { Task { await appState.testConnection() } } label: {
                    HealthRow(
                        title: appState.isTestingConnection
                            ? "Testing the connection…" : "Test the connection",
                        icon: "arrow.clockwise", accessory: nil
                    )
                }
                .buttonStyle(.plain)
                .disabled(isTestDisabled)
                .accessibilityIdentifier("test-hosted-connection-button")
            }
            if let feedback = appState.backendFeedback {
                HealthNotice(feedback: feedback)
                    .accessibilityIdentifier("backend-feedback")
            }
            HealthNotice(
                kind: .plain,
                message: "Kept in a private workspace on Cloudflare in the United States.",
                icon: "lock"
            )
        }
    }

    private var isTestDisabled: Bool {
        if needsNewStorage || appState.isTestingConnection || appState.isSavingSettings {
            return true
        }
        return appState.isBusy && !appState.canStopSync
    }

    private var change: some View {
        HealthSection(title: "Change it") {
            HealthRowGroup {
                NavigationLink(value: AppRoute.ownServer) {
                    HealthRow(
                        title: "Send to your own server instead", detail: "Free. You run it",
                        icon: "server.rack"
                    )
                }
                .buttonStyle(.plain)
                HealthRowDivider()
                Button { isConfirmingReset = true } label: {
                    HealthRow(
                        title: isResetting ? "Resetting…" : "Reset this storage",
                        detail: "Deletes what’s stored and starts again", icon: "trash",
                        accessory: nil, isDestructive: true
                    )
                }
                .buttonStyle(.plain)
                .disabled(appState.isBusy)
                .accessibilityIdentifier("reset-hosted-storage-button")
            }
        }
    }
}
