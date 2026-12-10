import SwiftUI
import SSHMonCore
import SSHMonShared

enum AdvancedSummaryTone: Equatable {
    case accent
    case info
    case warning

    var tint: Color {
        switch self {
        case .accent: return MonitorColor.mint
        case .info: return MonitorColor.blue
        case .warning: return MonitorColor.coral
        }
    }
}

struct AdvancedSummaryPill: Identifiable, Equatable {
    var id: String
    var text: String
    var tone: AdvancedSummaryTone
}

/// Single-line collapsible "高级设置" drawer with dynamic Smart Summary Pills.
struct ServerInspectorAdvancedSection: View {
    var model: AppModel
    @Binding var draft: ServerDefinition
    @Binding var restoreAtLaunch: Bool
    @Binding var isExpanded: Bool
    let editingExisting: Bool
    let invalidInput: ConnectionInput?

    @State private var headerHovered = false
    @State private var inspectedEngine: (request: SSHConnectionConfiguration, result: AirTTYEngineInspection)?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var isPeerSelf: Bool {
        draft.isPeerSelfHost && draft.peerNodeID != nil
    }

    static func hasValidationIssue(in draft: ServerDefinition) -> Bool {
        let isPeerSelf = draft.isPeerSelfHost && draft.peerNodeID != nil
        if !(5...300).contains(draft.connectionTimeoutSeconds) {
            return true
        }
        if draft.portForwards.contains(where: { $0.enabled && ServerInspectorPortForwardsSection.validationMessage(for: $0, meshPeer: isPeerSelf) != nil }) {
            return true
        }
        return false
    }

    static func summaryPills(
        for draft: ServerDefinition,
        restoreAtLaunch: Bool,
        bypassOverride: AirTTYBypassOverride = .inherit
    ) -> [AdvancedSummaryPill] {
        let isPeerSelf = draft.isPeerSelfHost && draft.peerNodeID != nil
        var pills: [AdvancedSummaryPill] = []

        if hasValidationIssue(in: draft) {
            pills.append(AdvancedSummaryPill(id: "invalid", text: L10n.tr("⚠ 配置待修正"), tone: .warning))
        }
        if !draft.portForwards.isEmpty {
            let enabledCount = draft.portForwards.filter(\.enabled).count
            let count = enabledCount > 0 ? enabledCount : draft.portForwards.count
            pills.append(AdvancedSummaryPill(
                id: "forwards",
                text: L10n.format("⇄ %lld 条转发", count),
                tone: enabledCount > 0 ? .accent : .info
            ))
        }
        if restoreAtLaunch {
            pills.append(AdvancedSummaryPill(id: "restore", text: L10n.tr("自启恢复"), tone: .accent))
        }
        if !isPeerSelf {
            switch bypassOverride {
            case .inherit:
                break
            case .on:
                pills.append(AdvancedSummaryPill(id: "tun", text: L10n.tr("绕过 TUN"), tone: .info))
            case .off:
                pills.append(AdvancedSummaryPill(id: "tun", text: L10n.tr("允许 TUN"), tone: .info))
            }
        }
        if !isPeerSelf && draft.connectionTimeoutSeconds != 30 && (5...300).contains(draft.connectionTimeoutSeconds) {
            pills.append(AdvancedSummaryPill(
                id: "timeout",
                text: L10n.format("超时 %llds", draft.connectionTimeoutSeconds),
                tone: .info
            ))
        }
        if !isPeerSelf && draft.enginePreference == .openssh {
            pills.append(AdvancedSummaryPill(id: "engine", text: "OpenSSH", tone: .info))
        }
        if !isPeerSelf && draft.persistentSessionMode != .none {
            let label = draft.persistentSessionMode == .tmux ? "tmux" : (draft.persistentSessionMode == .zellij ? "Zellij" : L10n.tr("持久会话"))
            pills.append(AdvancedSummaryPill(id: "persistent-session", text: label, tone: .accent))
        }
        if !isPeerSelf && draft.usesSSHConfig && draft.jumpChannelID == nil && draft.peerNodeID == nil {
            pills.append(AdvancedSummaryPill(id: "ssh-config", text: "SSH Config", tone: .info))
        }
        return pills
    }

    private var pills: [AdvancedSummaryPill] {
        Self.summaryPills(for: draft, restoreAtLaunch: restoreAtLaunch, bypassOverride: bypassOverride)
    }

    private var bypassOverride: AirTTYBypassOverride {
        preferences.value?.perHost[draft.id.uuidString] ?? .inherit
    }

    private var preferences: AirTTYBypassPreferences { model.airTTYBypassPreferences }
    private var preferencesService: (any ConnectionPreferencesService)? { model.connectionService?.preferences }

    private func engineRequest(for targetDraft: ServerDefinition) -> SSHConnectionConfiguration? {
        guard !isPeerSelf && !targetDraft.host.isEmpty else { return nil }
        var configuration = targetDraft.sshConfiguration(useSavedCredentials: false)
        configuration.portForwards = []
        return configuration
    }

    private func engineInspection(for request: SSHConnectionConfiguration?) -> AirTTYEngineInspection {
        guard let request else { return .needsTarget }
        guard let inspectedEngine, inspectedEngine.request == request else { return .checking }
        return inspectedEngine.result
    }

    var body: some View {
        let targetDraft = ServerEditorSheet.prepareDraft(draft, for: model)
        let request = engineRequest(for: targetDraft)
        let inspection = engineInspection(for: request)
        VStack(alignment: .leading, spacing: 10) {
            Button {
                if reduceMotion {
                    isExpanded.toggle()
                } else {
                    withAnimation(.easeOut(duration: 0.16)) {
                        isExpanded.toggle()
                    }
                }
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(MonitorColor.secondary)
                        .frame(width: 12)

                    Text("高级设置")
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(MonitorColor.text)

                    Spacer(minLength: 6)

                    if pills.isEmpty {
                        Text(LocalizedStringKey(isPeerSelf ? "默认（手动连接）" : "默认（30s）"))
                            .font(.system(size: 11))
                            .foregroundStyle(SettingsPalette.tertiaryText)
                            .lineLimit(1)
                    } else {
                        HStack(spacing: 5) {
                            ForEach(pills.prefix(3)) { pill in
                                SettingsTagPill(text: pill.text, tint: pill.tone.tint)
                            }
                            if pills.count > 3 {
                                SettingsTagPill(text: "+\(pills.count - 3)", tint: MonitorColor.secondary)
                            }
                        }
                    }
                }
                .padding(.horizontal, 12)
                .frame(height: 38)
                .contentShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
            }
            .buttonStyle(.plain)
            .background(
                headerHovered ? SettingsPalette.hover : SettingsPalette.card,
                in: RoundedRectangle(cornerRadius: 9, style: .continuous)
            )
            .overlay {
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .strokeBorder(
                        Self.hasValidationIssue(in: draft)
                            ? MonitorColor.coral.opacity(0.45)
                            : SettingsPalette.cardBorder,
                        lineWidth: 1
                    )
            }
            .onHover { headerHovered = $0 }

            if isExpanded {
                VStack(alignment: .leading, spacing: 12) {
                    ServerInspectorPortForwardsSection(
                        model: model, draft: $draft, editingExisting: editingExisting, meshPeer: isPeerSelf
                    )

                    sessionAndTimeoutGroup

                    if !isPeerSelf {
                        ServerInspectorEngineSection(draft: $draft, inspection: inspection)
                        tunBypassGroup
                    }
                }
            }
        }
        .task(id: request) {
            guard let request, !Task.isCancelled else { return }
            inspectedEngine = (request, .checking)
            let result = await model.inspectEngine(for: targetDraft)
            guard !Task.isCancelled else { return }
            inspectedEngine = (request, result)
        }
        .onAppear {
            if !isPeerSelf {
                Task { await preferences.refresh(using: preferencesService) }
            }
        }
    }

    private var sessionAndTimeoutGroup: some View {
        SettingsInspectorGroup("会话恢复与超时策略") {
            SettingsInspectorRow(
                "启动 App 时自动静默恢复",
                subtitle: "需人工交互认证时自动暂停", inlineInCreation: true
            ) {
                Toggle("启动时恢复监控", isOn: $restoreAtLaunch)
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .disabled(model.isDemo)
            }

            if !isPeerSelf {
                SettingsCardDivider()

                SettingsInspectorRow("远端持久终端会话", subtitle: "连接终端时自动复用远端 tmux / Zellij 会话") {
                    Menu {
                        ForEach(SSHPersistentSessionMode.allCases, id: \.self) { mode in
                            Button(mode.title) { draft.persistentSessionMode = mode }
                        }
                    } label: {
                        Text(draft.persistentSessionMode.title)
                            .font(.system(size: 11.5, weight: .medium))
                            .lineLimit(1)
                            .frame(width: 176, alignment: .leading)
                    }
                    .menuStyle(.borderedButton)
                    .controlSize(.small)
                }

                if draft.persistentSessionMode != .none {
                    SettingsInspectorRow("会话名称（选填）", subtitle: "留空默认 sshmon") {
                        SettingsTextInput(title: "sshmon", text: $draft.persistentSessionName, monospaced: true)
                            .frame(width: 150)
                    }
                }

                SettingsCardDivider()

                SettingsInspectorRow("建连与首帧超时") {
                    HStack(spacing: 6) {
                        SettingsPortInput(
                            value: $draft.connectionTimeoutSeconds,
                            invalid: invalidInput == .timeout,
                            title: "超时秒数"
                        )
                        .frame(width: 58)
                        Text("秒")
                            .font(.system(size: 11.5))
                            .foregroundStyle(MonitorColor.secondary)
                            .fixedSize()
                    }
                }
            }
        }
    }

    private var tunBypassGroup: some View {
        SettingsInspectorGroup("外层连接 TUN 策略") {
            SettingsSegmentedBar(
                options: [
                    (label: "跟随全局", value: AirTTYBypassOverride.inherit),
                    (label: "绕过 TUN", value: AirTTYBypassOverride.on),
                    (label: "允许走 TUN", value: AirTTYBypassOverride.off)
                ],
                selection: Binding(
                    get: { bypassOverride },
                    set: { override in
                        let serverID = draft.id
                        Task { await preferences.setOverride(override, for: serverID, using: preferencesService) }
                    }
                )
            )
            .disabled(!editingExisting || !preferences.canEdit)
            .accessibilityElement(children: .contain)
            .accessibilityLabel(Text("外层连接 TUN 策略"))
            .accessibilityHint(preferences.value?.bypassTUNSupported == false ? Text("当前平台不支持 TUN 绕过。") : Text(""))
            if preferences.value?.bypassTUNSupported != false {
                Text(LocalizedStringKey(editingExisting
                    ? "此偏好即时保存，适用于此服务器后续建立的连接。"
                    : "保存服务器后可以单独设置 TUN 绕过。"))
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            AirTTYBypassPreferenceFeedback(preferences: preferences)
        }
    }
}

extension AppModel {
    func inspectEngine(for draft: ServerDefinition) async -> AirTTYEngineInspection {
        guard let connectionService else {
            return .failed(L10n.tr("连接服务不可用"))
        }
        do {
            return .evaluated(try await connectionService.maintenance.engineOptions(target: maintenanceTarget(for: draft)))
        } catch {
            return .failed(L10n.format("无法检查连接引擎：%@", error.localizedDescription))
        }
    }
}
