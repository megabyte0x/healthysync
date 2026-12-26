import SwiftUI

/// The first screen, and the stack that the setup screens open on.
struct WelcomeView: View {
    @EnvironmentObject private var appState: AppState
    @EnvironmentObject private var navigator: AppNavigator

    var body: some View {
        NavigationStack(path: $navigator.setupPath) {
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    WelcomePicture()
                    HealthHeadline(
                        title: "Your health data, sent where you choose",
                        detail: "HealthSync reads the Apple Health types you pick and sends them "
                            + "to your own server or to storage we run."
                    )
                    HealthPoints(
                        points: [
                            "Nothing leaves your iPhone until you choose where it goes",
                            "Read only. It never writes to Apple Health"
                        ],
                        icon: "lock"
                    )
                    .padding(.horizontal, 20)
                    .padding(.bottom, 20)
                }
                .foregroundStyle(HealthField.sent.ink)
            }
            .background(HealthField.sent.background, ignoresSafeAreaEdges: .all)
            .environment(\.healthField, .sent)
            .safeAreaInset(edge: .bottom, spacing: 0) { footer }
            .toolbar(.hidden, for: .navigationBar)
            .navigationTitle("Welcome")
            .navigationDestination(for: AppRoute.self) { $0.screen }
        }
    }

    private var footer: some View {
        HealthFooter(field: .sent) {
            // A store that can't be opened is the one problem that setup can meet this early.
            if let error = appState.lastError, navigator.setupPath.isEmpty {
                HealthNotice(kind: .failure, message: error)
            }
            Button("Choose where it goes") {
                navigator.push(.destination, isSettingUp: true)
            }
            .buttonStyle(.health)
            .disabled(appState.isBusy)
            .accessibilityIdentifier("onboarding-continue-button")
        }
    }
}
