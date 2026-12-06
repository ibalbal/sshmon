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
    @State private var sortOrder: FleetSort = .status

    private enum FleetSort: String, CaseIterable {
        case status, name, cpu, memory

        var title: LocalizedStringKey {
            switch self {
            case .status: "按状态排序"
            case .name: "按名称排序"
            case .cpu: "按 CPU 从高到低"
            case .memory: "按内存从高到低"
            }
        }
    }

    private var onlineCount: Int { ServerFleetStatus.onlineCount(in: model) }
    private var attentionCount: Int { ServerFleetStatus.attentionCount(in: model) }
    private var offlineCount: Int { ServerFleetStatus.offlineCount(in: model) }

    private var filteredServers: [ServerDefinition] {
        let trimmedQuery = serverQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        return model.servers.filter { server in
            let matchesFilter: Bool
            switch fleetFilter {
            case .all: matchesFilter = true
            case .online: matchesFilter = ServerFleetStatus.isOnline(server, in: model)
            case .attention: matchesFilter = ServerFleetStatus.isAttention(server, in: model)
            case .offline: matchesFilter = ServerFleetStatus.isOffline(server, in: model)
            }
            guard matchesFilter else { return false }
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
            switch sortOrder {
            case .name:
                return lhs.displayName.localizedStandardCompare(rhs.displayName) == .orderedAscending
            case .cpu, .memory:
                let lhsMetric = ServerFleetStatus.utilization(lhs, memory: sortOrder == .memory, in: model)
                let rhsMetric = ServerFleetStatus.utilization(rhs, memory: sortOrder == .memory, in: model)
                return (lhsMetric ?? -1) > (rhsMetric ?? -1)
            case .status:
                let lTrust = model.states[lhs.id]?.hostKeyChanged == true
                let rTrust = model.states[rhs.id]?.hostKeyChanged == true
                if lTrust != rTrust { return lTrust }
                let lWarn = ServerFleetStatus.isAttention(lhs, in: model)
                let rWarn = ServerFleetStatus.isAttention(rhs, in: model)
                if lWarn != rWarn { return lWarn }
                return ServerFleetStatus.isOnline(lhs, in: model) && !ServerFleetStatus.isOnline(rhs, in: model)
            }
        }
    }

    var body: some View {
        let servers = filteredServers
        VStack(alignment: .leading, spacing: 0) {
            SettingsResourceHeader(title: "服务器", count: model.servers.count) {
                Button(action: onImportSSHConfig) { Label("导入 ~/.ssh/config", systemImage: "square.and.arrow.down") }
                    .buttonStyle(SettingsNeutralButtonStyle())
                    .fixedSize()
                    .disabled(model.isUpdatingServers || model.isShuttingDown)
                    .help("按需授权 ~/.ssh 并批量导入主机配置")

                SettingsResourceAddButton(title: "添加服务器", busy: model.isUpdatingServers || model.isShuttingDown, action: onAddServer)
            }

            if !model.servers.isEmpty {
                workspaceControls
                    .padding(.horizontal, SettingsMetrics.pageHorizontalPadding)
                if let flagged = model.servers.first(where: { model.states[$0.id]?.hostKeyChanged == true }) {
                    hostKeyAttentionBanner(for: flagged)
                        .padding(.horizontal, SettingsMetrics.pageHorizontalPadding)
                        .padding(.bottom, 10)
                }
            }
            ScrollView {
                if model.servers.isEmpty {
                    emptyFleetCard
                        .padding(.horizontal, SettingsMetrics.pageHorizontalPadding)
                } else if servers.isEmpty {
                    filteredEmptyCard
                        .padding(.horizontal, SettingsMetrics.pageHorizontalPadding)
                } else {
                    LazyVStack(spacing: 0, pinnedViews: [.sectionHeaders]) {
                        Section {
                            ForEach(servers) { server in
                                if let state = model.states[server.id] {
                                    FleetServerRowView(
                                        model: model, state: state, server: server,
                                        onEdit: { onEditServer(server.id) },
                                        onRequestResetTrust: { onRequestResetTrust(server) },
                                        onRequestForgetCredentials: { onRequestForgetCredentials(server) },
                                        onRequestDelete: { onRequestDeleteServer(server) }
                                    )
                                    .overlay(alignment: .bottom) { Divider() }
                                }
                            }
                        } header: {
                            FleetServerTableHeader()
                        }
                    }
                    .background(SettingsPalette.card)
                    .clipShape(RoundedRectangle(cornerRadius: SettingsMetrics.cardRadius))
                    .overlay {
                        RoundedRectangle(cornerRadius: SettingsMetrics.cardRadius).strokeBorder(SettingsPalette.cardBorder)
                            .allowsHitTesting(false)
                    }
                    .padding(.horizontal, SettingsMetrics.pageHorizontalPadding)
                }
            }
            .scrollBounceBehavior(.basedOnSize)
        }
    }

    private var workspaceControls: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 10) {
                SettingsSearchInput(text: $serverQuery, placeholder: "搜索服务器、地址或访问通道")
                    .withFindShortcut()

                Picker("排序", selection: $sortOrder) {
                    ForEach(FleetSort.allCases, id: \.self) { order in
                        Text(order.title).tag(order)
                    }
                }
                .labelsHidden()
                .fixedSize()
            }

            HStack(spacing: 12) {
                SettingsUnderlineTab(title: "全部 \(model.servers.count)", active: fleetFilter == .all) { fleetFilter = .all }
                SettingsUnderlineTab(title: "运行中 \(onlineCount)", active: fleetFilter == .online) { fleetFilter = .online }
                SettingsUnderlineTab(title: "异常 \(attentionCount)", active: fleetFilter == .attention) { fleetFilter = .attention }
                SettingsUnderlineTab(title: "未连接 \(offlineCount)", active: fleetFilter == .offline) { fleetFilter = .offline }
                Spacer(minLength: 4)
                if !model.detachedHostIDs.isEmpty {
                    Button("收纳浮窗 (\(model.detachedHostIDs.count))") { model.collectPanels() }
                        .buttonStyle(SettingsNeutralButtonStyle(compact: true))
                }
            }
        }
        .padding(.bottom, 10)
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
                    Text("通过内建原生 SSH 引擎或组网通道只读采集实时指标，远端服务器无需安装代理程序。")
                        .font(.system(size: 12))
                        .foregroundStyle(MonitorColor.secondary)
                    #else
                    Text("通过内建原生 SSH、系统 OpenSSH 或组网通道只读采集实时指标，远端服务器无需安装代理程序。")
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
                .fixedSize(horizontal: false, vertical: true)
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
