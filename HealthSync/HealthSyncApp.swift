import SwiftUI

/// Owns the app state so launch work starts in `didFinishLaunching`, before any scene exists.
/// HealthKit can relaunch the app in the background to deliver observer updates; Apple requires
/// observer queries to be set up during launch, which a SwiftUI view `.task` does not guarantee.
final class HealthSyncAppDelegate: NSObject, UIApplicationDelegate {
    let appState = AppState.shared

    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        Task { await appState.bootstrap() }
        #if HEALTHSYNC_DEVICE_CHECKS
        DeviceCheckHooks.runIfRequested(appState)
        #endif
        return true
    }
}

@main
struct HealthSyncApp: App {
    @UIApplicationDelegateAdaptor(HealthSyncAppDelegate.self) private var appDelegate

    var body: some Scene {
        WindowGroup {
            ContentRootView()
                .environmentObject(appDelegate.appState)
                .task {
                    await appDelegate.appState.bootstrap()
                }
        }
        .backgroundTask(.appRefresh(BackgroundSyncScheduler.taskIdentifier)) {
            await appDelegate.appState.performBackgroundSync()
        }
    }
}

/// Shows the app and tells the app state when the scene comes and goes.
struct ContentRootView: View {
    @EnvironmentObject private var appState: AppState
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var navigator = AppNavigator()
    @StateObject private var catalog = HostedPlanCatalog()

    var body: some View {
        AppShell()
            .environmentObject(navigator)
            .environmentObject(catalog)
            .onOpenURL { url in
                guard let purchase = WebPurchase(url: url) else { return }
                Task {
                    // Only the saved settings say whether this iPhone is still being set up.
                    await appState.bootstrap()
                    navigator.openWebPurchase(
                        purchase, isSettingUp: appState.shouldShowOnboarding
                    )
                }
            }
            .onChange(of: scenePhase, initial: true) { _, newPhase in
                appState.setScenePhase(newPhase)
                switch newPhase {
                case .active:
                    Task {
                        await appState.sceneDidBecomeActive()
                    }
                case .background:
                    appState.sceneDidEnterBackground()
                case .inactive:
                    break
                @unknown default:
                    break
                }
            }
    }
}

/// Setup until it is done, and the three tabs after that.
struct AppShell: View {
    @EnvironmentObject private var appState: AppState
    @EnvironmentObject private var navigator: AppNavigator

    var body: some View {
        if appState.shouldShowOnboarding {
            WelcomeView()
        } else {
            TabView(selection: $navigator.tab) {
                HomeView()
                    .tabItem { Label("Home", systemImage: "waveform.path.ecg") }
                    .tag(AppTab.home)
                ActivityView()
                    .tabItem { Label("Activity", systemImage: "list.bullet") }
                    .tag(AppTab.activity)
                SettingsView()
                    .tabItem { Label("Settings", systemImage: "gearshape") }
                    .tag(AppTab.settings)
            }
            .tint(HealthPalette.button)
        }
    }
}
