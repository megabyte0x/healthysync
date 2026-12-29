import SwiftUI

struct PlansView: View {
    @Environment(\.openURL) private var openURL
    @EnvironmentObject private var appState: AppState
    @EnvironmentObject private var navigator: AppNavigator
    @EnvironmentObject private var catalog: HostedPlanCatalog
    @State private var plan = HostedBillingPlanSlug.hostedYearly

    private var isSettingUp: Bool { appState.shouldShowOnboarding }

    /// A purchase saves the destination, so work that can't be stopped has to finish first.
    private var isBlocked: Bool {
        if appState.isBillingBusy || appState.isSavingSettings { return true }
        return appState.isBusy && !appState.canStopSync
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                HealthHeadline(
                    title: "HealthSync Plus keeps your data for you",
                    detail: "A private workspace we run, so there is no server to set up. "
                        + "Your own server stays free."
                )
                planChoice
                if appState.settings.storageMode == .customBackend {
                    planNotice(HealthNotice(
                        kind: .plain, message: DestinationCopy.planMovesUploads
                    ))
                }
                feedback
                buttons
                explanation
            }
            .foregroundStyle(HealthField.plus.ink)
        }
        .background(HealthField.plus.background, ignoresSafeAreaEdges: .all)
        .environment(\.healthField, .plus)
        .toolbarBackground(HealthField.plus.background, for: .navigationBar)
        .toolbarColorScheme(.dark, for: .navigationBar)
        .tint(HealthField.plus.ink)
        .navigationBarTitleDisplayMode(.inline)
        .healthScreenTitle("Plans")
        .navigationBarBackButtonHidden(appState.isBillingBusy)
        .task { await catalog.load() }
        .onAppear { clearMessages() }
        .onDisappear { clearMessages() }
    }

    private var planChoice: some View {
        VStack(spacing: 10) {
            PlanOption(
                title: "Yearly", detail: yearlyDetail,
                price: catalog.price(of: .hostedYearly), unit: "year",
                isSelected: plan == .hostedYearly
            ) { plan = .hostedYearly }
            .accessibilityIdentifier("onboarding-hosted-plan-hosted_yearly")
            PlanOption(
                title: "Monthly", detail: "Billed every month",
                price: catalog.price(of: .hostedMonthly), unit: "month",
                isSelected: plan == .hostedMonthly
            ) { plan = .hostedMonthly }
            .accessibilityIdentifier("onboarding-hosted-plan-hosted_monthly")
        }
        .disabled(isBlocked)
        .padding(.horizontal, 20)
        .padding(.bottom, 14)
    }

    private var yearlyDetail: String {
        catalog.savingPercent.map { "\($0)% less than monthly" } ?? "Billed once a year"
    }

    @ViewBuilder
    private var feedback: some View {
        if !appState.isBillingBusy {
            if let feedback = appState.billingFeedback {
                planNotice(HealthNotice(feedback: feedback))
                    .accessibilityIdentifier("plans-feedback")
            } else if let message = appState.lastError {
                planNotice(HealthNotice(kind: .failure, message: message))
            }
        }
    }

    private func planNotice(_ notice: HealthNotice) -> some View {
        notice
            .padding(.horizontal, 20)
            .padding(.bottom, 10)
    }

    private var buttons: some View {
        VStack(spacing: 9) {
            switch catalog.layout {
            case .webFirst:
                webButton(kind: .primary)
                appleButton(kind: .outline)
            case .appleFirstWithLink:
                appleButton(kind: .primary)
                webButton(kind: .primary)
            case .appleOnly:
                appleButton(kind: .primary)
            }
        }
        .padding(.horizontal, 20)
        .padding(.bottom, 14)
    }

    private func webButton(kind: HealthButtonStyle.Kind) -> some View {
        Button { openURL(HealthSyncLinks.webPlans) } label: {
            Label("Continue on healthysync.app", systemImage: "arrow.up.right")
        }
        .buttonStyle(.health(kind))
        .disabled(isBlocked)
        .accessibilityHint("Opens the website in your browser")
        .accessibilityIdentifier("plans-web-checkout")
    }

    private func appleButton(kind: HealthButtonStyle.Kind) -> some View {
        Button {
            Task {
                guard await appState.subscribeToPlus(plan: plan) else { return }
                navigator.planTurnedOn(isSettingUp: isSettingUp)
            }
        } label: {
            HealthBusyLabel(
                title: "Subscribe with Apple", busyTitle: "One moment…",
                isBusy: appState.isBillingBusy
            )
        }
        .buttonStyle(.health(kind))
        .disabled(isBlocked)
        .accessibilityIdentifier("onboarding-create-hosted-storage")
    }

    private var explanation: some View {
        VStack(alignment: .leading, spacing: 12) {
            HealthPoints(points: [
                "Private storage on Cloudflare in the United States",
                "A read-only address your agents and tools can read, with daily summaries",
                "Every data type, background sync and older history"
            ])
            VStack(alignment: .leading, spacing: 0) {
                Text(renewal).fixedSize(horizontal: false, vertical: true)
                legalLinks
            }
            .font(.footnote)
            Text("Already have a plan? Open your purchase link on this iPhone.")
                .font(.footnote)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("plans-existing-purchase")
            Button("Restore Apple purchases") {
                Task {
                    guard await appState.restorePlus() else { return }
                    navigator.planTurnedOn(isSettingUp: isSettingUp)
                }
            }
            .buttonStyle(.health(.text))
            .disabled(isBlocked)
            .accessibilityIdentifier("onboarding-hosted-restore-purchases")
        }
        .padding(.horizontal, 20)
        .padding(.bottom, 26)
    }

    private var renewal: String {
        (catalog.layout.showsWebLink ? "Prices on the website follow your country. " : "")
            + "Renews until you cancel."
    }

    /// Links of their own, because a link inside a sentence is only as tall as its text, which
    /// is too small to touch. Side by side where they fit, and one under the other in large text.
    private var legalLinks: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 24) { legalLinkItems }
            VStack(alignment: .leading, spacing: 0) { legalLinkItems }
        }
    }

    @ViewBuilder private var legalLinkItems: some View {
        if let termsOfUse = HealthSyncLinks.termsOfUse {
            legalLink("Terms of use", to: termsOfUse)
        }
        legalLink("Privacy policy", to: HealthSyncLinks.privacyPolicy)
    }

    private func legalLink(_ title: String, to url: URL) -> some View {
        Link(destination: url) {
            Text(title)
                .underline()
                .frame(minHeight: 44)
                .contentShape(Rectangle())
        }
        .foregroundStyle(HealthField.plus.ink)
    }

    /// Messages of another screen don't belong here, and these don't belong on another one.
    private func clearMessages() {
        guard !appState.isBillingBusy else { return }
        appState.billingFeedback = nil
        appState.lastError = nil
    }
}

private struct PlanOption: View {
    @Environment(\.dynamicTypeSize) private var typeSize

    let title: String
    let detail: String
    let price: String
    let unit: String
    let isSelected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 12) {
                HealthRadioMark(isSelected: isSelected)
                textLayout {
                    names
                        .frame(maxWidth: .infinity, alignment: .leading)
                    priceText
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 14)
            .overlay {
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .strokeBorder(
                        isSelected ? HealthField.plus.line : HealthField.plus.ink.opacity(0.4),
                        lineWidth: isSelected ? 4 : 2
                    )
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(title), \(price) a \(unit), \(detail)")
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
    }

    /// The price stands beside the name, and under it at the accessibility sizes.
    private var textLayout: AnyLayout {
        typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4))
            : AnyLayout(HStackLayout(spacing: 8))
    }

    private var names: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .font(.healthStop)
            Text(detail)
                .font(.footnote)
        }
        .multilineTextAlignment(.leading)
        .fixedSize(horizontal: false, vertical: true)
    }

    /// At the accessibility sizes the unit stands under the price. A long price then shrinks to
    /// fit, because one that breaks over two lines is hard to read.
    private var priceText: some View {
        priceLayout {
            Text(price)
                .font(.healthPrice)
                .minimumScaleFactor(0.5)
            Text("/\(unit)")
                .font(.footnote)
        }
        .lineLimit(1)
        .fixedSize(horizontal: !typeSize.isAccessibilitySize, vertical: true)
    }

    private var priceLayout: AnyLayout {
        typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 0))
            : AnyLayout(HStackLayout(alignment: .firstTextBaseline, spacing: 1))
    }
}
