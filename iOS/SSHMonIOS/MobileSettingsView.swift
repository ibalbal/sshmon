import SwiftUI
import UIKit
import UserNotifications
import SSHMonShared

struct MobileSettingsView: View {
    @Environment(MobileAppModel.self) private var model
    @Environment(AuthStore.self) private var authStore
    @Environment(FleetStore.self) private var fleetStore
    @Environment(TerminalStore.self) private var terminalStore
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @ObservedObject private var watchSync = WatchLink.shared
    @ObservedObject private var push = PushNotificationCoordinator.shared

    var previewWatchState: WatchLinkState? = nil
    var previewWatchSyncedAt: Date? = nil
    var previewWatchSyncing: Bool = false

    @State private var showingReloginSheet = false
    @State private var showingAlertPolicySheet = false
    @State private var terminalFontSize: CGFloat = MobileTerminalFontStore.currentSize

    private var effectiveWatchState: WatchLinkState {
        previewWatchState ?? watchSync.state
    }

    private var effectiveWatchSyncedAt: Date? {
        previewWatchSyncedAt ?? watchSync.lastSyncedAt
    }

    private var watchStatusLabel: String {
        if previewWatchSyncing {
            return "同步中…"
        }
        switch effectiveWatchState {
        case .reachable:
            if let syncedAt = effectiveWatchSyncedAt {
                return "已连接 · \(MobileFormat.shortTime(syncedAt))"
            }
            return "已连接"
        case .backgroundOnly:
            if let syncedAt = effectiveWatchSyncedAt {
                return "后台同步 · \(MobileFormat.shortTime(syncedAt))"
            }
            return "后台同步"
        case .notPaired:
            return "未配对"
        case .appNotInstalled:
            return "未安装"
        case .inactive:
            return "未连接"
        }
    }

    private var watchStatusColor: Color {
        if previewWatchSyncing { return MobilePalette.amber }
        switch effectiveWatchState {
        case .reachable: return MobilePalette.pulse
        case .notPaired, .appNotInstalled: return MobilePalette.amber
        case .backgroundOnly, .inactive: return MobilePalette.muted
        }
    }

    private var appVersionText: String {
        (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "0.3.0"
    }

    var body: some View {
        NavigationStack {
            List {
                accountSection
                serversAndJumpsSection
                devicesSection
                generalSection
            }
            .listStyle(.insetGrouped)
            .scrollContentBackground(.hidden)
            .background(MobilePalette.groupedBackground.ignoresSafeArea())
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

    // MARK: - Section 1: Account & Insecure HTTP Warning

    private var accountSection: some View {
        Section {
            if let bundle = authStore.authBundle, WatchEndpoint.isInsecurePublicHTTP(bundle.serverUrl) {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(MobileType.footnoteStrong)
                            .foregroundStyle(MobilePalette.amber)
                            .padding(.top, 1)
                        Text("当前服务器地址不安全，手表与小组件云端同步不可用")
                            .font(MobileType.footnoteMedium)
                            .foregroundStyle(MobilePalette.text)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Button {
                        showingReloginSheet = true
                    } label: {
                        Text("改用 HTTPS 重新登录")
                            .font(MobileType.footnoteStrong)
                            .frame(maxWidth: .infinity, minHeight: MobileMetrics.minTapSize - 4)
                            .background(MobilePalette.amber.opacity(0.18), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                            .foregroundStyle(MobilePalette.amber)
                    }
                    .buttonStyle(PressableButtonStyle())
                }
                .padding(.vertical, 4)
                .listRowBackground(MobilePalette.attentionFill)
            }

            NavigationLink {
                AccountSettingsView()
            } label: {
                HStack(spacing: 12) {
                    accountAvatar

                    if let bundle = authStore.authBundle {
                        let domain = WatchEndpoint.displayHost(from: bundle.serverUrl)
                        let encrypted = WatchEndpoint.isEncrypted(bundle.serverUrl)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(bundle.user.username)
                                .font(MobileType.headline)
                                .foregroundStyle(MobilePalette.text)
                                .lineLimit(1)

                            HStack(spacing: 4) {
                                Text(domain.isEmpty ? bundle.serverUrl : domain)
                                    .foregroundStyle(MobilePalette.secondary)
                                Text("·")
                                    .foregroundStyle(MobilePalette.muted)
                                Text(encrypted ? "已加密" : "未加密")
                                    .foregroundStyle(encrypted ? MobilePalette.secondary : MobilePalette.amber)
                            }
                            .font(MobileType.footnote)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        }
                    } else {
                        VStack(alignment: .leading, spacing: 3) {
                            Text("登录组网账号")
                                .font(MobileType.headline)
                                .foregroundStyle(MobilePalette.text)
                            Text("同步多机快照、APNs 告警与 Apple Watch")
                                .font(MobileType.footnote)
                                .foregroundStyle(MobilePalette.secondary)
                                .lineLimit(1)
                        }
                    }
                }
                .padding(.vertical, 4)
            }
            .listRowBackground(MobilePalette.surface)
        }
    }

    private var accountAvatar: some View {
        let initial: String = {
            if let name = authStore.authBundle?.user.username.trimmingCharacters(in: .whitespacesAndNewlines),
               let first = name.first {
                return String(first).uppercased()
            }
            return ""
        }()
        return ZStack {
            Circle()
                .fill(MobilePalette.avatarBackground)
                .frame(width: 48, height: 48)
            if initial.isEmpty {
                Image(systemName: "person.fill")
                    .font(MobileType.title3)
                    .foregroundStyle(MobilePalette.pulse)
            } else {
                Text(initial)
                    .font(.system(.title3, design: .rounded, weight: .bold))
                    .foregroundStyle(MobilePalette.pulse)
            }
        }
        .accessibilityHidden(true)
    }

    // MARK: - Section 2: Servers & Jump Channels

    private var serversAndJumpsSection: some View {
        Section("服务器与跳板") {
            NavigationLink {
                LocalServersSubpage()
            } label: {
                settingsRow(badge: "S", tint: MobilePalette.badgeBlue, title: "本地 SSH 主机", value: "\(fleetStore.localServers.count)")
            }
            .listRowBackground(MobilePalette.surface)

            NavigationLink {
                JumpChannelsSubpage()
            } label: {
                settingsRow(badge: "J", tint: MobilePalette.badgePurple, title: "SSH 跳板通道", value: "\(fleetStore.jumpChannels.count)")
            }
            .listRowBackground(MobilePalette.surface)

            NavigationLink {
                TrustedHostKeysSubpage()
            } label: {
                settingsRow(badge: "K", tint: MobilePalette.badgeGray, title: "受信任主机指纹", value: "\(authStore.trustedHostKeys.count)")
            }
            .listRowBackground(MobilePalette.surface)
        }
    }

    // MARK: - Section 3: Devices

    private var devicesSection: some View {
        Section("设备") {
            NavigationLink {
                WatchSyncSettingsView()
            } label: {
                HStack(spacing: 12) {
                    iconBadge("W", tint: MobilePalette.badgeGreen)
                    Text("Apple Watch")
                        .font(MobileType.body)
                        .foregroundStyle(MobilePalette.text)
                    Spacer(minLength: 8)
                    HStack(spacing: 6) {
                        if previewWatchSyncing {
                            watchBreathingDot
                        }
                        Text(watchStatusLabel)
                            .font(MobileType.subheadline)
                            .monospacedDigit()
                            .foregroundStyle(watchStatusColor)
                            .contentTransition(.interpolate)
                            .lineLimit(1)
                    }
                }
                .frame(minHeight: MobileMetrics.minTapSize - 10)
            }
            .listRowBackground(MobilePalette.surface)

            Button {
                showingAlertPolicySheet = true
            } label: {
                HStack(spacing: 12) {
                    iconBadge("N", tint: MobilePalette.badgeRed)
                    Text("通知")
                        .font(MobileType.body)
                        .foregroundStyle(MobilePalette.text)
                    Spacer(minLength: 8)
                    Text(pushStatusLabel)
                        .font(MobileType.subheadline)
                        .foregroundStyle(MobilePalette.muted)
                    Image(systemName: "chevron.right")
                        .font(MobileType.captionStrong)
                        .foregroundStyle(MobilePalette.muted)
                }
                .frame(minHeight: MobileMetrics.minTapSize - 10)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .listRowBackground(MobilePalette.surface)
        }
    }

    @ViewBuilder
    private var watchBreathingDot: some View {
        let dot = Circle()
            .fill(MobilePalette.amber)
            .frame(width: 7, height: 7)
        if reduceMotion {
            dot
        } else {
            dot.phaseAnimator([0.35, 1.0]) { view, opacity in
                view.opacity(opacity)
            } animation: { _ in
                .easeInOut(duration: 0.6)
            }
        }
    }

    // MARK: - Section 4: General

    private var generalSection: some View {
        Section("通用") {
            Menu {
                ForEach(MobileAppearanceMode.allCases) { mode in
                    Button {
                        model.appearanceMode = mode
                    } label: {
                        if model.appearanceMode == mode {
                            Label(mode.title, systemImage: "checkmark")
                        } else {
                            Text(mode.title)
                        }
                    }
                }
            } label: {
                HStack(spacing: 12) {
                    iconBadge("A", tint: MobilePalette.badgeNeutral)
                    Text("外观")
                        .font(MobileType.body)
                        .foregroundStyle(MobilePalette.text)
                    Spacer(minLength: 8)
                    Text(model.appearanceMode.title)
                        .font(MobileType.subheadline)
                        .foregroundStyle(MobilePalette.muted)
                    Image(systemName: "chevron.right")
                        .font(MobileType.captionStrong)
                        .foregroundStyle(MobilePalette.muted)
                }
                .frame(minHeight: MobileMetrics.minTapSize - 10)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .listRowBackground(MobilePalette.surface)

            Menu {
                ForEach([11, 12, 13, 14, 15, 16, 18], id: \.self) { size in
                    Button {
                        let newSize = CGFloat(size)
                        terminalFontSize = newSize
                        MobileTerminalFontStore.save(newSize)
                        for session in terminalStore.sessions {
                            session.applySharedFontSize(newSize)
                        }
                    } label: {
                        if Int(terminalFontSize.rounded()) == size {
                            Label("\(size) pt", systemImage: "checkmark")
                        } else {
                            Text("\(size) pt")
                        }
                    }
                }
            } label: {
                HStack(spacing: 12) {
                    iconBadge("T", tint: MobilePalette.badgeNeutral)
                    Text("终端字号")
                        .font(MobileType.body)
                        .foregroundStyle(MobilePalette.text)
                    Spacer(minLength: 8)
                    Text("\(Int(terminalFontSize.rounded())) pt")
                        .font(MobileType.subheadline)
                        .monospacedDigit()
                        .foregroundStyle(MobilePalette.muted)
                    Image(systemName: "chevron.right")
                        .font(MobileType.captionStrong)
                        .foregroundStyle(MobilePalette.muted)
                }
                .frame(minHeight: MobileMetrics.minTapSize - 10)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .listRowBackground(MobilePalette.surface)

            NavigationLink {
                AboutSettingsSubpage(versionText: appVersionText)
            } label: {
                settingsRow(badge: "i", tint: MobilePalette.badgeNeutral, title: "关于", value: appVersionText)
            }
            .listRowBackground(MobilePalette.surface)
        }
    }

    private func settingsRow(badge: String, tint: Color, title: String, value: String) -> some View {
        HStack(spacing: 12) {
            iconBadge(badge, tint: tint)
            if dynamicTypeSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(MobileType.body)
                        .foregroundStyle(MobilePalette.text)
                    Text(value)
                        .font(MobileType.subheadline)
                        .monospacedDigit()
                        .foregroundStyle(MobilePalette.muted)
                }
                Spacer(minLength: 4)
            } else {
                Text(title)
                    .font(MobileType.body)
                    .foregroundStyle(MobilePalette.text)
                Spacer(minLength: 8)
                Text(value)
                    .font(MobileType.subheadline)
                    .monospacedDigit()
                    .foregroundStyle(MobilePalette.muted)
                    .lineLimit(1)
            }
        }
        .frame(minHeight: MobileMetrics.minTapSize - 10)
    }

    private func iconBadge(_ glyph: String, tint: Color) -> some View {
        Text(glyph)
            .font(.system(size: 13, weight: .bold, design: .rounded))
            .foregroundStyle(Color.white)
            .frame(width: 29, height: 29)
            .background(tint, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
            .accessibilityHidden(true)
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
}

private struct AboutSettingsSubpage: View {
    @Environment(FleetStore.self) private var fleetStore
    let versionText: String

    var body: some View {
        @Bindable var bindableFleet = fleetStore
        List {
            Section("SSH Mon") {
                HStack {
                    Text("版本")
                        .foregroundStyle(MobilePalette.secondary)
                    Spacer()
                    Text(versionText)
                        .font(MobileType.monoFootnote)
                        .foregroundStyle(MobilePalette.text)
                }
                HStack {
                    Text("传输安全")
                        .foregroundStyle(MobilePalette.secondary)
                    Spacer()
                    Text("HTTPS / SSH 端到端加密")
                        .font(MobileType.footnote)
                        .foregroundStyle(MobilePalette.pulse)
                }
            }

            Section {
                Toggle("演示预览模式", isOn: $bindableFleet.isDemoMode)
                    .tint(MobilePalette.pulse)
            } footer: {
                Text("开启后将在未配置服务器时展示内置示例监控数据，便于体验界面。")
            }
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .background(MobilePalette.groupedBackground.ignoresSafeArea())
        .navigationTitle("关于")
        .navigationBarTitleDisplayMode(.inline)
    }
}

// MARK: - Previews (IOS-WATCH-EXECUTION.md §4: All Settings States, Dark & Light)

#if DEBUG
@MainActor
private struct SettingsPreviewHost: View {
    let model: MobileAppModel
    let watchState: WatchLinkState?
    let watchSyncedAt: Date?

    init(
        serverURL: String?,
        watchState: WatchLinkState? = .reachable,
        watchSyncedAt: Date? = Date()
    ) {
        let m = MobileAppModel(autoBootstrap: false)
        m.authStore.configureForPreview(serverURL: serverURL, username: "y")
        self.model = m
        self.watchState = watchState
        self.watchSyncedAt = watchSyncedAt
    }

    var body: some View {
        MobileSettingsView(
            previewWatchState: watchState,
            previewWatchSyncedAt: watchSyncedAt
        )
        .environment(model)
        .environment(model.authStore)
        .environment(model.fleetStore)
        .environment(model.terminalStore)
        .environment(model.alertStore)
        .environment(model.watchBridge)
    }
}

#Preview("设置 · 已登录 HTTPS 深色") {
    SettingsPreviewHost(serverURL: "https://api.sshmon.com", watchState: .reachable).preferredColorScheme(.dark)
}

#Preview("设置 · 已登录 HTTPS 浅色") {
    SettingsPreviewHost(serverURL: "https://api.sshmon.com", watchState: .reachable).preferredColorScheme(.light)
}

#Preview("设置 · 已登录 HTTP 警告 深色") {
    SettingsPreviewHost(serverURL: "http://139.224.194.32:8090", watchState: .reachable).preferredColorScheme(.dark)
}

#Preview("设置 · 已登录 HTTP 警告 浅色") {
    SettingsPreviewHost(serverURL: "http://139.224.194.32:8090", watchState: .reachable).preferredColorScheme(.light)
}

#Preview("设置 · 未登录 深色") {
    SettingsPreviewHost(serverURL: nil, watchState: .inactive, watchSyncedAt: nil).preferredColorScheme(.dark)
}

#Preview("设置 · 未登录 浅色") {
    SettingsPreviewHost(serverURL: nil, watchState: .inactive, watchSyncedAt: nil).preferredColorScheme(.light)
}

#Preview("设置 · 手表未配对 深色") {
    SettingsPreviewHost(serverURL: "https://api.sshmon.com", watchState: .notPaired, watchSyncedAt: nil).preferredColorScheme(.dark)
}

#Preview("设置 · 手表未配对 浅色") {
    SettingsPreviewHost(serverURL: "https://api.sshmon.com", watchState: .notPaired, watchSyncedAt: nil).preferredColorScheme(.light)
}

#Preview("设置 · 手表未安装 深色") {
    SettingsPreviewHost(serverURL: "https://api.sshmon.com", watchState: .appNotInstalled, watchSyncedAt: nil).preferredColorScheme(.dark)
}

#Preview("设置 · 手表未安装 浅色") {
    SettingsPreviewHost(serverURL: "https://api.sshmon.com", watchState: .appNotInstalled, watchSyncedAt: nil).preferredColorScheme(.light)
}
#endif
