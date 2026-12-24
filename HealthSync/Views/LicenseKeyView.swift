import SwiftUI

struct LicenseKeyView: View {
    @EnvironmentObject private var appState: AppState
    @EnvironmentObject private var navigator: AppNavigator
    @State private var licenseKey = ""
    @State private var failure: String?

    private var isSettingUp: Bool { appState.shouldShowOnboarding }

    private var isBlocked: Bool {
        if appState.isBillingBusy || appState.isSavingSettings { return true }
        return appState.isBusy && !appState.canStopSync
    }

    /// `failure` lets a test or a picture show the screen after a refused key.
    init(licenseKey: String = "", failure: String? = nil) {
        _licenseKey = State(initialValue: licenseKey)
        _failure = State(initialValue: failure)
    }

    var body: some View {
        HealthPage {
            HealthHeadline(
                title: "Enter your license key",
                detail: "It’s in your purchase email. "
                    + "It turns on HealthSync storage for this iPhone."
            )
        } content: {
            HealthSection {
                HealthInput(title: "License key") {
                    TextField("From your purchase email", text: $licenseKey)
                        .font(.callout.monospaced())
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .submitLabel(.done)
                        .onChange(of: licenseKey) { failure = nil }
                        .accessibilityIdentifier("license-key-field")
                }
                if appState.settings.storageMode == .customBackend {
                    HealthNotice(kind: .plain, message: DestinationCopy.planMovesUploads)
                }
                if let failure {
                    HealthNotice(kind: .failure, message: failure)
                        .accessibilityIdentifier("license-key-failure")
                }
                Button { Task { await redeem() } } label: {
                    HealthBusyLabel(
                        title: "Turn on Plus", busyTitle: "Checking the key…",
                        isBusy: appState.isBillingBusy
                    )
                }
                .buttonStyle(.health)
                .disabled(isBlocked)
                .accessibilityIdentifier("license-key-redeem")
                // The system button reads the clipboard only when it is pressed, so iOS doesn't
                // ask for permission.
                PasteButton(payloadType: String.self) { values in
                    guard let value = values.first else { return }
                    Task { @MainActor in
                        licenseKey = value.trimmingCharacters(in: .whitespacesAndNewlines)
                    }
                }
                .buttonBorderShape(.capsule)
                .tint(HealthPalette.button)
                .frame(maxWidth: .infinity)
                HealthFinePrint(
                    text: "A key works once, for one storage workspace. "
                        + "If you haven’t made one yet, this makes it."
                )
            }
        }
        .healthScreenTitle("License key")
        .navigationBarBackButtonHidden(appState.isBillingBusy)
        .onDisappear { if failure != nil { appState.lastError = nil } }
    }

    private func redeem() async {
        let key = licenseKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else {
            failure = "Enter the key from your purchase email."
            return
        }
        failure = nil
        if await appState.redeemHostedLicense(key) {
            licenseKey = ""
            navigator.planTurnedOn(isSettingUp: isSettingUp)
        } else {
            failure = appState.lastError ?? "Could not redeem your license. Try again."
        }
    }
}
