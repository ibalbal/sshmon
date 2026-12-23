import SwiftUI
import UIKit
import UserNotifications
import SSHMonShared
import SSHMonCore

/// Settings tab shell. Each section lives in its own child view under `App/iOS/Settings/`.
struct MobileSettingsView: View {
    @Environment(MobileAppModel.self) private var model
    @Environment(AuthStore.self) private var authStore
    private var push: PushNotificationCoordinator { .shared }

    @State private var showingReloginSheet = false
    @State private var showingAlertPolicySheet = false
    @State private var showingTeamGovernanceSheet = false

    private var appVersionText: String {
        (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "0.7.0"
    }

    var body: some View {
        NavigationStack {
            ScrollView(showsIndicators: false) {
                VStack(alignment: .leading, spacing: 14) {
                    if let bundle = authStore.authBundle, HostSnapshotEndpoint.isInsecurePublicHTTP(bundle.serverUrl) {
                        MobileSettingsInsecureHTTPBanner {
                            showingReloginSheet = true
                        }
                        .staggeredAppear(index: 0)
                    }

                    MobileSettingsProfileCard()
                        .staggeredAppear(index: 0)

                    MobileSettingsPushAlertCard(onTap: { showingAlertPolicySheet = true })
                        .staggeredAppear(index: 1)

                    MobileSettingsAutoApprovalCard()
                        .staggeredAppear(index: 2)

                    MobileSettingsSSHSecuritySection()
                        .staggeredAppear(index: 3)

                    MobileSettingsDisplayTerminalCard(appearanceStore: model.terminalAppearanceStore)
                        .staggeredAppear(index: 4)

                    MobileSettingsSnippetSyncCard(service: model.snippetSync)
                        .staggeredAppear(index: 5)

                    MobileSettingsTeamGovernanceCard(onTap: { showingTeamGovernanceSheet = true })
                        .staggeredAppear(index: 6)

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
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        AirTTYConnectionPresentation.shared.openRequests()
                    } label: {
                        Label(AirTTYConnectionText.string("attention.requests"), systemImage: "person.crop.circle.badge.exclamationmark")
                            .frame(minWidth: 44, minHeight: 44)
                    }
                }
            }
            .task {
                await authStore.refreshTrustedHostKeys()
                await push.refreshAuthorizationStatus()
            }
            .sheet(isPresented: $showingReloginSheet) {
                CloudAccountSheet(reloginMode: true)
            }
            .sheet(isPresented: $showingAlertPolicySheet) {
                AlertPolicySheet()
            }
            .sheet(isPresented: $showingTeamGovernanceSheet) {
                MobileTeamGovernanceSheet()
            }
        }
    }
}
