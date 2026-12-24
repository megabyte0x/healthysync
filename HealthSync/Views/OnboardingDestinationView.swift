import SwiftUI

enum OnboardingDestinationCopy {
    static let intro = """
        HealthSync uploads nothing until you confirm a destination. \
        You can change it later in Settings, \
        and data queued for one destination is never sent to another.
        """
    static let ownBackend = """
        Uploads go only to the server you enter. HealthSync never copies them anywhere else.
        """
    static let hosted = """
        Selected Apple Health data will be uploaded to HealthSync’s hosted storage \
        (api.healthysync.app). HealthSync stores it in a private workspace \
        on Cloudflare’s infrastructure in the United States.
        """
}

struct OnboardingDestinationView: View {
    @EnvironmentObject private var appState: AppState
    @State private var choice: StorageMode?
    @State private var backendURL: String
    @State private var tokenDraft = ""
    @State private var testedBackendURL: String?
    @State private var confirmedHosted = false
    @State private var selectedHostedPlan: HostedBillingPlanSlug = .hostedYearly
    @State private var isLicenseRedemptionPresented = false

    init(initialSettings: AppSettings) {
        _choice = State(initialValue: initialSettings.storageMode)
        _backendURL = State(initialValue: initialSettings.backendURL)
    }

    private var isBusy: Bool {
        appState.isBusy || appState.isSavingSettings || appState.isBillingBusy
    }

    private var isHostedEntitled: Bool {
        appState.hostedBillingStatus?.accessAllowed ?? false
    }

    private var isConfirmed: Bool {
        guard let choice,
              appState.settings.storageMode == choice,
              appState.hasChosenStorageDestination
        else {
            return false
        }
        switch choice {
        case .customBackend:
            return testedBackendURL == backendURL && tokenDraft.isEmpty
        case .hostedHealthSync:
            return confirmedHosted || isHostedEntitled
        }
    }

    var body: some View {
        ScrollViewReader { scroll in
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    header

                    DestinationOptionCard(
                        title: StorageMode.customBackend.label,
                        detail: OnboardingDestinationCopy.ownBackend,
                        icon: "server.rack",
                        color: HealthSyncTheme.primaryBlue,
                        isSelected: choice == .customBackend
                    ) { choice = .customBackend }
                    .disabled(isBusy)
                    .accessibilityIdentifier("onboarding-destination-own-backend")

                    if choice == .customBackend {
                        ownBackendForm
                    }

                    DestinationOptionCard(
                        title: StorageMode.hostedHealthSync.label,
                        detail: "Stored by HealthSync on api.healthysync.app.",
                        icon: "icloud.and.arrow.up",
                        color: .purple,
                        isSelected: choice == .hostedHealthSync
                    ) { choice = .hostedHealthSync }
                    .disabled(isBusy)
                    .accessibilityIdentifier("onboarding-destination-hosted")

                    if choice == .hostedHealthSync {
                        hostedExplanation
                            .id(StorageMode.hostedHealthSync)
                    }
                }
                .padding(24)
            }
            .scrollDismissesKeyboard(.interactively)
            .safeAreaInset(edge: .bottom) {
                NavigationLink(value: OnboardingStep.healthData) {
                    Text(isConfirmed ? "Continue" : "Confirm a destination to continue")
                }
                .buttonStyle(HealthSyncTheme.PrimaryButtonStyle(
                    isBusy: isBusy,
                    gradient: continueGradient
                ))
                .disabled(!isConfirmed || isBusy)
                .padding(.horizontal, 24)
                .padding(.bottom, 8)
                .accessibilityIdentifier("onboarding-destination-continue")
            }
            .onChange(of: choice, initial: true) { oldChoice, newChoice in
                if oldChoice != newChoice { appState.lastError = nil }
                if newChoice == .hostedHealthSync {
                    scroll.scrollTo(StorageMode.hostedHealthSync, anchor: .bottom)
                }
            }
        }
        .background { HealthSyncTheme.backgroundGradient.ignoresSafeArea() }
        .navigationTitle("Storage Destination")
        .navigationBarTitleDisplayMode(.inline)
        .navigationBarBackButtonHidden(isBusy)
        .sheet(isPresented: $isLicenseRedemptionPresented) {
            HostedLicenseRedemptionSheet()
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Where should your health data go?")
                .font(.title2.weight(.bold))
            Text(OnboardingDestinationCopy.intro)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.bottom, 4)
    }

    private var ownBackendForm: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Backend URL")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            TextField("https://api.example.com", text: $backendURL)
                .textInputAutocapitalization(.never)
                .keyboardType(.URL)
                .autocorrectionDisabled()
                .textFieldStyle(.roundedBorder)
                .disabled(isBusy)

            Text("Auth token")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            SecureField("Bearer token for your backend", text: $tokenDraft)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .textFieldStyle(.roundedBorder)
                .disabled(isBusy)

            Button {
                Task {
                    testedBackendURL = nil
                    let accepted = await appState.useOwnBackend(
                        backendURL: backendURL,
                        tokenDraft: tokenDraft
                    )
                    if accepted {
                        testedBackendURL = backendURL
                        tokenDraft = ""
                    }
                }
            } label: {
                HStack(spacing: 8) {
                    if isBusy {
                        ProgressView().tint(.white)
                    }
                    Text(isBusy ? "Testing…" : "Save and Test")
                }
            }
            .buttonStyle(HealthSyncTheme.PrimaryButtonStyle(
                isBusy: isBusy,
                gradient: HealthSyncTheme.stepsGradient
            ))
            .disabled(isBusy)
            .accessibilityIdentifier("onboarding-own-backend-save-test")

            if isConfirmed, let destination = appState.settings.uploadDestination {
                confirmation("""
                    \(UploadConfiguration.host(of: destination)) accepted the test upload. \
                    Uploads will go only there.
                    """)
            } else {
                errorMessage
            }
        }
        .healthCardStyle(padding: 16)
    }

    private var hostedExplanation: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("What hosted storage means", systemImage: "lock.shield")
                .font(.subheadline.weight(.semibold))
            Text(OnboardingDestinationCopy.hosted)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            if isConfirmed {
                confirmation("""
                    Hosted storage is ready. Uploads will go to \
                    \(UploadConfiguration.host(of: AppSettings.hostedBackendURL)).
                    """)
            } else {
                hostedPlanPicker
                hostedActionButtons
                errorMessage
            }
        }
        .healthCardStyle(padding: 16)
    }

    private var hostedPlanPicker: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Choose a hosted storage plan")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)

            ForEach(HostedBillingPlanSlug.allCases) { plan in
                HostedPlanOptionRow(
                    plan: plan,
                    isSelected: selectedHostedPlan == plan
                ) { selectedHostedPlan = plan }
                .disabled(isBusy)
                .accessibilityIdentifier("onboarding-hosted-plan-\(plan.rawValue)")
            }
        }
    }

    private var hostedActionButtons: some View {
        VStack(alignment: .leading, spacing: 10) {
            Button {
                Task { await handleHostedSelection() }
            } label: {
                HStack(spacing: 8) {
                    if isBusy {
                        ProgressView().tint(.white)
                    }
                    Text(hostedButtonTitle)
                }
            }
            .buttonStyle(HealthSyncTheme.PrimaryButtonStyle(
                isBusy: isBusy,
                gradient: HealthSyncTheme.stepsGradient
            ))
            .disabled(isBusy)
            .accessibilityIdentifier("onboarding-create-hosted-storage")

            Button {
                isLicenseRedemptionPresented = true
            } label: {
                Label("Have a license key?", systemImage: "key")
                    .font(.footnote.weight(.semibold))
            }
            .disabled(isBusy)

            if appState.hostedBillingStatus?.accessAllowed == false {
                Button {
                    Task {
                        if await appState.restoreAppleHostedPurchases() {
                            confirmedHosted = true
                        }
                    }
                } label: {
                    Label("Restore Purchases / Refresh Status", systemImage: "arrow.clockwise")
                        .font(.footnote.weight(.semibold))
                }
                .disabled(isBusy)
                .accessibilityIdentifier("onboarding-hosted-restore-purchases")
            }
        }
    }

    private func handleHostedSelection() async {
        guard appState.hasHostedIngestToken else {
            confirmedHosted = await appState.createHostedStorageWithAppleIAP(
                plan: selectedHostedPlan
            )
            return
        }
        guard await appState.useHostedStorage() else { return }

        guard let billing = await appState.refreshHostedBillingStatus() else {
            appState.lastError = "Could not verify hosted storage billing status. Try again."
            return
        }
        if !billing.accessAllowed {
            if await appState.purchaseHostedPlanWithAppleIAP(plan: selectedHostedPlan) {
                confirmedHosted = true
            }
            return
        }
        confirmedHosted = true
    }

    private var continueGradient: LinearGradient {
        if isConfirmed {
            return HealthSyncTheme.heartGradient
        }
        return HealthSyncTheme.disabledGradient
    }

    /// The hosted storage button title, which names the step the button will take.
    private var hostedButtonTitle: LocalizedStringKey {
        if isBusy {
            return "Saving…"
        }
        if appState.hostedBillingStatus?.accessAllowed == false {
            return "Subscribe (\(selectedHostedPlan.priceLabel))"
        }
        if appState.hasHostedIngestToken {
            return "Use Hosted Storage"
        }
        return "Create Hosted Storage (\(selectedHostedPlan.priceLabel))"
    }

    @ViewBuilder
    private var errorMessage: some View {
        if !isBusy, let error = appState.lastError {
            Label(error, systemImage: "exclamationmark.circle.fill")
                .font(.footnote.weight(.medium))
                .foregroundStyle(HealthSyncTheme.primaryRed)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func confirmation(_ text: String) -> some View {
        Label(text, systemImage: "checkmark.circle.fill")
            .font(.footnote.weight(.medium))
            .foregroundStyle(HealthSyncTheme.successGreen)
            .fixedSize(horizontal: false, vertical: true)
    }
}

struct HostedLicenseRedemptionSheet: View {
    @EnvironmentObject private var appState: AppState
    @Environment(\.dismiss) private var dismiss
    @State private var licenseKey = ""
    @State private var failure: String?

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    SecureField("License key", text: $licenseKey)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .disabled(appState.isBillingBusy)
                    if let failure {
                        Text(failure)
                            .foregroundStyle(.red)
                    }
                    Button(appState.isBillingBusy ? "Redeeming…" : "Redeem License") {
                        Task {
                            failure = nil
                            if await appState.redeemHostedLicense(licenseKey) {
                                licenseKey = ""
                                dismiss()
                            } else {
                                failure = appState.lastError
                                    ?? "Could not redeem your license. Try again."
                            }
                        }
                    }
                    .disabled(appState.isBillingBusy ||
                              licenseKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                } footer: {
                    Text("Enter the key from your purchase email to use HealthSync hosted storage "
                         + "as your sync destination.")
                }
            }
            .navigationTitle("Redeem License")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                        .disabled(appState.isBillingBusy)
                }
            }
        }
        .interactiveDismissDisabled(appState.isBillingBusy)
    }
}

private struct HostedPlanOptionRow: View {
    let plan: HostedBillingPlanSlug
    let isSelected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Image(systemName: isSelected ? "largecircle.fill.circle" : "circle")
                    .foregroundStyle(isSelected ? HealthSyncTheme.primaryBlue : .secondary)
                VStack(alignment: .leading, spacing: 2) {
                    Text("\(plan.title) — \(plan.priceLabel)")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(.primary)
                    Text(plan.detailLabel)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
            }
            .padding(10)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(isSelected ? HealthSyncTheme.primaryBlue.opacity(0.08) : Color.clear)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .stroke(
                        isSelected ? HealthSyncTheme.primaryBlue : Color(uiColor: .separator),
                        lineWidth: isSelected ? 1.5 : 0.5
                    )
            )
        }
        .buttonStyle(.plain)
    }
}

private struct DestinationOptionCard: View {
    let title: String
    let detail: String
    let icon: String
    let color: Color
    let isSelected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(alignment: .top, spacing: 14) {
                Image(systemName: icon)
                    .font(.title3)
                    .foregroundStyle(color)
                    .frame(width: 44, height: 44)
                    .background(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .fill(color.opacity(0.12))
                    )

                VStack(alignment: .leading, spacing: 4) {
                    Text(title)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                    Text(detail)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Spacer(minLength: 0)

                Image(systemName: isSelected ? "largecircle.fill.circle" : "circle")
                    .font(.title3)
                    .foregroundStyle(isSelected ? color : .secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .healthCardStyle(padding: 12)
            .overlay(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .stroke(isSelected ? color : .clear, lineWidth: 2)
            )
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}
