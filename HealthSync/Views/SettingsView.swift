import SwiftUI

struct SettingsView: View {
    @EnvironmentObject private var appState: AppState
    @EnvironmentObject private var navigator: AppNavigator

    var body: some View {
        NavigationStack(path: $navigator.settingsPath) {
            HealthPage {
                HealthHeadline(title: "Settings")
                    .padding(.top, 12)
            } content: {
                line
                storage
                thisPhone
                about
            }
            .toolbar(.hidden, for: .navigationBar)
            .navigationTitle("Settings")
            .navigationDestination(for: AppRoute.self) { $0.screen }
        }
    }

    private var line: some View {
        HealthRowGroup {
            link(.whatLeaves, HealthRow(
                title: "What leaves",
                detail: "\(HealthTypeCount.label(appState.approvedHealthTypes.count)) "
                    + "of \(HealthDataType.allCases.count)",
                icon: "heart"
            ))
            HealthRowDivider()
            link(.howOften, HealthRow(
                title: "How often", detail: appState.settings.syncFrequency.title, icon: "clock"
            ))
            HealthRowDivider()
            link(.destination, HealthRow(
                title: "Where it goes",
                detail: appState.settings.storageMode?.title ?? "Nowhere yet",
                icon: appState.settings.storageMode == .customBackend ? "server.rack" : "cloud"
            ))
        }
        .padding(.horizontal, 20)
    }

    private var storage: some View {
        let hasStorage = appState.hasHostedIngestToken

        return HealthSection(title: "Hosted storage") {
            HealthRowGroup {
                link(hasStorage ? .plan : .plans, HealthRow(
                    title: "HealthSync Plus", value: hasStorage
                        ? PlanPresentation(state: appState.planState).summary : "Not on",
                    icon: "key"
                ))
                if appState.settings.storageMode == .hostedHealthSync {
                    HealthRowDivider()
                    link(.agentAccess, HealthRow(
                        title: "Give an agent access", detail: "Read-only address and token",
                        icon: "bolt"
                    ))
                }
            }
        }
    }

    private var thisPhone: some View {
        HealthSection(title: "This iPhone") {
            HealthRowGroup {
                link(.healthAccess, HealthRow(
                    title: "Apple Health access",
                    value: appState.hasAppleHealthAccess ? "Asked for" : "Not set", icon: "lock"
                ))
                HealthRowDivider()
                link(.shortcuts, HealthRow(title: "Shortcuts", icon: "bolt"))
                HealthRowDivider()
                Button { navigator.showActivity(.wakeUps) } label: {
                    HealthRow(title: "iOS wake-ups", icon: "clock.arrow.circlepath")
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("settings-wake-ups")
                HealthRowDivider()
                link(.olderHistory, HealthRow(title: "Send older history", icon: "calendar"))
            }
        }
    }

    private var about: some View {
        HealthSection(title: "About") {
            HealthRowGroup {
                webLink("Help and guides", icon: "questionmark.circle", HealthSyncLinks.support)
                HealthRowDivider()
                webLink("Privacy policy", icon: "hand.raised", HealthSyncLinks.privacyPolicy)
                HealthRowDivider()
                webLink(
                    "Source code", detail: "Open source, Apache 2.0",
                    icon: "chevron.left.forwardslash.chevron.right", HealthSyncLinks.sourceCode
                )
            }
        }
    }

    private func link(_ route: AppRoute, _ row: HealthRow) -> some View {
        NavigationLink(value: route) { row }
            .buttonStyle(.plain)
            .accessibilityIdentifier("settings-\(route.name)")
    }

    private func webLink(
        _ title: String, detail: String? = nil, icon: String, _ url: URL
    ) -> some View {
        Link(destination: url) {
            HealthRow(title: title, detail: detail, icon: icon, accessory: "arrow.up.right")
        }
        .buttonStyle(.plain)
    }
}
