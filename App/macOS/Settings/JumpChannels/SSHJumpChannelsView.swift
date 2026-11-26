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
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(model: AppModel) {
        self.model = model
    }

    private var busy: Bool { model.isUpdatingServers || model.isShuttingDown }
    private var totalBoundCount: Int {
        model.jumpChannels.reduce(0) { $0 + model.channelUseCount($1.id) }
    }

    var body: some View {
        ZStack {
            VStack(alignment: .leading, spacing: 0) {
                SettingsCalmHeader(title: "跳板通道") {
                    Text(
                        model.jumpChannels.isEmpty
                            ? "复用企业堡垒机或公网跳板安全连接内网主机"
                            : "\(model.jumpChannels.count) 条通道  ·  关联 \(totalBoundCount) 台内网主机"
                    )
                    .font(.system(size: 12.5))
                    .foregroundStyle(MonitorColor.secondary)
                } actions: {
                    Button {
                        editingChannel = SSHJumpChannel()
                        model.channelMessage = ""
                        editorPresented = true
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: "plus")
                                .font(.system(size: 11, weight: .semibold))
                            Text("新建通道")
                        }
                    }
                    .buttonStyle(SettingsNeutralButtonStyle())
                    .fixedSize()
                    .disabled(busy)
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
                                        Rectangle()
                                            .fill(SettingsPalette.divider)
                                            .frame(height: 1)
                                            .padding(.leading, 42)
                                    }
                                }
                            }
                            .background(SettingsPalette.card, in: RoundedRectangle(cornerRadius: SettingsMetrics.cardRadius, style: .continuous))
                            .overlay {
                                RoundedRectangle(cornerRadius: SettingsMetrics.cardRadius, style: .continuous)
                                    .strokeBorder(SettingsPalette.cardBorder, lineWidth: 1)
                            }
                        }
                    }
                    .padding(.horizontal, SettingsMetrics.pageHorizontalPadding)
                    .padding(.bottom, 24)
                }
            }

            if editorPresented {
                SSHJumpChannelEditorSheet(
                    model: model,
                    initialChannel: editingChannel,
                    onClose: { editorPresented = false },
                    onSaved: { editorPresented = false },
                    onRequestDelete: { deleting = $0 },
                    onRequestForgetCredentials: { forgettingCredentials = $0 },
                    onRequestResetTrust: { resettingHostTrust = $0 }
                )
                .transition(.opacity)
            }
        }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.14), value: editorPresented)
        .alert("删除此跳板通道？", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } })) {
            Button("取消", role: .cancel) { deleting = nil }
            Button("删除", role: .destructive) {
                if let value = deleting {
                    model.deleteJumpChannel(value)
                    editorPresented = false
                }
                deleting = nil
            }
        } message: {
            Text("将永久移除该通道配置，并清理保存在钥匙串中的跳板凭据。")
        }
        .alert("清除此通道保存的凭据？", isPresented: Binding(get: { forgettingCredentials != nil }, set: { if !$0 { forgettingCredentials = nil } })) {
            Button("取消", role: .cancel) { forgettingCredentials = nil }
            Button("清除", role: .destructive) {
                if let value = forgettingCredentials { model.forgetJumpChannelCredentials(value) }
                forgettingCredentials = nil
            }
        } message: {
            Text("将断开关联会话并删除钥匙串中的跳板密码或私钥口令，通道配置与服务器绑定关系保留。")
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
            Text("尚未创建 SSH 跳板通道")
                .font(.system(size: 14, weight: .semibold))
            Text("配置一台本机可达的企业堡垒机或公网跳板机，保存后即可在多台内网服务器中直接复用，凭据与主机指纹严格隔离。")
                .font(.system(size: 12))
                .foregroundStyle(MonitorColor.secondary)
                .lineSpacing(1.5)

            Button {
                editingChannel = SSHJumpChannel()
                editorPresented = true
            } label: {
                Label("创建第一条跳板通道", systemImage: "plus")
            }
            .buttonStyle(SettingsNeutralButtonStyle())
            .fixedSize()
            .padding(.top, 2)
        }
        .padding(22)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(SettingsPalette.card, in: RoundedRectangle(cornerRadius: SettingsMetrics.cardRadius, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: SettingsMetrics.cardRadius, style: .continuous)
                .strokeBorder(SettingsPalette.cardBorder, lineWidth: 1)
        }
    }

    private func channelRow(_ channel: SSHJumpChannel) -> some View {
        let isHovered = hoveredID == channel.id
        let count = model.channelUseCount(channel.id)

        return Button {
            editingChannel = channel
            model.channelMessage = ""
            editorPresented = true
        } label: {
            HStack(spacing: 14) {
                Circle()
                    .fill(count > 0 ? MonitorColor.mint.opacity(0.85) : SettingsPalette.tertiaryText.opacity(0.5))
                    .frame(width: 7, height: 7)

                VStack(alignment: .leading, spacing: 3) {
                    Text(cleanLabel(channel.displayName))
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(MonitorColor.text)
                        .lineLimit(1)

                    Text("\(channel.username)@\(channel.host):\(String(channel.port))  ·  \(authLabel(channel.authentication))")
                        .font(.system(size: 11.5))
                        .foregroundStyle(SettingsPalette.tertiaryText)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                Text(count > 0 ? "关联 \(count) 台" : "未关联")
                    .font(.system(size: 12))
                    .foregroundStyle(count > 0 ? MonitorColor.secondary : SettingsPalette.tertiaryText)
            }
            .padding(.horizontal, 18)
            .frame(height: 60)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .background(isHovered ? SettingsPalette.hover : .clear)
        .onHover { hoveredID = $0 ? channel.id : (hoveredID == channel.id ? nil : hoveredID) }
        .contextMenu {
            Button("编辑通道…") {
                editingChannel = channel
                model.channelMessage = ""
                editorPresented = true
            }
            Divider()
            Button("重置跳板主机指纹…") {
                resettingHostTrust = channel
            }
            .disabled(model.isDemo || busy)
            Button("清除保存的凭据…", role: .destructive) {
                forgettingCredentials = channel
            }
            .disabled(model.isDemo || busy)
            Divider()
            Button("删除此通道…", role: .destructive) {
                deleting = channel
            }
            .disabled(busy || count > 0)
        }
    }

    private func authLabel(_ method: SSHAuthenticationMethod) -> String {
        switch method {
        case .password: return "账号密码"
        case .privateKey: return "SSH 私钥"
        case .automatic: return "SSH Agent"
        }
    }
}
