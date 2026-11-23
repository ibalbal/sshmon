import SwiftUI
import UIKit
import UserNotifications
import SSHMonShared

struct MobileSettingsView: View {
    @EnvironmentObject private var model: MobileAppModel
    @ObservedObject private var watchSync = WatchSyncCoordinator.shared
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
                        HStack {
                            MobileSlashMark(color: MobilePalette.pulse)
                                .frame(width: 16, height: 13)
                            Text("设置")
                                .font(.system(size: 28, weight: .bold))
                                .foregroundStyle(MobilePalette.text)
                            Spacer()
                        }

                        accountAndShareGroup

                        sectionHeader("通知与跨端协同")
                        crossDeviceAndAlertsGroup

                        sectionHeader("外观与安全")
                        appearanceAndSecurityGroup
                    }
                    .padding(.horizontal, 16)
                    .padding(.top, 8)
                    .padding(.bottom, 28)
                }
            }
            .toolbar(.hidden, for: .navigationBar)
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

    // MARK: - Group 1: Account & Share Code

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
                                        .font(.system(size: 15, weight: .semibold))
                                        .foregroundStyle(MobilePalette.text)
                                        .lineLimit(1)
                                    Circle()
                                        .fill(model.daemonStatus.signalConnected ? MobilePalette.mint : MobilePalette.cyan)
                                        .frame(width: 6, height: 6)
                                    Text(model.daemonStatus.signalConnected ? "云端在线" : "已登录")
                                        .font(.system(size: 11, weight: .medium))
                                        .foregroundStyle(MobilePalette.mint)
                                }
                                Text("\(cleanServerHost(bundle.serverUrl)) · \(model.daemonStatus.peers.count) 台设备")
                                    .font(.system(size: 11, design: .monospaced))
                                    .foregroundStyle(MobilePalette.secondary)
                                    .lineLimit(1)
                            }
                        } else {
                            VStack(alignment: .leading, spacing: 3) {
                                Text("登录 / 注册组网账号")
                                    .font(.system(size: 15, weight: .semibold))
                                    .foregroundStyle(MobilePalette.text)
                                Text("同步多机快照、开启 APNs 告警与手表协同")
                                    .font(.system(size: 11.5))
                                    .foregroundStyle(MobilePalette.secondary)
                                    .lineLimit(1)
                            }
                        }

                        Spacer(minLength: 4)
                        Image(systemName: "chevron.right")
                            .font(.system(size: 10, weight: .semibold))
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
                        settingsRowContent(
                            icon: "qrcode",
                            title: "兑换节点共享码",
                            value: "SM-XXXX"
                        )
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    // MARK: - Group 2: Notifications & Cross-Device

    private var crossDeviceAndAlertsGroup: some View {
        MobileGlassCard(cornerRadius: 18, padding: 0) {
            VStack(spacing: 0) {
                Button {
                    showingAlertPolicySheet = true
                } label: {
                    settingsRowContent(
                        icon: "bell.badge",
                        title: "告警消息推送（APNs）",
                        value: pushStatusLabel
                    )
                }
                .buttonStyle(.plain)

                Divider().overlay(MobilePalette.line).padding(.leading, 40)

                Button {
                    showingWatchSheet = true
                } label: {
                    settingsRowContent(
                        icon: "applewatch",
                        title: "Apple Watch 同步",
                        value: watchStatusSummary
                    )
                }
                .buttonStyle(.plain)
            }
        }
    }

    // MARK: - Group 3: Appearance & Security

    private var appearanceAndSecurityGroup: some View {
        MobileGlassCard(cornerRadius: 18, padding: 0) {
            VStack(spacing: 0) {
                // Appearance Mode Menu (System / Dark / Light)
                Menu {
                    ForEach(MobileAppearanceMode.allCases) { mode in
                        Button {
                            model.appearanceMode = mode
                        } label: {
                            HStack {
                                Text(mode.title)
                                if model.appearanceMode == mode {
                                    Image(systemName: "checkmark")
                                }
                            }
                        }
                    }
                } label: {
                    settingsRowContent(
                        icon: "circle.lefthalf.filled",
                        title: "外观主题",
                        value: model.appearanceMode.title
                    )
                }
                .buttonStyle(.plain)

                Divider().overlay(MobilePalette.line).padding(.leading, 40)

                NavigationLink {
                    TrustedHostKeysSubpage()
                        .environmentObject(model)
                } label: {
                    settingsRowContent(
                        icon: "key.viewfinder",
                        title: "已信任主机指纹",
                        value: "\(model.trustedHostKeys.count) 条"
                    )
                }
                .buttonStyle(.plain)

                if model.authBundle == nil && model.localServers.isEmpty || model.isDemoMode {
                    Divider().overlay(MobilePalette.line).padding(.leading, 40)

                    HStack(spacing: 11) {
                        Image(systemName: "sparkles")
                            .font(.system(size: 13.5, weight: .medium))
                            .foregroundStyle(MobilePalette.secondary)
                            .frame(width: 18)
                        Text("演示预览模式")
                            .font(.system(size: 14, weight: .medium))
                            .foregroundStyle(MobilePalette.text)
                        Spacer()
                        Toggle("", isOn: $model.isDemoMode)
                            .labelsHidden()
                    }
                    .padding(.horizontal, 14)
                    .frame(height: 46)
                }
            }
        }
    }

    private var watchStatusSummary: String {
        if !watchSync.isPaired {
            return "未配对手表"
        }
        if watchSync.isReachable {
            return "蓝牙直连可达"
        }
        if !watchSync.isWatchAppInstalled {
            return "未安装手表应用"
        }
        return "后台队列同步"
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
            .font(.system(size: 11, weight: .semibold))
            .tracking(0.4)
            .foregroundStyle(MobilePalette.muted)
            .padding(.horizontal, 4)
            .padding(.top, 2)
    }

    private func settingsRowContent(icon: String, title: String, value: String) -> some View {
        HStack(spacing: 11) {
            Image(systemName: icon)
                .font(.system(size: 13.5, weight: .medium))
                .foregroundStyle(MobilePalette.secondary)
                .frame(width: 18)
            Text(title)
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(MobilePalette.text)
            Spacer(minLength: 4)
            Text(value)
                .font(.system(size: 12.5, design: .monospaced))
                .foregroundStyle(MobilePalette.secondary)
            Image(systemName: "chevron.right")
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(MobilePalette.muted)
        }
        .padding(.horizontal, 14)
        .frame(height: 46)
        .contentShape(Rectangle())
    }
}

// MARK: - Subpage 1: Local SSH Servers Management (With Delete Confirmation)

private struct LocalServersSubpage: View {
    @EnvironmentObject private var model: MobileAppModel
    @State private var showingAddServer = false
    @State private var editingServer: ServerDefinition?
    @State private var pendingDeleteServer: ServerDefinition?

    var body: some View {
        ZStack {
            MobileAmbientCanvas(ambientTint: MobilePalette.pulse)

            ScrollView(showsIndicators: false) {
                VStack(spacing: 12) {
                    if model.localServers.isEmpty {
                        MobileGlassCard(cornerRadius: 20, padding: 24) {
                            VStack(spacing: 10) {
                                Image(systemName: "server.rack")
                                    .font(.system(size: 28))
                                    .foregroundStyle(MobilePalette.secondary)
                                Text("暂无本地 SSH 主机")
                                    .font(.system(size: 15.5, weight: .bold))
                                    .foregroundStyle(MobilePalette.text)
                                Text("密码与私钥严格加密保存在 iOS 钥匙串，支持直连、跳板与组网穿透。")
                                    .font(.system(size: 12.5))
                                    .foregroundStyle(MobilePalette.secondary)
                                    .multilineTextAlignment(.center)
                                Button {
                                    showingAddServer = true
                                } label: {
                                    Text("添加主机")
                                        .font(.system(size: 13, weight: .bold))
                                        .padding(.horizontal, 16)
                                        .padding(.vertical, 9)
                                        .background(MobilePalette.ctaFill, in: Capsule())
                                        .foregroundStyle(MobilePalette.ctaForeground)
                                }
                                .buttonStyle(.plain)
                                .padding(.top, 4)
                            }
                            .frame(maxWidth: .infinity)
                        }
                    } else {
                        ForEach(model.localServers) { srv in
                            MobileGlassCard(cornerRadius: 17, padding: 13) {
                                HStack(spacing: 10) {
                                    Button {
                                        editingServer = srv
                                    } label: {
                                        VStack(alignment: .leading, spacing: 3) {
                                            Text(srv.displayName)
                                                .font(.system(size: 15, weight: .semibold))
                                                .foregroundStyle(MobilePalette.text)
                                                .lineLimit(1)
                                            Text(srv.isPeerSelfHost ? "免 sshd · \(srv.peerNodeID ?? "")" : "\(srv.username)@\(srv.host):\(srv.port)")
                                                .font(.system(size: 11.5, design: .monospaced))
                                                .foregroundStyle(MobilePalette.secondary)
                                                .lineLimit(1)
                                        }
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                        .contentShape(Rectangle())
                                    }
                                    .buttonStyle(.plain)

                                    Button {
                                        _ = model.openTerminalForHost(srv.id)
                                    } label: {
                                        Image(systemName: "terminal.fill")
                                            .font(.system(size: 12, weight: .semibold))
                                            .foregroundStyle(MobilePalette.pulse)
                                            .frame(width: 32, height: 32)
                                            .background(MobilePalette.elevated, in: Circle())
                                    }
                                    .buttonStyle(.plain)
                                    .accessibilityLabel("连接终端")

                                    Menu {
                                        Button {
                                            editingServer = srv
                                        } label: {
                                            Label("编辑主机配置", systemImage: "pencil")
                                        }
                                        Button {
                                            _ = model.openTerminalForHost(srv.id)
                                        } label: {
                                            Label("打开排障终端", systemImage: "terminal")
                                        }
                                        Divider()
                                        Button(role: .destructive) {
                                            pendingDeleteServer = srv
                                        } label: {
                                            Label("删除主机…", systemImage: "trash")
                                        }
                                    } label: {
                                        Image(systemName: "ellipsis")
                                            .font(.system(size: 12, weight: .bold))
                                            .foregroundStyle(MobilePalette.secondary)
                                            .frame(width: 32, height: 32)
                                            .background(MobilePalette.elevated, in: Circle())
                                    }
                                }
                            }
                        }
                    }
                }
                .padding(16)
            }
        }
        .navigationTitle("本地 SSH 主机")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    showingAddServer = true
                } label: {
                    Image(systemName: "plus")
                        .fontWeight(.semibold)
                }
            }
        }
        .sheet(isPresented: $showingAddServer) {
            ServerEditorSheet(existing: nil)
                .environmentObject(model)
        }
        .sheet(item: $editingServer) { srv in
            ServerEditorSheet(existing: srv)
                .environmentObject(model)
        }
        .confirmationDialog(
            "确认删除此主机？",
            isPresented: Binding(
                get: { pendingDeleteServer != nil },
                set: { if !$0 { pendingDeleteServer = nil } }
            ),
            titleVisibility: .visible,
            presenting: pendingDeleteServer
        ) { srv in
            Button("删除「\(srv.displayName)」及凭据", role: .destructive) {
                model.deleteServer(id: srv.id)
                pendingDeleteServer = nil
            }
            Button("取消", role: .cancel) {
                pendingDeleteServer = nil
            }
        }
    }
}

// MARK: - SSH Jump Channels Management Sheet (Hosted from Servers & Terminal Workspace)

struct JumpChannelsSheet: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var model: MobileAppModel

    var body: some View {
        NavigationStack {
            JumpChannelsSubpage()
                .environmentObject(model)
                .toolbar {
                    ToolbarItem(placement: .topBarLeading) {
                        Button("完成") { dismiss() }
                    }
                }
        }
    }
}

struct JumpChannelsSubpage: View {
    @EnvironmentObject private var model: MobileAppModel
    @State private var showingAddJump = false
    @State private var editingJump: SSHJumpChannel?
    @State private var pendingDeleteJump: SSHJumpChannel?

    var body: some View {
        ZStack {
            MobileAmbientCanvas(ambientTint: MobilePalette.pulse)

            if model.jumpChannels.isEmpty {
                ScrollView(showsIndicators: false) {
                    MobileGlassCard(cornerRadius: 20, padding: 24) {
                        VStack(spacing: 10) {
                            Image(systemName: "point.topleft.down.curvedto.point.bottomright.up")
                                .font(.system(size: 28))
                                .foregroundStyle(MobilePalette.secondary)
                            Text("暂无 SSH 跳板通道")
                                .font(.system(size: 15.5, weight: .bold))
                                .foregroundStyle(MobilePalette.text)
                            Text("添加堡垒机或公网跳板后，内网目标主机可直接复用跳板隧道。")
                                .font(.system(size: 12.5))
                                .foregroundStyle(MobilePalette.secondary)
                                .multilineTextAlignment(.center)
                            Button {
                                showingAddJump = true
                            } label: {
                                Text("添加跳板通道")
                                    .font(.system(size: 13, weight: .bold))
                                    .padding(.horizontal, 16)
                                    .padding(.vertical, 9)
                                    .background(MobilePalette.ctaFill, in: Capsule())
                                    .foregroundStyle(MobilePalette.ctaForeground)
                            }
                            .buttonStyle(.plain)
                            .padding(.top, 4)
                        }
                        .frame(maxWidth: .infinity)
                    }
                    .padding(16)
                }
            } else {
                List {
                    ForEach(model.jumpChannels) { jump in
                        MobileGlassCard(cornerRadius: 17, padding: 13) {
                            Button {
                                editingJump = jump
                            } label: {
                                HStack(spacing: 10) {
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text(jump.displayName)
                                            .font(.system(size: 15, weight: .semibold))
                                            .foregroundStyle(MobilePalette.text)
                                        Text("\(jump.username)@\(jump.host):\(jump.port)")
                                            .font(.system(size: 11.5, design: .monospaced))
                                            .foregroundStyle(MobilePalette.secondary)
                                    }
                                    .frame(maxWidth: .infinity, alignment: .leading)

                                    Image(systemName: "chevron.right")
                                        .font(.system(size: 11, weight: .semibold))
                                        .foregroundStyle(MobilePalette.muted)
                                }
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                        .listRowBackground(Color.clear)
                        .listRowSeparator(.hidden)
                        .listRowInsets(EdgeInsets(top: 5, leading: 16, bottom: 5, trailing: 16))
                        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                            Button(role: .destructive) {
                                UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                                pendingDeleteJump = jump
                            } label: {
                                Label("删除", systemImage: "trash")
                            }
                            Button {
                                editingJump = jump
                            } label: {
                                Label("编辑", systemImage: "pencil")
                            }
                            .tint(.indigo)
                        }
                    }
                }
                .listStyle(.plain)
                .scrollContentBackground(.hidden)
            }
        }
        .navigationTitle("SSH 跳板通道")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    showingAddJump = true
                } label: {
                    Image(systemName: "plus")
                        .fontWeight(.semibold)
                }
            }
        }
        .sheet(isPresented: $showingAddJump) {
            JumpChannelEditorSheet(existing: nil)
                .environmentObject(model)
        }
        .sheet(item: $editingJump) { jump in
            JumpChannelEditorSheet(existing: jump)
                .environmentObject(model)
        }
        .confirmationDialog(
            "确认删除此跳板通道？",
            isPresented: Binding(
                get: { pendingDeleteJump != nil },
                set: { if !$0 { pendingDeleteJump = nil } }
            ),
            titleVisibility: .visible,
            presenting: pendingDeleteJump
        ) { jump in
            Button("删除「\(jump.displayName)」", role: .destructive) {
                model.deleteJumpChannel(id: jump.id)
                pendingDeleteJump = nil
            }
            Button("取消", role: .cancel) {
                pendingDeleteJump = nil
            }
        }
    }
}

// MARK: - Subpage 3: Trusted Host Key Fingerprints (With Reset Confirmation)

private struct TrustedHostKeysSubpage: View {
    @EnvironmentObject private var model: MobileAppModel
    @State private var pendingResetItem: MobileTrustedHostKey?

    var body: some View {
        ZStack {
            MobileAmbientCanvas(ambientTint: MobilePalette.pulse)

            ScrollView(showsIndicators: false) {
                VStack(spacing: 12) {
                    if model.trustedHostKeys.isEmpty {
                        MobileGlassCard(cornerRadius: 20, padding: 24) {
                            VStack(spacing: 10) {
                                Image(systemName: "key.viewfinder")
                                    .font(.system(size: 28))
                                    .foregroundStyle(MobilePalette.secondary)
                                Text("暂无已信任主机指纹")
                                    .font(.system(size: 15.5, weight: .bold))
                                    .foregroundStyle(MobilePalette.text)
                                Text("首次建立 SSH 连接并确认指纹后将记录在此；重装远端系统后可在此重置。")
                                    .font(.system(size: 12.5))
                                    .foregroundStyle(MobilePalette.secondary)
                                    .multilineTextAlignment(.center)
                            }
                            .frame(maxWidth: .infinity)
                        }
                    } else {
                        ForEach(model.trustedHostKeys) { item in
                            MobileGlassCard(cornerRadius: 17, padding: 13) {
                                HStack(spacing: 10) {
                                    VStack(alignment: .leading, spacing: 4) {
                                        Text("\(item.target) · \(item.keyType)")
                                            .font(.system(size: 13.5, weight: .semibold))
                                            .foregroundStyle(MobilePalette.text)
                                        Text(item.fingerprint)
                                            .font(.system(size: 11, design: .monospaced))
                                            .foregroundStyle(MobilePalette.pulse)
                                            .lineLimit(1)
                                            .textSelection(.enabled)
                                    }
                                    Spacer()
                                    Button("重置", role: .destructive) {
                                        pendingResetItem = item
                                    }
                                    .font(.system(size: 12, weight: .semibold))
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 5.5)
                                    .background(MobilePalette.coral.opacity(0.14), in: Capsule())
                                    .foregroundStyle(MobilePalette.coral)
                                    .buttonStyle(.plain)
                                }
                            }
                        }
                    }
                }
                .padding(16)
            }
        }
        .navigationTitle("已信任主机指纹")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    Task { await model.refreshTrustedHostKeys() }
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
            }
        }
        .confirmationDialog(
            "确认重置此主机指纹？",
            isPresented: Binding(
                get: { pendingResetItem != nil },
                set: { if !$0 { pendingResetItem = nil } }
            ),
            titleVisibility: .visible,
            presenting: pendingResetItem
        ) { item in
            Button("清除「\(item.target)」历史指纹", role: .destructive) {
                Task { await model.resetTrustedHostKey(item.scopeKey) }
                pendingResetItem = nil
            }
            Button("取消", role: .cancel) {
                pendingResetItem = nil
            }
        }
    }
}

// MARK: - Sheet 1: Cloud & Mesh Account Modal

private struct CloudAccountSheet: View {
    private enum Field { case url, user, pass }

    @EnvironmentObject private var model: MobileAppModel
    @Environment(\.dismiss) private var dismiss

    @State private var serverURLInput = ""
    @State private var usernameInput = ""
    @State private var passwordInput = ""
    @State private var isRegisterMode = false
    @State private var showingLogoutConfirm = false
    @FocusState private var focusedField: Field?

    var body: some View {
        NavigationStack {
            ZStack {
                MobileAmbientCanvas(ambientTint: MobilePalette.pulse)

                ScrollView {
                    VStack(spacing: 14) {
                        if let bundle = model.authBundle {
                            MobileGlassCard(cornerRadius: 18, padding: 16) {
                                VStack(alignment: .leading, spacing: 11) {
                                    MobileBentoHeader(icon: "person.crop.circle.badge.checkmark", title: "当前组网账号")

                                    detailRow("用户名", "\(bundle.user.username) (\(bundle.user.role))")
                                    detailRow("服务端点", bundle.serverUrl)
                                    detailRow("连线状态", model.daemonStatus.signalConnected ? "在线连接" : "重连中")
                                    detailRow("互联节点", "\(model.daemonStatus.peers.count) 台")

                                    HStack(spacing: 10) {
                                        Button {
                                            Task {
                                                await model.refreshMeshPeers()
                                                await model.refreshSnapshotsOnce()
                                            }
                                        } label: {
                                            Label("刷新节点与快照", systemImage: "arrow.clockwise")
                                                .font(.system(size: 13, weight: .semibold))
                                                .frame(maxWidth: .infinity)
                                                .padding(.vertical, 10)
                                                .background(MobilePalette.elevated, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                                                .foregroundStyle(MobilePalette.text)
                                        }
                                        .buttonStyle(.plain)

                                        Button(role: .destructive) {
                                            showingLogoutConfirm = true
                                        } label: {
                                            Text("退出登录")
                                                .font(.system(size: 13, weight: .semibold))
                                                .padding(.horizontal, 16)
                                                .padding(.vertical, 10)
                                                .background(MobilePalette.coral.opacity(0.15), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                                                .foregroundStyle(MobilePalette.coral)
                                        }
                                        .buttonStyle(.plain)
                                    }
                                    .padding(.top, 4)
                                }
                            }
                        } else {
                            MobileGlassCard(cornerRadius: 18, padding: 16) {
                                VStack(alignment: .leading, spacing: 12) {
                                    Picker("模式", selection: $isRegisterMode) {
                                        Text("账号登录").tag(false)
                                        Text("注册新账号").tag(true)
                                    }
                                    .pickerStyle(.segmented)

                                    TextField("服务端地址 (https://mesh.example.com)", text: $serverURLInput)
                                        .focused($focusedField, equals: .url)
                                        .textInputAutocapitalization(.never)
                                        .autocorrectionDisabled()
                                        .keyboardType(.URL)
                                        .submitLabel(.next)
                                        .onSubmit { focusedField = .user }
                                        .padding(11)
                                        .background(MobilePalette.elevated, in: RoundedRectangle(cornerRadius: 11, style: .continuous))

                                    TextField("用户名", text: $usernameInput)
                                        .focused($focusedField, equals: .user)
                                        .textInputAutocapitalization(.never)
                                        .autocorrectionDisabled()
                                        .submitLabel(.next)
                                        .onSubmit { focusedField = .pass }
                                        .padding(11)
                                        .background(MobilePalette.elevated, in: RoundedRectangle(cornerRadius: 11, style: .continuous))

                                    SecureField("密码", text: $passwordInput)
                                        .focused($focusedField, equals: .pass)
                                        .submitLabel(.go)
                                        .onSubmit { submitAuth() }
                                        .padding(11)
                                        .background(MobilePalette.elevated, in: RoundedRectangle(cornerRadius: 11, style: .continuous))

                                    if !model.authErrorMessage.isEmpty {
                                        Text(model.authErrorMessage)
                                            .font(.system(size: 12))
                                            .foregroundStyle(MobilePalette.coral)
                                    }

                                    Button(action: submitAuth) {
                                        HStack(spacing: 6) {
                                            if model.isAuthenticating {
                                                ProgressView().scaleEffect(0.85)
                                            }
                                            Text(isRegisterMode ? "注册并接入" : "登录并同步")
                                                .font(.system(size: 14, weight: .bold))
                                        }
                                        .frame(maxWidth: .infinity)
                                        .padding(.vertical, 12)
                                        .background(MobilePalette.ctaFill, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                                        .foregroundStyle(MobilePalette.ctaForeground)
                                    }
                                    .buttonStyle(.plain)
                                    .disabled(model.isAuthenticating)
                                }
                            }
                        }
                    }
                    .padding(16)
                }
            }
            .navigationTitle("组网与多端账号")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
            .confirmationDialog("确认退出当前账号？", isPresented: $showingLogoutConfirm, titleVisibility: .visible) {
                Button("退出登录", role: .destructive) {
                    Task {
                        await model.logout()
                        dismiss()
                    }
                }
                Button("取消", role: .cancel) {}
            }
        }
        .presentationDetents([.medium, .large])
    }

    private func submitAuth() {
        focusedField = nil
        Task {
            await model.loginOrRegister(
                isRegister: isRegisterMode,
                serverURL: serverURLInput,
                username: usernameInput,
                password: passwordInput
            )
            if model.authBundle != nil {
                passwordInput = ""
                dismiss()
            }
        }
    }

    private func detailRow(_ label: String, _ value: String) -> some View {
        HStack {
            Text(label)
                .foregroundStyle(MobilePalette.secondary)
            Spacer()
            Text(value)
                .font(.system(size: 12.5, weight: .medium, design: .monospaced))
                .foregroundStyle(MobilePalette.text)
                .lineLimit(1)
        }
        .font(.system(size: 12.5))
    }
}

// MARK: - Sheet 2: Share Code Redemption Modal

private struct ShareRedeemSheet: View {
    @EnvironmentObject private var model: MobileAppModel
    @Environment(\.dismiss) private var dismiss
    @State private var code = ""
    @State private var feedback = ""
    @State private var isError = false

    var body: some View {
        NavigationStack {
            ZStack {
                MobileAmbientCanvas(ambientTint: MobilePalette.pulse)

                VStack(spacing: 14) {
                    MobileGlassCard(cornerRadius: 18, padding: 16) {
                        VStack(alignment: .leading, spacing: 12) {
                            MobileBentoHeader(icon: "qrcode", title: "输入节点共享码")
                            TextField("SM-XXXX-XXXX", text: $code)
                                .textInputAutocapitalization(.characters)
                                .autocorrectionDisabled()
                                .font(.system(size: 15, weight: .semibold, design: .monospaced))
                                .padding(12)
                                .background(MobilePalette.elevated, in: RoundedRectangle(cornerRadius: 11, style: .continuous))

                            if !feedback.isEmpty {
                                Text(feedback)
                                    .font(.system(size: 12))
                                    .foregroundStyle(isError ? MobilePalette.coral : MobilePalette.mint)
                            }

                            Button {
                                Task { await redeem() }
                            } label: {
                                Text("兑换接入")
                                    .font(.system(size: 14, weight: .bold))
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 11)
                                    .background(MobilePalette.ctaFill, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                                    .foregroundStyle(MobilePalette.ctaForeground)
                            }
                            .buttonStyle(.plain)
                            .disabled(code.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        }
                    }
                    Spacer()
                }
                .padding(16)
            }
            .navigationTitle("兑换共享节点")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
        }
        .presentationDetents([.medium])
    }

    private func redeem() async {
        let trimmed = code.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        do {
            let grant = try await model.redeemShareCode(trimmed)
            isError = false
            feedback = "已接入共享节点：\(grant.nodeName)"
            code = ""
        } catch {
            isError = true
            feedback = "兑换失败：\(error.localizedDescription)"
        }
    }
}

// MARK: - Sheet 3: Apple Watch Zero-Input Sync Modal

private struct WatchSyncDetailSheet: View {
    @EnvironmentObject private var model: MobileAppModel
    @ObservedObject private var watchSync = WatchSyncCoordinator.shared
    @Environment(\.dismiss) private var dismiss
    @State private var statusMessage = ""
    @State private var isPushing = false
    @State private var isStatusError = false

    private var pairingStatusText: String {
        if !watchSync.isPaired {
            return "未配对手表"
        }
        if watchSync.isReachable {
            return "蓝牙直连可达"
        }
        if !watchSync.isWatchAppInstalled {
            return "未安装手表应用"
        }
        return "后台队列同步"
    }

    var body: some View {
        NavigationStack {
            ZStack {
                MobileAmbientCanvas(ambientTint: MobilePalette.pulse)

                ScrollView {
                    VStack(spacing: 14) {
                        MobileGlassCard(cornerRadius: 18, padding: 16) {
                            VStack(alignment: .leading, spacing: 11) {
                                MobileBentoHeader(icon: "applewatch", title: "WATCH 蓝牙与云端双通道")

                                row("配对状态", pairingStatusText)
                                row("手表端应用", watchSync.isWatchAppInstalled ? "已安装" : (watchSync.isReachable ? "运行中" : "未检测到"))
                                row("只读云令牌", watchSync.maskedWatchToken)
                                row("表盘复杂功能", watchSync.isComplicationEnabled ? "高优直推通道" : "标准同步")
                                row("最近同步", MobileFormat.clockTime(watchSync.lastSyncedAt))

                                if !watchSync.lastSyncError.isEmpty {
                                    HStack(alignment: .top, spacing: 6) {
                                        Image(systemName: "exclamationmark.triangle.fill")
                                            .font(.system(size: 12, weight: .semibold))
                                            .foregroundStyle(MobilePalette.coral)
                                            .padding(.top, 1)
                                        Text(watchSync.lastSyncError)
                                            .font(.system(size: 12, weight: .medium))
                                            .foregroundStyle(MobilePalette.coral)
                                            .fixedSize(horizontal: false, vertical: true)
                                    }
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(10)
                                    .background(MobilePalette.coral.opacity(0.12), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                                }

                                if !statusMessage.isEmpty && (!isStatusError || statusMessage != watchSync.lastSyncError) {
                                    Text(statusMessage)
                                        .font(.system(size: 12, weight: .medium))
                                        .foregroundStyle(isStatusError ? MobilePalette.coral : MobilePalette.mint)
                                        .fixedSize(horizontal: false, vertical: true)
                                }

                                HStack(spacing: 10) {
                                    Button {
                                        Task { await pushSnapshotNow() }
                                    } label: {
                                        HStack(spacing: 6) {
                                            if isPushing {
                                                ProgressView()
                                                    .scaleEffect(0.8)
                                                    .tint(MobilePalette.ctaForeground)
                                            } else {
                                                Image(systemName: "bolt.horizontal.fill")
                                            }
                                            Text(isPushing ? "正在同步…" : "立即推送至手表")
                                        }
                                        .font(.system(size: 13, weight: .bold))
                                        .frame(maxWidth: .infinity)
                                        .padding(.vertical, 11)
                                        .background(MobilePalette.ctaFill, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                                        .foregroundStyle(MobilePalette.ctaForeground)
                                        .opacity(isPushing ? 0.72 : 1.0)
                                    }
                                    .buttonStyle(.plain)
                                    .disabled(isPushing)

                                    if let bundle = model.authBundle {
                                        Button {
                                            Task { await rotateTokenNow(bundle: bundle) }
                                        } label: {
                                            Text("轮换令牌")
                                                .font(.system(size: 13, weight: .semibold))
                                                .padding(.horizontal, 14)
                                                .padding(.vertical, 11)
                                                .background(MobilePalette.elevated, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                                                .foregroundStyle(MobilePalette.text)
                                                .opacity(isPushing ? 0.6 : 1.0)
                                        }
                                        .buttonStyle(.plain)
                                        .disabled(isPushing)
                                    }
                                }
                                .padding(.top, 4)
                            }
                        }
                    }
                    .padding(16)
                }
            }
            .navigationTitle("Apple Watch 协同")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
        }
        .presentationDetents([.medium, .large])
    }

    private func pushSnapshotNow() async {
        guard !isPushing else { return }
        isPushing = true
        defer { isPushing = false }

        let outcome = await model.pushWatchSnapshotNow()
        switch outcome {
        case .deliveredRealtime(let hostCount):
            isStatusError = false
            statusMessage = "已通过蓝牙实时送达手表（共 \(hostCount) 台主机）。"
        case .queuedBackground(let hostCount):
            isStatusError = false
            statusMessage = "手表未在前台，已写入后台同步队列（共 \(hostCount) 台主机）。"
        case .notConfiguredOnPhone(let reason):
            isStatusError = true
            statusMessage = reason
        case .failed(let reason):
            isStatusError = true
            statusMessage = reason
        }
    }

    private func rotateTokenNow(bundle: MobileAuthBundle) async {
        guard !isPushing else { return }
        isPushing = true
        defer { isPushing = false }

        do {
            let catalog = WatchCatalog(hosts: Array(model.realMergedHosts.prefix(128)))
            let activeBundle = model.authBundle ?? bundle
            let outcome = try await watchSync.rotateWatchToken(
                serverURL: activeBundle.serverUrl,
                accessToken: activeBundle.accessToken,
                apiClient: model.apiClient,
                catalog: catalog,
                authState: .authenticated,
                userInitiated: true
            )
            switch outcome {
            case .deliveredRealtime(let hostCount):
                isStatusError = false
                statusMessage = "已轮换只读令牌并通过蓝牙实时送达手表（共 \(hostCount) 台主机）。"
            case .queuedBackground(let hostCount):
                isStatusError = false
                statusMessage = "已轮换只读令牌，手表未在前台，已写入后台同步队列（共 \(hostCount) 台主机）。"
            case .notConfiguredOnPhone(let reason), .failed(let reason):
                isStatusError = true
                statusMessage = "令牌已轮换，但同步手表失败：\(reason)"
            }
        } catch {
            isStatusError = true
            statusMessage = "轮换令牌失败：\(error.localizedDescription)"
        }
    }

    private func row(_ label: String, _ value: String) -> some View {
        HStack {
            Text(label)
                .foregroundStyle(MobilePalette.secondary)
            Spacer()
            Text(value)
                .font(.system(size: 12.5, weight: .medium, design: .monospaced))
                .foregroundStyle(MobilePalette.text)
        }
        .font(.system(size: 12.5))
    }
}

// MARK: - Server Editor Sheet (Shared with FleetDashboardView)

struct ServerEditorSheet: View {
    @EnvironmentObject private var model: MobileAppModel
    @Environment(\.dismiss) private var dismiss

    let existing: ServerDefinition?
    var prefillID: UUID? = nil
    var prefillName: String = ""

    @State private var name: String = ""
    @State private var channelKind: String = "direct"
    @State private var host: String = ""
    @State private var port: String = "22"
    @State private var username: String = "root"
    @State private var authMethod: AuthenticationMethod = .password
    @State private var password: String = ""
    @State private var privateKeyPEM: String = ""
    @State private var passphrase: String = ""
    @State private var jumpID: UUID?
    @State private var peerNodeID: String = ""
    @State private var errorText: String = ""

    var body: some View {
        NavigationStack {
            Form {
                Section("基本信息与通道") {
                    TextField("显示名称（如 hk-prod-01）", text: $name)
                    Picker("连接通道", selection: $channelKind) {
                        Text("SSH 直连").tag("direct")
                        Text("SSH 跳板机").tag("jump")
                        Text("内网穿透（经组网）").tag("mesh_subnet")
                        Text("直连（免 SSHD）").tag("mesh_peer")
                    }
                }

                if channelKind == "jump" {
                    Section("跳板机") {
                        Picker("跳板通道", selection: $jumpID) {
                            Text("请选择…").tag(UUID?.none)
                            ForEach(model.jumpChannels) { j in
                                Text(j.displayName).tag(UUID?.some(j.id))
                            }
                        }
                    }
                }

                if channelKind == "mesh_subnet" || channelKind == "mesh_peer" {
                    Section("组网节点") {
                        if !model.daemonStatus.peers.isEmpty {
                            Picker("已知节点", selection: $peerNodeID) {
                                Text("请选择…").tag("")
                                ForEach(model.daemonStatus.peers, id: \.node.id) { p in
                                    Text(p.node.name.isEmpty ? p.node.hostname : p.node.name).tag(p.node.id)
                                }
                            }
                        }
                        TextField("组网节点 ID", text: $peerNodeID)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                    }
                }

                if channelKind != "mesh_peer" {
                    Section("目标地址") {
                        TextField("IP 或域名", text: $host)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .keyboardType(.URL)
                        TextField("端口", text: $port)
                            .keyboardType(.numberPad)
                        TextField("用户名", text: $username)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                    }

                    Section("认证凭据（仅存本机钥匙串）") {
                        Picker("认证方式", selection: $authMethod) {
                            Text("密码").tag(AuthenticationMethod.password)
                            Text("SSH 私钥").tag(AuthenticationMethod.privateKey)
                        }
                        .pickerStyle(.segmented)

                        if authMethod == .password {
                            SecureField("SSH 登录密码", text: $password)
                        } else {
                            HStack {
                                Text("PEM / OpenSSH 私钥")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                Spacer()
                                Button("从剪贴板粘贴") {
                                    if let str = UIPasteboard.general.string, !str.isEmpty {
                                        privateKeyPEM = str
                                    }
                                }
                                .font(.caption.weight(.semibold))
                            }
                            TextEditor(text: $privateKeyPEM)
                                .font(.system(size: 11, design: .monospaced))
                                .frame(minHeight: 110)
                            SecureField("私钥口令 Passphrase（选填）", text: $passphrase)
                        }
                    }
                }

                if !errorText.isEmpty {
                    Section {
                        Text(errorText).foregroundStyle(MobilePalette.coral).font(.caption)
                    }
                }
            }
            .navigationTitle(existing == nil ? "添加主机" : "编辑主机")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") { save() }.fontWeight(.bold)
                }
            }
            .onAppear { populate() }
        }
    }

    private func populate() {
        if let srv = existing {
            name = srv.name
            host = srv.host
            port = String(srv.port)
            username = srv.username
            authMethod = srv.authentication == .privateKey ? .privateKey : .password
            jumpID = srv.jumpChannelID
            peerNodeID = srv.peerNodeID ?? ""
            if srv.isPeerSelfHost { channelKind = "mesh_peer" }
            else if srv.jumpChannelID != nil { channelKind = "jump" }
            else if srv.peerNodeID != nil { channelKind = "mesh_subnet" }
            else { channelKind = "direct" }

            let sec = MobileKeychainStore.shared.readServerSecrets(serverID: srv.id)
            password = sec.password
            privateKeyPEM = sec.privateKeyPEM
            passphrase = sec.passphrase
        } else {
            name = prefillName
        }
    }

    private func save() {
        let id = existing?.id ?? prefillID ?? UUID()
        let portNum = Int(port) ?? 22
        let isPeerSelf = channelKind == "mesh_peer"

        if !isPeerSelf {
            guard !host.trimmingCharacters(in: .whitespaces).isEmpty,
                  !username.trimmingCharacters(in: .whitespaces).isEmpty else {
                errorText = "请填写主机地址与 SSH 用户名。"
                return
            }
        } else if peerNodeID.trimmingCharacters(in: .whitespaces).isEmpty {
            errorText = "请选择组网节点。"
            return
        }

        let def = ServerDefinition(
            id: id,
            name: name.trimmingCharacters(in: .whitespaces),
            host: host.trimmingCharacters(in: .whitespaces),
            port: portNum,
            username: username.trimmingCharacters(in: .whitespaces),
            authentication: authMethod,
            privateKeyPath: authMethod == .privateKey ? "keychain://inline" : "",
            usesSSHConfig: false,
            connectionTimeoutSeconds: 30,
            jumpChannelID: channelKind == "jump" ? jumpID : nil,
            peerNodeID: (channelKind == "mesh_subnet" || isPeerSelf) ? peerNodeID.trimmingCharacters(in: .whitespaces) : nil,
            isPeerSelfHost: isPeerSelf
        )

        do {
            try model.upsertServer(def, secrets: .init(password: password, privateKeyPEM: privateKeyPEM, passphrase: passphrase))
            dismiss()
        } catch {
            errorText = error.localizedDescription
        }
    }
}

// MARK: - Jump Channel Editor Sheet

struct JumpChannelEditorSheet: View {
    @EnvironmentObject private var model: MobileAppModel
    @Environment(\.dismiss) private var dismiss

    let existing: SSHJumpChannel?

    @State private var name: String = ""
    @State private var host: String = ""
    @State private var port: String = "22"
    @State private var username: String = "root"
    @State private var auth: SSHAuthenticationMethod = .password
    @State private var password: String = ""
    @State private var privateKeyPEM: String = ""
    @State private var passphrase: String = ""
    @State private var errorText: String = ""

    var body: some View {
        NavigationStack {
            Form {
                Section("跳板机地址") {
                    TextField("名称（如 生产堡垒机）", text: $name)
                    TextField("IP 或域名", text: $host)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    TextField("端口", text: $port)
                        .keyboardType(.numberPad)
                    TextField("用户名", text: $username)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                }
                Section("认证凭据（仅存钥匙串）") {
                    Picker("方式", selection: $auth) {
                        Text("密码").tag(SSHAuthenticationMethod.password)
                        Text("SSH 私钥").tag(SSHAuthenticationMethod.privateKey)
                    }
                    .pickerStyle(.segmented)

                    if auth == .password {
                        SecureField("跳板登录密码", text: $password)
                    } else {
                        HStack {
                            Text("PEM / OpenSSH 私钥")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Spacer()
                            Button("从剪贴板粘贴") {
                                if let str = UIPasteboard.general.string, !str.isEmpty {
                                    privateKeyPEM = str
                                }
                            }
                            .font(.caption.weight(.semibold))
                        }
                        TextEditor(text: $privateKeyPEM)
                            .font(.system(size: 11, design: .monospaced))
                            .frame(minHeight: 100)
                        SecureField("私钥口令（选填）", text: $passphrase)
                    }
                }
                if !errorText.isEmpty {
                    Section { Text(errorText).foregroundStyle(MobilePalette.coral).font(.caption) }
                }
            }
            .navigationTitle(existing == nil ? "添加跳板通道" : "编辑跳板通道")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) { Button("保存") { save() }.fontWeight(.bold) }
            }
            .onAppear {
                if let j = existing {
                    name = j.name; host = j.host; port = String(j.port); username = j.username
                    auth = j.authentication == .privateKey ? .privateKey : .password
                    let sec = MobileKeychainStore.shared.readJumpSecrets(jumpID: j.id)
                    password = sec.password; privateKeyPEM = sec.privateKeyPEM; passphrase = sec.passphrase
                }
            }
        }
    }

    private func save() {
        let id = existing?.id ?? UUID()
        let portNum = Int(port) ?? 22
        guard !host.trimmingCharacters(in: .whitespaces).isEmpty,
              !username.trimmingCharacters(in: .whitespaces).isEmpty else {
            errorText = "请填写跳板主机地址与用户名。"
            return
        }
        let ch = SSHJumpChannel(
            id: id,
            name: name.trimmingCharacters(in: .whitespaces),
            host: host.trimmingCharacters(in: .whitespaces),
            port: portNum,
            username: username.trimmingCharacters(in: .whitespaces),
            authentication: auth,
            identityFile: auth == .privateKey ? "keychain://inline" : ""
        )
        do {
            try model.upsertJumpChannel(ch, secrets: .init(password: password, privateKeyPEM: privateKeyPEM, passphrase: passphrase))
            dismiss()
        } catch {
            errorText = error.localizedDescription
        }
    }
}
