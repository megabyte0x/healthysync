import SwiftUI

enum DestinationCopy {
    static let hostedPlace = "A private workspace we run on Cloudflare in the United States."
    static let ownServer = "You run it and enter its address. "
        + "HealthSync never copies your data anywhere else."
    static let planMovesUploads = "A plan moves your uploads to HealthSync storage. "
        + "Anything waiting for your own server won’t be sent there."
    static let moveToHosted = "Your selected data will be kept in a private workspace on "
        + "Cloudflare in the United States. Anything waiting for your own server "
        + "won’t be sent there."
}

/// Where it goes: the choice while none is made, and the chosen place after that.
struct DestinationView: View {
    @EnvironmentObject private var appState: AppState

    var body: some View {
        if appState.shouldShowOnboarding {
            DestinationChooser()
        } else {
            switch appState.settings.storageMode {
            case .customBackend: OwnServerView()
            case .hostedHealthSync: HostedStorageView()
            case nil: DestinationChooser()
            }
        }
    }
}

private struct DestinationChooser: View {
    @EnvironmentObject private var appState: AppState
    @EnvironmentObject private var navigator: AppNavigator
    @State private var choice: StorageMode?
    @State private var isOpeningStorage = false
    @State private var failure: String?

    private var isSettingUp: Bool { appState.shouldShowOnboarding }

    var body: some View {
        HealthPage(field: isSettingUp ? .sent : .paper) {
            if isSettingUp {
                SetupProgress(current: .whereItGoes, done: [.howOften])
            }
            HealthHeadline(
                title: "Where should it go?",
                detail: "Nothing is uploaded until you confirm. Change it any time, "
                    + "and data waiting for one place is never sent to another."
            )
        } content: {
            HealthSection {
                DestinationOption(
                    title: StorageMode.customBackend.title, price: "Free",
                    detail: DestinationCopy.ownServer, isSelected: choice == .customBackend
                ) { choice = .customBackend }
                .accessibilityIdentifier("onboarding-destination-own-backend")
                DestinationOption(
                    title: StorageMode.hostedHealthSync.title, price: "Plus",
                    detail: DestinationCopy.hostedPlace + " Nothing to set up.",
                    isSelected: choice == .hostedHealthSync
                ) { choice = .hostedHealthSync }
                .accessibilityIdentifier("onboarding-destination-hosted")
                if choice == .hostedHealthSync {
                    Button("Have a license key?") { open(.licenseKey) }
                        .buttonStyle(.health(.text))
                }
                if let failure { HealthNotice(kind: .failure, message: failure) }
            }
        } footer: {
            HealthFooter {
                Button { confirm() } label: {
                    HealthBusyLabel(
                        title: confirmTitle, busyTitle: "Opening your storage…",
                        isBusy: isOpeningStorage
                    )
                }
                .buttonStyle(.health)
                .disabled(choice == nil || isOpeningStorage || appState.isBillingBusy)
                .accessibilityIdentifier("onboarding-destination-continue")
            }
        }
        .healthScreenTitle("Where it goes")
    }

    private var confirmTitle: String {
        switch choice {
        case .customBackend: "Enter its address"
        case .hostedHealthSync:
            appState.hasHostedIngestToken ? "Use HealthSync storage" : "See Plus plans"
        case nil: "Pick one to continue"
        }
    }

    private func confirm() {
        switch choice {
        case .customBackend: open(.ownServer)
        case .hostedHealthSync:
            if appState.hasHostedIngestToken {
                Task { await useExistingStorage() }
            } else {
                open(.plans)
            }
        case nil:
            assertionFailure("The button is disabled until a place is picked.")
        }
    }

    /// This iPhone already has storage from an earlier setup, so only its plan is in question.
    private func useExistingStorage() async {
        isOpeningStorage = true
        failure = nil
        defer { isOpeningStorage = false }
        guard await appState.useHostedStorage() else {
            failure = appState.lastError ?? "HealthSync storage couldn’t be opened. Try again."
            return
        }
        guard let billing = await appState.refreshHostedBillingStatus() else {
            failure = "Your plan couldn’t be checked. Try again."
            return
        }
        guard billing.accessAllowed else {
            open(.plans)
            return
        }
        if isSettingUp { open(.whatLeaves) }
    }

    private func open(_ route: AppRoute) {
        navigator.push(route, isSettingUp: isSettingUp)
    }
}

private struct DestinationOption: View {
    let title: String
    let price: String
    let detail: String
    let isSelected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(alignment: .top, spacing: 14) {
                HealthRadioMark(isSelected: isSelected)
                VStack(alignment: .leading, spacing: 4) {
                    HStack(alignment: .firstTextBaseline) {
                        Text(title)
                        Spacer(minLength: 8)
                        Text(price)
                    }
                    .font(.healthStop)
                    Text(detail)
                        .font(.subheadline)
                        .foregroundStyle(isSelected ? HealthPalette.ink : HealthPalette.dim)
                }
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(isSelected ? HealthPalette.selection : HealthPalette.fill)
            .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 20, style: .continuous)
                    .strokeBorder(isSelected ? HealthPalette.button : .clear, lineWidth: 3)
            }
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
    }
}
