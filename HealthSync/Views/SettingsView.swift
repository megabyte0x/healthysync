import SwiftUI
import UIKit

struct SettingsView: View {
    @EnvironmentObject private var appState: AppState
    @EnvironmentObject private var navigator: AppNavigator
    @State private var isShowingSupport = false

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
            .sheet(isPresented: $isShowingSupport) { SupportSheet(prompt: .current) }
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
                // Purchase emails and the website send people to Settings for this row.
                if !appState.planState.isOn {
                    HealthRowDivider()
                    link(.licenseKey, HealthRow(title: "Have a license key?", icon: "ticket"))
                        .accessibilityIdentifier("settings-license-key")
                }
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
                Button { isShowingSupport = true } label: {
                    HealthRow(
                        title: "Support HealthSync", detail: "Send ZEC to help development",
                        icon: "heart"
                    )
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("support-development-button")
                HealthRowDivider()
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

struct SupportDevelopmentPrompt: Equatable {
    let paymentMethodLabel: String
    let zcashAddress: String

    var message: String {
        "Send \(paymentMethodLabel) to help pay for continued development. "
            + "It doesn’t unlock anything."
    }

    static let current = SupportDevelopmentPrompt(
        paymentMethodLabel: "ZEC",
        // The address is one unbroken string; the literal only wraps it for line length.
        zcashAddress: """
            u1cyxqx2za9c7g2h7tjz0nn7rdf5fgykmqgw4eke7fvfa9pd7lynjkqfeq4hzd3t\
            kys4pvku5xnmmwclm77jv9ljkhdefrvzc6pgehc63rcnmylqlxt0fmz55t6wdp6d\
            yk5w2hzx06hs93xun5smexvwn04ju4ppy54gx477ftequajh0t
            """
    )
}

struct SupportSheet: View {
    @Environment(\.dismiss) private var dismiss

    let prompt: SupportDevelopmentPrompt

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                Text("Support HealthSync")
                    .font(.healthSection)
                    .accessibilityAddTraits(.isHeader)
                Text(prompt.message)
                    .font(.callout)
                    .foregroundStyle(HealthPalette.dim)
                    .fixedSize(horizontal: false, vertical: true)
                HealthCopyBlock(title: "Zcash address", value: prompt.zcashAddress)
                Button("Done") { dismiss() }
                    .buttonStyle(.health(.outline))
            }
            .foregroundStyle(HealthPalette.ink)
            .padding(.horizontal, 20)
            .padding(.vertical, 28)
        }
        .background(HealthPalette.paper)
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
    }
}
