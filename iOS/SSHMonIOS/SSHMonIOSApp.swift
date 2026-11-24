import SwiftUI
import UIKit
import SSHMonShared

@main
struct SSHMonIOSApp: App {
    @UIApplicationDelegateAdaptor(PushNotificationCoordinator.self) private var appDelegate
    @StateObject private var model = MobileAppModel()
    @Environment(\.scenePhase) private var scenePhase

    init() {
        let tabAppearance = UITabBarAppearance()
        tabAppearance.configureWithDefaultBackground()
        UITabBar.appearance().standardAppearance = tabAppearance
        UITabBar.appearance().scrollEdgeAppearance = tabAppearance

        let navAppearance = UINavigationBarAppearance()
        navAppearance.configureWithDefaultBackground()
        UINavigationBar.appearance().standardAppearance = navAppearance
        UINavigationBar.appearance().scrollEdgeAppearance = navAppearance
    }

    var body: some Scene {
        WindowGroup {
            TabView(selection: $model.selectedTab) {
                FleetDashboardView()
                    .environmentObject(model)
                    .tabItem {
                        Label("服务器", systemImage: "server.rack")
                    }
                    .tag(MobileTab.dashboard)

                MobileTerminalWorkspaceView()
                    .environmentObject(model)
                    .tabItem {
                        Label("终端", systemImage: "terminal")
                    }
                    .tag(MobileTab.terminal)

                MobileAlertsView()
                    .environmentObject(model)
                    .tabItem {
                        Label("告警", systemImage: "bell")
                    }
                    .badge(model.triggeredAlertCount)
                    .tag(MobileTab.alerts)

                MobileSettingsView()
                    .environmentObject(model)
                    .tabItem {
                        Label("设置", systemImage: "gearshape")
                    }
                    .tag(MobileTab.settings)
            }
            .tint(MobilePalette.pulse)
            .preferredColorScheme(model.appearanceMode.colorScheme)
            .fullScreenCover(isPresented: $model.isPresentingTerminal) {
                MobileFullScreenTerminalView()
                    .environmentObject(model)
                    .preferredColorScheme(model.appearanceMode.colorScheme)
            }
            .onChange(of: scenePhase) { _, newPhase in
                model.setSceneActive(newPhase == .active)
            }
            .onOpenURL { url in
                model.handleIncomingURL(url)
            }
        }
    }
}
