import SwiftUI

struct OwnServerView: View {
    @EnvironmentObject private var appState: AppState
    @EnvironmentObject private var navigator: AppNavigator
    @State private var addressDraft: String?
    @State private var tokenDraft = ""
    /// The address of the last test upload that the server accepted.
    @State private var acceptedAddress: String?
    @State private var failure: String?
    @State private var testFeedback: HealthActionFeedback?
    @State private var isConfirmingHosted = false

    private var isSettingUp: Bool { appState.shouldShowOnboarding }
    private var address: String { addressDraft ?? appState.settings.backendURL }

    /// Editing either field after a test means that the shown server is not the tested one.
    private var isAccepted: Bool {
        guard let acceptedAddress else { return false }
        return acceptedAddress == address && tokenDraft.isEmpty
            && appState.settings.storageMode == .customBackend
    }

    private var isWorking: Bool { appState.isSavingSettings || appState.isTestingConnection }

    private var field: HealthField {
        if isAccepted { return .sent }
        return failure == nil ? .paper : .stopped
    }

    var body: some View {
        HealthPage(field: field) {
            if isSettingUp {
                SetupProgress(
                    current: .whereItGoes,
                    done: isAccepted ? [.howOften, .whereItGoes] : [.howOften]
                )
            }
            HealthHeadline(title: "Your own server", detail: headlineDetail)
                .accessibilityIdentifier("own-server-status")
        } content: {
            form
            if !isSettingUp { change }
        } footer: {
            if isSettingUp && isAccepted {
                HealthFooter {
                    Button("Choose what leaves") {
                        navigator.push(.whatLeaves, isSettingUp: true)
                    }
                    .buttonStyle(.health)
                    .accessibilityIdentifier("onboarding-own-backend-continue")
                }
            }
        }
        .healthScreenTitle("Your own server")
        .navigationBarBackButtonHidden(isSettingUp && isWorking)
        .alert("Send to HealthSync storage?", isPresented: $isConfirmingHosted) {
            Button("Use HealthSync storage") { Task { await useHostedStorage() } }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(DestinationCopy.moveToHosted)
        }
        .onAppear { appState.backendFeedback = nil }
        .onDisappear {
            // Another screen would show this screen's problem as its own.
            if failure != nil { appState.lastError = nil }
            appState.backendFeedback = nil
        }
        .task { await appState.refreshHostedBillingStatus() }
    }

    private var headlineDetail: String {
        if isAccepted, let destination = appState.settings.uploadDestination {
            return "\(UploadConfiguration.host(of: destination)) accepted the test upload. "
                + "Uploads will go only there."
        }
        return failure ?? "Uploads go only to the address you enter. This is free."
    }

    private var form: some View {
        HealthSection {
            HealthInput(title: "Address") {
                TextField("https://api.example.com", text: Binding(
                    get: { address }, set: { addressDraft = $0 }
                ))
                .keyboardType(.URL)
                .textContentType(.URL)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .accessibilityIdentifier("own-server-address")
            }
            HealthInput(title: "Upload token") {
                SecureField(tokenPlaceholder, text: $tokenDraft)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .accessibilityIdentifier("own-server-token")
            }
            if isWorking {
                HealthNotice(
                    kind: .plain, message: "Sending a test upload…", icon: "arrow.up.circle"
                )
            }
            Button("Save and test") { Task { await saveAndTest() } }
                .buttonStyle(.health)
                .disabled(!canSave)
                .accessibilityIdentifier("onboarding-own-backend-save-test")
            Button("Test without saving") { Task { await testOnly() } }
                .buttonStyle(.health(.text))
                .disabled(isWorking)
                .accessibilityIdentifier("test-own-server-button")
            if let testFeedback {
                HealthNotice(feedback: testFeedback)
                    .accessibilityIdentifier("backend-feedback")
            }
            Link("Setup guide", destination: HealthSyncLinks.ownServerGuide)
                .buttonStyle(.health(.outline))
        }
        .disabled(isWorking)
    }

    private var tokenPlaceholder: String {
        let isSavedServer = address == appState.settings.backendURL
        return appState.hasCustomToken && isSavedServer
            ? "Saved. Type to replace it" : "From your server"
    }

    /// A running sync that can be stopped is stopped by the save, and any other work blocks it.
    private var canSave: Bool {
        guard !isWorking else { return false }
        guard !appState.isBillingBusy else { return false }
        return !appState.isBusy || appState.canStopSync
    }

    private var change: some View {
        HealthSection(title: "Change it") {
            HealthRowGroup {
                Button { moveToHosted() } label: {
                    HealthRow(
                        title: "Send to HealthSync storage instead",
                        detail: "With HealthSync Plus", icon: "cloud"
                    )
                }
                .buttonStyle(.plain)
                .disabled(!canSave)
                .accessibilityIdentifier("use-hosted-storage-button")
                if !appState.planState.isOn {
                    HealthRowDivider()
                    NavigationLink(value: AppRoute.licenseKey) {
                        HealthRow(title: "Have a license key?", icon: "ticket")
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    private func moveToHosted() {
        if appState.hasHostedIngestToken && appState.isHostedStorageEntitled {
            isConfirmingHosted = true
        } else {
            navigator.push(.plans, isSettingUp: false)
        }
    }

    /// Sends a test upload to the typed address and leaves the destination as it is.
    private func testOnly() async {
        testFeedback = nil
        await appState.testConnection(backendURL: address, tokenDraft: tokenDraft)
        testFeedback = appState.backendFeedback
    }

    private func useHostedStorage() async {
        guard await !appState.useHostedStorage() else { return }
        failure = appState.lastError ?? "Another action is running. Try again."
    }

    private func saveAndTest() async {
        let testedAddress = address
        failure = nil
        testFeedback = nil
        acceptedAddress = nil
        let isSaved = await appState.useOwnBackend(
            backendURL: testedAddress, tokenDraft: tokenDraft
        )
        if isSaved {
            acceptedAddress = testedAddress
            tokenDraft = ""
        } else {
            failure = appState.lastError ?? "Another action is running. Try again."
        }
    }
}
