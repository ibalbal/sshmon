import SwiftUI
import SSHMonShared

struct FleetDashboardView: View {
    @EnvironmentObject private var model: MobileAppModel
    @State private var showingQuickAddServer = false

    var body: some View {
        NavigationStack(path: $model.dashboardPath) {
            ZStack {
                MobilePalette.background.ignoresSafeArea()

                ScrollView {
                    VStack(spacing: 14) {
                        summaryHeaderCard
                        filterStrip

                        if model.isDemoMode && model.authBundle == nil && model.localServers.isEmpty {
                            demoBannerCard
                        }

                        if model.filteredHosts.isEmpty {
                            emptyFleetCard
                        } else {
                            LazyVStack(spacing: 10) {
                                ForEach(model.filteredHosts) { host in
                                    NavigationLink(value: host.hostID) {
                                        FleetHostCard(
                                            host: host,
                                            isLocalDirect: model.localServers.contains(where: { $0.id == host.hostID })
                                        )
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 12)
                }
                .refreshable {
                    await model.refreshSnapshotsOnce()
                }
            }
            .navigationTitle("服务器监控看板")
            .navigationBarTitleDisplayMode(.inline)
            .searchable(text: $model.searchQuery, placement: .navigationBarDrawer(displayMode: .automatic), prompt: "搜索主机名称或标识")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        showingQuickAddServer = true
                    } label: {
                        Image(systemName: "plus.circle.fill")
                            .foregroundStyle(MobilePalette.mint)
                    }
                    .accessibilityLabel("添加本地 SSH 服务器")
                }
            }
            .navigationDestination(for: UUID.self) { hostID in
                MobileHostDetailView(hostID: hostID)
                    .environmentObject(model)
            }
            .sheet(isPresented: $showingQuickAddServer) {
                ServerEditorSheet(existing: nil)
                    .environmentObject(model)
            }
        }
    }

    private var summaryHeaderCard: some View {
        let counts = model.fleetSummary
        return VStack(spacing: 12) {
            HStack(spacing: 10) {
                summaryStatBox(title: "在线正常", value: "\(counts.online)", tint: MobilePalette.mint, icon: "checkmark.circle.fill")
                summaryStatBox(title: "异常关注", value: "\(counts.attention)", tint: MobilePalette.amber, icon: "exclamationmark.triangle.fill")
                summaryStatBox(title: "离线 / 超时", value: "\(counts.offline)", tint: counts.offline > 0 ? MobilePalette.coral : MobilePalette.secondary, icon: "wifi.slash")
            }

            HStack(spacing: 6) {
                Circle()
                    .fill(model.authBundle != nil ? MobilePalette.mint : MobilePalette.cyan)
                    .frame(width: 6, height: 6)
                if let bundle = model.authBundle {
                    Text("云端 3s 活跃高刷 · \(bundle.user.username)")
                        .foregroundStyle(MobilePalette.secondary)
                } else if !model.localServers.isEmpty {
                    Text("本地直连模式 · \(model.localServers.count) 台主机")
                        .foregroundStyle(MobilePalette.secondary)
                } else {
                    Text("演示预览舰队 · 登录后自动同步真实主机")
                        .foregroundStyle(MobilePalette.secondary)
                }
                Spacer(minLength: 4)
                if let last = model.lastPollAt {
                    Text(MobileFormat.clockTime(last))
                        .monospacedDigit()
                        .foregroundStyle(MobilePalette.muted)
                }
            }
            .font(.system(size: 11.5, weight: .medium))
        }
        .padding(14)
        .background(MobilePalette.surface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(MobilePalette.line, lineWidth: 1))
    }

    private func summaryStatBox(title: String, value: String, tint: Color, icon: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 4) {
                Image(systemName: icon)
                    .font(.system(size: 10))
                    .foregroundStyle(tint)
                Text(title)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(MobilePalette.secondary)
                    .lineLimit(1)
            }
            Text(value)
                .font(.system(size: 24, weight: .bold, design: .rounded))
                .monospacedDigit()
                .foregroundStyle(MobilePalette.text)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(10)
        .background(MobilePalette.elevated.opacity(0.65), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    private var filterStrip: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(FleetFilterMode.allCases) { mode in
                    let selected = model.filterMode == mode
                    Button {
                        model.filterMode = mode
                    } label: {
                        Text(mode.rawValue)
                            .font(.system(size: 12, weight: .semibold))
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .background(
                                selected ? MobilePalette.mint.opacity(0.20) : MobilePalette.surface,
                                in: Capsule()
                            )
                            .foregroundStyle(selected ? MobilePalette.mint : MobilePalette.secondary)
                            .overlay(
                                Capsule().stroke(selected ? MobilePalette.mint.opacity(0.5) : MobilePalette.line, lineWidth: 1)
                            )
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    private var demoBannerCard: some View {
        HStack(spacing: 12) {
            Image(systemName: "sparkles.rectangle.stack.fill")
                .font(.system(size: 20))
                .foregroundStyle(MobilePalette.cyan)
            VStack(alignment: .leading, spacing: 3) {
                Text("当前展示演示监控数据")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(MobilePalette.text)
                Text("前往「协同与设置」登录云端账号或添加本地 SSH 主机，即可接入全部服务器与手表同步。")
                    .font(.system(size: 11.5))
                    .foregroundStyle(MobilePalette.secondary)
            }
            Spacer(minLength: 0)
            Button("去配置") {
                model.selectedTab = .settings
            }
            .font(.system(size: 12, weight: .semibold))
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(MobilePalette.cyan.opacity(0.18), in: Capsule())
            .foregroundStyle(MobilePalette.cyan)
        }
        .padding(12)
        .background(MobilePalette.surface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(MobilePalette.cyan.opacity(0.28), lineWidth: 1))
    }

    private var emptyFleetCard: some View {
        VStack(spacing: 12) {
            Image(systemName: "server.rack")
                .font(.system(size: 32))
                .foregroundStyle(MobilePalette.secondary)
            Text("暂无匹配的监控主机")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(MobilePalette.text)
            Text("登录 sshmon-server 自动聚合 Mac 与组网节点，或点击右上角 + 添加本地 SSH 直连主机。")
                .font(.system(size: 12.5))
                .foregroundStyle(MobilePalette.secondary)
                .multilineTextAlignment(.center)
            HStack(spacing: 10) {
                Button("登录组网账号") { model.selectedTab = .settings }
                    .buttonStyle(.borderedProminent)
                    .tint(MobilePalette.mint)
                    .foregroundStyle(.black)
                Button("体验演示数据") { model.isDemoMode = true }
                    .buttonStyle(.bordered)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(24)
        .background(MobilePalette.surface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(MobilePalette.line, lineWidth: 1))
    }
}

private struct FleetHostCard: View {
    let host: HostSnapshot
    let isLocalDirect: Bool

    private var isStale: Bool {
        host.status != .connected || host.isStale(maximumAge: 45)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Circle()
                    .fill(MobilePalette.statusColor(host))
                    .frame(width: 8, height: 8)
                Text(host.name)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(MobilePalette.text)
                    .lineLimit(1)
                if isLocalDirect {
                    Text("SSH 直连")
                        .font(.system(size: 10, weight: .semibold))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(MobilePalette.cyan.opacity(0.16), in: Capsule())
                        .foregroundStyle(MobilePalette.cyan)
                }
                Spacer(minLength: 4)
                statusBadge
            }

            HStack(alignment: .center, spacing: 12) {
                metricColumn(title: "CPU", value: host.cpuPercent, primary: MobilePalette.mint)
                metricColumn(title: "内存", value: host.memoryPercent, primary: MobilePalette.cyan)
                metricColumn(title: "磁盘", value: host.diskPercent, primary: MobilePalette.text)

                if !host.cpuHistory.isEmpty || !host.memoryHistory.isEmpty {
                    MobileDualSparkline(cpuPoints: host.cpuHistory, memoryPoints: host.memoryHistory, stale: isStale)
                        .frame(width: 78, height: 34)
                }
            }

            Rectangle()
                .fill(MobilePalette.line)
                .frame(height: 0.5)

            HStack(spacing: 12) {
                HStack(spacing: 3) {
                    Image(systemName: "arrow.down")
                        .foregroundStyle(MobilePalette.cyan)
                    Text(MobileFormat.rate(host.receiveBytesPerSecond, compact: true))
                        .foregroundStyle(MobilePalette.text)
                }
                HStack(spacing: 3) {
                    Image(systemName: "arrow.up")
                        .foregroundStyle(MobilePalette.mint)
                    Text(MobileFormat.rate(host.sendBytesPerSecond, compact: true))
                        .foregroundStyle(MobilePalette.text)
                }
                if let temp = host.temperatureCelsius {
                    Text(MobileFormat.temperature(temp))
                        .foregroundStyle(temp >= 80 ? MobilePalette.amber : MobilePalette.secondary)
                }
                Spacer(minLength: 4)
                Text(MobileFormat.clockTime(host.sampledAt))
                    .foregroundStyle(MobilePalette.muted)
                Image(systemName: "chevron.right")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(MobilePalette.muted)
            }
            .font(.system(size: 11.5, weight: .medium, design: .rounded))
            .monospacedDigit()
        }
        .padding(14)
        .background(MobilePalette.surface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .stroke(borderColor, lineWidth: 1)
        )
    }

    private var borderColor: Color {
        if host.status == .error { return MobilePalette.coral.opacity(0.45) }
        if [host.cpuPercent, host.memoryPercent, host.diskPercent].contains(where: { ($0 ?? 0) >= 90 }) {
            return MobilePalette.amber.opacity(0.45)
        }
        return MobilePalette.line
    }

    private var statusBadge: some View {
        let label: String
        let tint: Color
        switch host.status {
        case .connected:
            if host.isStale(maximumAge: 45) {
                label = "快照陈旧"; tint = MobilePalette.amber
            } else if [host.cpuPercent, host.memoryPercent, host.diskPercent].contains(where: { ($0 ?? 0) >= 90 }) {
                label = "高负载"; tint = MobilePalette.amber
            } else {
                label = "在线"; tint = MobilePalette.mint
            }
        case .connecting:
            label = "连接中"; tint = MobilePalette.cyan
        case .disconnected:
            label = "已离线"; tint = MobilePalette.secondary
        case .error:
            label = "连接异常"; tint = MobilePalette.coral
        }
        return Text(label)
            .font(.system(size: 10.5, weight: .semibold))
            .padding(.horizontal, 7)
            .padding(.vertical, 2.5)
            .background(tint.opacity(0.15), in: Capsule())
            .foregroundStyle(tint)
    }

    private func metricColumn(title: String, value: Double?, primary: Color) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title)
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(MobilePalette.secondary)
            Text(MobileFormat.percent(value))
                .font(.system(size: 18, weight: .bold, design: .rounded))
                .monospacedDigit()
                .foregroundStyle(MobilePalette.metricColor(value, primaryTint: primary, stale: isStale))
            MobileGaugeRail(value: value, tint: MobilePalette.metricColor(value, primaryTint: primary, stale: isStale))
                .frame(height: 5)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

// MARK: - Single-Host Detail View

struct MobileHostDetailView: View {
    @EnvironmentObject private var model: MobileAppModel
    let hostID: UUID

    @State private var historyHours: Double = 1.0
    @State private var historySamples: [BasicHistorySample] = []

    // On-demand live SSH / Mesh collector stream state (Docker Containers & Top Processes)
    @State private var isLiveStreaming: Bool = false
    @State private var liveStreamStatus: String = "按需建立 SSH / 组网实时流以查看容器与进程"
    @State private var liveMetrics: LinuxMetricsSnapshot?
    @State private var livePrompt: MobilePromptEvent?
    @State private var liveStreamTask: Task<Void, Never>?
    @State private var showingConfigureSSH = false

    private var host: HostSnapshot {
        model.mergedHosts.first(where: { $0.hostID == hostID })
            ?? HostSnapshot(hostID: hostID, name: "目标服务器", status: .disconnected, sampledAt: nil)
    }

    private var canLiveConnect: Bool {
        model.resolveConnectionTarget(for: hostID) != nil
    }

    var body: some View {
        ZStack {
            MobilePalette.background.ignoresSafeArea()

            ScrollView {
                VStack(spacing: 14) {
                    if let banner = model.activeDeepLinkBanner, banner.hostID == hostID {
                        deepLinkAlertBanner(banner)
                    }

                    emergencyTerminalHeroButton
                    realtimeMetricsCard
                    historyCurveCard
                    liveContainersAndProcessesSection
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
            }
        }
        .navigationTitle(host.name)
        .navigationBarTitleDisplayMode(.inline)
        .task(id: historyHours) {
            historySamples = await model.queryHistory(hostID: hostID, hours: historyHours)
        }
        .onDisappear {
            stopLiveStream()
        }
        .sheet(item: $livePrompt) { prompt in
            HostKeyVerificationModal(prompt: prompt) { approved in
                MobileBridgeClient.shared.respondToPrompt(promptID: prompt.id, approved: approved)
                livePrompt = nil
            }
        }
        .sheet(isPresented: $showingConfigureSSH) {
            ServerEditorSheet(existing: model.localServers.first(where: { $0.id == hostID }), prefillID: hostID, prefillName: host.name)
                .environmentObject(model)
        }
    }

    private func deepLinkAlertBanner(_ banner: DeepLinkAlertPayload) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Image(systemName: "bell.and.waves.left.and.right.fill")
                    .foregroundStyle(MobilePalette.coral)
                Text("来自推送告警通知 · \(banner.metric.uppercased())")
                    .font(.system(size: 13, weight: .bold))
                    .foregroundStyle(MobilePalette.text)
                Spacer()
                Button {
                    model.activeDeepLinkBanner = nil
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(MobilePalette.secondary)
                }
            }
            Text("点击下方按钮可立即打开该主机的紧急排障终端处理异常。")
                .font(.system(size: 12))
                .foregroundStyle(MobilePalette.secondary)
        }
        .padding(12)
        .background(MobilePalette.coral.opacity(0.14), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(MobilePalette.coral.opacity(0.45), lineWidth: 1))
    }

    private var emergencyTerminalHeroButton: some View {
        Button {
            if !model.openTerminalForHost(hostID) {
                showingConfigureSSH = true
            }
        } label: {
            HStack(spacing: 12) {
                ZStack {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(Color.black.opacity(0.24))
                        .frame(width: 40, height: 40)
                    Image(systemName: "terminal.fill")
                        .font(.system(size: 18, weight: .bold))
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text("紧急排障终端")
                        .font(.system(size: 16, weight: .bold))
                    Text(canLiveConnect ? "一键直连交互式 Shell（支持触控快捷键与诊断指令）" : "配置此主机的 SSH / 组网通道后即可一键进入终端")
                        .font(.system(size: 11.5, weight: .medium))
                        .opacity(0.82)
                        .lineLimit(1)
                }
                Spacer(minLength: 4)
                Image(systemName: "arrow.up.right.circle.fill")
                    .font(.system(size: 20))
            }
            .foregroundStyle(Color(red: 0.04, green: 0.07, blue: 0.06))
            .padding(14)
            .background(
                LinearGradient(
                    colors: [MobilePalette.mint, Color(red: 0.40, green: 0.86, blue: 0.78)],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                ),
                in: RoundedRectangle(cornerRadius: 16, style: .continuous)
            )
        }
        .buttonStyle(.plain)
    }

    private var realtimeMetricsCard: some View {
        let stale = host.status != .connected || host.isStale(maximumAge: 45)
        return VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("60 秒实时双轨曲线 · CPU / 内存")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(MobilePalette.text)
                Spacer()
                HStack(spacing: 10) {
                    legendDot("CPU", color: MobilePalette.mint)
                    legendDot("内存", color: MobilePalette.cyan)
                }
            }

            MobileDualSparkline(cpuPoints: host.cpuHistory, memoryPoints: host.memoryHistory, windowSeconds: 60, stale: stale)
                .frame(height: 110)
                .padding(.vertical, 4)

            HStack(spacing: 10) {
                detailStatTile(label: "CPU 占用", value: MobileFormat.percent(host.cpuPercent, decimals: 1),
                               rail: host.cpuPercent, tint: MobilePalette.mint)
                detailStatTile(label: "内存占用", value: MobileFormat.percent(host.memoryPercent, decimals: 1),
                               rail: host.memoryPercent, tint: MobilePalette.cyan)
            }

            HStack(spacing: 10) {
                detailStatTile(label: "磁盘容量", value: MobileFormat.percent(host.diskPercent, decimals: 1),
                               rail: host.diskPercent, tint: MobilePalette.amber)
                detailStatTile(label: "核心温度", value: MobileFormat.temperature(host.temperatureCelsius),
                               rail: nil, tint: MobilePalette.text)
            }

            HStack(spacing: 12) {
                Label("下行 \(MobileFormat.rate(host.receiveBytesPerSecond))", systemImage: "arrow.down.circle.fill")
                    .foregroundStyle(MobilePalette.cyan)
                Spacer()
                Label("上行 \(MobileFormat.rate(host.sendBytesPerSecond))", systemImage: "arrow.up.circle.fill")
                    .foregroundStyle(MobilePalette.mint)
            }
            .font(.system(size: 12.5, weight: .semibold, design: .rounded))
            .monospacedDigit()
        }
        .padding(14)
        .background(MobilePalette.surface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(MobilePalette.line, lineWidth: 1))
    }

    private func legendDot(_ title: String, color: Color) -> some View {
        HStack(spacing: 4) {
            Circle().fill(color).frame(width: 6, height: 6)
            Text(title).font(.system(size: 11)).foregroundStyle(MobilePalette.secondary)
        }
    }

    private func detailStatTile(label: String, value: String, rail: Double?, tint: Color) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(label)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(MobilePalette.secondary)
            Text(value)
                .font(.system(size: 20, weight: .bold, design: .rounded))
                .monospacedDigit()
                .foregroundStyle(MobilePalette.text)
            if let rail {
                MobileGaugeRail(value: rail, tint: MobilePalette.metricColor(rail, primaryTint: tint), showTicks: true)
                    .frame(height: 8)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(10)
        .background(MobilePalette.elevated.opacity(0.6), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    private var historyCurveCard: some View {
        let cpuPts = historySamples.map { SnapshotPoint(sampledAt: $0.sampledAt, value: $0.cpuPercent) }
        let memPts = historySamples.map { SnapshotPoint(sampledAt: $0.sampledAt, value: $0.memoryPercent) }

        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("本地 SQLite 历史趋势")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(MobilePalette.text)
                Spacer()
                Picker("时间窗口", selection: $historyHours) {
                    Text("1 小时").tag(1.0)
                    Text("24 小时").tag(24.0)
                }
                .pickerStyle(.segmented)
                .frame(width: 150)
            }

            if cpuPts.isEmpty {
                Text("正在积累本机 SQLite 采样点（每 3 秒自动归档一次）…")
                    .font(.system(size: 12))
                    .foregroundStyle(MobilePalette.secondary)
                    .frame(maxWidth: .infinity, minHeight: 72, alignment: .center)
            } else {
                MobileDualSparkline(cpuPoints: cpuPts, memoryPoints: memPts, windowSeconds: historyHours * 3600)
                    .frame(height: 88)
                HStack {
                    Text("样本数 \(historySamples.count)")
                    Spacer()
                    let avgCPU = historySamples.compactMap(\.cpuPercent)
                    if !avgCPU.isEmpty {
                        Text(String(format: "平均 CPU %.1f%%", avgCPU.reduce(0, +) / Double(avgCPU.count)))
                    }
                }
                .font(.system(size: 11))
                .monospacedDigit()
                .foregroundStyle(MobilePalette.muted)
            }
        }
        .padding(14)
        .background(MobilePalette.surface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(MobilePalette.line, lineWidth: 1))
    }

    private var liveContainersAndProcessesSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("按需深度采集 · Docker 容器与进程排行")
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundStyle(MobilePalette.text)
                    Text(liveStreamStatus)
                        .font(.system(size: 11))
                        .foregroundStyle(MobilePalette.secondary)
                        .lineLimit(2)
                }
                Spacer(minLength: 8)
                if isLiveStreaming {
                    Button("停止实时流") { stopLiveStream() }
                        .font(.system(size: 12, weight: .semibold))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(MobilePalette.coral.opacity(0.18), in: Capsule())
                        .foregroundStyle(MobilePalette.coral)
                } else if model.isDemoMode && !canLiveConnect {
                    Button("查看演示详情") { loadDemoDeepSnapshot() }
                        .font(.system(size: 12, weight: .semibold))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(MobilePalette.cyan.opacity(0.18), in: Capsule())
                        .foregroundStyle(MobilePalette.cyan)
                } else if canLiveConnect {
                    Button("开启实时流") { startLiveStream() }
                        .font(.system(size: 12, weight: .semibold))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(MobilePalette.mint.opacity(0.18), in: Capsule())
                        .foregroundStyle(MobilePalette.mint)
                } else {
                    Button("绑定 SSH 凭据") { showingConfigureSSH = true }
                        .font(.system(size: 12, weight: .semibold))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(MobilePalette.elevated, in: Capsule())
                        .foregroundStyle(MobilePalette.text)
                }
            }

            if let snap = liveMetrics {
                // Containers list
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Label("Docker 容器 (\(snap.containers.count))", systemImage: "shippingbox.fill")
                            .font(.system(size: 12.5, weight: .semibold))
                            .foregroundStyle(MobilePalette.cyan)
                        Spacer()
                        if let msg = snap.modules["containers"]?.message {
                            Text(msg).font(.system(size: 10.5)).foregroundStyle(MobilePalette.muted)
                        }
                    }

                    if snap.containers.isEmpty {
                        Text("当前无运行中容器或未安装 Docker")
                            .font(.system(size: 11.5))
                            .foregroundStyle(MobilePalette.muted)
                    } else {
                        ForEach(snap.containers.prefix(8)) { c in
                            HStack(spacing: 8) {
                                Circle()
                                    .fill(c.state == "running" ? MobilePalette.mint : MobilePalette.amber)
                                    .frame(width: 7, height: 7)
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(c.name)
                                        .font(.system(size: 12.5, weight: .semibold))
                                        .foregroundStyle(MobilePalette.text)
                                        .lineLimit(1)
                                    Text(c.status.isEmpty ? c.state : c.status)
                                        .font(.system(size: 10.5))
                                        .foregroundStyle(MobilePalette.secondary)
                                        .lineLimit(1)
                                }
                                Spacer()
                                VStack(alignment: .trailing, spacing: 1) {
                                    Text("CPU \(MobileFormat.percent(c.cpuPercent, decimals: 1))")
                                        .foregroundStyle(MobilePalette.mint)
                                    Text(MobileFormat.bytes(c.memoryBytes))
                                        .foregroundStyle(MobilePalette.secondary)
                                }
                                .font(.system(size: 11, weight: .medium, design: .rounded))
                                .monospacedDigit()
                            }
                            .padding(8)
                            .background(MobilePalette.elevated.opacity(0.55), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                        }
                    }
                }

                Rectangle().fill(MobilePalette.line).frame(height: 0.5)

                // Top Processes list
                VStack(alignment: .leading, spacing: 8) {
                    Label("高占用进程 Top \(min(8, snap.processes.count))", systemImage: "cpu.fill")
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(MobilePalette.mint)

                    if snap.processes.isEmpty {
                        Text("正在计算进程时间片增量…")
                            .font(.system(size: 11.5))
                            .foregroundStyle(MobilePalette.muted)
                    } else {
                        ForEach(snap.processes.prefix(8)) { p in
                            HStack(spacing: 8) {
                                Text("#\(p.pid)")
                                    .font(.system(size: 11, design: .monospaced))
                                    .foregroundStyle(MobilePalette.muted)
                                    .frame(width: 52, alignment: .leading)
                                Text(p.name)
                                    .font(.system(size: 12.5, weight: .medium))
                                    .foregroundStyle(MobilePalette.text)
                                    .lineLimit(1)
                                Spacer()
                                Text(MobileFormat.percent(p.cpuPercent, decimals: 1))
                                    .font(.system(size: 12, weight: .semibold, design: .rounded))
                                    .foregroundStyle(MobilePalette.metricColor(p.cpuPercent))
                                    .frame(width: 52, alignment: .trailing)
                                Text(MobileFormat.bytes(p.residentBytes))
                                    .font(.system(size: 11, design: .rounded))
                                    .foregroundStyle(MobilePalette.secondary)
                                    .frame(width: 68, alignment: .trailing)
                            }
                            .monospacedDigit()
                        }
                    }
                }
            }
        }
        .padding(14)
        .background(MobilePalette.surface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(MobilePalette.line, lineWidth: 1))
    }

    private func startLiveStream() {
        stopLiveStream()
        guard let target = model.resolveConnectionTarget(for: hostID) else { return }
        isLiveStreaming = true
        liveStreamStatus = "正在建立 \(target.transport.shortBadge) 加密采集通道…"

        let hostName = host.name
        liveStreamTask = Task {
            let stream = MobileBridgeClient.shared.streamLiveMetrics(
                transport: target.transport,
                sshConfig: target.sshConfig,
                peerNodeID: target.peerNodeID,
                includeSlow: true
            )
            for await event in stream {
                if Task.isCancelled { break }
                switch event {
                case .connecting:
                    liveStreamStatus = "正在握手认证…"
                case .prompt(let p):
                    livePrompt = p
                    liveStreamStatus = "请核对并确认服务器 SSH 主机密钥指纹"
                case .snapshot(let snap):
                    liveMetrics = snap
                    liveStreamStatus = "实时流已连接 · 序列 #\(snap.sequence)"
                    model.recordLocalLiveMetrics(hostID: hostID, name: hostName, metrics: snap)
                case .error(let msg):
                    liveStreamStatus = "流已停止：\(msg)"
                    isLiveStreaming = false
                case .stopped:
                    liveStreamStatus = "实时采集流已结束"
                    isLiveStreaming = false
                }
            }
            isLiveStreaming = false
        }
    }

    private func stopLiveStream() {
        liveStreamTask?.cancel()
        liveStreamTask = nil
        isLiveStreaming = false
    }

    private func loadDemoDeepSnapshot() {
        liveStreamStatus = "演示快照 · 含容器与进程实时视图"
        liveMetrics = LinuxMetricsSnapshot(
            receivedAt: Date(),
            serverUptime: 842_100,
            sequence: 18,
            host: LinuxHostInfo(hostname: host.name, operatingSystem: "Ubuntu 24.04 LTS", kernel: "6.8.0-45-generic", coreCount: 8),
            cpu: LinuxCPUUsage(overallPercent: host.cpuPercent, perCore: [:], loadAverages: [2.14, 1.88, 1.42]),
            memory: LinuxMemoryUsage(totalBytes: 16 * 1_073_741_824, availableBytes: 4 * 1_073_741_824, usedBytes: 12 * 1_073_741_824, swapTotalBytes: 0, swapUsedBytes: 0, cachedBytes: 2 * 1_073_741_824),
            networks: [],
            disks: [],
            volumes: [],
            temperatures: [],
            processes: [
                LinuxProcessUsage(pid: 4120, startTimeTicks: 1, name: "nginx: worker", cpuPercent: 38.4, residentBytes: 412_000_000, state: "R"),
                LinuxProcessUsage(pid: 1892, startTimeTicks: 2, name: "postgres", cpuPercent: 24.1, residentBytes: 2_480_000_000, state: "S"),
                LinuxProcessUsage(pid: 992, startTimeTicks: 3, name: "sshmon-netd", cpuPercent: 0.8, residentBytes: 28_000_000, state: "S"),
            ],
            containers: [
                LinuxContainerUsage(id: "c1", name: "api-gateway-prod", state: "running", status: "Up 9 days", cpuPercent: 41.2, memoryBytes: 680_000_000, memoryLimitBytes: 2_147_483_648, memoryPercent: 31.6),
                LinuxContainerUsage(id: "c2", name: "redis-session-cache", state: "running", status: "Up 9 days", cpuPercent: 4.5, memoryBytes: 192_000_000, memoryLimitBytes: 1_073_741_824, memoryPercent: 17.8),
            ],
            modules: ["containers": LinuxModuleStatus(.available), "processes": LinuxModuleStatus(.available)]
        )
    }
}
