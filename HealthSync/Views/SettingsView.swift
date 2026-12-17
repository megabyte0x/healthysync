import SwiftUI
import UIKit

struct SupportDevelopmentPrompt: Equatable {
    let paymentMethodLabel: String
    let zcashAddress: String

    var message: String {
        "Support continued HealthSync development with \(paymentMethodLabel)."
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

enum HostedStorageFeedbackKind: Equatable {
    case none
    case info
    case success
    case error
}

struct HostedStorageSetupPresentation: Equatable {
    let isBusy: Bool
    let backendURL: String
    let lastError: String?
    let hostedAgentEndpoint: String?
    let hostedAgentToken: String
    let hasStoredUploadToken: Bool

    var createButtonTitle: String {
        if isBusy {
            return "Creating Hosted Storage..."
        }
        if hasUsableHostedStorage {
            return "Hosted Storage Created"
        }
        return hasAgentAccess ? "Refresh Hosted Storage" : "Create Hosted Storage"
    }

    var createButtonSystemImage: String {
        if isBusy {
            return "hourglass"
        }
        if hasUsableHostedStorage {
            return "checkmark.circle"
        }
        return hasAgentAccess ? "arrow.clockwise" : "externaldrive.badge.plus"
    }

    var isCreateButtonDisabled: Bool {
        isBusy || hasUsableHostedStorage
    }

    var showsResetButton: Bool {
        hasAgentAccess || hasStoredUploadToken
    }

    var resetButtonTitle: String {
        hasUsableHostedStorage ? "Reset Hosted Storage" : "Create Hosted Storage Again"
    }

    var isResetButtonDisabled: Bool {
        isBusy
    }

    var progressMessage: String? {
        isBusy ? "Creating hosted storage..." : nil
    }

    var feedbackMessage: String? {
        if let errorMessage = trimmed(lastError), !errorMessage.isEmpty {
            return errorMessage
        }

        if hasUsableHostedStorage {
            return "Hosted storage is ready."
        }
        if hasAgentAccess {
            return "Hosted storage needs refresh before uploads can reach the agent endpoint."
        }

        return nil
    }

    var feedbackKind: HostedStorageFeedbackKind {
        if let errorMessage = trimmed(lastError), !errorMessage.isEmpty {
            return .error
        }

        if hasUsableHostedStorage {
            return .success
        }
        if hasAgentAccess {
            return .info
        }

        return .none
    }

    private var hasAgentAccess: Bool {
        !(trimmed(hostedAgentEndpoint) ?? "").isEmpty || !(trimmed(hostedAgentToken) ?? "").isEmpty
    }

    private var hasUsableHostedStorage: Bool {
        hasAgentAccess && hasStoredUploadToken
    }

    private func trimmed(_ value: String?) -> String? {
        value?.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

struct HealthPermissionSettingsPresentation: Equatable {
    let permissionSummary: String
    let isBusy: Bool

    var approvalButtonTitle: String {
        "Continue"
    }

    var approvalButtonSystemImage: String {
        isBusy ? "hourglass" : "heart.text.square.fill"
    }

    var isApprovalButtonDisabled: Bool {
        isBusy || permissionSummary == "Unavailable"
    }

    var showsSettingsButton: Bool {
        permissionSummary == "Requested"
    }

    var settingsButtonTitle: String {
        "Open iPhone Settings"
    }
}

struct SettingsOverviewPresentation: Equatable {
    let storageMode: StorageMode?
    let permissionSummary: String
    let selectedHealthDataCount: Int
    let totalHealthDataCount: Int
    let hasStoredUploadToken: Bool

    var storageLabel: String {
        switch storageMode {
        case .customBackend:
            "Custom backend"
        case .hostedHealthSync:
            "Hosted storage"
        case nil:
            "No destination"
        }
    }

    var storageDetail: String {
        switch storageMode {
        case .customBackend:
            "Uploads use your configured endpoint."
        case .hostedHealthSync:
            "Uploads use managed HealthSync storage."
        case nil:
            "Nothing uploads until you choose a destination."
        }
    }

    var permissionLabel: String {
        switch permissionSummary {
        case "Requested":
            "Apple Health ready"
        case "Unavailable":
            "Apple Health unavailable"
        default:
            "Apple Health not set"
        }
    }

    var healthDataSummary: String {
        "\(selectedHealthDataCount) of \(totalHealthDataCount) selected"
    }

    var tokenLabel: String {
        hasStoredUploadToken ? "Token saved" : "Token needed"
    }
}

struct SettingsView: View {
    @Environment(\.openURL) private var openURL
    @EnvironmentObject private var appState: AppState
    @State private var isSupportPromptPresented = false
    @State private var isResetHostedStorageConfirmationPresented = false
    @State private var isUseHostedStorageConfirmationPresented = false
    @State private var isLicenseRedemptionPresented = false
    @State private var storageModeDraft: StorageMode?
    @State private var backendURLDraft: String?
    @State private var tokenDraft = ""
    @State private var selectedHostedPlan: HostedBillingPlanSlug = .hostedYearly

    /// The diagnostics card shows only the newest entries; older ones stay in the store.
    private static let diagnosticHistoryCountMax = 6

    private var displayedStorageMode: StorageMode? {
        storageModeDraft ?? appState.settings.storageMode
    }

    private var backendURLField: Binding<String> {
        Binding(
            get: { backendURLDraft ?? appState.settings.backendURL },
            set: { backendURLDraft = $0 }
        )
    }

    private var destinationControlsDisabled: Bool {
        appState.isSavingSettings
            || appState.isTestingConnection
            || (appState.isBusy && !appState.canStopSync)
    }

    var body: some View {
        NavigationStack {
            ZStack {
                HealthSyncTheme.backgroundGradient
                    .ignoresSafeArea()

                settingsScrollView
            }
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    supportButton
                }
            }
            .sheet(isPresented: $isSupportPromptPresented) {
                SupportDevelopmentSheet(prompt: .current)
            }
            .sheet(isPresented: $isLicenseRedemptionPresented) {
                HostedLicenseRedemptionSheet()
            }
            .alert("Use hosted storage?", isPresented: $isUseHostedStorageConfirmationPresented) {
                Button("Use hosted storage") {
                    Task { await appState.useHostedStorage() }
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text(OnboardingDestinationCopy.hosted)
            }
            .confirmationDialog(
                "Reset hosted storage?",
                isPresented: $isResetHostedStorageConfirmationPresented,
                titleVisibility: .visible
            ) {
                Button("Reset Hosted Storage", role: .destructive) {
                    Task { await appState.resetHostedStorage() }
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("""
                    This deletes the current hosted workspace data when the saved token is \
                    still valid, then creates a new hosted workspace and fresh agent token. \
                    Pending uploads on this iPhone will also be discarded.
                    """)
            }
        }
    }

    private var settingsScrollView: some View {
        ScrollView {
            VStack(spacing: 16) {
                settingsHeader
                overviewCard
                storageDestinationCard
                manualBackendCard
                appleHealthCard
                agentAccessCard
                healthDataCard
                syncControlsCard
                diagnosticsCard

                Color.clear
                    .frame(height: 96)
                    .accessibilityHidden(true)
            }
            .padding(16)
            .safeAreaPadding(.bottom, 32)
        }
        .safeAreaInset(edge: .top, spacing: 0) {
            backendFeedbackBanner
        }
    }

    @ViewBuilder
    private var backendFeedbackBanner: some View {
        if let feedback = appState.backendFeedback {
            SettingsInfoBanner(
                text: feedback.message,
                systemImage: feedback.kind.systemImage,
                color: feedback.kind.color
            )
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(feedback.message)
            .accessibilityIdentifier("backend-feedback")
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
            .background(.bar)
        }
    }

    private var supportButton: some View {
        Button {
            isSupportPromptPresented = true
        } label: {
            Image(systemName: "heart.circle.fill")
                .font(.title3)
                .foregroundStyle(HealthSyncTheme.primaryRed)
        }
        .accessibilityIdentifier("support-development-button")
    }

    private var settingsHeader: some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 6) {
                Text("Settings")
                    .font(.largeTitle.weight(.bold))
                    .foregroundStyle(.primary)

                Text("Manage storage, Apple Health access, and sync behavior.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer(minLength: 12)
        }
        .padding(.horizontal, 4)
    }

    private var overviewCard: some View {
        LazyVGrid(
            columns: [
                GridItem(.flexible(), spacing: 10),
                GridItem(.flexible(), spacing: 10)
            ],
            spacing: 10
        ) {
            SettingsSummaryTile(
                title: "Destination",
                value: overviewPresentation.storageLabel,
                systemImage: "externaldrive.connected.to.line.below",
                color: .purple
            )
            SettingsSummaryTile(
                title: "Access",
                value: overviewPresentation.permissionLabel,
                systemImage: "heart.text.square.fill",
                color: permissionColor
            )
            SettingsSummaryTile(
                title: "Health Data",
                value: overviewPresentation.healthDataSummary,
                systemImage: "checklist",
                color: HealthSyncTheme.primaryBlue
            )
            SettingsSummaryTile(
                title: "Credentials",
                value: overviewPresentation.tokenLabel,
                systemImage: appState.hasStoredToken ? "key.fill" : "key.slash.fill",
                color: appState.hasStoredToken
                    ? HealthSyncTheme.successGreen
                    : HealthSyncTheme.warningOrange
            )
        }
    }

    private var storageDestinationCard: some View {
        SettingsCard(
            title: "Storage Destination",
            subtitle: overviewPresentation.storageDetail,
            systemImage: "server.rack",
            color: .purple
        ) {
            SettingsPickerRow(
                title: "Mode",
                detail: displayedStorageMode?.label ?? "Not chosen",
                systemImage: "externaldrive.connected.to.line.below",
                color: .purple
            ) {
                SettingsStorageModeMenu(appState: appState, draft: $storageModeDraft)
                    .disabled(destinationControlsDisabled)
            }

            if displayedStorageMode != appState.settings.storageMode {
                SettingsInfoBanner(
                    text: pendingStorageModeText,
                    systemImage: "info.circle",
                    color: .secondary
                )
            }

            if displayedStorageMode == .hostedHealthSync {
                SettingsDivider()
                hostedStorageControls
            }
        }
    }

    /// Explains that a drafted storage mode does not change where uploads go until it is saved.
    private var pendingStorageModeText: String {
        appState.settings.storageMode.map { "Not active yet. Uploads still use \($0.label)." }
            ?? "Not active yet. No health data is uploaded."
    }

    @ViewBuilder
    private var manualBackendCard: some View {
        if displayedStorageMode?.showsManualBackendSettings == true {
            SettingsCard(
                title: "Backend Configuration",
                subtitle: "Point HealthSync at your own ingestion endpoint.",
                systemImage: "link",
                color: HealthSyncTheme.primaryBlue
            ) {
                manualBackendFields

                HStack(spacing: 10) {
                    Button {
                        Task {
                            let accepted = await appState.useOwnBackend(
                                backendURL: backendURLField.wrappedValue,
                                tokenDraft: tokenDraft
                            )
                            if accepted {
                                backendURLDraft = nil
                                tokenDraft = ""
                            }
                        }
                    } label: {
                        Label(
                            appState.isSavingSettings ? "Saving…" : "Save and Test",
                            systemImage: "square.and.arrow.down"
                        )
                    }
                    .buttonStyle(SettingsActionButtonStyle(
                        color: HealthSyncTheme.primaryBlue,
                        filled: true
                    ))
                    .disabled(destinationControlsDisabled)

                    testConnectionButton(
                        "Test",
                        backendURL: backendURLField.wrappedValue,
                        tokenDraft: tokenDraft
                    )
                }
            }
        }
    }

    @ViewBuilder
    private var manualBackendFields: some View {
        SettingsInputRow(
            title: "Backend URL",
            systemImage: "link",
            color: HealthSyncTheme.primaryBlue
        ) {
            TextField("https://api.example.com", text: backendURLField)
                .textInputAutocapitalization(.never)
                .keyboardType(.URL)
                .autocorrectionDisabled()
                .disabled(destinationControlsDisabled)
        }

        SettingsInputRow(
            title: "Auth Token",
            systemImage: "key.fill",
            color: HealthSyncTheme.warningOrange
        ) {
            SecureField(
                appState.hasCustomToken
                    && backendURLField.wrappedValue == appState.settings.backendURL
                    ? "New token (optional)" : "Token for this backend",
                text: $tokenDraft
            )
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .disabled(destinationControlsDisabled)
        }
    }

    private func testConnectionButton(
        _ title: String,
        backendURL: String? = nil,
        tokenDraft: String = ""
    ) -> some View {
        Button {
            Task { await appState.testConnection(backendURL: backendURL, tokenDraft: tokenDraft) }
        } label: {
            if appState.isTestingConnection {
                HStack(spacing: 8) {
                    ProgressView()
                        .controlSize(.small)
                    Text("Testing…")
                }
            } else {
                Label(title, systemImage: "network")
            }
        }
        .buttonStyle(SettingsActionButtonStyle(color: HealthSyncTheme.primaryBlue, filled: false))
        .disabled(appState.isTestingConnection || appState.isSavingSettings)
    }

    private var appleHealthCard: some View {
        SettingsCard(
            title: "Apple Health Access",
            subtitle: "Review permissions and recover access from iPhone Settings.",
            systemImage: "heart.text.square.fill",
            color: HealthSyncTheme.primaryRed
        ) {
            let presentation = healthPermissionPresentation

            HStack(spacing: 12) {
                SettingsIconBadge(systemImage: "shield.checkered", color: permissionColor, size: 36)

                VStack(alignment: .leading, spacing: 2) {
                    Text("Permission status")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text(overviewPresentation.permissionLabel)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                }

                Spacer()
            }

            SettingsDivider()

            Button {
                Task { await appState.connectAppleHealth() }
            } label: {
                Label(
                    presentation.approvalButtonTitle,
                    systemImage: presentation.approvalButtonSystemImage
                )
            }
            .buttonStyle(SettingsActionButtonStyle(color: HealthSyncTheme.primaryRed, filled: true))
            .disabled(
                presentation.isApprovalButtonDisabled
                    || appState.settings.selectedTypes.isEmpty
            )
            .accessibilityIdentifier("request-apple-health-approval-button")

            if presentation.showsSettingsButton {
                Button {
                    openAppSettings()
                } label: {
                    Label(presentation.settingsButtonTitle, systemImage: "gearshape")
                }
                .buttonStyle(SettingsActionButtonStyle(color: .secondary, filled: false))
                .disabled(appState.isBusy)
                .accessibilityIdentifier("open-app-settings-health-permissions-button")
            }
        }
    }

    @ViewBuilder
    private var agentAccessCard: some View {
        if appState.settings.storageMode == .hostedHealthSync && hasAgentAccess {
            SettingsCard(
                title: "Agent Access Details",
                subtitle: "Copy workspace and read-only agent credentials.",
                systemImage: "key.viewfinder",
                color: HealthSyncTheme.successGreen
            ) {
                Text("""
                    If your agent uses an old HealthSync URL, replace it with the endpoint \
                    below. Keep the same token; refreshing creates a new one.
                    """)
                    .font(.footnote)
                    .foregroundStyle(.secondary)

                agentAccessCopyButtons

                Button {
                    Task { await appState.refreshHostedAgentToken() }
                } label: {
                    Label(
                        "Refresh read-only agent token",
                        systemImage: "arrow.triangle.2.circlepath"
                    )
                }
                .buttonStyle(SettingsActionButtonStyle(
                    color: HealthSyncTheme.successGreen,
                    filled: true
                ))
                .disabled(appState.isBusy || !appState.hasStoredToken)
            }
        }
    }

    @ViewBuilder
    private var agentAccessCopyButtons: some View {
        if !hostedWorkspaceID.isEmpty {
            SettingsCopyBlock(title: "Workspace ID", value: hostedWorkspaceID)
            Button {
                copyToPasteboard(hostedWorkspaceID)
            } label: {
                Label("Copy workspace ID", systemImage: "number")
            }
            .buttonStyle(SettingsActionButtonStyle(
                color: HealthSyncTheme.primaryBlue,
                filled: false
            ))
        }

        if !hostedAgentEndpoint.isEmpty {
            SettingsCopyBlock(title: "Endpoint URL", value: hostedAgentEndpoint, lineLimit: 4)
            Button {
                copyToPasteboard(hostedAgentEndpoint)
            } label: {
                Label("Copy agent endpoint", systemImage: "doc.on.doc")
            }
            .buttonStyle(SettingsActionButtonStyle(
                color: HealthSyncTheme.primaryBlue,
                filled: false
            ))
        }

        if !appState.hostedAgentToken.isEmpty {
            Button {
                copyToPasteboard(appState.hostedAgentToken)
            } label: {
                Label("Copy read-only agent token", systemImage: "key")
            }
            .buttonStyle(SettingsActionButtonStyle(
                color: HealthSyncTheme.primaryBlue,
                filled: false
            ))
        }
    }

    private var healthDataCard: some View {
        SettingsCard(
            title: "Health Data",
            subtitle: overviewPresentation.healthDataSummary,
            systemImage: "checklist",
            color: HealthSyncTheme.primaryBlue
        ) {
            healthDataPresetButtons

            Text("""
                Core: \(HealthDataPreset.core.summary.lowercased()). \
                After changing types here or in a category, tap Save selection to keep them \
                and allow Health access for new types.
                """)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            healthDataWorkoutRoutes

            healthDataSaveButton

            SettingsDivider()

            healthDataCategoryList
        }
    }

    private var healthDataPresetButtons: some View {
        let selectedTypes = appState.settings.selectedTypes

        return HStack(spacing: 8) {
            Button {
                appState.settings.selectedTypes = HealthDataPreset.everything.types
            } label: {
                Label("All", systemImage: "checkmark.circle")
            }
            .buttonStyle(SettingsActionButtonStyle(
                color: HealthSyncTheme.primaryBlue,
                filled: false
            ))
            .disabled(selectedTypes == HealthDataPreset.everything.types)
            .accessibilityLabel("Select all health data")
            .accessibilityIdentifier("health-data-select-all-button")

            Button {
                appState.settings.selectedTypes = []
            } label: {
                Label("None", systemImage: "xmark.circle")
            }
            .buttonStyle(SettingsActionButtonStyle(
                color: HealthSyncTheme.primaryBlue,
                filled: false
            ))
            .disabled(selectedTypes.isEmpty)
            .accessibilityLabel("Select no health data")
            .accessibilityIdentifier("health-data-select-none-button")

            Button {
                appState.settings.selectedTypes = HealthDataPreset.core.types
            } label: {
                Label("Core", systemImage: "arrow.counterclockwise")
            }
            .buttonStyle(SettingsActionButtonStyle(
                color: HealthSyncTheme.primaryBlue,
                filled: true
            ))
            .disabled(selectedTypes == HealthDataPreset.core.types)
            .accessibilityLabel("Reset to core health data")
            .accessibilityIdentifier("health-data-reset-core-button")
        }
    }

    @ViewBuilder
    private var healthDataWorkoutRoutes: some View {
        if appState.settings.selectedTypes.contains(.workouts) {
            if appState.settings.storageMode == .customBackend {
                Toggle(
                    "Include workout GPS routes",
                    isOn: $appState.settings.includeWorkoutRoutes
                )
                .font(.subheadline.weight(.semibold))
                Text("""
                    Routes can reveal home and frequently visited places. \
                    They are off by default and are read and uploaded only when enabled \
                    to a custom backend.
                    """)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                Text("""
                    Workout GPS routes are not supported with hosted HealthSync storage. \
                    Switch to a custom backend to enable route access. \
                    Routes won't be requested or sent while hosted storage is selected.
                    """)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var healthDataSaveButton: some View {
        let selectedTypes = appState.settings.selectedTypes

        return Button {
            Task { await appState.connectAppleHealth() }
        } label: {
            Label("Save selection", systemImage: "square.and.arrow.down")
        }
        .buttonStyle(SettingsActionButtonStyle(color: HealthSyncTheme.primaryBlue, filled: true))
        .disabled((appState.isBusy && !appState.canStopSync)
            || (selectedTypes.isEmpty && !appState.settings.hasRequestedHealthPermissions))
        .accessibilityIdentifier("health-data-save-selection-button")
    }

    private var healthDataCategoryList: some View {
        let categories = HealthMetricCategory.allCases

        return VStack(spacing: 0) {
            ForEach(categories.indices, id: \.self) { index in
                let category = categories[index]

                NavigationLink {
                    HealthMetricCategoryView(category: category)
                } label: {
                    HealthMetricCategoryRow(
                        category: category,
                        selectedCount: category.selectedCount(
                            from: appState.settings.selectedTypes
                        ),
                        totalCount: category.types.count
                    )
                }
                .buttonStyle(.plain)

                if index < categories.count - 1 {
                    SettingsDivider()
                }
            }
        }
    }

    private var syncControlsCard: some View {
        SettingsCard(
            title: "Sync Controls",
            subtitle: "Set background cadence, open sync, or start a manual sync.",
            systemImage: "arrow.triangle.2.circlepath.circle.fill",
            color: HealthSyncTheme.successGreen
        ) {
            syncFrequencyRow

            Text("""
                iOS decides when to run in the background. \
                Hourly and daily are not guaranteed upload intervals.
                """)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            Toggle(
                "Sync when I open the app",
                isOn: Binding(
                    get: { appState.settings.syncOnOpenEnabled },
                    set: { enabled in Task { await appState.setSyncOnOpenEnabled(enabled) } }
                )
            )
            .disabled(!appState.canEditSyncOnOpen)

            Text("""
                Runs an incremental sync when HealthSync returns to the foreground, \
                independently of background sync.
                """)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            SettingsDivider()

            manualSyncButtons
        }
    }

    private var syncFrequencyRow: some View {
        SettingsPickerRow(
            title: "Background Sync",
            detail: appState.settings.syncFrequency.label,
            systemImage: "clock.arrow.circlepath",
            color: HealthSyncTheme.successGreen
        ) {
            Menu {
                ForEach(SyncFrequency.allCases) { frequency in
                    Button {
                        Task { await appState.setSyncFrequency(frequency) }
                    } label: {
                        HStack {
                            Text(frequency.label)
                            if appState.settings.syncFrequency == frequency {
                                Image(systemName: "checkmark")
                            }
                        }
                    }
                }
            } label: {
                Image(systemName: "chevron.up.chevron.down")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(.secondary)
                    .frame(width: 32, height: 32)
                    .background(Color.primary.opacity(0.05))
                    .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
            }
            .disabled(appState.isSavingSettings)
        }
    }

    @ViewBuilder
    private var manualSyncButtons: some View {
        Button {
            Task { await appState.syncLast24Hours() }
        } label: {
            if appState.isBusy {
                HStack(spacing: 8) {
                    ProgressView()
                        .controlSize(.small)
                    Text("Syncing…")
                }
                .frame(maxWidth: .infinity)
            } else {
                Label("Sync last 24 hours", systemImage: "arrow.up.doc")
            }
        }
        .buttonStyle(SettingsActionButtonStyle(color: HealthSyncTheme.primaryBlue, filled: true))
        .disabled(appState.isBusy)

        NavigationLink {
            BackfillView()
        } label: {
            Label("Sync historical range", systemImage: "calendar")
                .frame(maxWidth: .infinity)
        }
        .buttonStyle(SettingsActionButtonStyle(
            color: HealthSyncTheme.primaryPink,
            filled: false
        ))
    }

    private var diagnosticsCard: some View {
        SettingsCard(
            title: "Background Wake Diagnostics",
            subtitle: "See when iOS woke HealthSync and what happened next.",
            systemImage: "clock.badge.checkmark",
            color: HealthSyncTheme.primaryBlue
        ) {
            if appState.isDiagnosticsFixture {
                Text("""
                    Synthetic custom-backend simulator fixture — not a physical-device wake.
                    """)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(HealthSyncTheme.primaryBlue)
                    .accessibilityIdentifier("sync-diagnostics-fixture-banner")
            }

            diagnosticsSummaryRows

            if !appState.syncDiagnostics.isEmpty {
                SettingsDivider()
                Text("Recent diagnostic history")
                    .font(.subheadline.weight(.semibold))
                diagnosticsHistory
            }

            SettingsInfoBanner(
                text: """
                    A scheduled refresh is only a request to iOS, not proof of a wake. \
                    Diagnostics store timestamps and status only, \
                    never health values or credentials.
                    """,
                systemImage: "lock.shield.fill",
                color: HealthSyncTheme.primaryBlue
            )
        }
    }

    @ViewBuilder
    private var diagnosticsSummaryRows: some View {
        diagnosticsValueRow(
            "Last background wake",
            value: lastBackgroundWakeDescription,
            detail: appState.lastBackgroundWake?.diagnosticDetail,
            identifier: "sync-diagnostics-last-background-wake"
        )
        diagnosticsValueRow(
            "Last upload attempt",
            value: appState.status.lastAttemptedSyncAt.map {
                $0.formatted(date: .abbreviated, time: .shortened)
            } ?? "Never recorded",
            identifier: "sync-diagnostics-last-upload-attempt"
        )
        diagnosticsValueRow(
            "Last upload success",
            value: appState.status.lastSuccessfulSyncAt.map {
                $0.formatted(date: .abbreviated, time: .shortened)
            } ?? "Never recorded",
            identifier: "sync-diagnostics-last-upload-success"
        )
        diagnosticsValueRow(
            "Next iOS refresh request",
            value: nextRefreshDescription,
            identifier: "sync-diagnostics-next-refresh"
        )
    }

    private var lastBackgroundWakeDescription: String {
        appState.lastBackgroundWake.map {
            """
            \($0.source.label) · \($0.outcome.label) · \
            \($0.occurredAt.formatted(date: .abbreviated, time: .shortened))
            """
        } ?? "Never recorded"
    }

    /// Describes the pending iOS refresh request, which iOS may honour late or never.
    private var nextRefreshDescription: String {
        if let error = appState.backgroundScheduleError {
            return "Scheduling failed: \(error)"
        } else if let date = appState.scheduledBackgroundRefreshAt {
            return """
                Requested for no earlier than \
                \(date.formatted(date: .abbreviated, time: .shortened)); \
                this is not a confirmed wake.
                """
        } else {
            return "No future request recorded."
        }
    }

    private var diagnosticsHistory: some View {
        let entries = Array(appState.syncDiagnostics.prefix(Self.diagnosticHistoryCountMax))
        assert(entries.count <= Self.diagnosticHistoryCountMax, "too many diagnostic entries")

        return ForEach(Array(entries.enumerated()), id: \.element.id) { index, entry in
            VStack(alignment: .leading, spacing: 4) {
                Text(diagnosticTitle(for: entry))
                    .font(.caption.weight(.semibold))
                    .accessibilityIdentifier("sync-diagnostics-history-\(index)")
                Text("""
                    \(entry.outcome.label) · \
                    \(entry.occurredAt.formatted(date: .abbreviated, time: .shortened))
                    """)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if let detail = entry.diagnosticDetail {
                    Text(detail)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("sync-diagnostics-detail-\(index)")
                }
            }
        }
    }

    private func diagnosticsValueRow(
        _ title: String, value: String, detail: String? = nil, identifier: String
    ) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            Text(value)
                .font(.subheadline)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier(identifier)
            if let detail {
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func diagnosticTitle(for entry: SyncDiagnosticEntry) -> String {
        switch entry.kind {
        case .sync: "\(entry.source.label) · \(entry.appState.label)"
        case .observerSetup: "HealthKit observer setup"
        case .backgroundSchedule: "Background refresh scheduling"
        }
    }

    private var hostedStorageControls: some View {
        VStack(alignment: .leading, spacing: 12) {
            SettingsInfoBanner(
                text: OnboardingDestinationCopy.hosted,
                systemImage: "lock.shield.fill",
                color: HealthSyncTheme.primaryBlue
            )

            hostedStorageStatus

            hostedBillingControls

            Button {
                isLicenseRedemptionPresented = true
            } label: {
                Label("Have a license key?", systemImage: "key")
            }
            .buttonStyle(SettingsActionButtonStyle(color: .secondary, filled: false))
            .disabled(destinationControlsDisabled || appState.isBillingBusy)

            hostedStorageSetupButton

            hostedStorageMaintenanceButtons
        }
    }

    @ViewBuilder
    private var hostedStorageStatus: some View {
        let presentation = hostedStoragePresentation

        if appState.isSavingSettings, let progressMessage = presentation.progressMessage {
            HStack(spacing: 8) {
                ProgressView()
                    .controlSize(.small)
                Text(progressMessage)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }

        if appState.settings.storageMode == .hostedHealthSync,
           let feedbackMessage = presentation.feedbackMessage {
            SettingsInfoBanner(
                text: feedbackMessage,
                systemImage: presentation.feedbackKind == .error
                    ? "exclamationmark.circle.fill"
                    : "checkmark.circle.fill",
                color: presentation.feedbackKind.color
            )
        }
    }

    @ViewBuilder
    private var hostedBillingControls: some View {
        if appState.settings.storageMode == .hostedHealthSync,
           let billing = appState.hostedBillingStatus {
            VStack(alignment: .leading, spacing: 10) {
                hostedBillingBanner(for: billing)

                if let feedback = appState.billingFeedback {
                    SettingsInfoBanner(
                        text: feedback.message,
                        systemImage: feedback.kind.systemImage,
                        color: feedback.kind.color
                    )
                }

                if billing.billingProvider == "apple" && billing.billingStatus == .active {
                    Button {
                        openURL(AppState.appleManageSubscriptionsURL)
                    } label: {
                        Label("Manage Apple Subscription", systemImage: "creditcard")
                    }
                    .buttonStyle(SettingsActionButtonStyle(
                        color: HealthSyncTheme.primaryBlue, filled: false
                    ))
                    .disabled(appState.isBillingBusy)
                }

                if billing.billingStatus != .active && billing.billingStatus != .pastDue,
                   billing.enforcementMode == "enforce" || billing.billingStatus == .grace {
                    hostedPlanSubscribeControls
                } else {
                    Button {
                        Task { await appState.restoreAppleHostedPurchases() }
                    } label: {
                        Label("Refresh subscription status", systemImage: "arrow.clockwise")
                    }
                    .buttonStyle(SettingsActionButtonStyle(color: .secondary, filled: false))
                    .disabled(appState.isBillingBusy)
                }
                if let token = appState.hostedBillingTokenForCopy() {
                    Button {
                        copyToPasteboard(token)
                    } label: {
                        Label("Copy web billing token", systemImage: "key.fill")
                    }
                    .buttonStyle(SettingsActionButtonStyle(color: .secondary, filled: false))
                }
            }
        }
    }

    @ViewBuilder
    private func hostedBillingBanner(for billing: HostedBillingStatusResponse) -> some View {
        if billing.billingStatus == .grace {
            SettingsInfoBanner(
                text: "7-day grace period active. Subscribe ($5/month or $15/year) "
                    + "to keep hosted storage syncing without interruption.",
                systemImage: "clock.badge.exclamationmark",
                color: HealthSyncTheme.warningOrange
            )
        } else if !billing.accessAllowed {
            SettingsInfoBanner(
                text: "Hosted storage subscription required ($5/month or $15/year).",
                systemImage: "exclamationmark.triangle.fill",
                color: HealthSyncTheme.primaryRed
            )
        } else if billing.billingStatus == .active {
            let planText = billing.planSlug?.priceLabel ?? "Active"
            let providerSuffix = billing.billingProvider == "dodo" ? " (Web)" : ""
            SettingsInfoBanner(
                text: "Hosted storage plan: \(planText)\(providerSuffix).",
                systemImage: "checkmark.seal.fill",
                color: HealthSyncTheme.successGreen
            )
        }
    }

    private var hostedPlanSubscribeControls: some View {
        VStack(alignment: .leading, spacing: 8) {
            Picker("Hosted plan", selection: $selectedHostedPlan) {
                ForEach(HostedBillingPlanSlug.allCases) { plan in
                    Text("\(plan.title) (\(plan.priceLabel))").tag(plan)
                }
            }
            .pickerStyle(.segmented)
            .disabled(appState.isBillingBusy)

            Button {
                Task {
                    await appState.purchaseHostedPlanWithAppleIAP(plan: selectedHostedPlan)
                }
            } label: {
                Label(
                    "Subscribe (\(selectedHostedPlan.priceLabel))",
                    systemImage: "creditcard.fill"
                )
            }
            .buttonStyle(SettingsActionButtonStyle(
                color: HealthSyncTheme.primaryBlue, filled: true
            ))
            .disabled(appState.isBillingBusy)
            .accessibilityIdentifier("settings-hosted-subscribe-button")

            Button {
                Task { await appState.restoreAppleHostedPurchases() }
            } label: {
                Label("Restore Purchases", systemImage: "arrow.clockwise")
            }
            .buttonStyle(SettingsActionButtonStyle(color: .secondary, filled: false))
            .disabled(appState.isBillingBusy)
        }
    }

    @ViewBuilder
    private var hostedStorageSetupButton: some View {
        let presentation = hostedStoragePresentation

        if appState.settings.storageMode != .hostedHealthSync && appState.hasHostedIngestToken {
            Button {
                isUseHostedStorageConfirmationPresented = true
            } label: {
                Label("Use hosted storage", systemImage: "externaldrive.badge.checkmark")
            }
            .buttonStyle(SettingsActionButtonStyle(
                color: HealthSyncTheme.primaryBlue,
                filled: true
            ))
            .disabled(destinationControlsDisabled)
            .accessibilityIdentifier("use-hosted-storage-button")
        } else if !appState.hasHostedIngestToken || presentation.isCreateButtonDisabled {
            Button {
                Task { await appState.createHostedStorage() }
            } label: {
                Label(
                    presentation.createButtonTitle,
                    systemImage: presentation.createButtonSystemImage
                )
            }
            .buttonStyle(SettingsActionButtonStyle(
                color: HealthSyncTheme.primaryBlue,
                filled: true
            ))
            .disabled(
                destinationControlsDisabled
                    || presentation.isCreateButtonDisabled
                    || appState.hasHostedIngestToken
            )
            .accessibilityIdentifier("create-hosted-storage-button")
        }
    }

    @ViewBuilder
    private var hostedStorageMaintenanceButtons: some View {
        let presentation = hostedStoragePresentation

        if appState.settings.storageMode == .hostedHealthSync {
            testConnectionButton("Test hosted connection")
                .disabled(
                    (appState.isBusy && !appState.canStopSync)
                        || !appState.hasHostedIngestToken
                )
                .accessibilityIdentifier("test-hosted-connection-button")
        }

        if appState.settings.storageMode == .hostedHealthSync && presentation.showsResetButton {
            Button(role: .destructive) {
                isResetHostedStorageConfirmationPresented = true
            } label: {
                Label(presentation.resetButtonTitle, systemImage: "arrow.triangle.2.circlepath")
            }
            .buttonStyle(SettingsActionButtonStyle(
                color: HealthSyncTheme.primaryRed,
                filled: false
            ))
            .disabled(appState.isBusy || presentation.isResetButtonDisabled)
            .accessibilityIdentifier("reset-hosted-storage-button")
        }
    }

    private var overviewPresentation: SettingsOverviewPresentation {
        SettingsOverviewPresentation(
            storageMode: appState.settings.storageMode,
            permissionSummary: appState.permissionSummary,
            selectedHealthDataCount: appState.settings.selectedTypes.count,
            totalHealthDataCount: HealthDataType.allCases.count,
            hasStoredUploadToken: appState.hasStoredToken
        )
    }

    private var permissionColor: Color {
        switch appState.permissionSummary {
        case "Requested":
            HealthSyncTheme.successGreen
        case "Unavailable":
            HealthSyncTheme.primaryRed
        default:
            HealthSyncTheme.warningOrange
        }
    }

    private var hostedAgentEndpoint: String {
        appState.settings.hostedAgentEndpoint?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }

    private var hostedWorkspaceID: String {
        appState.settings.hostedWorkspaceID?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }

    private var hostedStoragePresentation: HostedStorageSetupPresentation {
        HostedStorageSetupPresentation(
            isBusy: appState.isSavingSettings,
            backendURL: appState.settings.backendURL,
            lastError: appState.lastError,
            hostedAgentEndpoint: appState.settings.hostedAgentEndpoint,
            hostedAgentToken: appState.hostedAgentToken,
            hasStoredUploadToken: appState.hasHostedIngestToken
        )
    }

    private var healthPermissionPresentation: HealthPermissionSettingsPresentation {
        HealthPermissionSettingsPresentation(
            permissionSummary: appState.permissionSummary,
            isBusy: appState.isBusy
        )
    }

    private var hasAgentAccess: Bool {
        !hostedAgentEndpoint.isEmpty || !appState.hostedAgentToken.isEmpty
    }

    private func copyToPasteboard(_ value: String) {
        UIPasteboard.general.string = value
    }

    private func openAppSettings() {
        guard let url = URL(string: UIApplication.openSettingsURLString) else { return }
        openURL(url)
    }
}

struct SettingsStorageModeMenu: View {
    @ObservedObject var appState: AppState
    @Binding var draft: StorageMode?

    func select(_ mode: StorageMode) {
        draft = mode
    }

    var body: some View {
        Menu {
            ForEach(StorageMode.allCases) { mode in
                Button {
                    select(mode)
                } label: {
                    HStack {
                        Text(mode.label)
                        if (draft ?? appState.settings.storageMode) == mode {
                            Image(systemName: "checkmark")
                        }
                    }
                }
            }
        } label: {
            Image(systemName: "chevron.up.chevron.down")
                .font(.caption.weight(.bold))
                .foregroundStyle(.secondary)
                .frame(width: 32, height: 32)
                .background(Color.primary.opacity(0.05))
                .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
        }
        .accessibilityLabel("Storage mode")
        .accessibilityIdentifier("storage-mode-menu")
    }
}

struct HealthMetricCategoryRow: View {
    let category: HealthMetricCategory
    let selectedCount: Int
    let totalCount: Int

    var body: some View {
        HStack(spacing: 12) {
            SettingsIconBadge(
                systemImage: category.settingsIcon,
                color: category.settingsColor,
                size: 36
            )

            VStack(alignment: .leading, spacing: 3) {
                Text(category.title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)

                Text(category.subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer(minLength: 8)

            VStack(alignment: .trailing, spacing: 2) {
                Text("\(selectedCount)/\(totalCount)")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(category.settingsColor)

                Image(systemName: "chevron.right")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(.tertiary)
            }
        }
        .padding(.vertical, 10)
        .contentShape(Rectangle())
    }
}

struct HealthMetricCategoryView: View {
    @EnvironmentObject private var appState: AppState

    let category: HealthMetricCategory

    private var selectedCount: Int {
        category.selectedCount(from: appState.settings.selectedTypes)
    }

    var body: some View {
        ZStack {
            HealthSyncTheme.backgroundGradient
                .ignoresSafeArea()

            ScrollView {
                VStack(spacing: 16) {
                    SettingsCard(
                        title: category.title,
                        subtitle: "\(selectedCount) of \(category.types.count) selected",
                        systemImage: category.settingsIcon,
                        color: category.settingsColor
                    ) {
                        Text(category.subtitle)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)

                        HStack(spacing: 10) {
                            Button {
                                setCategory(enabled: true)
                            } label: {
                                Label("Select all", systemImage: "checkmark.circle")
                            }
                            .buttonStyle(SettingsActionButtonStyle(
                                color: category.settingsColor,
                                filled: true
                            ))

                            Button {
                                setCategory(enabled: false)
                            } label: {
                                Label("Clear", systemImage: "xmark.circle")
                            }
                            .buttonStyle(SettingsActionButtonStyle(
                                color: category.settingsColor,
                                filled: false
                            ))
                        }

                        SettingsDivider()

                        VStack(spacing: 0) {
                            ForEach(category.types.indices, id: \.self) { index in
                                let type = category.types[index]

                                HealthMetricToggleRow(type: type)

                                if index < category.types.count - 1 {
                                    SettingsDivider()
                                }
                            }
                        }
                    }

                    Color.clear
                        .frame(height: 48)
                        .accessibilityHidden(true)
                }
                .padding(16)
                .safeAreaPadding(.bottom, 32)
            }
        }
        .navigationTitle(category.title)
        .navigationBarTitleDisplayMode(.inline)
    }

    private func setCategory(enabled: Bool) {
        for type in category.types {
            appState.set(type: type, enabled: enabled)
        }
    }
}

private struct HealthMetricToggleRow: View {
    @EnvironmentObject private var appState: AppState

    let type: HealthDataType

    var body: some View {
        Toggle(isOn: Binding(
            get: { appState.settings.selectedTypes.contains(type) },
            set: { enabled in appState.set(type: type, enabled: enabled) }
        )) {
            HStack(spacing: 12) {
                SettingsIconBadge(
                    systemImage: type.settingsIcon,
                    color: type.settingsColor,
                    size: 34
                )

                Text(type.label)
                    .font(.subheadline)
                    .foregroundStyle(.primary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .tint(type.settingsColor)
        .padding(.vertical, 10)
    }
}

private struct SettingsCard<Content: View>: View {
    let title: String
    let subtitle: String
    let systemImage: String
    let color: Color
    let content: Content

    init(
        title: String,
        subtitle: String,
        systemImage: String,
        color: Color,
        @ViewBuilder content: () -> Content
    ) {
        self.title = title
        self.subtitle = subtitle
        self.systemImage = systemImage
        self.color = color
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .top, spacing: 12) {
                SettingsIconBadge(systemImage: systemImage, color: color, size: 38)

                VStack(alignment: .leading, spacing: 3) {
                    Text(title)
                        .font(.headline)
                        .foregroundStyle(.primary)
                    Text(subtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Spacer(minLength: 0)
            }

            content
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .healthCardStyle(padding: 14)
    }
}

private struct SettingsSummaryTile: View {
    let title: String
    let value: String
    let systemImage: String
    let color: Color

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            SettingsIconBadge(systemImage: systemImage, color: color, size: 30)

            VStack(alignment: .leading, spacing: 2) {
                Text(value)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(2)
                    .minimumScaleFactor(0.85)

                Text(title)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
        .frame(maxWidth: .infinity, minHeight: 96, alignment: .leading)
        .healthCardStyle(padding: 14)
    }
}

private struct SettingsIconBadge: View {
    let systemImage: String
    let color: Color
    let size: CGFloat

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: min(size * 0.28, 10), style: .continuous)
                .fill(color.opacity(0.12))
                .frame(width: size, height: size)

            Image(systemName: systemImage)
                .font(.system(size: size * 0.43, weight: .semibold))
                .foregroundStyle(color)
                .symbolRenderingMode(.hierarchical)
        }
    }
}

private struct SettingsDivider: View {
    var body: some View {
        Rectangle()
            .fill(Color(uiColor: .separator).opacity(0.35))
            .frame(height: 0.5)
    }
}

private struct SettingsPickerRow<PickerContent: View>: View {
    let title: String
    let detail: String
    let systemImage: String
    let color: Color
    let picker: PickerContent

    init(
        title: String,
        detail: String,
        systemImage: String,
        color: Color,
        @ViewBuilder picker: () -> PickerContent
    ) {
        self.title = title
        self.detail = detail
        self.systemImage = systemImage
        self.color = color
        self.picker = picker()
    }

    var body: some View {
        HStack(spacing: 12) {
            SettingsIconBadge(systemImage: systemImage, color: color, size: 34)

            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Text(detail)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer(minLength: 8)

            picker
        }
    }
}

private struct SettingsInputRow<Field: View>: View {
    let title: String
    let systemImage: String
    let color: Color
    let field: Field

    init(
        title: String,
        systemImage: String,
        color: Color,
        @ViewBuilder field: () -> Field
    ) {
        self.title = title
        self.systemImage = systemImage
        self.color = color
        self.field = field()
    }

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            SettingsIconBadge(systemImage: systemImage, color: color, size: 34)

            VStack(alignment: .leading, spacing: 6) {
                Text(title)
                    .font(.caption)
                    .foregroundStyle(.secondary)

                field
                    .font(.subheadline)
                    .padding(.vertical, 8)
                    .padding(.horizontal, 10)
                    .background(Color.primary.opacity(0.04))
                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            }
        }
    }
}

private struct SettingsInfoBanner: View {
    let text: String
    let systemImage: String
    let color: Color

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: systemImage)
                .font(.caption.weight(.semibold))
                .foregroundStyle(color)
                .padding(.top, 1)

            Text(text)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(color.opacity(0.08))
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
    }
}

private struct SettingsCopyBlock: View {
    let title: String
    let value: String
    var lineLimit = 2

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)

            Text(value)
                .font(.caption.monospaced())
                .foregroundStyle(.primary)
                .lineLimit(lineLimit)
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.primary.opacity(0.04))
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
    }
}

private struct SettingsActionButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled

    let color: Color
    let filled: Bool

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.subheadline.weight(.semibold))
            .lineLimit(1)
            .minimumScaleFactor(0.82)
            .padding(.vertical, 11)
            .padding(.horizontal, 12)
            .frame(maxWidth: .infinity)
            .foregroundStyle(filled ? Color.white : color)
            .background(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(filled ? color : color.opacity(0.12))
            )
            .opacity(isEnabled ? (configuration.isPressed ? 0.78 : 1) : 0.45)
            .scaleEffect(configuration.isPressed ? 0.98 : 1)
            .animation(
                .spring(response: 0.25, dampingFraction: 0.8),
                value: configuration.isPressed
            )
    }
}

private extension HealthMetricCategory {
    var settingsIcon: String {
        switch self {
        case .bodyMeasurements:
            "figure.arms.open"
        case .activity:
            "figure.run"
        case .heart:
            "heart.text.square.fill"
        case .mobility:
            "figure.walk.motion"
        case .nutrition:
            "fork.knife"
        case .hearingEnvironment:
            "ear.and.waveform"
        case .clinical:
            "cross.case.fill"
        case .respiratory:
            "lungs.fill"
        case .sleepMindfulness:
            "moon.zzz.fill"
        case .reproductiveHealth:
            "calendar.badge.heart"
        case .symptomsEvents:
            "list.bullet.clipboard.fill"
        }
    }

    var settingsColor: Color {
        switch self {
        case .bodyMeasurements:
            .teal
        case .activity:
            HealthSyncTheme.warningOrange
        case .heart:
            HealthSyncTheme.primaryRed
        case .mobility:
            HealthSyncTheme.primaryBlue
        case .nutrition:
            .green
        case .hearingEnvironment:
            .indigo
        case .clinical:
            .purple
        case .respiratory:
            .cyan
        case .sleepMindfulness:
            .blue
        case .reproductiveHealth:
            HealthSyncTheme.primaryPink
        case .symptomsEvents:
            .secondary
        }
    }

    func selectedCount(from selectedTypes: Set<HealthDataType>) -> Int {
        types.filter { selectedTypes.contains($0) }.count
    }
}

private extension HealthDataType {
    var settingsIcon: String {
        switch self {
        case .stepCount: "figure.walk"
        case .heartRate: "heart.fill"
        case .restingHeartRate: "heart.text.square"
        case .hrvSDNN: "waveform.path.ecg"
        case .activeEnergy: "flame.fill"
        case .basalEnergy: "bolt.fill"
        case .bodyMass: "scalemass.fill"
        case .bodyFatPercentage: "percent"
        case .dietaryEnergy: "fork.knife"
        case .dietaryProtein: "fish.fill"
        case .dietaryCarbohydrates: "leaf.fill"
        case .dietaryFat: "drop.fill"
        case .water: "drop.bubble.fill"
        case .sleepAnalysis: "moon.fill"
        case .workouts: "figure.run"
        default:
            switch kind {
            case .quantity:
                rawValue.hasPrefix("dietary_") ? "fork.knife" : "waveform.path.ecg.rectangle"
            case .category:
                "tag.fill"
            case .workout:
                "figure.run"
            }
        }
    }

    var settingsColor: Color {
        switch self {
        case .stepCount: HealthSyncTheme.primaryBlue
        case .heartRate: HealthSyncTheme.primaryRed
        case .restingHeartRate: HealthSyncTheme.primaryPink
        case .hrvSDNN: .purple
        case .activeEnergy: HealthSyncTheme.warningOrange
        case .basalEnergy: .orange
        case .bodyMass: .teal
        case .bodyFatPercentage: .indigo
        case .dietaryEnergy: .green
        case .dietaryProtein: .orange
        case .dietaryCarbohydrates: .yellow
        case .dietaryFat: .red
        case .water: .blue
        case .sleepAnalysis: .indigo
        case .workouts: .green
        default:
            switch kind {
            case .quantity:
                rawValue.hasPrefix("dietary_") ? .green : HealthSyncTheme.primaryBlue
            case .category:
                .purple
            case .workout:
                .green
            }
        }
    }
}

private extension HostedStorageFeedbackKind {
    var color: Color {
        switch self {
        case .none, .info:
            .secondary
        case .success:
            HealthSyncTheme.successGreen
        case .error:
            HealthSyncTheme.primaryRed
        }
    }
}

private struct SupportDevelopmentSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var didCopyAddress = false

    let prompt: SupportDevelopmentPrompt

    var body: some View {
        NavigationStack {
            ZStack {
                HealthSyncTheme.backgroundGradient
                    .ignoresSafeArea()
                
                VStack(spacing: 24) {
                    headerIcon
                    
                    Text(prompt.message)
                        .font(.body)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 16)
                    
                    addressCard
                    
                    Spacer()
                }
                .padding(24)
            }
            .navigationTitle("Support HealthSync")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") {
                        dismiss()
                    }
                    .font(.body.weight(.semibold))
                }
            }
        }
    }

    private var headerIcon: some View {
        ZStack {
            Circle()
                .fill(HealthSyncTheme.primaryRed.opacity(0.1))
                .frame(width: 72, height: 72)
            Image(systemName: "heart.fill")
                .font(.system(size: 32, weight: .semibold))
                .foregroundStyle(HealthSyncTheme.primaryRed)
        }
        .padding(.top, 16)
    }

    private var addressCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Zcash Address")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            
            Button {
                copyZcashAddress()
            } label: {
                VStack(alignment: .leading, spacing: 10) {
                    Text(prompt.zcashAddress)
                        .font(.caption.monospaced())
                        .foregroundStyle(.primary)
                        .multilineTextAlignment(.leading)
                        .lineLimit(8)
                        .minimumScaleFactor(0.8)
                        .padding(12)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color.primary.opacity(0.04))
                        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                    
                    copyStatus
                }
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("copy-zcash-address-button")
        }
        .healthCardStyle(padding: 16)
    }

    private var copyStatus: some View {
        HStack {
            Image(systemName: didCopyAddress ? "checkmark.circle.fill" : "doc.on.doc")
                .font(.subheadline.weight(.semibold))
            Text(didCopyAddress ? "Address Copied" : "Tap to Copy Wallet Address")
                .font(.subheadline.weight(.semibold))
        }
        .foregroundStyle(
            didCopyAddress ? HealthSyncTheme.successGreen : HealthSyncTheme.primaryBlue
        )
        .padding(.leading, 2)
    }

    private func copyZcashAddress() {
        UIPasteboard.general.string = prompt.zcashAddress

        withAnimation {
            didCopyAddress = true
        }
    }
}
