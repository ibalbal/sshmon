import SwiftUI
import SSHMonCore
import SSHMonSSHMac

struct SSHJumpChannelConnectionTestRow: View {
    let testing: Bool
    let busy: Bool
    let probeReport: SSHConnectionProbeReport?
    let probeError: String?
    let onTest: () -> Void
    let onStop: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            if testing {
                ProgressView().controlSize(.small)
                Text("正在测试连接…")
            } else {
                let reachable = probeReport.map { $0.ok || $0.authenticated }
                Label(
                    reachable == true ? "可达" : (reachable == false || probeError != nil ? "不可达" : "未测试连接"),
                    systemImage: reachable == true ? "checkmark.circle" : "bolt.horizontal.circle"
                )
                .foregroundStyle(.secondary)
            }
            Spacer()
            Button(testing ? "停止测试" : "测试连接") {
                if testing { onStop() } else { onTest() }
            }
            .disabled(busy && !testing)
        }
        .font(.body)
    }
}

struct SSHJumpChannelEndpointSection: View {
    @Binding var draft: SSHJumpChannel
    let allChannels: [SSHJumpChannel]
    let existing: Bool
    let busy: Bool
    let parsedEndpointNotice: String?
    let invalidEndpoint: SettingsConnectionEndpointIssue?
    let onParentChanged: () -> Void

    var body: some View {
        SettingsInspectorGroup("跳板端点参数", badge: parsedEndpointNotice) {
            SettingsInspectorRow("跳板地址 / 端口", subtitle: "支持粘贴 user@host:port 自动拆分") {
                HStack(spacing: 6) {
                    SettingsTextInput(
                        title: existing ? "IP、域名或 user@host:port" : "bastion.example.com",
                        text: $draft.host,
                        monospaced: true,
                        invalid: invalidEndpoint == .host,
                        label: "跳板地址",
                        focusesOnAppear: !existing
                    )
                    .frame(width: existing ? 154 : nil)
                    SettingsPortInput(value: $draft.port, invalid: invalidEndpoint == .port)
                        .frame(width: existing ? 54 : 62)
                }
            }
            SettingsCardDivider()
            SettingsInspectorRow("通道名称", subtitle: "选填，留空默认使用跳板地址") {
                SettingsTextInput(title: "如 北京生产堡垒", text: $draft.name)
                    .frame(width: existing ? 210 : nil)
            }
            let parentCandidates = SSHJumpChannel.validParentCandidates(for: draft.id, among: allChannels)
            if !parentCandidates.isEmpty || draft.parentJumpChannelID != nil {
                SettingsCardDivider()
                SettingsInspectorRow("上级跳板通道", subtitle: "可选，支持构建多级级联堡垒链路") {
                    Menu {
                        Button {
                            draft.parentJumpChannelID = nil
                            onParentChanged()
                        } label: {
                            HStack {
                                Text("无（作为首跳直连）")
                                if draft.parentJumpChannelID == nil { Image(systemName: "checkmark") }
                            }
                        }
                        Divider()
                        ForEach(parentCandidates) { candidate in
                            Button {
                                draft.parentJumpChannelID = candidate.id
                                onParentChanged()
                            } label: {
                                HStack {
                                    Text(cleanLabel(candidate.displayName))
                                    if draft.parentJumpChannelID == candidate.id { Image(systemName: "checkmark") }
                                }
                            }
                        }
                    } label: {
                        let parentName = draft.parentJumpChannelID.flatMap { pid in
                            allChannels.first(where: { $0.id == pid })?.displayName
                        }
                        Text(parentName.map { "上级 · \(cleanLabel($0))" } ?? "无（作为首跳直连）")
                            .font(.system(size: 11.5, weight: .medium))
                            .lineLimit(1)
                            .frame(width: existing ? 196 : nil, alignment: .leading)
                    }
                    .menuStyle(.borderedButton)
                    .controlSize(.small)
                }
            }
        }
        .disabled(busy)
    }
}

struct SSHJumpChannelEditorFooterBar: View {
    let existing: Bool
    let isDemo: Bool
    let isUpdatingServers: Bool
    let testing: Bool
    let busy: Bool
    let boundCount: Int
    let validation: String?
    let onResetTrust: () -> Void
    let onForgetCredentials: () -> Void
    let onDelete: () -> Void
    let onTest: () -> Void
    let onStopTest: () -> Void
    let onSave: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            if let validation {
                SettingsFormValidation(message: validation)
            }
            SettingsFooterBar {
                if existing {
                    Menu {
                        Button("重置跳板主机指纹…", action: onResetTrust).disabled(isDemo)
                        Button("清除保存的凭据…", role: .destructive, action: onForgetCredentials).disabled(isDemo)
                        Divider()
                        Button("删除此通道…", role: .destructive, action: onDelete).disabled(boundCount > 0)
                    } label: { Text("维护").font(.system(size: 12)) }
                    .menuStyle(.borderedButton)
                    .controlSize(.regular)
                    .fixedSize()
                    .disabled(busy)
                }
                Spacer(minLength: 8)
                if testing {
                    ProgressView().controlSize(.small)
                    Button("取消", action: onStopTest)
                        .buttonStyle(SettingsNeutralButtonStyle())
                        .fixedSize()
                } else {
                    Button("测试连接", action: onTest)
                        .buttonStyle(SettingsNeutralButtonStyle())
                        .fixedSize()
                        .disabled(busy)
                }
                Button(isUpdatingServers ? "保存中…" : "保存修改", action: onSave)
                    .buttonStyle(SettingsPrimaryButtonStyle())
                    .keyboardShortcut(.defaultAction)
                    .fixedSize()
                    .disabled(busy)
            }
        }
    }
}

struct SSHJumpChannelTopologySection: View {
    var model: AppModel
    let draft: SSHJumpChannel
    let existing: Bool
    let boundCount: Int
    let testing: Bool
    let probeReport: SSHConnectionProbeReport?
    let probeError: String?
    let onRunProbe: () -> Void
    let onCancelProbe: () -> Void

    var body: some View {
        let graph = model.buildJumpEditorTopology(draft: draft, boundCount: boundCount, report: probeReport, isTesting: testing)
        LinkTopologyView(mode: .inlineRoute(
            nodes: graph.nodes,
            edges: graph.edges,
            isTesting: testing,
            liveRTTMillis: model.probeState(forJumpChannel: draft.id).rttMilliseconds,
            report: probeReport,
            errorMessage: probeError,
            onRunProbe: existing ? onRunProbe : nil,
            onCancelProbe: existing ? onCancelProbe : nil,
            onEditMiddleHop: nil
        ))
    }
}

enum SSHJumpChannelDraftHelper {
    @MainActor
    static func prepared(_ draft: SSHJumpChannel, model: AppModel) -> SSHJumpChannel {
        var value = draft
        value.name = value.name.trimmingCharacters(in: .whitespacesAndNewlines)
        value.host = value.host.trimmingCharacters(in: .whitespacesAndNewlines)
        value.username = value.username.trimmingCharacters(in: .whitespacesAndNewlines)
        value.identityFile = value.identityFile.trimmingCharacters(in: .whitespacesAndNewlines)
        if let linked = model.identity(for: value.identityID) {
            value.authentication = linked.sshAuthenticationMethod
            value.identityFile = linked.privateKeyPath
            value.privateKeyBookmarkBase64 = linked.privateKeyBookmarkBase64
            if value.username.isEmpty { value.username = linked.username.trimmingCharacters(in: .whitespacesAndNewlines) }
        }
        return value
    }
}
