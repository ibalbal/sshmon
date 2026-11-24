import SwiftUI
import UIKit
import UserNotifications
import SSHMonShared

struct MobileSettingsView: View {
    @EnvironmentObject private var model: MobileAppModel
    @ObservedObject private var watchSync = WatchLink.shared
    @ObservedObject private var push = PushNotificationCoordinator.shared

    @State private var showingAccountSheet = false
    @State private var showingRedeemSheet = false
    @State private var showingWatchSheet = false
    @State private var showingAlertPolicySheet = false

    var body: some View {
        NavigationStack {
            ZStack {
                MobileAmbientCanvas(ambientTint: MobilePalette.pulse)

                ScrollView(showsIndicators: false) {
                    VStack(alignment: .leading, spacing: 14) {
                        accountAndShareGroup

                        sectionHeader("主机与跳板管理")
                        serversAndJumpsGroup

                        sectionHeader("通知与跨端协同")
                        crossDeviceAndAlertsGroup

                        sectionHeader("外观与安全")
                        appearanceAndSecurityGroup
                    }
                    .padding(.horizontal, 16)
                    .padding(.top, 6)
                    .padding(.bottom, 28)
                }
                .scrollContentBackground(.hidden)
            }
            .navigationTitle("设置")
            .navigationBarTitleDisplayMode(.large)
            .task {
                await model.refreshTrustedHostKeys()
                await push.refreshAuthorizationStatus()
            }
            .sheet(isPresented: $showingAccountSheet) {
                CloudAccountSheet()
                    .environmentObject(model)
            }
            .sheet(isPresented: $showingRedeemSheet) {
                ShareRedeemSheet()
                    .environmentObject(model)
            }
            .sheet(isPresented: $showingWatchSheet) {
                WatchSyncDetailSheet()
                    .environmentObject(model)
            }
            .sheet(isPresented: $showingAlertPolicySheet) {
                AlertPolicySheet()
                    .environmentObject(model)
            }
        }
    }

    private var accountAndShareGroup: some View {
        MobileGlassCard(cornerRadius: 18, padding: 0) {
            VStack(spacing: 0) {
                Button {
                    showingAccountSheet = true
                } label: {
                    HStack(spacing: 12) {
                        Circle()
                            .fill(MobilePalette.elevated)
                            .frame(width: 40, height: 40)
                            .overlay {
                                MobileSlashMark(color: MobilePalette.pulse)
                                    .frame(width: 15, height: 11)
                            }

                        if let bundle = model.authBundle {
                            VStack(alignment: .leading, spacing: 3) {
                                HStack(spacing: 6) {
                                    Text(bundle.user.username)
                                        .font(MobileType.cardTitle)
                                        .foregroundStyle(MobilePalette.text)
                                        .lineLimit(1)
                                    Circle()
                                        .fill(model.daemonStatus.signalConnected ? MobilePalette.mint : MobilePalette.cyan)
                                        .frame(width: 6, height: 6)
                                    Text(model.daemonStatus.signalConnected ? "云端在线" : "已登录")
                                        .font(MobileType.captionMedium)
                                        .foregroundStyle(MobilePalette.mint)
                                }
                                Text("\(cleanServerHost(bundle.serverUrl)) · \(model.daemonStatus.peers.count) 台设备")
                                    .font(MobileType.monoCaption)
                                    .monospacedDigit()
                                    .foregroundStyle(MobilePalette.secondary)
                                    .lineLimit(1)
                            }
                        } else {
                            VStack(alignment: .leading, spacing: 3) {
                                Text("登录 / 注册组网账号")
                                    .font(MobileType.cardTitle)
                                    .foregroundStyle(MobilePalette.text)
                                Text("同步多机快照、开启 APNs 告警与手表协同")
                                    .font(MobileType.caption)
                                    .foregroundStyle(MobilePalette.secondary)
                                    .lineLimit(1)
                            }
                        }

                        Spacer(minLength: 4)
                        Image(systemName: "chevron.right")
                            .font(MobileType.micro)
                            .foregroundStyle(MobilePalette.muted)
                    }
                    .padding(14)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                if model.authBundle != nil {
                    Divider().overlay(MobilePalette.line).padding(.leading, 14)

                    Button {
                        showingRedeemSheet = true
                    } label: {
                        settingsRowContent(icon: "qrcode", title: "兑换节点共享码", value: "SM-XXXX")
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    private var serversAndJumpsGroup: some View {
        MobileGlassCard(cornerRadius: 18, padding: 0) {
            VStack(spacing: 0) {
                NavigationLink {
                    LocalServersSubpage().environmentObject(model)
                } label: {
                    settingsRowContent(icon: "server.rack", title: "本地 SSH 主机", value: "\(model.localServers.count) 台")
                }
                .buttonStyle(.plain)

                Divider().overlay(MobilePalette.line).padding(.leading, 40)

                NavigationLink {
                    JumpChannelsSubpage().environmentObject(model)
                } label: {
                    settingsRowContent(
                        icon: "point.topleft.down.curvedto.point.bottomright.up",
                        title: "SSH 跳板通道",
                        value: "\(model.jumpChannels.count) 条"
                    )
                }
                .buttonStyle(.plain)
            }
        }
    }

    private var crossDeviceAndAlertsGroup: some View {
        MobileGlassCard(cornerRadius: 18, padding: 0) {
            VStack(spacing: 0) {
                Button {
                    showingAlertPolicySheet = true
                } label: {
                    settingsRowContent(icon: "bell.badge", title: "告警消息推送（APNs）", value: pushStatusLabel)
                }
                .buttonStyle(.plain)

                Divider().overlay(MobilePalette.line).padding(.leading, 40)

                Button {
                    showingWatchSheet = true
                } label: {
                    settingsRowContent(icon: "applewatch", title: "Apple Watch 同步", value: watchSync.state.iosSummary)
                }
                .buttonStyle(.plain)
            }
        }
    }

    private var appearanceAndSecurityGroup: some View {
        MobileGlassCard(cornerRadius: 18, padding: 0) {
            VStack(spacing: 0) {
                Menu {
                    ForEach(MobileAppearanceMode.allCases) { mode in
                        Button {
                            model.appearanceMode = mode
                        } label: {
                            HStack {
                                Text(mode.title)
                                if model.appearanceMode == mode { Image(systemName: "checkmark") }
                            }
                        }
                    }
                } label: {
                    settingsRowContent(icon: "circle.lefthalf.filled", title: "外观主题", value: model.appearanceMode.title)
                }
                .buttonStyle(.plain)

                Divider().overlay(MobilePalette.line).padding(.leading, 40)

                NavigationLink {
                    TrustedHostKeysSubpage().environmentObject(model)
                } label: {
                    settingsRowContent(icon: "key.viewfinder", title: "已信任主机指纹", value: "\(model.trustedHostKeys.count) 条")
                }
                .buttonStyle(.plain)

                if model.authBundle == nil && model.localServers.isEmpty || model.isDemoMode {
                    Divider().overlay(MobilePalette.line).padding(.leading, 40)

                    HStack(spacing: 11) {
                        Image(systemName: "sparkles")
                            .font(MobileType.footnoteMedium)
                            .foregroundStyle(MobilePalette.secondary)
                            .frame(width: 18)
                        Text("演示预览模式")
                            .font(MobileType.rowTitle)
                            .foregroundStyle(MobilePalette.text)
                        Spacer()
                        Toggle("", isOn: $model.isDemoMode)
                            .labelsHidden()
                    }
                    .padding(.horizontal, 14)
                    .frame(minHeight: 46)
                }
            }
        }
    }

    private var pushStatusLabel: String {
        switch push.authorizationStatus {
        case .authorized, .provisional, .ephemeral:
            return push.tokenUploadedToServer ? "已开启" : "已授权"
        case .denied:
            return "已关闭"
        default:
            return "待开启"
        }
    }

    private func cleanServerHost(_ raw: String) -> String {
        raw.replacingOccurrences(of: "https://", with: "")
            .replacingOccurrences(of: "http://", with: "")
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    }

    private func sectionHeader(_ text: String) -> some View {
        Text(text)
            .font(MobileType.captionStrong)
            .tracking(0.4)
            .foregroundStyle(MobilePalette.muted)
            .padding(.horizontal, 4)
            .padding(.top, 2)
    }

    private func settingsRowContent(icon: String, title: String, value: String) -> some View {
        HStack(spacing: 11) {
            Image(systemName: icon)
                .font(MobileType.footnoteMedium)
                .foregroundStyle(MobilePalette.secondary)
                .frame(width: 18)
            Text(title)
                .font(MobileType.rowTitle)
                .foregroundStyle(MobilePalette.text)
            Spacer(minLength: 4)
            Text(value)
                .font(MobileType.monoFootnote)
                .monospacedDigit()
                .foregroundStyle(MobilePalette.secondary)
            Image(systemName: "chevron.right")
                .font(MobileType.micro)
                .foregroundStyle(MobilePalette.muted)
        }
        .padding(.horizontal, 14)
        .frame(minHeight: 46)
        .contentShape(Rectangle())
    }
}
