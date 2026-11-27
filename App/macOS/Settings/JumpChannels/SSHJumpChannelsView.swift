import SwiftUI
import SSHMonCore

struct SSHJumpChannelsView: View {
    var model: AppModel
    @State private var editingChannel = SSHJumpChannel()
    @State private var editorPresented = false
    @State private var deleting: SSHJumpChannel?
    @State private var forgettingCredentials: SSHJumpChannel?
    @State private var resettingHostTrust: SSHJumpChannel?
    @State private var hoveredID: UUID?
    @State private var topologyPopoverID: UUID?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(model: AppModel) { self.model = model }

    private var busy: Bool { model.isUpdatingServers || model.isShuttingDown }
    private var totalBoundCount: Int { model.jumpChannels.reduce(0) { $0 + model.channelUseCount($1.id) } }
    private var anyProbing: Bool { model.jumpChannels.contains { model.probeState(forJumpChannel: $0.id).isProbing } }

    var body: some View {
        ZStack {
            VStack(alignment: .leading, spacing: 0) {
                SettingsCalmHeader(title: "跳板通道") {
                    Text(
                        model.jumpChannels.isEmpty
                            ? "复用企业堡垒机或公网跳板安全连接内网主机，支持关联统一身份凭证与实时连通探测"
                            : "\(model.jumpChannels.count) 条通道  ·  关联 \(totalBoundCount) 台内网主机"
                    )
                    .font(.system(size: 12.5)).foregroundStyle(MonitorColor.secondary)
                } actions: {
                    HStack(spacing: 8) {
                        if !model.jumpChannels.isEmpty {
                            Button { model.probeAllJumpChannels() } label: {
                                HStack(spacing: 5) {
                                    if anyProbing { ProgressView().controlSize(.mini) }
                                    else { Image(systemName: "bolt.horizontal.fill").font(.system(size: 10.5, weight: .semibold)) }
                                    Text("全部探测")
                                }
                            }.buttonStyle(SettingsNeutralButtonStyle()).fixedSize().disabled(busy || anyProbing)
                        }
                        Button {
                            editingChannel = SSHJumpChannel(); model.channelMessage = ""; editorPresented = true
                        } label: {
                            HStack(spacing: 5) { Image(systemName: "plus").font(.system(size: 11, weight: .semibold)); Text("新建通道") }
                        }.buttonStyle(SettingsPrimaryButtonStyle()).fixedSize().disabled(busy)
                    }
                }

                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        if !model.channelMessage.isEmpty {
                            SettingsCallout(text: model.channelMessage, icon: "info.circle", tint: MonitorColor.secondary)
                        }
                        if model.jumpChannels.isEmpty {
                            emptyChannelsCard
                        } else {
                            VStack(spacing: 0) {
                                ForEach(Array(model.jumpChannels.enumerated()), id: \.element.id) { index, channel in
                                    channelRow(channel)
                                    if index < model.jumpChannels.count - 1 {
                                        Rectangle().fill(SettingsPalette.divider).frame(height: 1).padding(.leading, 44)
                                    }
                                }
                            }
                            .background(SettingsPalette.card, in: RoundedRectangle(cornerRadius: SettingsMetrics.cardRadius, style: .continuous))
                            .overlay { RoundedRectangle(cornerRadius: SettingsMetrics.cardRadius, style: .continuous).strokeBorder(SettingsPalette.cardBorder, lineWidth: 1) }
                        }
                    }
                    .padding(.horizontal, SettingsMetrics.pageHorizontalPadding).padding(.bottom, 24)
                }
            }

            if editorPresented {
                SSHJumpChannelEditorSheet(
                    model: model, initialChannel: editingChannel,
                    onClose: { editorPresented = false }, onSaved: { editorPresented = false },
                    onRequestDelete: { deleting = $0 }, onRequestForgetCredentials: { forgettingCredentials = $0 },
                    onRequestResetTrust: { resettingHostTrust = $0 }
                ).transition(.opacity)
            }
        }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.14), value: editorPresented)
        .alert("删除此跳板通道？", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } })) {
            Button("取消", role: .cancel) { deleting = nil }
            Button("删除", role: .destructive) {
                if let value = deleting { model.deleteJumpChannel(value); editorPresented = false }
                deleting = nil
            }
        } message: {
            Text("将永久移除该通道配置，并清理为此跳板单独保存的钥匙串凭据（共享身份凭证不受影响）。")
        }
        .alert("清除此通道保存的凭据？", isPresented: Binding(get: { forgettingCredentials != nil }, set: { if !$0 { forgettingCredentials = nil } })) {
            Button("取消", role: .cancel) { forgettingCredentials = nil }
            Button("清除", role: .destructive) {
                if let value = forgettingCredentials { model.forgetJumpChannelCredentials(value) }
                forgettingCredentials = nil
            }
        } message: {
            Text("将断开关联会话并删除钥匙串中此跳板的独立密码或口令，通道配置与服务器绑定关系保留。")
        }
        .alert("重置此跳板的主机指纹？", isPresented: Binding(get: { resettingHostTrust != nil }, set: { if !$0 { resettingHostTrust = nil } })) {
            Button("取消", role: .cancel) { resettingHostTrust = nil }
            Button("清除旧指纹", role: .destructive) {
                if let value = resettingHostTrust { model.resetJumpChannelHostTrust(value) }
                resettingHostTrust = nil
            }
        } message: {
            Text("仅在跳板机重装或正常更换 SSH 主机密钥后使用。下次连接将重新提示核对 SHA256 指纹。")
        }
    }

    private var emptyChannelsCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("尚未创建 SSH 跳板通道").font(.system(size: 14, weight: .semibold))
            Text("配置一台本机可达的企业堡垒机或公网跳板机，可直接选用「身份凭证」库中的账号或密钥，在多台内网服务器中安全复用并实时可视化链路状态。")
                .font(.system(size: 12)).foregroundStyle(MonitorColor.secondary).lineSpacing(1.5)
            Button { editingChannel = SSHJumpChannel(); editorPresented = true } label: {
                Label("创建第一条跳板通道", systemImage: "plus")
            }.buttonStyle(SettingsPrimaryButtonStyle()).fixedSize().padding(.top, 2)
        }
        .padding(22).frame(maxWidth: .infinity, alignment: .leading)
        .background(SettingsPalette.card, in: RoundedRectangle(cornerRadius: SettingsMetrics.cardRadius, style: .continuous))
        .overlay { RoundedRectangle(cornerRadius: SettingsMetrics.cardRadius, style: .continuous).strokeBorder(SettingsPalette.cardBorder, lineWidth: 1) }
    }

    private func channelRow(_ channel: SSHJumpChannel) -> some View {
        let isHovered = hoveredID == channel.id
        let boundList = model.boundServers(forJumpChannel: channel.id)
        let count = boundList.count
        let probeState = model.probeState(forJumpChannel: channel.id)
        let linked = model.identity(for: channel.identityID)
        let effUser = channel.username.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? (linked?.username ?? "") : channel.username

        return HStack(spacing: 12) {
            Button { editingChannel = channel; model.channelMessage = ""; editorPresented = true } label: {
                HStack(spacing: 14) {
                    statusIndicator(for: probeState).frame(width: 10, height: 10)
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 7) {
                            Text(cleanLabel(channel.displayName)).font(.system(size: 14, weight: .semibold)).lineLimit(1)
                            if let linked { SettingsTagPill(text: "🔑 \(cleanLabel(linked.displayName))", tint: MonitorColor.mint) }
                            probeStatusPill(for: probeState)
                        }
                        Text("\(effUser.isEmpty ? "ssh" : effUser)@\(channel.host):\(channel.port)  ·  \(authSummary(channel: channel, identity: linked))")
                            .font(.system(size: 11.5, design: .monospaced)).foregroundStyle(SettingsPalette.tertiaryText).lineLimit(1).truncationMode(.middle)
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }.contentShape(Rectangle())
            }.buttonStyle(.plain)

            Button { topologyPopoverID = topologyPopoverID == channel.id ? nil : channel.id } label: {
                HStack(spacing: 4) {
                    Image(systemName: "point.3.connected.trianglepath.dotted").font(.system(size: 10))
                    Text(count > 0 ? "关联 \(count) 台" : "拓扑预览").font(.system(size: 11.5, weight: count > 0 ? .medium : .regular))
                }
                .foregroundStyle(count > 0 ? MonitorColor.secondary : SettingsPalette.tertiaryText)
                .padding(.horizontal, 8).padding(.vertical, 4).background(SettingsPalette.subtleFill, in: Capsule())
            }
            .buttonStyle(.plain)
            .popover(isPresented: Binding(get: { topologyPopoverID == channel.id }, set: { if !$0 && topologyPopoverID == channel.id { topologyPopoverID = nil } }), arrowEdge: .bottom) {
                LinkTopologyView(mode: .jumpFanOut(
                    channel: channel, identityName: linked?.displayName, probeState: probeState, boundServers: boundList,
                    serverStatusProvider: { sid in model.states[sid]?.isMonitoring == true },
                    onProbeChannel: { model.triggerBackgroundJumpProbe(channel) },
                    onSelectServer: { server in topologyPopoverID = nil; model.selectServer(server.id); model.settingsRoute = .connection }
                ))
            }

            SettingsInlineIconButton(symbol: "bolt.horizontal.fill", tint: MonitorColor.mint, active: probeState.isProbing, help: "实时探测此跳板连通性与延迟") {
                model.triggerBackgroundJumpProbe(channel)
            }.disabled(busy || probeState.isProbing)
        }
        .padding(.horizontal, 18).frame(height: 62).background(isHovered ? SettingsPalette.hover : .clear)
        .onHover { hoveredID = $0 ? channel.id : (hoveredID == channel.id ? nil : hoveredID) }
        .contextMenu {
            Button("编辑通道…") { editingChannel = channel; model.channelMessage = ""; editorPresented = true }
            Button("探测跳板连通性") { model.triggerBackgroundJumpProbe(channel) }.disabled(busy || probeState.isProbing)
            Divider()
            Button("重置跳板主机指纹…") { resettingHostTrust = channel }.disabled(model.isDemo || busy)
            Button("清除保存的凭据…", role: .destructive) { forgettingCredentials = channel }.disabled(model.isDemo || busy)
            Divider()
            Button("删除此通道…", role: .destructive) { deleting = channel }.disabled(busy || count > 0)
        }
    }

    @ViewBuilder
    private func statusIndicator(for state: JumpChannelProbeState) -> some View {
        switch state {
        case .probing: ProgressView().controlSize(.mini)
        case .reachable: Circle().fill(MonitorColor.mint).frame(width: 7.5, height: 7.5)
        case .failed: Circle().fill(MonitorColor.coral).frame(width: 7.5, height: 7.5)
        case .untested: Circle().fill(SettingsPalette.tertiaryText.opacity(0.45)).frame(width: 7, height: 7)
        }
    }

    @ViewBuilder
    private func probeStatusPill(for state: JumpChannelProbeState) -> some View {
        switch state {
        case .reachable(let ms, _, _): SettingsTagPill(text: "\(max(1, ms)) ms", tint: ms < 80 ? MonitorColor.mint : MonitorColor.copper)
        case .failed: SettingsTagPill(text: "探测失败", tint: MonitorColor.coral)
        case .probing: SettingsTagPill(text: "探测中…", tint: MonitorColor.blue)
        case .untested: EmptyView()
        }
    }

    private func authSummary(channel: SSHJumpChannel, identity: SSHIdentityProfile?) -> String {
        if let identity { return identity.authentication.title }
        let lang = AppLanguageStore.shared
        switch channel.authentication {
        case .password: return lang.tr("账号密码")
        case .privateKey: return lang.tr(channel.usesKeychainPrivateKey ? "钥匙串私钥" : "SSH 私钥")
        case .automatic: return lang.tr("SSH 代理")
        }
    }
}
