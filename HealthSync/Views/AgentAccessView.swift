import SwiftUI

struct AgentAccessView: View {
    @EnvironmentObject private var appState: AppState
    @State private var isConfirmingToken = false
    @State private var feedback: HealthActionFeedback?

    private var endpoint: String { Self.trimmed(appState.settings.hostedAgentEndpoint) }
    private var workspaceID: String { Self.trimmed(appState.settings.hostedWorkspaceID) }

    var body: some View {
        HealthPage {
            HealthHeadline(
                title: "Give an agent access",
                detail: "Your agent or tool reads your health data from this address. "
                    + "It can’t change or upload anything."
            )
        } content: {
            HealthSection { credentials }
            HealthSection(title: "What it sees") { sample }
            HealthSection {
                Button { isConfirmingToken = true } label: {
                    HealthBusyLabel(
                        title: "Make a new token", busyTitle: "Making a new token…",
                        isBusy: appState.isBusy
                    )
                }
                .buttonStyle(.health(.outline))
                .disabled(appState.isBusy || !appState.hasStoredToken)
                .accessibilityIdentifier("agent-new-token")
                HealthFinePrint(text: "The old token stops working at once.")
                HealthFinePrint(
                    text: "If your agent uses an old HealthSync address, replace it with the one "
                        + "above and keep the same token."
                )
            }
        }
        .healthScreenTitle("Agent access")
        .alert("Make a new agent token?", isPresented: $isConfirmingToken) {
            Button("Make a new token") {
                Task {
                    feedback = await appState.feedback { await appState.refreshHostedAgentToken() }
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Agents using the old token lose access at once. Give them the new one.")
        }
    }

    @ViewBuilder
    private var credentials: some View {
        if !endpoint.isEmpty {
            HealthCopyBlock(title: "Address", value: endpoint)
        }
        if appState.hostedAgentToken.isEmpty {
            HealthNotice(
                kind: .caution,
                message: "The token isn’t saved on this iPhone. Make a new one to see it here."
            )
        } else {
            HealthCopyBlock(
                title: "Read-only token", value: appState.hostedAgentToken,
                maskedValue: "••••••••••••••••"
            )
        }
        if !workspaceID.isEmpty {
            HealthCopyBlock(title: "Workspace ID", value: workspaceID)
        }
        if let feedback {
            HealthNotice(feedback: feedback)
        }
        HealthNotice(
            kind: .plain,
            message: "Anyone with this token can read what you’ve synced. "
                + "Keep it in your tool’s private settings.",
            icon: "lock"
        )
    }

    private var sample: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("""
                "metric_daily_summaries": [
                  { "local_date": "2026-12-23",
                    "type": "step_count",
                    "total_value": 8214 },
                  { "local_date": "2026-12-23",
                    "type": "heart_rate",
                    "average_value": 68 }
                ]
                """)
                .font(.footnote.monospaced())
                .padding(16)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(HealthPalette.fill)
                .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                .accessibilityLabel(
                    "Sample answer: daily summaries with a date, a type, and a total or an average"
                )
            HealthFinePrint(text: "Shortened sample of the reply.")
        }
    }

    private static func trimmed(_ value: String?) -> String {
        value?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }
}
