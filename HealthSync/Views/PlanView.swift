import SwiftUI

struct PlanView: View {
    @Environment(\.openURL) private var openURL
    @EnvironmentObject private var appState: AppState
    @EnvironmentObject private var catalog: HostedPlanCatalog
    @State private var hasAsked = false

    private var state: HostedPlanState { appState.planState }

    var body: some View {
        let presentation = state == .unknown && !hasAsked
            ? PlanPresentation.checking : PlanPresentation(state: state)

        HealthPage(field: presentation.field) {
            HealthHeadline(title: presentation.title, detail: presentation.detail)
                .accessibilityIdentifier("plan-status")
            if offersPlans { offers }
        } content: {
            HealthSection {
                if let feedback = appState.billingFeedback {
                    HealthNotice(feedback: feedback)
                        .accessibilityIdentifier("plan-feedback")
                }
                management
            }
            if state.isOn {
                coverage
            } else if appState.settings.storageMode == .hostedHealthSync {
                alternative
            }
        }
        .healthScreenTitle("Plan")
        .task {
            await appState.refreshHostedBillingStatus()
            hasAsked = true
            await catalog.load()
        }
        .onDisappear { appState.billingFeedback = nil }
    }

    private var offersPlans: Bool {
        switch state {
        case .active, .paymentFailed, .unknown: false
        case .notNeeded, .grace, .ended, .none: true
        }
    }

    private var offers: some View {
        VStack(spacing: 9) {
            NavigationLink("See plans", value: AppRoute.plans)
                .buttonStyle(.health)
            NavigationLink("Have a license key?", value: AppRoute.licenseKey)
                .buttonStyle(.health(.text))
        }
        .padding(.horizontal, 20)
        .padding(.bottom, 22)
    }

    private var management: some View {
        HealthRowGroup {
            Button { Task { await appState.checkHostedPlan() } } label: {
                HealthRow(
                    title: appState.isBillingBusy ? "Checking the plan…" : "Check the plan again",
                    detail: state.isOn
                        ? "Asks the server for the latest status"
                        : "If you’ve just paid, ask the server again",
                    icon: "arrow.clockwise", accessory: nil
                )
            }
            .buttonStyle(.plain)
            .disabled(appState.isBillingBusy)
            if state.seller == .apple {
                HealthRowDivider()
                Button { openURL(AppState.appleManageSubscriptionsURL) } label: {
                    HealthRow(
                        title: "Manage with Apple",
                        detail: "Change or cancel in your Apple account",
                        icon: "creditcard", accessory: "arrow.up.right"
                    )
                }
                .buttonStyle(.plain)
            }
            if showsBillingToken, let token = appState.hostedBillingTokenForCopy() {
                HealthRowDivider()
                CopyRow(
                    title: "Copy web billing token",
                    detail: catalog.layout.showsWebLink
                        ? "Manage this plan at healthysync.app/billing"
                        : "For managing the plan you already have",
                    value: token
                )
            }
        }
    }

    /// The token manages a plan bought on the web. Apple's rules keep any hint about buying on
    /// the web out of most countries, so elsewhere it shows only beside such a plan.
    private var showsBillingToken: Bool {
        // A plan that ended or waits for a payment still names who sold it.
        switch appState.hostedBillingStatus?.billingProvider {
        case "apple": return false
        case "dodo": return true
        default: return catalog.layout.showsWebLink
        }
    }

    private var coverage: some View {
        HealthSection(title: "What it covers") {
            HealthPoints(points: [
                "Private storage on Cloudflare in the United States",
                "A read-only address for your agents and tools",
                "New records sent as they arrive"
            ])
            Text("If you stop paying")
                .font(.healthSection)
                .padding(.top, 12)
                .accessibilityAddTraits(.isHeader)
            Text("Storage keeps working until the time you’ve paid for ends. After that, new "
                + "records wait on your iPhone until you renew or switch to your own server.")
                .font(.subheadline)
                .foregroundStyle(HealthPalette.dim)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var alternative: some View {
        HealthSection(title: "Or send it somewhere free") {
            HealthRowGroup {
                NavigationLink(value: AppRoute.ownServer) {
                    HealthRow(
                        title: "Your own server", detail: "Free. You run it", icon: "server.rack"
                    )
                }
                .buttonStyle(.plain)
            }
        }
    }
}

/// A row that copies a secret and says so in place.
private struct CopyRow: View {
    private static let confirmationSeconds = 2

    let title: String
    let detail: String
    let value: String
    @State private var copyCount = 0
    @State private var isConfirming = false

    var body: some View {
        Button {
            UIPasteboard.general.string = value
            copyCount += 1
        } label: {
            HealthRow(
                title: isConfirming ? "Copied" : title, detail: detail, icon: "doc.on.doc",
                accessory: nil
            )
        }
        .buttonStyle(.plain)
        .task(id: copyCount) {
            guard copyCount > 0 else { return }
            isConfirming = true
            // A newer copy cancels this wait and shows its own confirmation.
            guard (try? await Task.sleep(for: .seconds(Self.confirmationSeconds))) != nil else {
                return
            }
            isConfirming = false
        }
    }
}
