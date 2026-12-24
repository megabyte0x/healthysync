import SwiftUI

struct WhatLeavesView: View {
    @EnvironmentObject private var appState: AppState
    @EnvironmentObject private var navigator: AppNavigator
    @State private var failure: String?

    private var isSettingUp: Bool { appState.shouldShowOnboarding }
    private var selectedTypes: Set<HealthDataType> { appState.settings.selectedTypes }

    var body: some View {
        HealthPage {
            if isSettingUp {
                SetupProgress(current: .whatLeaves, done: [.howOften, .whereItGoes])
            }
            HealthHeadline(title: "What should leave this iPhone?", detail: selectionSummary)
                .accessibilityIdentifier("health-data-summary")
        } content: {
            HealthSection { presets }
            HealthSection(title: "Or pick by category") { categories }
            if selectedTypes.contains(.workouts) {
                HealthSection(title: "Workout routes") { routes }
            }
        } footer: {
            footer
        }
        .healthScreenTitle("What leaves")
    }

    private var selectionSummary: String {
        let count = selectedTypes.count
        // A set of enum cases can never hold more elements than the enum has cases.
        assert(count <= HealthDataType.allCases.count, "Selected more types than exist.")
        guard count > 0 else {
            return isSettingUp
                ? "Pick at least one type to continue."
                : "Nothing is selected, so no new records leave this iPhone."
        }
        let name = HealthDataPreset.matching(selectedTypes)?.title ?? "Your own mix"
        return "\(name): \(count) of \(HealthDataType.allCases.count) types."
    }

    private var presets: some View {
        HealthRowGroup {
            ForEach(HealthDataPreset.allCases) { preset in
                if preset != HealthDataPreset.allCases.first { HealthRowDivider() }
                HealthChoiceRow(
                    title: preset.title, detail: preset.summary, value: "\(preset.types.count)",
                    isSelected: HealthDataPreset.matching(selectedTypes) == preset
                ) { appState.settings.selectedTypes = preset.types }
                .accessibilityIdentifier("health-data-preset-\(preset.rawValue)")
            }
            // Setup needs at least one type; later, none is the way to stop everything at once.
            if !isSettingUp {
                HealthRowDivider()
                HealthChoiceRow(
                    title: "None", detail: "Stops new records from leaving", value: "0",
                    isSelected: selectedTypes.isEmpty
                ) { appState.settings.selectedTypes = [] }
                .accessibilityIdentifier("health-data-preset-none")
            }
        }
    }

    private var categories: some View {
        HealthRowGroup {
            ForEach(HealthMetricCategory.allCases) { category in
                if category != HealthMetricCategory.allCases.first { HealthRowDivider() }
                NavigationLink(value: AppRoute.category(category)) {
                    HealthRow(
                        title: category.title, detail: category.subtitle,
                        value: category.selectionLabel(from: selectedTypes)
                    )
                }
                .buttonStyle(.plain)
            }
        }
    }

    @ViewBuilder
    private var routes: some View {
        if appState.settings.storageMode == .customBackend {
            HealthRowGroup {
                HealthToggleRow(
                    title: "Include GPS routes",
                    detail: "Routes can show your home and places you visit often. "
                        + "Off unless you turn it on.",
                    isOn: $appState.settings.includeWorkoutRoutes
                )
            }
        } else {
            HealthNotice(
                kind: .plain,
                message: "GPS routes only go to your own server. "
                    + "HealthSync storage never asks for them.",
                icon: "lock"
            )
        }
    }

    @ViewBuilder
    private var footer: some View {
        if isSettingUp || appState.hasUnsavedHealthSelection {
            HealthFooter {
                if let failure {
                    HealthNotice(kind: .failure, message: failure)
                        .accessibilityIdentifier("health-action-feedback")
                }
                Button { Task { await save() } } label: {
                    HealthBusyLabel(
                        title: saveTitle, busyTitle: isSettingUp ? "Setting up…" : "Saving…",
                        isBusy: appState.isBusy && !appState.canStopSync
                    )
                }
                .buttonStyle(.health)
                .disabled(!canSave)
                .accessibilityIdentifier(
                    isSettingUp
                        ? "onboarding-allow-health-access-button"
                        : "health-data-save-selection-button"
                )
            }
        }
    }

    private var saveTitle: String {
        if isSettingUp { return "Continue" }
        return selectedTypes.isEmpty ? "Save" : "Save and allow access"
    }

    /// A sync that can be stopped is stopped by the save. An empty selection can be saved only
    /// after setup, to stop everything from leaving.
    private var canSave: Bool {
        if appState.isSavingSettings { return false }
        if appState.isBusy && !appState.canStopSync { return false }
        if selectedTypes.isEmpty { return !isSettingUp }
        return true
    }

    private func save() async {
        let wasSettingUp = isSettingUp
        failure = nil
        await appState.connectAppleHealth()
        if appState.actionFeedback?.kind == .error { failure = appState.actionFeedback?.message }
        if wasSettingUp && !appState.shouldShowOnboarding { navigator.finishSetup() }
    }
}

/// One category with a switch for each of its types.
struct HealthCategoryView: View {
    @EnvironmentObject private var appState: AppState

    let category: HealthMetricCategory

    private var selectedTypes: Set<HealthDataType> { appState.settings.selectedTypes }

    var body: some View {
        HealthPage {
            HealthHeadline(
                title: category.title,
                detail: "\(category.selectionLabel(from: selectedTypes)) selected. "
                    + category.subtitle
            )
        } content: {
            HealthSection {
                HStack(spacing: 9) {
                    Button("Select all") { setAll(enabled: true) }
                        .buttonStyle(.health)
                    Button("Clear") { setAll(enabled: false) }
                        .buttonStyle(.health(.outline))
                }
                HealthRowGroup {
                    ForEach(category.types) { type in
                        if type != category.types.first { HealthRowDivider() }
                        HealthToggleRow(title: type.label, isOn: Binding(
                            get: { selectedTypes.contains(type) },
                            set: { appState.set(type: type, enabled: $0) }
                        ))
                    }
                }
            }
        } footer: {
            if !appState.shouldShowOnboarding && appState.hasUnsavedHealthSelection {
                HealthFooter {
                    Text("Go back to What leaves to save your changes.")
                        .font(.subheadline)
                        .foregroundStyle(HealthPalette.dim)
                }
            }
        }
        .healthScreenTitle(category.title)
    }

    private func setAll(enabled: Bool) {
        for type in category.types {
            appState.set(type: type, enabled: enabled)
        }
    }
}

extension HealthMetricCategory {
    func selectionLabel(from selectedTypes: Set<HealthDataType>) -> String {
        let types = types
        let count = types.filter(selectedTypes.contains).count
        assert(count <= types.count, "A category holds at most all of its own types.")
        return "\(count) of \(types.count)"
    }
}
