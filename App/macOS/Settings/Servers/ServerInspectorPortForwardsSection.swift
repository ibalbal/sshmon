import SwiftUI
import SSHMonCore

struct ServerInspectorPortForwardsSection: View {
    @Environment(\.serverEditorBinding) private var editor
    var model: AppModel
    @Binding var draft: ServerDefinition
    let editingExisting: Bool
    let meshPeer: Bool

    @State private var expandedRuleID: UUID?
    @State private var isSyncing = false
    @State private var syncFeedback: (ok: Bool, text: String)?

    private var statusesByRuleID: [String: AirTTYForwardStatus] {
        let list = model.portForwardStatuses(for: draft.id)
        return Dictionary(list.map { ($0.ruleID.lowercased(), $0) }, uniquingKeysWith: { _, latest in latest })
    }

    private var activeCount: Int {
        model.portForwardStatuses(for: draft.id).filter { $0.state == .active }.count
    }

    static func validationMessage(for rule: SSHPortForwardRule, meshPeer: Bool) -> String? {
        if meshPeer {
            let bindHost = rule.bindHost.trimmingCharacters(in: .whitespacesAndNewlines)
            let targetHost = rule.targetHost.trimmingCharacters(in: .whitespacesAndNewlines)
            guard rule.kind == .local, bindHost == "127.0.0.1",
                  ["127.0.0.1", "localhost", "::1"].contains(targetHost),
                  rule.bindSocketPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  rule.targetSocketPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return AppLanguageStore.shared.tr("Mesh 设备仅支持在两端回环地址之间转发 TCP 端口。")
            }
        }
        return rule.validationMessage
    }

    private var hasInvalidEnabledRule: Bool {
        draft.portForwards.contains { $0.enabled && Self.validationMessage(for: $0, meshPeer: meshPeer) != nil }
    }

    private var sectionBadge: String {
        if activeCount > 0 { return "\(activeCount) 运行中" }
        return draft.portForwards.isEmpty ? "0 条规则" : "\(draft.portForwards.count) 条规则"
    }

    var body: some View {
        SettingsInspectorGroup("端口转发与隧道", badge: sectionBadge) {
            HStack(spacing: 8) {
                if meshPeer {
                    Button {
                        addRule(kind: .local)
                    } label: {
                        Label("添加规则", systemImage: "plus")
                    }
                    .controlSize(.small)
                    .disabled(model.isShuttingDown)
                } else {
                    Menu {
                        Button("本地端口转发 (-L · 访问远端内网端口)") { addRule(kind: .local) }
                        Button("远端端口转发 (-R · 暴露本机端口给远端)") { addRule(kind: .remote) }
                        Button("动态 SOCKS5 代理 (-D)") { addRule(kind: .dynamicSOCKS5) }
                        Divider()
                        Button("本地 Unix 套接字转发 (-L · 如 docker.sock)") { addRule(kind: .localUnix) }
                        Button("远端 Unix 套接字转发 (-R · 暴露本机 Socket)") { addRule(kind: .remoteUnix) }
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "plus")
                                .font(.system(size: 10.5, weight: .semibold))
                            Text("添加规则")
                                .font(.system(size: 11.5, weight: .medium))
                        }
                    }
                    .menuStyle(.borderlessButton)
                    .padding(.horizontal, 9)
                    .frame(height: 26)
                    .background(SettingsPalette.elevatedControl, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                    .overlay {
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .strokeBorder(SettingsPalette.fieldBorder, lineWidth: 1)
                    }
                    .fixedSize()
                    .disabled(model.isShuttingDown)
                }

                if !draft.portForwards.isEmpty || activeCount > 0 {
                    Button {
                        syncNow()
                    } label: {
                        HStack(spacing: 5) {
                            if isSyncing {
                                ProgressView().controlSize(.mini)
                            } else {
                                Image(systemName: "arrow.triangle.2.circlepath")
                                    .font(.system(size: 10.5, weight: .semibold))
                            }
                            Text("立即同步转发")
                        }
                    }
                    .buttonStyle(SettingsNeutralButtonStyle(compact: true))
                    .fixedSize()
                    .disabled(isSyncing || hasInvalidEnabledRule || model.isShuttingDown)
                }

                Spacer(minLength: 0)
            }

            if meshPeer {
                SettingsNote(
                    text: "Mesh 设备仅支持在两端回环地址之间转发 TCP 端口。",
                    icon: "arrow.left.arrow.right"
                )
                .padding(.top, 2)
            } else if draft.portForwards.isEmpty {
                SettingsNote(
                    text: "暂无端口转发规则。支持本地转发 (-L)、远端转发 (-R) 与动态 SOCKS5 代理 (-D)，复用当前 SSH 连接。",
                    icon: "arrow.left.arrow.right"
                )
                .padding(.top, 2)
            }
            if !draft.portForwards.isEmpty {
                VStack(spacing: 7) {
                    ForEach($draft.portForwards) { $rule in
                        ruleRowCard(rule: $rule)
                    }
                }
                .padding(.top, 3)
            }

            if let syncFeedback {
                SettingsCallout(
                    text: syncFeedback.text,
                    icon: syncFeedback.ok ? "checkmark.circle.fill" : "exclamationmark.triangle.fill",
                    tint: syncFeedback.ok ? MonitorColor.mint : MonitorColor.coral
                )
                .padding(.top, 2)
            } else if let error = model.portForwards.errors[draft.id] {
                SettingsCallout(text: error, icon: "exclamationmark.triangle.fill", tint: MonitorColor.coral)
                    .padding(.top, 2)
            }
        }
        .task(id: draft.id) {
            syncFeedback = nil
            expandedRuleID = nil
            if editingExisting {
                await model.refreshPortForwardStatuses(for: draft.id)
            }
        }
    }

    private func ruleRowCard(rule: Binding<SSHPortForwardRule>) -> some View {
        let current = rule.wrappedValue
        let expanded = expandedRuleID == current.id
        let status = statusesByRuleID[current.id.uuidString.lowercased()]
        let validationError = Self.validationMessage(for: current, meshPeer: meshPeer)

        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 7) {
                Toggle("启用规则", isOn: rule.enabled)
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.mini)

                SettingsTagPill(text: current.kind.cliFlag, tint: flagTint(for: current.kind))

                VStack(alignment: .leading, spacing: 1.5) {
                    Text(current.label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        ? current.cliSummary
                        : cleanLabel(current.label))
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(MonitorColor.text)
                        .lineLimit(1)
                    if !current.label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        Text(current.cliSummary)
                            .font(.system(size: 10.5, design: .monospaced))
                            .foregroundStyle(MonitorColor.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                statusPill(for: current, status: status, validationError: validationError)

                Button {
                    expandedRuleID = expanded ? nil : current.id
                } label: {
                    Image(systemName: expanded ? "chevron.up" : "pencil")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(MonitorColor.secondary)
                        .frame(width: 22, height: 22)
                }
                .buttonStyle(.plain)
                .help(expanded ? "收起编辑" : "编辑转发参数")

                Button {
                    removeRule(id: current.id)
                } label: {
                    Image(systemName: "trash")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(MonitorColor.coral.opacity(0.85))
                        .frame(width: 22, height: 22)
                }
                .buttonStyle(.plain)
                .help("删除转发规则")
            }

            if let validationError {
                Text(validationError)
                    .font(.system(size: 10.5))
                    .foregroundStyle(MonitorColor.coral)
            } else if let status, !status.error.isEmpty {
                Text(cleanLabel(status.error))
                    .font(.system(size: 10.5))
                    .foregroundStyle(MonitorColor.coral)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if expanded {
                SettingsCardDivider()
                ServerPortForwardRuleEditorView(rule: rule, meshPeer: meshPeer)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(SettingsPalette.field, in: RoundedRectangle(cornerRadius: 7.5, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 7.5, style: .continuous)
                .strokeBorder(validationError != nil ? MonitorColor.coral.opacity(0.45) : SettingsPalette.cardBorder, lineWidth: 1)
        }
    }

    @ViewBuilder
    private func statusPill(
        for rule: SSHPortForwardRule,
        status: AirTTYForwardStatus?,
        validationError: String?
    ) -> some View {
        if validationError != nil {
            SettingsTagPill(text: "配置无效", tint: MonitorColor.coral)
        } else if !rule.enabled {
            SettingsTagPill(text: "未启用", tint: MonitorColor.secondary)
        } else if let status {
            switch status.state {
            case .active:
                let label = status.activeConnections > 0 ? "运行中 (\(status.activeConnections))" : "运行中"
                SettingsTagPill(text: label, tint: MonitorColor.mint)
            case .reconnecting:
                SettingsTagPill(text: "自愈重连中", tint: MonitorColor.copper)
            case .authRequired:
                SettingsTagPill(text: "需要认证", tint: MonitorColor.copper)
            case .error:
                SettingsTagPill(text: "异常", tint: MonitorColor.coral)
            case .stopped:
                SettingsTagPill(text: "已停止", tint: MonitorColor.secondary)
            }
        } else {
            SettingsTagPill(text: "未启用", tint: MonitorColor.secondary)
        }
    }

    private func flagTint(for kind: SSHPortForwardKind) -> Color {
        switch kind {
        case .local, .localUnix: return MonitorColor.blue
        case .remote, .remoteUnix: return MonitorColor.copper
        case .dynamicSOCKS5: return MonitorColor.mint
        }
    }

    private func addRule(kind: SSHPortForwardKind) {
        let newRule: SSHPortForwardRule
        switch kind {
        case .local:
            newRule = SSHPortForwardRule(enabled: true, label: "", kind: .local, bindHost: "127.0.0.1", bindPort: 15432, targetHost: "127.0.0.1", targetPort: 5432)
        case .remote:
            newRule = SSHPortForwardRule(enabled: true, label: "", kind: .remote, bindHost: "127.0.0.1", bindPort: 8080, targetHost: "127.0.0.1", targetPort: 3000)
        case .dynamicSOCKS5:
            newRule = SSHPortForwardRule(enabled: true, label: "", kind: .dynamicSOCKS5, bindHost: "127.0.0.1", bindPort: 1080, targetHost: "", targetPort: 0)
        case .localUnix:
            newRule = SSHPortForwardRule(enabled: true, label: "Docker Socket", kind: .localUnix, bindSocketPath: "/tmp/sshmon-docker.sock", targetSocketPath: "/var/run/docker.sock")
        case .remoteUnix:
            newRule = SSHPortForwardRule(enabled: true, label: "", kind: .remoteUnix, bindSocketPath: "/tmp/remote-service.sock", targetSocketPath: "/tmp/local-service.sock")
        }
        draft.portForwards.append(newRule)
        expandedRuleID = newRule.id
        syncFeedback = nil
    }

    private func removeRule(id: UUID) {
        if expandedRuleID == id { expandedRuleID = nil }
        draft.portForwards.removeAll { $0.id == id }
        syncFeedback = nil
    }

    private func syncNow() {
        isSyncing = true
        syncFeedback = nil
        let targetDraft = draft
        Task {
            defer { isSyncing = false }
            do {
                try editor?.validate(in: model.credentialBindingRegistry)
                let statuses = try await model.syncPortForwards(for: targetDraft, source: .foreground)
                let running = statuses.filter { $0.state == .active }.count
                let failed = statuses.filter { $0.state == .error }.count
                if failed > 0 {
                    syncFeedback = (false, "已同步：\(running) 条运行中，\(failed) 条启动异常，请展开规则查看原因。")
                } else {
                    syncFeedback = (true, running > 0 ? "已同步 \(running) 条活跃端口转发规则。" : "已停止全部端口转发规则。")
                }
            } catch {
                syncFeedback = (false, SSHOutputSanitizer.clean(error.localizedDescription))
            }
        }
    }
}
