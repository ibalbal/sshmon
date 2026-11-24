import Charts
import SwiftUI
import UIKit
import SSHMonPersistence
import SSHMonShared

struct MobileHostDetailView: View {
    enum TimeRange: String, CaseIterable, Identifiable {
        case hour1 = "1 小时"
        case hour24 = "24 小时"
        var id: String { rawValue }
        var hours: Double { self == .hour1 ? 1.0 : 24.0 }
    }

    private struct ChartSeriesPoint: Identifiable {
        let id: String
        let series: String
        let date: Date
        let value: Double
    }

    @Environment(MobileAppModel.self) private var model
    @Environment(AuthStore.self) private var authStore
    @Environment(FleetStore.self) private var fleetStore
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.terminalZoomNamespace) private var terminalZoomNS

    let hostID: UUID
    var previewForceNoHistory: Bool = false

    @State private var selectedRange: TimeRange = .hour1
    @State private var historySamples: [BasicHistorySample] = []
    @State private var workloadTab: HostWorkloadsBentoCard.WorkloadTab = .containers
    @State private var workloadsExpanded: Bool = false

    @State private var isLiveStreaming = false
    @State private var liveStreamStatus = "按需建立加密实时流查看容器与进程"
    @State private var liveMetrics: LinuxMetricsSnapshot?
    @State private var livePrompt: MobilePromptEvent?
    @State private var liveStreamTask: Task<Void, Never>?
    @State private var showingConfigureSSH = false
    @State private var showingDeleteConfirm = false
    @State private var sharingText: ShareTextItem?
    @State private var openTerminalTrigger = 0

    private var host: HostSnapshot {
        fleetStore.mergedHosts.first(where: { $0.hostID == hostID })
            ?? HostSnapshot(hostID: hostID, name: "目标服务器", status: .disconnected, sampledAt: nil)
    }

    private var localServer: ServerDefinition? {
        fleetStore.localServers.first(where: { $0.id == hostID })
    }

    private var connectionTarget: (
        title: String, subtitle: String, transport: MobileChannelTransport,
        sshConfig: MobileBridgeSSHConfig, peerNodeID: String?
    )? {
        fleetStore.resolveConnectionTarget(for: hostID, daemonStatus: authStore.daemonStatus)
    }

    private var health: HostHealth {
        fleetStore.hostHealth(host)
    }

    private var isOffline: Bool {
        health == .offline
    }

    private var cpuLinePoints: [SnapshotPoint] {
        guard !previewForceNoHistory else { return [] }
        if !historySamples.isEmpty {
            let pts = historySamples.map { SnapshotPoint(sampledAt: $0.sampledAt, value: $0.cpuPercent) }
            return selectedRange == .hour24 ? Self.downsample(pts, maxPoints: 300) : pts
        }
        return selectedRange == .hour1 ? host.cpuHistory : []
    }

    private var memoryLinePoints: [SnapshotPoint] {
        guard !previewForceNoHistory else { return [] }
        if !historySamples.isEmpty {
            let pts = historySamples.map { SnapshotPoint(sampledAt: $0.sampledAt, value: $0.memoryPercent) }
            return selectedRange == .hour24 ? Self.downsample(pts, maxPoints: 300) : pts
        }
        return selectedRange == .hour1 ? host.memoryHistory : []
    }

    private var hasChartHistory: Bool {
        cpuLinePoints.compactMap(\.value).count >= 2 || memoryLinePoints.compactMap(\.value).count >= 2
    }

    private var chartSeriesData: [ChartSeriesPoint] {
        var result: [ChartSeriesPoint] = []
        result.reserveCapacity(cpuLinePoints.count + memoryLinePoints.count)
        for (idx, pt) in cpuLinePoints.enumerated() {
            if let v = pt.value, v.isFinite {
                result.append(ChartSeriesPoint(id: "c-\(idx)", series: "CPU", date: pt.sampledAt, value: min(100, max(0, v))))
            }
        }
        for (idx, pt) in memoryLinePoints.enumerated() {
            if let v = pt.value, v.isFinite {
                result.append(ChartSeriesPoint(id: "m-\(idx)", series: "内存", date: pt.sampledAt, value: min(100, max(0, v))))
            }
        }
        return result
    }

    private var cpuAccentColor: Color {
        HostHealth.isMetricAttention(host.cpuPercent) ? MobilePalette.amber : MobilePalette.pulse
    }

    var body: some View {
        ScrollView(showsIndicators: false) {
            VStack(alignment: .leading, spacing: 14) {
                if let banner = model.activeDeepLinkBanner, banner.hostID == hostID {
                    deepLinkAlertBanner(banner)
                }

                statusHeaderLine

                Picker("时间范围", selection: $selectedRange) {
                    ForEach(TimeRange.allCases) { range in
                        Text(range.rawValue).tag(range)
                    }
                }
                .pickerStyle(.segmented)
                .sensoryFeedback(.selection, trigger: selectedRange)

                trendChartCard

                metricTilesSection
                    .opacity(isOffline ? 0.5 : 1.0)

                detailsGroupCard
            }
            .padding(.horizontal, MobileMetrics.horizontalPadding)
            .padding(.top, 10)
            .padding(.bottom, 20)
        }
        .background(MobilePalette.background.ignoresSafeArea())
        .navigationTitle(host.name)
        .navigationBarTitleDisplayMode(.inline)
        .safeAreaInset(edge: .bottom) {
            primaryTerminalButtonBar
        }
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Button { showingConfigureSSH = true } label: {
                        Label(localServer == nil ? "配置 SSH 凭据" : "编辑 SSH 配置", systemImage: "slider.horizontal.3")
                    }

                    Button { copyHostAddress() } label: {
                        Label("复制地址", systemImage: "doc.on.doc")
                    }

                    Button { sharingText = ShareTextItem(text: fleetStore.shareSummary(for: host)) } label: {
                        Label("分享", systemImage: "square.and.arrow.up")
                    }

                    if connectionTarget != nil {
                        Button { isLiveStreaming ? stopLiveStream() : startLiveStream() } label: {
                            Label(
                                isLiveStreaming ? "停止实时采集" : "开启进程与容器采集",
                                systemImage: isLiveStreaming ? "stop.circle" : "waveform.path.ecg"
                            )
                        }
                    }

                    if localServer != nil {
                        Divider()
                        Button(role: .destructive) { showingDeleteConfirm = true } label: {
                            Label("删除", systemImage: "trash")
                        }
                    }
                } label: {
                    Image(systemName: "ellipsis")
                        .font(MobileType.headline)
                        .frame(minWidth: MobileMetrics.minTapSize, minHeight: MobileMetrics.minTapSize)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel("更多主机操作")
            }
        }
        .task(id: selectedRange) {
            await reloadHistory()
        }
        .onAppear {
            model.setHostDetailVisible(true)
            if fleetStore.isDemoMode && liveMetrics == nil && connectionTarget == nil {
                loadDemoDeepSnapshot()
            }
        }
        .onDisappear {
            model.setHostDetailVisible(false)
            stopLiveStream()
        }
        .sheet(item: $livePrompt) { prompt in
            HostKeyVerificationModal(prompt: prompt) { approved in
                MobileBridgeClient.shared.respondToPrompt(promptID: prompt.id, approved: approved)
                livePrompt = nil
            }
        }
        .sheet(isPresented: $showingConfigureSSH) {
            ServerEditorSheet(existing: localServer, prefillID: hostID, prefillName: host.name)
        }
        .sheet(item: $sharingText) { item in
            ActivityShareSheet(items: [item.text]).presentationDetents([.medium, .large])
        }
        .confirmationDialog("确认删除此主机？", isPresented: $showingDeleteConfirm, titleVisibility: .visible) {
            Button("删除主机与凭据", role: .destructive) {
                model.deleteServer(id: hostID)
                dismiss()
            }
            Button("取消", role: .cancel) {}
        }
    }

    // MARK: - Status Line

    private var statusHeaderLine: some View {
        HStack(spacing: 8) {
            StatusDotView(health: health, size: MobileMetrics.statusDotSize)
            Text(primaryStatusTitle)
                .font(MobileType.subheadlineStrong)
                .foregroundStyle(health.color)
            if !secondaryStatusSuffix.isEmpty {
                Text("· \(secondaryStatusSuffix)")
                    .font(MobileType.subheadline)
                    .foregroundStyle(MobilePalette.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
        }
        .accessibilityElement(children: .combine)
    }

    private var primaryStatusTitle: String {
        switch health {
        case .offline:
            return FleetHostRow.offlineDurationLabel(sampledAt: host.sampledAt)
        case .noData:
            return "等待数据"
        case .attention:
            if HostHealth.isMetricAttention(host.cpuPercent) { return "CPU 偏高" }
            if HostHealth.isMetricAttention(host.memoryPercent) { return "内存偏高" }
            if HostHealth.isMetricAttention(host.diskPercent) { return "磁盘偏高" }
            return "需要关注"
        case .normal:
            return "在线"
        }
    }

    private var secondaryStatusSuffix: String {
        if isOffline {
            return host.sampledAt.map { "最后数据 \(MobileFormat.shortTime($0))" } ?? ""
        }
        if let info = liveMetrics?.host {
            var parts: [String] = []
            if !info.operatingSystem.isEmpty { parts.append(info.operatingSystem) }
            if let up = liveMetrics?.serverUptime, up > 0 {
                parts.append(Self.chineseUptime(up))
            }
            if !parts.isEmpty { return parts.joined(separator: " · ") }
        }
        if let sampledAt = host.sampledAt {
            return "更新于 \(MobileFormat.shortTime(sampledAt))"
        }
        return ""
    }

    // MARK: - Swift Charts Dual-Line Trend Card

    private var trendChartCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 14) {
                legendItem(color: isOffline ? MobilePalette.muted : cpuAccentColor, label: "CPU")
                legendItem(color: isOffline ? MobilePalette.muted : MobilePalette.memory, label: "内存")
                Spacer()
                if selectedRange == .hour24, !historySamples.isEmpty {
                    Text("\(cpuLinePoints.count) 采样")
                        .font(MobileType.caption)
                        .monospacedDigit()
                        .foregroundStyle(MobilePalette.muted)
                }
            }

            if hasChartHistory {
                Chart(chartSeriesData) { point in
                    LineMark(
                        x: .value("时间", point.date),
                        y: .value("占比", point.value)
                    )
                    .foregroundStyle(by: .value("指标", point.series))
                    .lineStyle(StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round))
                    .interpolationMethod(.monotone)
                }
                .chartForegroundStyleScale([
                    "CPU": isOffline ? MobilePalette.muted : cpuAccentColor,
                    "内存": isOffline ? MobilePalette.muted.opacity(0.7) : MobilePalette.memory,
                ])
                .chartLegend(.hidden)
                .chartYScale(domain: 0...100)
                .chartYAxis {
                    AxisMarks(position: .trailing, values: [0, 50, 100]) { value in
                        AxisGridLine(stroke: StrokeStyle(lineWidth: 0.75, dash: value.as(Int.self) == 0 ? [] : [3, 4]))
                            .foregroundStyle(MobilePalette.line)
                    }
                }
                .chartXAxis {
                    AxisMarks(values: .automatic(desiredCount: 3)) { value in
                        AxisValueLabel {
                            if let date = value.as(Date.self) {
                                Text(MobileFormat.shortTime(date))
                                    .font(MobileType.caption)
                                    .monospacedDigit()
                                    .foregroundStyle(MobilePalette.muted)
                                    .fixedSize()
                            }
                        }
                    }
                }
                .frame(height: 150)
                .motionAware(MobileMotion.content, value: selectedRange)
                .accessibilityLabel("CPU 与内存趋势折线图")
            } else {
                VStack(spacing: 6) {
                    Text("正在收集数据")
                        .font(MobileType.subheadlineStrong)
                        .foregroundStyle(MobilePalette.secondary)
                    Text("当前 CPU \(MobileFormat.percent(host.cpuPercent)) · 内存 \(MobileFormat.percent(host.memoryPercent))")
                        .font(MobileType.caption)
                        .monospacedDigit()
                        .foregroundStyle(MobilePalette.muted)
                }
                .frame(maxWidth: .infinity, minHeight: 130)
            }
        }
        .padding(14)
        .background(MobilePalette.surface, in: RoundedRectangle(cornerRadius: MobileMetrics.groupCornerRadius, style: .continuous))
    }

    private func legendItem(color: Color, label: String) -> some View {
        HStack(spacing: 5) {
            Capsule()
                .fill(color)
                .frame(width: 12, height: 2.5)
            Text(label)
                .font(MobileType.caption)
                .foregroundStyle(color)
        }
    }

    // MARK: - 3-Column Metric Tiles

    private var metricTilesSection: some View {
        let cpuSub: String = {
            if let cores = liveMetrics?.host?.coreCount, cores > 0 {
                if let load = liveMetrics?.cpu?.loadAverages.first {
                    return String(format: "%d 核 · 负载 %.1f", cores, load)
                }
                return "\(cores) 核"
            }
            return "处理器"
        }()

        let memSub: String = {
            if let mem = liveMetrics?.memory {
                return "\(Self.gbText(mem.usedBytes)) / \(Self.gbText(mem.totalBytes))"
            }
            return "内存占用"
        }()

        let diskSub: String = {
            if let vol = liveMetrics?.volumes.first {
                return "\(Self.gbText(vol.usedBytes)) / \(Self.gbText(vol.totalBytes))"
            }
            return "根分区"
        }()

        return Group {
            if dynamicTypeSize.isAccessibilitySize {
                VStack(spacing: 10) {
                    metricTile(title: "CPU", value: host.cpuPercent, subtitle: cpuSub)
                    metricTile(title: "内存", value: host.memoryPercent, subtitle: memSub)
                    metricTile(title: "磁盘", value: host.diskPercent, subtitle: diskSub)
                }
            } else {
                HStack(spacing: 10) {
                    metricTile(title: "CPU", value: host.cpuPercent, subtitle: cpuSub)
                    metricTile(title: "内存", value: host.memoryPercent, subtitle: memSub)
                    metricTile(title: "磁盘", value: host.diskPercent, subtitle: diskSub)
                }
            }
        }
    }

    private func metricTile(title: String, value: Double?, subtitle: String) -> some View {
        let hot = !isOffline && HostHealth.isMetricAttention(value)
        return VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(MobileType.caption)
                .foregroundStyle(MobilePalette.secondary)

            Group {
                if let value, value.isFinite {
                    Text(Int(value.rounded()), format: .percent)
                        .contentTransition(.numericText(value: value))
                        .motionAware(MobileMotion.value, value: Int(value.rounded()))
                } else {
                    Text("—")
                }
            }
            .font(MobileType.tileMetric)
            .monospacedDigit()
            .foregroundStyle(hot ? MobilePalette.amber : MobilePalette.text)
            .lineLimit(1)
            .minimumScaleFactor(0.8)

            Text(subtitle)
                .font(MobileType.caption)
                .monospacedDigit()
                .foregroundStyle(MobilePalette.secondary)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(MobileMetrics.tilePadding)
        .background(
            hot ? MobilePalette.attentionFill : MobilePalette.surface,
            in: RoundedRectangle(cornerRadius: MobileMetrics.tileCornerRadius, style: .continuous)
        )
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(title) \(MobileFormat.percent(value))，\(subtitle)")
    }

    // MARK: - Grouped Info Card (Network, Temperature, Workloads)

    private var detailsGroupCard: some View {
        VStack(spacing: 0) {
            HStack {
                Text("网络")
                    .font(MobileType.subheadline)
                    .foregroundStyle(MobilePalette.secondary)
                Spacer(minLength: 8)
                HStack(spacing: 10) {
                    Text("↓ \(MobileFormat.rate(host.receiveBytesPerSecond))")
                        .foregroundStyle(isOffline ? MobilePalette.muted : MobilePalette.cyan)
                    Text("↑ \(MobileFormat.rate(host.sendBytesPerSecond))")
                        .foregroundStyle(isOffline ? MobilePalette.muted : MobilePalette.text)
                }
                .font(MobileType.subheadline)
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.8)
            }
            .padding(.vertical, 12)
            .padding(.trailing, 14)

            Divider().overlay(MobilePalette.line)

            HStack {
                Text("温度")
                    .font(MobileType.subheadline)
                    .foregroundStyle(MobilePalette.secondary)
                Spacer(minLength: 8)
                Text(MobileFormat.temperature(host.temperatureCelsius))
                    .font(MobileType.subheadline)
                    .monospacedDigit()
                    .foregroundStyle(MobilePalette.text)
            }
            .padding(.vertical, 12)
            .padding(.trailing, 14)

            Divider().overlay(MobilePalette.line)

            DisclosureGroup(isExpanded: $workloadsExpanded) {
                HostWorkloadsBentoCard(
                    workloadTab: $workloadTab,
                    liveMetrics: liveMetrics,
                    isLiveStreaming: isLiveStreaming,
                    liveStreamStatus: liveStreamStatus,
                    hasConnectionTarget: connectionTarget != nil,
                    isDemoMode: fleetStore.isDemoMode,
                    onStartStream: startLiveStream,
                    onStopStream: stopLiveStream,
                    onLoadDemo: loadDemoDeepSnapshot,
                    onConfigureSSH: { showingConfigureSSH = true }
                )
                .padding(.trailing, 14)
                .padding(.bottom, 12)
            } label: {
                HStack {
                    Text("进程与容器")
                        .font(MobileType.subheadline)
                        .foregroundStyle(MobilePalette.secondary)
                    Spacer(minLength: 8)
                    Text(HostWorkloadsBentoCard.summaryText(for: liveMetrics))
                        .font(MobileType.subheadline)
                        .foregroundStyle(MobilePalette.text)
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                }
                .padding(.vertical, 12)
            }
            .tint(MobilePalette.muted)
            .padding(.trailing, 14)
        }
        .padding(.leading, 14)
        .background(MobilePalette.surface, in: RoundedRectangle(cornerRadius: MobileMetrics.groupCornerRadius, style: .continuous))
    }

    // MARK: - Bottom SafeAreaInset Primary Terminal CTA

    private var primaryTerminalButtonBar: some View {
        let canConnectDirectly = connectionTarget != nil
        let buttonTitle = canConnectDirectly ? "打开终端" : "配置 SSH 后打开终端"
        let buttonIcon = canConnectDirectly ? "terminal" : "key.fill"

        return VStack(spacing: 0) {
            Button {
                openTerminalTrigger += 1
                if canConnectDirectly {
                    _ = model.openTerminalForHost(hostID)
                } else {
                    showingConfigureSSH = true
                }
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: buttonIcon)
                        .font(MobileType.headline)
                    Text(buttonTitle)
                        .font(MobileType.headline)
                }
                .frame(maxWidth: .infinity)
                .frame(height: MobileMetrics.ctaButtonHeight)
                .background(
                    MobilePalette.ctaFill,
                    in: RoundedRectangle(cornerRadius: MobileMetrics.ctaButtonCornerRadius, style: .continuous)
                )
                .foregroundStyle(MobilePalette.ctaForeground)
            }
            .buttonStyle(PressableButtonStyle())
            .zoomTransitionSource(id: "terminalCover", in: terminalZoomNS)
            .sensoryFeedback(.impact(weight: .medium), trigger: openTerminalTrigger)
            .padding(.horizontal, MobileMetrics.horizontalPadding)
            .padding(.top, 10)
            .padding(.bottom, MobileMetrics.ctaBottomInset)
        }
        .background(MobilePalette.background.opacity(0.95))
    }

    private func deepLinkAlertBanner(_ banner: DeepLinkAlertPayload) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "bell.and.waves.left.and.right.fill")
                .foregroundStyle(MobilePalette.coral)
            VStack(alignment: .leading, spacing: 2) {
                Text("推送告警直达 · \(banner.metric.uppercased())")
                    .font(MobileType.footnoteStrong)
                    .foregroundStyle(MobilePalette.text)
                Text("点击底部「打开终端」可立即介入处理")
                    .font(MobileType.caption)
                    .foregroundStyle(MobilePalette.secondary)
            }
            Spacer()
            Button {
                model.activeDeepLinkBanner = nil
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .foregroundStyle(MobilePalette.muted)
                    .frame(minWidth: MobileMetrics.minTapSize, minHeight: MobileMetrics.minTapSize)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(MobilePalette.coral.opacity(0.14), in: RoundedRectangle(cornerRadius: MobileMetrics.groupCornerRadius, style: .continuous))
    }

    // MARK: - Helpers & Streaming

    private func reloadHistory() async {
        guard !previewForceNoHistory else {
            historySamples = []
            return
        }
        historySamples = await fleetStore.queryHistory(hostID: hostID, hours: selectedRange.hours)
    }

    private func copyHostAddress() {
        let text: String
        if let srv = localServer {
            text = srv.host.isEmpty ? host.name : "\(srv.username)@\(srv.host):\(srv.port)"
        } else {
            text = host.name
        }
        UIPasteboard.general.string = text
        UINotificationFeedbackGenerator().notificationOccurred(.success)
    }

    private func startLiveStream() {
        stopLiveStream()
        guard let target = connectionTarget else { return }
        isLiveStreaming = true
        liveStreamStatus = "正在建立 \(target.transport.shortBadge) 采集通道…"
        let hostName = host.name
        liveStreamTask = Task {
            let stream = MobileBridgeClient.shared.streamLiveMetrics(
                transport: target.transport, sshConfig: target.sshConfig, peerNodeID: target.peerNodeID, includeSlow: true
            )
            for await event in stream {
                if Task.isCancelled { break }
                switch event {
                case .connecting: liveStreamStatus = "正在握手认证…"
                case .prompt(let p): livePrompt = p; liveStreamStatus = "请确认服务器主机密钥指纹"
                case .snapshot(let snap):
                    liveMetrics = snap
                    liveStreamStatus = "实时采集中 · #\(snap.sequence)"
                    fleetStore.recordLocalLiveMetrics(hostID: hostID, name: hostName, metrics: snap)
                case .error(let msg): liveStreamStatus = "采集停止：\(msg)"; isLiveStreaming = false
                case .stopped: liveStreamStatus = "实时采集已结束"; isLiveStreaming = false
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
        liveStreamStatus = "演示快照 · 容器与进程实时视图"
        liveMetrics = HostWorkloadsBentoCard.makeDemoSnapshot(host: host)
    }

    static func downsample(_ points: [SnapshotPoint], maxPoints: Int = 300) -> [SnapshotPoint] {
        guard points.count > maxPoints, maxPoints >= 2 else { return points }
        let strideSize = Double(points.count - 1) / Double(maxPoints - 1)
        var out: [SnapshotPoint] = []
        out.reserveCapacity(maxPoints)
        for i in 0..<maxPoints {
            let idx = min(points.count - 1, Int((Double(i) * strideSize).rounded()))
            out.append(points[idx])
        }
        return out
    }

    private static func chineseUptime(_ seconds: Double) -> String {
        let total = max(0, Int(seconds))
        let days = total / 86_400
        let hours = (total % 86_400) / 3_600
        if days > 0 { return "已运行 \(days) 天" }
        if hours > 0 { return "已运行 \(hours) 小时" }
        return "已运行 \(max(1, total / 60)) 分钟"
    }

    private static func gbText(_ bytes: UInt64) -> String {
        let gb = Double(bytes) / 1_073_741_824.0
        if gb >= 100 {
            return String(format: "%.0f GB", gb)
        }
        return String(format: "%.1f GB", gb)
    }
}

// MARK: - Previews (IOS-WATCH-EXECUTION.md §4: All Host Detail States, Dark & Light)

#if DEBUG
@MainActor
private struct HostDetailPreviewHost: View {
    let model: MobileAppModel
    let hostID: UUID
    let noHistory: Bool

    init(
        hostIndex: Int,
        withSSH: Bool = true,
        noHistory: Bool = false
    ) {
        let m = MobileAppModel(autoBootstrap: false)
        let snaps = FleetStore.demoFleetSnapshots()
        let chosen = snaps[min(hostIndex, snaps.count - 1)]
        m.fleetStore.configureForPreview(cloudHosts: snaps, isDemoMode: true)
        if withSSH {
            let srv = ServerDefinition(
                id: chosen.hostID, name: chosen.name, host: "10.0.0.10", port: 22,
                username: "deploy", authentication: .password, privateKeyPath: "",
                usesSSHConfig: false, connectionTimeoutSeconds: 20
            )
            try? m.fleetStore.upsertServer(srv, secrets: .init(password: "", privateKeyPEM: "", passphrase: ""))
        }
        self.model = m
        self.hostID = chosen.hostID
        self.noHistory = noHistory
    }

    var body: some View {
        NavigationStack {
            MobileHostDetailView(hostID: hostID, previewForceNoHistory: noHistory)
        }
        .environment(model)
        .environment(model.authStore)
        .environment(model.fleetStore)
        .environment(model.terminalStore)
        .environment(model.alertStore)
        .environment(model.watchBridge)
    }
}

#Preview("主机详情 · 关注 深色") { HostDetailPreviewHost(hostIndex: 0).preferredColorScheme(.dark) }
#Preview("主机详情 · 关注 浅色") { HostDetailPreviewHost(hostIndex: 0).preferredColorScheme(.light) }
#Preview("主机详情 · 正常 深色") { HostDetailPreviewHost(hostIndex: 1).preferredColorScheme(.dark) }
#Preview("主机详情 · 正常 浅色") { HostDetailPreviewHost(hostIndex: 1).preferredColorScheme(.light) }
#Preview("主机详情 · 离线 深色") { HostDetailPreviewHost(hostIndex: 5).preferredColorScheme(.dark) }
#Preview("主机详情 · 离线 浅色") { HostDetailPreviewHost(hostIndex: 5).preferredColorScheme(.light) }
#Preview("主机详情 · 无历史 深色") { HostDetailPreviewHost(hostIndex: 1, noHistory: true).preferredColorScheme(.dark) }
#Preview("主机详情 · 无历史 浅色") { HostDetailPreviewHost(hostIndex: 1, noHistory: true).preferredColorScheme(.light) }
#Preview("主机详情 · 未配置 SSH 深色") { HostDetailPreviewHost(hostIndex: 0, withSSH: false).preferredColorScheme(.dark) }
#Preview("主机详情 · 未配置 SSH 浅色") { HostDetailPreviewHost(hostIndex: 0, withSSH: false).preferredColorScheme(.light) }
#endif
