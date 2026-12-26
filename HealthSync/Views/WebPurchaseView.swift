import SwiftUI

/// A plan bought on the website, as the website's link hands it to the app.
///
/// The link is `com.megabyte0x.healthsync://plus?purchase=<code>`. The code comes from the payment
/// provider, and the server checks it before anything turns on.
struct WebPurchase: Hashable {
    static let scheme = "com.megabyte0x.healthsync"
    private static let host = "plus"
    private static let codeName = "purchase"
    /// The server refuses longer codes too.
    private static let codeCharactersMax = 256

    let code: String

    /// `nil` for every link that doesn't carry a purchase. Any app or page can open a link.
    init?(url: URL) {
        guard url.scheme?.lowercased() == Self.scheme, url.host?.lowercased() == Self.host else {
            return nil
        }
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        let codes = items.filter { $0.name == Self.codeName }.compactMap(\.value)
        guard codes.count == 1, let code = codes.first else { return nil }
        guard !code.isEmpty, code.count <= Self.codeCharactersMax else { return nil }
        guard code.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || "-_".contains($0)) })
        else { return nil }
        self.code = code
    }
}

/// Turns on a plan that was bought on the website. The website's link opens this screen.
struct WebPurchaseView: View {
    @EnvironmentObject private var appState: AppState
    @EnvironmentObject private var navigator: AppNavigator
    @State private var hasStarted = false
    @State private var failure: String?

    let purchase: WebPurchase

    private var isSettingUp: Bool { appState.shouldShowOnboarding }

    private var isBlocked: Bool {
        if appState.isBillingBusy || appState.isSavingSettings { return true }
        return appState.isBusy && !appState.canStopSync
    }

    /// The plan moves uploads away from someone's own server, so a link alone can't do that.
    private var movesUploads: Bool { appState.settings.storageMode == .customBackend }

    var body: some View {
        HealthPage {
            HealthHeadline(
                title: "Turn on your HealthSync Plus",
                detail: "Your purchase turns on HealthSync storage for this iPhone."
            )
        } content: {
            HealthSection {
                if movesUploads {
                    HealthNotice(kind: .plain, message: DestinationCopy.planMovesUploads)
                }
                if let failure {
                    HealthNotice(kind: .failure, message: failure)
                        .accessibilityIdentifier("web-purchase-failure")
                }
                Button { Task { await turnOn() } } label: {
                    HealthBusyLabel(
                        title: failure == nil ? "Turn on Plus" : "Try again",
                        busyTitle: "Turning on Plus…", isBusy: appState.isBillingBusy
                    )
                }
                .buttonStyle(.health)
                .disabled(isBlocked)
                .accessibilityIdentifier("web-purchase-turn-on")
                HealthFinePrint(
                    text: "A purchase works for one storage. "
                        + "If you don’t have storage yet, this makes it."
                )
            }
        }
        .healthScreenTitle("HealthSync Plus")
        .navigationBarBackButtonHidden(appState.isBillingBusy)
        .onChange(of: isBlocked, initial: true) { startOnce() }
        .onDisappear { if failure != nil { appState.lastError = nil } }
    }

    /// Opening the link is the person's request, so the plan turns on without another tap.
    /// The work has a task of its own, because it makes `isBlocked` change while it runs.
    private func startOnce() {
        guard !hasStarted, !isBlocked, !movesUploads else { return }
        // Pictures and tests show the screen without a server.
        guard !appState.isSyntheticDiagnosticsFixture else { return }
        hasStarted = true
        Task { await turnOn() }
    }

    private func turnOn() async {
        failure = nil
        if await appState.turnOnWebPurchase(purchase) {
            navigator.planTurnedOn(isSettingUp: isSettingUp)
        } else {
            failure = appState.lastError ?? "Plus could not be turned on. Try again."
        }
    }
}
