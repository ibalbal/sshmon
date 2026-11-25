import SwiftUI
import UIKit
import UserNotifications
import SSHMonShared

struct MobileSettingsView: View {
    @Environment(MobileAppModel.self) private var model
    @Environment(AuthStore.self) private var authStore
    @Environment(FleetStore.self) private var fleetStore
    @Environment(TerminalStore.self) private var terminalStore
    @Environment(AlertStore.self) private var alertStore
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.colorScheme) private var colorScheme
    @ObservedObject private var watchSync = WatchLink.shared
    @ObservedObject private var push = PushNotificationCoordinator.shared

    var previewWatchState: WatchLinkState? = nil
    var previewWatchSyncedAt: Date? = nil
    var previewWatchSyncing: Bool = false

    @Namespace private var appearanceNamespace

    @State private var showingReloginSheet = false
    @State private var showingAlertPolicySheet = false
    @State private var terminalFontSize: CGFloat = MobileTerminalFontStore.currentSize
    @State private var fontStepTrigger = 0

    private var effectiveWatchState: WatchLinkState {
        previewWatchState ?? watchSync.state
    }

    private var effectiveWatchSyncedAt: Date? {
        previewWatchSyncedAt ?? watchSync.lastSyncedAt
    }

    private var watchStatusLabel: String {
        if previewWatchSyncing { return "同步中…" }
        switch effectiveWatchState {
        case .reachable:
            if let syncedAt = effectiveWatchSyncedAt {
                return "已连接 · \(MobileFormat.shortTime(syncedAt))"
            }
            return "已连接"
        case .backgroundOnly:
            if let syncedAt = effectiveWatchSyncedAt {
                return "后台 · \(MobileFormat.shortTime(syncedAt))"
            }
            return "后台同步"
        case .notPaired: return "未配对"
        case .appNotInstalled: return "未安装"
        case .inactive: return "未连接"
        }
    }

    private var watchLEDColor: Color {
        if previewWatchSyncing { return MobilePalette.amber }
        switch effectiveWatchState {
        case .reachable: return MobilePalette.pulse
        case .notPaired, .appNotInstalled: return MobilePalette.amber
        case .backgroundOnly, .inactive: return MobilePalette.muted
        }
    }

    private var pushSubtitle: String {
        let cpu = Int(alertStore.alertRules.cpuThreshold.rounded())
        return "\(pushStatusLabel) · ≥\(cpu)%"
    }

    private var pushStatusLabel: String {
        switch push.authorizationStatus {
        case .authorized, .provisional, .ephemeral:
            return push.tokenUploadedToServer ? "已开启" : "已授权"
        case .denied: return "已关闭"
        default: return "待开启"
        }
    }

    private var appVersionText: String {
        (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "0.7.0"
    }

    var body: some View {
        NavigationStack {
            ScrollView(showsIndicators: false) {
                VStack(alignment: .leading, spacing: 14) {
                    if let bundle = authStore.authBundle, WatchEndpoint.isInsecurePublicHTTP(bundle.serverUrl) {
                        insecureHTTPBanner
                            .staggeredAppear(index: 0)
                    }

                    controlPlaneProfileCard
                        .staggeredAppear(index: 0)

                    deviceAndAlertBentoPair
                        .staggeredAppear(index: 1)

                    sshAndSecuritySection
                        .staggeredAppear(index: 2)

                    displayAndTerminalCard
                        .staggeredAppear(index: 3)

                    aboutFooterLink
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

    // MARK: - S0 Insecure HTTP Warning

    private var insecureHTTPBanner: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(MobileType.footnoteStrong)
                    .foregroundStyle(MobilePalette.amber)
                    .padding(.top, 1)
                Text("当前服务器使用明文 HTTP，Apple Watch 与小组件云端同步不可用")
                    .font(MobileType.footnoteMedium)
                    .foregroundStyle(MobilePalette.text)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Button {
                showingReloginSheet = true
            } label: {
                Text("改用 HTTPS 重新登录")
                    .font(MobileType.footnoteStrong)
                    .frame(maxWidth: .infinity, minHeight: 40)
                    .background(MobilePalette.amber.opacity(0.16), in: Capsule())
                    .foregroundStyle(MobilePalette.amber)
            }
            .buttonStyle(PressableButtonStyle())
        }
        .padding(14)
        .serverCard(fill: MobilePalette.surface, border: MobilePalette.amber.opacity(0.32))
    }

    // MARK: - 1. Control Plane Profile Hero Card

    private var controlPlaneProfileCard: some View {
        let encrypted = authStore.authBundle.map { WatchEndpoint.isEncrypted($0.serverUrl) } ?? true
        let initial: String = {
            if let name = authStore.authBundle?.user.username.trimmingCharacters(in: .whitespacesAndNewlines),
               let first = name.first {
                return String(first).uppercased()
            }
            return ""
        }()

        return NavigationLink {
            AccountSettingsView()
        } label: {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 12) {
                    ZStack(alignment: .bottomTrailing) {
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .fill(
                                LinearGradient(
                                    colors: [MobilePalette.avatarGradientTop, MobilePalette.avatarGradientBottom],
                                    startPoint: .topLeading,
                                    endPoint: .bottomTrailing
                                )
                            )
                            .frame(width: 48, height: 48)
                            .overlay {
                                if initial.isEmpty {
                                    Image(systemName: "person.fill")
                                        .font(.system(size: 18, weight: .semibold))
                                        .foregroundStyle(Color.white)
                                } else {
                                    Text(initial)
                                        .font(.system(size: 18, weight: .bold, design: .rounded))
                                        .foregroundStyle(Color.white)
                                }
                            }

                        if authStore.authBundle != nil {
                            Image(systemName: encrypted ? "lock.fill" : "exclamationmark.triangle.fill")
                                .font(.system(size: 8.5, weight: .bold))
                                .foregroundStyle(Color.white)
                                .frame(width: 17, height: 17)
                                .background(encrypted ? MobilePalette.pulse : MobilePalette.amber, in: Circle())
                                .overlay(Circle().stroke(MobilePalette.surface, lineWidth: 2))
                                .offset(x: 3, y: 3)
                        }
                    }
                    .accessibilityHidden(true)

                    if let bundle = authStore.authBundle {
                        let domain = WatchEndpoint.displayHost(from: bundle.serverUrl)
                        VStack(alignment: .leading, spacing: 4) {
                            HStack(spacing: 7) {
                                Text(bundle.user.username)
                                    .font(MobileType.headline)
                                    .foregroundStyle(MobilePalette.text)
                                    .lineLimit(1)

                                Text(encrypted ? "TLS 已加密" : "未加密")
                                    .font(MobileType.monoMicro)
                                    .foregroundStyle(encrypted ? MobilePalette.pulse : MobilePalette.amber)
                                    .padding(.horizontal, 7)
                                    .padding(.vertical, 2.5)
                                    .background(
                                        (encrypted ? MobilePalette.pulse : MobilePalette.amber).opacity(0.13),
                                        in: Capsule()
                                    )
                                    .fixedSize()
                            }

                            Text(domain.isEmpty ? bundle.serverUrl : domain)
                                .font(MobileType.monoCaption)
                                .foregroundStyle(MobilePalette.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                    } else {
                        VStack(alignment: .leading, spacing: 3) {
                            Text("登录组网账号")
                                .font(MobileType.headline)
                                .foregroundStyle(MobilePalette.text)
                            Text("同步多机快照、APNs 告警与 Apple Watch")
                                .font(MobileType.caption)
                                .foregroundStyle(MobilePalette.secondary)
                                .lineLimit(1)
                        }
                    }

                    Spacer(minLength: 4)

                    Image(systemName: "chevron.right")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(MobilePalette.muted)
                }

                Divider().overlay(MobilePalette.line)

                HStack {
                    Text(authStore.authBundle != nil ? "云端组网账号 · 实时同步中" : "未绑定云端控制平面")
                        .font(MobileType.caption)
                        .foregroundStyle(MobilePalette.secondary)
                    Spacer(minLength: 4)
                    Text(authStore.authBundle != nil ? "管理账号" : "立即登录")
                        .font(MobileType.monoCaptionStrong)
                        .foregroundStyle(MobilePalette.accentText)
                }
            }
            .padding(16)
            .serverCard()
        }
        .buttonStyle(BentoCardPressStyle())
    }

    // MARK: - 2. 2-Column Hardware & Alert Guard Bento Cards

    @ViewBuilder
    private var deviceAndAlertBentoPair: some View {
        if dynamicTypeSize.isAccessibilitySize {
            VStack(spacing: 10) {
                watchCompanionCard
                pushAlertGuardCard
            }
        } else {
            HStack(spacing: 10) {
                watchCompanionCard
                pushAlertGuardCard
            }
        }
    }

    private var watchCompanionCard: some View {
        NavigationLink {
            WatchSyncSettingsView()
        } label: {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    monochromeWell("applewatch")
                    Spacer()
                    watchStatusLED
                }

                VStack(alignment: .leading, spacing: 3) {
                    Text("Apple Watch")
                        .font(MobileType.subheadlineStrong)
                        .foregroundStyle(MobilePalette.text)
                        .lineLimit(1)

                    Text(watchStatusLabel)
                        .font(MobileType.monoMicro)
                        .foregroundStyle(effectiveWatchState == .reachable ? MobilePalette.pulse : MobilePalette.secondary)
                        .contentTransition(.interpolate)
                        .lineLimit(1)
                        .minimumScaleFactor(0.85)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(14)
            .serverCard()
        }
        .buttonStyle(BentoCardPressStyle())
    }

    @ViewBuilder
    private var watchStatusLED: some View {
        let dot = Circle()
            .fill(watchLEDColor)
            .frame(width: 7.5, height: 7.5)
            .shadow(color: watchLEDColor.opacity(effectiveWatchState == .reachable ? 0.55 : 0.0), radius: 4)

        if previewWatchSyncing && !reduceMotion {
            dot.phaseAnimator([0.35, 1.0]) { view, opacity in
                view.opacity(opacity)
            } animation: { _ in
                .easeInOut(duration: 0.6)
            }
        } else {
            dot.motionAware(MobileMotion.value, value: watchLEDColor)
        }
    }

    private var pushAlertGuardCard: some View {
        Button {
            showingAlertPolicySheet = true
        } label: {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    monochromeWell("bell.badge")
                    Spacer()
                    Text("APNs")
                        .font(MobileType.monoMicro)
                        .foregroundStyle(MobilePalette.muted)
                }

                VStack(alignment: .leading, spacing: 3) {
                    Text("推送告警")
                        .font(MobileType.subheadlineStrong)
                        .foregroundStyle(MobilePalette.text)
                        .lineLimit(1)

                    Text(pushSubtitle)
                        .font(MobileType.monoMicro)
                        .foregroundStyle(MobilePalette.secondary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.85)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(14)
            .serverCard()
        }
        .buttonStyle(BentoCardPressStyle())
    }

    // MARK: - 3. Monochrome Pro SSH & Security Group

    private var sshAndSecuritySection: some View {
        VStack(alignment: .leading, spacing: 7) {
            Text("SSH 与安全凭证")
                .font(MobileType.captionStrong)
                .foregroundStyle(MobilePalette.secondary)
                .padding(.leading, 6)

            VStack(spacing: 0) {
                NavigationLink {
                    LocalServersSubpage()
                } label: {
                    monochromeNavRow(symbol: "server.rack", title: "本地 SSH 主机", count: fleetStore.localServers.count)
                }
                .buttonStyle(.plain)

                Divider().overlay(MobilePalette.line).padding(.leading, 56)

                NavigationLink {
                    JumpChannelsSubpage()
                } label: {
                    monochromeNavRow(symbol: "point.3.connected.trianglepath.dotted", title: "SSH 跳板通道", count: fleetStore.jumpChannels.count)
                }
                .buttonStyle(.plain)

                Divider().overlay(MobilePalette.line).padding(.leading, 56)

                NavigationLink {
                    TrustedHostKeysSubpage()
                } label: {
                    monochromeNavRow(symbol: "key", title: "受信任主机指纹", count: authStore.trustedHostKeys.count)
                }
                .buttonStyle(.plain)
            }
            .serverCard()
        }
    }

    private func monochromeNavRow(symbol: String, title: String, count: Int) -> some View {
        HStack(spacing: 12) {
            monochromeWell(symbol)
            Text(title)
                .font(MobileType.subheadlineStrong)
                .foregroundStyle(MobilePalette.text)
                .lineLimit(1)
            Spacer(minLength: 8)
            Text("\(count)")
                .font(MobileType.monoCaptionStrong)
                .foregroundStyle(MobilePalette.text)
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(MobilePalette.wellBackground, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            Image(systemName: "chevron.right")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(MobilePalette.muted)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 11)
        .frame(minHeight: MobileMetrics.minTapSize)
        .contentShape(Rectangle())
    }

    private func monochromeWell(_ systemName: String) -> some View {
        Image(systemName: systemName)
            .font(.system(size: 14, weight: .medium))
            .foregroundStyle(MobilePalette.wellInk)
            .frame(width: 30, height: 30)
            .background(MobilePalette.wellBackground, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
            .accessibilityHidden(true)
    }

    // MARK: - 4. Tactile Inline Display & Live Terminal Preview Card

    private var displayAndTerminalCard: some View {
        VStack(alignment: .leading, spacing: 7) {
            Text("显示与终端手感")
                .font(MobileType.captionStrong)
                .foregroundStyle(MobilePalette.secondary)
                .padding(.leading, 6)

            VStack(alignment: .leading, spacing: 13) {
                // Inline 3-way Appearance Switcher
                Group {
                    if dynamicTypeSize.isAccessibilitySize {
                        VStack(alignment: .leading, spacing: 8) {
                            Text("外观主题")
                                .font(MobileType.subheadlineStrong)
                                .foregroundStyle(MobilePalette.text)
                            appearanceSegmentedPill
                        }
                    } else {
                        HStack(spacing: 10) {
                            Text("外观主题")
                                .font(MobileType.subheadlineStrong)
                                .foregroundStyle(MobilePalette.text)
                            Spacer(minLength: 6)
                            appearanceSegmentedPill
                        }
                    }
                }

                Divider().overlay(MobilePalette.line)

                // Live Terminal Font Size Stepper + Real Preview Strip
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 10) {
                        Text("终端字号")
                            .font(MobileType.subheadlineStrong)
                            .foregroundStyle(MobilePalette.text)
                        Spacer(minLength: 6)
                        HStack(spacing: 6) {
                            fontStepButton(label: "A-", enabled: terminalFontSize > 10) {
                                updateTerminalFontSize(max(10, terminalFontSize - 1))
                            }
                            Text("\(Int(terminalFontSize.rounded()))pt")
                                .font(MobileType.monoCaptionStrong)
                                .foregroundStyle(MobilePalette.text)
                                .contentTransition(.numericText(value: Double(terminalFontSize)))
                                .frame(minWidth: 38)
                            fontStepButton(label: "A+", enabled: terminalFontSize < 20) {
                                updateTerminalFontSize(min(20, terminalFontSize + 1))
                            }
                        }
                        .sensoryFeedback(.impact(weight: .light), trigger: fontStepTrigger)
                    }

                    // Live dark terminal command preview
                    HStack(spacing: 0) {
                        Text("deploy@prod-01")
                            .foregroundStyle(MobilePalette.pulse)
                        Text(":")
                            .foregroundStyle(Color.white.opacity(0.65))
                        Text("~")
                            .foregroundStyle(MobilePalette.accentText)
                        Text("$ uptime")
                            .foregroundStyle(Color.white.opacity(0.92))
                        Spacer(minLength: 8)
                        RoundedRectangle(cornerRadius: 1)
                            .fill(MobilePalette.accentText)
                            .frame(width: 6, height: max(11, terminalFontSize * 0.92))
                    }
                    .font(.system(size: terminalFontSize, weight: .medium, design: .monospaced))
                    .lineLimit(1)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 10)
                    .background(MobilePalette.terminalPreviewSurface, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
                    .motionAware(MobileMotion.springSnappy, value: terminalFontSize)
                    .accessibilityLabel("终端字号实时预览 \(Int(terminalFontSize.rounded())) 磅")
                }
            }
            .padding(14)
            .serverCard()
        }
    }

    private var appearanceSegmentedPill: some View {
        HStack(spacing: 2) {
            ForEach(MobileAppearanceMode.allCases) { mode in
                let selected = model.appearanceMode == mode
                let shortLabel = mode == .system ? "自动" : mode.title
                Button {
                    let anim = MobileMotion.resolved(MobileMotion.springSnappy, reduceMotion: reduceMotion)
                    withAnimation(anim) {
                        model.appearanceMode = mode
                    }
                } label: {
                    Text(shortLabel)
                        .font(MobileType.captionStrong)
                        .foregroundStyle(selected ? MobilePalette.text : MobilePalette.secondary)
                        .padding(.horizontal, 11)
                        .padding(.vertical, 6)
                        .background {
                            if selected {
                                RoundedRectangle(cornerRadius: 8, style: .continuous)
                                    .fill(MobilePalette.segmentActive)
                                    .shadow(color: Color.black.opacity(colorScheme == .dark ? 0.25 : 0.08), radius: 2.5, y: 1)
                                    .matchedGeometryEffect(id: "settingsAppearancePill", in: appearanceNamespace)
                            }
                        }
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(3)
        .background(MobilePalette.segmentTrack, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .sensoryFeedback(.selection, trigger: model.appearanceMode)
    }

    private func fontStepButton(label: String, enabled: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(label)
                .font(.system(size: 12, weight: .bold, design: .rounded))
                .foregroundStyle(enabled ? MobilePalette.text : MobilePalette.muted)
                .frame(width: 32, height: 28)
                .background(MobilePalette.wellBackground, in: RoundedRectangle(cornerRadius: 7.5, style: .continuous))
        }
        .buttonStyle(PressableButtonStyle())
        .disabled(!enabled)
    }

    private func updateTerminalFontSize(_ newSize: CGFloat) {
        fontStepTrigger += 1
        terminalFontSize = newSize
        MobileTerminalFontStore.save(newSize)
        for session in terminalStore.sessions {
            session.applySharedFontSize(newSize)
        }
    }

    // MARK: - 5. Quiet Apple Footer Link

    private var aboutFooterLink: some View {
        NavigationLink {
            AboutSettingsSubpage(versionText: appVersionText)
        } label: {
            HStack(spacing: 6) {
                Text("关于 SSH Mon")
                Text("·")
                Text("v\(appVersionText)")
                    .font(MobileType.monoCaption)
                Text("·")
                Text("端到端加密")
                Image(systemName: "chevron.right")
                    .font(.system(size: 10, weight: .semibold))
            }
            .font(MobileType.caption)
            .foregroundStyle(MobilePalette.muted)
            .frame(maxWidth: .infinity, minHeight: 36)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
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
                    .tint(MobilePalette.accent)
            } footer: {
                Text("开启后将在未配置服务器时展示内置示例监控数据，便于体验界面。")
            }
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .background(MobilePalette.background.ignoresSafeArea())
        .navigationTitle("关于")
        .navigationBarTitleDisplayMode(.inline)
    }
}

// MARK: - Previews

#if DEBUG
@MainActor
private struct SettingsPreviewHost: View {
    let model: MobileAppModel
    let watchState: WatchLinkState?
    let watchSyncedAt: Date?

    init(serverURL: String?, watchState: WatchLinkState? = .reachable, watchSyncedAt: Date? = Date()) {
        let m = MobileAppModel(autoBootstrap: false)
        m.authStore.configureForPreview(serverURL: serverURL, username: "y")
        self.model = m
        self.watchState = watchState
        self.watchSyncedAt = watchSyncedAt
    }

    var body: some View {
        MobileSettingsView(previewWatchState: watchState, previewWatchSyncedAt: watchSyncedAt)
            .environment(model)
            .environment(model.authStore)
            .environment(model.fleetStore)
            .environment(model.terminalStore)
            .environment(model.alertStore)
            .environment(model.watchBridge)
    }
}

#Preview("设置 · 深色") { SettingsPreviewHost(serverURL: "https://api.sshmon.com").preferredColorScheme(.dark) }
#Preview("设置 · 浅色") { SettingsPreviewHost(serverURL: "https://api.sshmon.com").preferredColorScheme(.light) }
#Preview("设置 · HTTP 警告") { SettingsPreviewHost(serverURL: "http://139.224.194.32:8090").preferredColorScheme(.dark) }
#endif
