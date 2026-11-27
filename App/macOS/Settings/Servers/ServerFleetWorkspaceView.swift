import SwiftUI
import SSHMonCore

struct ServerFleetWorkspaceView: View {
    var model: AppModel
    let onAddServer: () -> Void
    let onImportSSHConfig: () -> Void
    let onEditServer: (UUID) -> Void
    let onReviewHostKey: (UUID) -> Void
    let onRequestResetTrust: (ServerDefinition) -> Void
    let onRequestForgetCredentials: (ServerDefinition) -> Void
    let onRequestDeleteServer: (ServerDefinition) -> Void

    @State private var serverQuery = ""
    @State private var fleetFilter: FleetFilter = .all

    private var onlineCount: Int { ServerFleetStatus.onlineCount(in: model) }
    private var attentionCount: Int { ServerFleetStatus.attentionCount(in: model) }
    private var offlineCount: Int { ServerFleetStatus.offlineCount(in: model) }

    private var filteredServers: [ServerDefinition] {
        model.servers.filter { server in
            let matchesFilter: Bool
            switch fleetFilter {
            case .all: matchesFilter = true
            case .online: matchesFilter = ServerFleetStatus.isOnline(server, in: model)
            case .attention: matchesFilter = ServerFleetStatus.isAttention(server, in: model)
            case .offline: matchesFilter = ServerFleetStatus.isOffline(server, in: model)
            }
            guard matchesFilter else { return false }
            let trimmedQuery = serverQuery.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedQuery.isEmpty else { return true }
            if server.displayName.localizedCaseInsensitiveContains(trimmedQuery)
                || server.host.localizedCaseInsensitiveContains(trimmedQuery)
                || server.username.localizedCaseInsensitiveContains(trimmedQuery) {
                return true
            }
            if let jump = model.jumpChannel(for: server),
               jump.displayName.localizedCaseInsensitiveContains(trimmedQuery) || jump.host.localizedCaseInsensitiveContains(trimmedQuery) {
                return true
            }
            if let peerID = server.peerNodeID {
                let peerName = model.meshController.peer(for: peerID)?.node.displayName ?? peerID
                if peerName.localizedCaseInsensitiveContains(trimmedQuery) { return true }
            }
            if let os = model.states[server.id]?.snapshot?.host?.operatingSystem,
               os.localizedCaseInsensitiveContains(trimmedQuery) {
                return true
            }
            if model.isDemo,
               let demo = DemoServerProfile.resolve(for: server, demoMaximum: model.demoMaximum),
               demo.osSummary.localizedCaseInsensitiveContains(trimmedQuery) || demo.endpoint.localizedCaseInsensitiveContains(trimmedQuery) {
                return true
            }
            return false
        }
        .sorted { lhs, rhs in
            let lWarn = ServerFleetStatus.isAttention(lhs, in: model)
            let rWarn = ServerFleetStatus.isAttention(rhs, in: model)
            if lWarn != rWarn { return lWarn && !rWarn }
            let lOnline = ServerFleetStatus.isOnline(lhs, in: model)
            let rOnline = ServerFleetStatus.isOnline(rhs, in: model)
            if lOnline != rOnline { return lOnline && !rOnline }
            return false
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SettingsCalmHeader(title: "服务器") {
                HStack(spacing: 6) {
                    Text("\(onlineCount) 台监控中")
                        .foregroundStyle(MonitorColor.secondary)
                    if attentionCount > 0 {
                        Text("·")
                            .foregroundStyle(SettingsPalette.tertiaryText)
                        Text("\(attentionCount) 台负载或状态异常")
                            .foregroundStyle(MonitorColor.copper)
                    } else if !model.servers.isEmpty {
                        Text("· 共 \(model.servers.count) 台")
                            .foregroundStyle(SettingsPalette.tertiaryText)
                    }
                }
                .font(.system(size: 12.5))
            } actions: {
                HStack(spacing: 8) {
                    SettingsSearchInput(text: $serverQuery, placeholder: "搜索…")
                        .frame(width: 140)

                    Button {
                        onImportSSHConfig()
                    } label: {
                        HStack(spacing: 4.5) {
                            Image(systemName: "doc.badge.plus")
                                .font(.system(size: 11, weight: .medium))
                            Text("导入 ~/.ssh/config")
                        }
                    }
                    .buttonStyle(SettingsNeutralButtonStyle(compact: true))
                    .fixedSize()
                    .disabled(model.isUpdatingServers || model.isShuttingDown)
                    .help("按需授权 ~/.ssh 并批量导入主机配置")

                    Button {
                        serverQuery = ""
                        fleetFilter = .all
                        onAddServer()
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: "plus")
                                .font(.system(size: 11, weight: .semibold))
                            Text("添加服务器")
                        }
                    }
                    .buttonStyle(SettingsNeutralButtonStyle())
                    .fixedSize()
                    .keyboardShortcut("n", modifiers: .command)
                    .disabled(model.isUpdatingServers || model.isShuttingDown)
                    .help("添加新服务器（⌘N）")
                }
            }

            HStack(spacing: 18) {
                SettingsUnderlineTab(title: "全部 \(model.servers.count)", active: fleetFilter == .all) {
                    fleetFilter = .all
                }
                SettingsUnderlineTab(title: "运行中 \(onlineCount)", active: fleetFilter == .online) {
                    fleetFilter = .online
                }
                SettingsUnderlineTab(title: "异常 \(attentionCount)", active: fleetFilter == .attention) {
                    fleetFilter = .attention
                }
                SettingsUnderlineTab(title: "未连接 \(offlineCount)", active: fleetFilter == .offline) {
                    fleetFilter = .offline
                }

                Spacer(minLength: 8)

                if !model.detachedHostIDs.isEmpty {
                    Button("收纳浮窗 (\(model.detachedHostIDs.count))") {
                        model.collectPanels()
                    }
                    .buttonStyle(SettingsNeutralButtonStyle(compact: true))
                    .fixedSize()
                }
            }
            .padding(.horizontal, SettingsMetrics.pageHorizontalPadding)
            .padding(.bottom, 12)

            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if model.servers.isEmpty {
                        emptyFleetCard
                    } else if filteredServers.isEmpty {
                        filteredEmptyCard
                    } else {
                        VStack(spacing: 0) {
                            ForEach(Array(filteredServers.enumerated()), id: \.element.id) { index, server in
                                if let state = model.states[server.id] {
                                    FleetServerRowView(
                                        model: model,
                                        state: state,
                                        server: server,
                                        onEdit: { onEditServer(server.id) },
                                        onRequestResetTrust: { onRequestResetTrust(server) },
                                        onRequestForgetCredentials: { onRequestForgetCredentials(server) },
                                        onRequestDelete: { onRequestDeleteServer(server) }
                                    )
                                }
                                if index < filteredServers.count - 1 {
                                    Rectangle()
                                        .fill(SettingsPalette.divider)
                                        .frame(height: 1)
                                        .padding(.leading, 36)
                                }
                            }
                        }
                        .background(SettingsPalette.card, in: RoundedRectangle(cornerRadius: SettingsMetrics.cardRadius, style: .continuous))
                        .overlay {
                            RoundedRectangle(cornerRadius: SettingsMetrics.cardRadius, style: .continuous)
                                .strokeBorder(SettingsPalette.cardBorder, lineWidth: 1)
                        }
                    }

                    if let flaggedServer = model.servers.first(where: { model.states[$0.id]?.hostKeyChanged == true }) {
                        hostKeyAttentionBanner(for: flaggedServer)
                    }
                }
                .padding(.horizontal, SettingsMetrics.pageHorizontalPadding)
                .padding(.bottom, 24)
            }
        }
    }

    private var emptyFleetCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 11) {
                ZStack {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(SettingsPalette.subtleFill)
                        .frame(width: 34, height: 34)
                        .overlay {
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .strokeBorder(SettingsPalette.cardBorder, lineWidth: 1)
                        }
                    Image(systemName: "server.rack")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(MonitorColor.mint)
                }
                .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 2.5) {
                    Text("尚未添加任何服务器")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(MonitorColor.text)
                    #if SSHMON_MAS
                    Text("通过内建原生 SSH 引擎或组网通道只读采集实时指标，远端服务器无需安装 Agent。")
                        .font(.system(size: 12))
                        .foregroundStyle(MonitorColor.secondary)
                    #else
                    Text("通过内建原生 SSH、系统 OpenSSH 或组网通道只读采集实时指标，远端服务器无需安装 Agent。")
                        .font(.system(size: 12))
                        .foregroundStyle(MonitorColor.secondary)
                    #endif
                }
            }

            HStack(spacing: 7) {
                Text(verbatim: "⌘N")
                    .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                    .foregroundStyle(MonitorColor.secondary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(SettingsPalette.subtleFill, in: RoundedRectangle(cornerRadius: 4.5, style: .continuous))
                    .overlay {
                        RoundedRectangle(cornerRadius: 4.5, style: .continuous)
                            .strokeBorder(SettingsPalette.cardBorder, lineWidth: 0.75)
                    }
                Text("使用右上角「添加服务器」或「导入 ~/.ssh/config」开始配置。")
                    .font(.system(size: 11.5))
                    .foregroundStyle(MonitorColor.secondary)
            }

            if !model.meshController.status.loggedIn {
                HStack(spacing: 6) {
                    Image(systemName: "person.crop.circle.badge.checkmark")
                        .font(.system(size: 11))
                        .foregroundStyle(SettingsPalette.tertiaryText)
                        .accessibilityHidden(true)
                    Text("已在其他设备接入组网？登录左下角账号即可自动同步远端服务器列表。")
                        .font(.system(size: 11))
                        .foregroundStyle(SettingsPalette.tertiaryText)
                }
            }
        }
        .padding(22)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(SettingsPalette.card, in: RoundedRectangle(cornerRadius: SettingsMetrics.cardRadius, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: SettingsMetrics.cardRadius, style: .continuous)
                .strokeBorder(SettingsPalette.cardBorder, lineWidth: 1)
        }
    }

    private var filteredEmptyCard: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text("没有匹配的服务器")
                    .font(.system(size: 13.5, weight: .medium))
                Text("请尝试调整筛选标签或搜索关键字。")
                    .font(.system(size: 12))
                    .foregroundStyle(MonitorColor.secondary)
            }
            Spacer(minLength: 8)
            Button("清除筛选") {
                serverQuery = ""
                fleetFilter = .all
            }
            .buttonStyle(SettingsNeutralButtonStyle(compact: true))
            .fixedSize()
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(SettingsPalette.card, in: RoundedRectangle(cornerRadius: SettingsMetrics.cardRadius, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: SettingsMetrics.cardRadius, style: .continuous)
                .strokeBorder(SettingsPalette.cardBorder, lineWidth: 1)
        }
    }

    private func hostKeyAttentionBanner(for server: ServerDefinition) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "exclamationmark.shield.fill")
                .font(.system(size: 13.5, weight: .semibold))
                .foregroundStyle(MonitorColor.copper)
            Text("\(cleanLabel(server.displayName)) 远端指纹已变化，已暂停自动重连以防中间人风险")
                .font(.system(size: 12))
                .foregroundStyle(MonitorColor.secondary)
                .lineLimit(1)
            Spacer(minLength: 8)
            Button("核对新指纹 →") {
                onReviewHostKey(server.id)
            }
            .buttonStyle(.plain)
            .font(.system(size: 12, weight: .semibold))
            .foregroundStyle(MonitorColor.copper)
            .fixedSize()
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(MonitorColor.copper.opacity(0.08), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .strokeBorder(MonitorColor.copper.opacity(0.24), lineWidth: 1)
        }
    }
}
