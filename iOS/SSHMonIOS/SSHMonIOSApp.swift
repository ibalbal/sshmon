import SwiftUI
import SSHMonShared

@main
struct SSHMonIOSApp: App {
    @UIApplicationDelegateAdaptor(PushNotificationCoordinator.self) private var appDelegate
    @StateObject private var model = MobileAppModel()
    @Environment(\.scenePhase) private var scenePhase

    init() {
        let tabAppearance = UITabBarAppearance()
        tabAppearance.configureWithOpaqueBackground()
        tabAppearance.backgroundColor = UIColor(red: 0.065, green: 0.078, blue: 0.092, alpha: 0.98)
        UITabBar.appearance().standardAppearance = tabAppearance
        UITabBar.appearance().scrollEdgeAppearance = tabAppearance

        let navAppearance = UINavigationBarAppearance()
        navAppearance.configureWithOpaqueBackground()
        navAppearance.backgroundColor = UIColor(red: 0.055, green: 0.067, blue: 0.078, alpha: 0.96)
        navAppearance.titleTextAttributes = [.foregroundColor: UIColor.white]
        navAppearance.largeTitleTextAttributes = [.foregroundColor: UIColor.white]
        UINavigationBar.appearance().standardAppearance = navAppearance
        UINavigationBar.appearance().scrollEdgeAppearance = navAppearance
    }

    var body: some Scene {
        WindowGroup {
            TabView(selection: $model.selectedTab) {
                FleetDashboardView()
                    .environmentObject(model)
                    .tabItem {
                        Label("看板", systemImage: "gauge.with.dots.needle.33percent")
                    }
                    .tag(MobileTab.dashboard)

                MobileTerminalWorkspaceView()
                    .environmentObject(model)
                    .tabItem {
                        Label("终端", systemImage: "terminal.fill")
                    }
                    .tag(MobileTab.terminal)

                MobileAlertsView()
                    .environmentObject(model)
                    .tabItem {
                        Label("告警", systemImage: "bell.badge.waveform.fill")
                    }
                    .tag(MobileTab.alerts)

                MobileSettingsView()
                    .environmentObject(model)
                    .tabItem {
                        Label("协同与设置", systemImage: "applewatch.radiowaves.left.and.right")
                    }
                    .tag(MobileTab.settings)
            }
            .tint(MobilePalette.mint)
            .preferredColorScheme(.dark)
            .onChange(of: scenePhase) { _, newPhase in
                model.setSceneActive(newPhase == .active)
            }
            .onOpenURL { url in
                model.handleIncomingURL(url)
            }
        }
    }
}
