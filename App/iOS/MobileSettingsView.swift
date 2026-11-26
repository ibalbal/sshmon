import SwiftUI
import UIKit
import UserNotifications
import SSHMonShared

/// Settings tab shell. Each section lives in its own child view under `App/iOS/Settings/`.
struct MobileSettingsView: View {
    @Environment(AuthStore.self) private var authStore
    private var push: PushNotificationCoordinator { .shared }

    var previewWatchState: WatchLinkState? = nil
    var previewWatchSyncedAt: Date? = nil
    var previewWatchSyncing: Bool = false

    @State private var showingReloginSheet = false
    @State private var showingAlertPolicySheet = false
    @State private var terminalFontSize: CGFloat = MobileTerminalFontStore.currentSize

    private var appVersionText: String {
        (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "0.7.0"
    }

    var body: some View {
        NavigationStack {
            ScrollView(showsIndicators: false) {
                VStack(alignment: .leading, spacing: 14) {
                    if let bundle = authStore.authBundle, WatchEndpoint.isInsecurePublicHTTP(bundle.serverUrl) {
                        MobileSettingsInsecureHTTPBanner {
                            showingReloginSheet = true
                        }
                        .staggeredAppear(index: 0)
                    }

                    MobileSettingsProfileCard()
                        .staggeredAppear(index: 0)

                    MobileSettingsDeviceAlertPair(
                        previewWatchState: previewWatchState,
                        previewWatchSyncedAt: previewWatchSyncedAt,
                        previewWatchSyncing: previewWatchSyncing,
                        onOpenAlertPolicy: { showingAlertPolicySheet = true }
                    )
                    .staggeredAppear(index: 1)

                    MobileSettingsSSHSecuritySection()
                        .staggeredAppear(index: 2)

                    MobileSettingsDisplayTerminalCard(terminalFontSize: $terminalFontSize)
                        .staggeredAppear(index: 3)

                    MobileSettingsAboutFooterLink(versionText: appVersionText)
                        .padding(.top, 4)
                        .padding(.bottom, 40)
                }
                .padding(.horizontal, MobileMetrics.horizontalPadding)
                .padding(.top, 8)
            }
            .background(MobilePalette.background.ignoresSafeArea())
            .navigationTitle("设置")
            .navigationBarTitleDisplayMode(.large)
            .task {
                terminalFontSize = MobileTerminalFontStore.currentSize
                await authStore.refreshTrustedHostKeys()
                await push.refreshAuthorizationStatus()
            }
            .sheet(isPresented: $showingReloginSheet) {
                CloudAccountSheet(reloginMode: true)
            }
            .sheet(isPresented: $showingAlertPolicySheet) {
                AlertPolicySheet()
            }
        }
    }
}
