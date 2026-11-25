import Charts
import SwiftUI
import UIKit
import SSHMonPersistence
import SSHMonShared

struct MobileHostDetailView: View {
    enum TimeRange: String, CaseIterable, Identifiable {
        case hour1 = "1h"
        case hour24 = "24h"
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
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.terminalZoomNamespace) private var terminalZoomNS

    @Namespace private var rangeNamespace

    let hostID: UUID
    var previewForceNoHistory: Bool = false

    @State private var selectedRange: TimeRange = .hour1
    @State private var historySamples: [BasicHistorySample] = []
    @State private var scrubbedDate: Date?
    @State private var scrubHapticBucket: Int = -1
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
    @State private var isManualRefreshing = false
    @State private var manualRefreshTrigger = 0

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

    private var endpointDisplay: String {
        if let srv = localServer, !srv.host.isEmpty {
            let user = srv.username.isEmpty ? "" : "\(srv.username)@"
            return "\(user)\(srv.host):\(srv.port)"
        }
        return connectionTarget?.subtitle ?? "云端监控节点"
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
                result.append(ChartSeriesPoint(id: "m-\(idx)", series: "MEM", date: pt.sampledAt, value: min(100, max(0, v))))
            }
        }
        return result
    }

    private var scrubbedReading: (date: Date, cpu: Double?, memory: Double?)? {
        guard let target = scrubbedDate else { return nil }
        let nearestCPU = nearestPoint(in: cpuLinePoints, to: target)
        let nearestMem = nearestPoint(in: memoryLinePoints, to: target)
        guard nearestCPU != nil || nearestMem != nil else { return nil }
        let resolvedDate = nearestCPU?.sampledAt ?? nearestMem?.sampledAt ?? target
        return (resolvedDate, nearestCPU?.value, nearestMem?.value)
    }

    private var cpuStrokeColor: Color {
        if isOffline { return MobilePalette.muted }
        return HostHealth.isMetricAttention(host.cpuPercent) ? MobilePalette.amber : MobilePalette.accentText
    }

    var body: some View {
        ScrollView(showsIndicators: false) {
            VStack(alignment: .leading, spacing: 12) {
                if let banner = model.activeDeepLinkBanner, banner.hostID == hostID {
                    deepLinkAlertBanner(banner)
                }

                serverEnvironmentStrip
                    .staggeredAppear(index: 0)

                telemetryChartCard
                    .staggeredAppear(index: 1)

                hardwareSpecGrid
                    .opacity(isOffline ? 0.55 : 1.0)
                    .staggeredAppear(index: 2)

                operationsGroupCard
                    .staggeredAppear(index: 3)
            }
            .padding(.horizontal, MobileMetrics.horizontalPadding)
            .padding(.top, 8)
            .padding(.bottom, 22)
        }
        .background(MobilePalette.background.ignoresSafeArea())
        .refreshable {
            await refreshHostNow()
        }
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.hidden, for: .tabBar)
        .safeAreaInset(edge: .bottom) {
            floatingBottomOpsBar
        }
        .toolbar {
            ToolbarItem(placement: .principal) {
                VStack(spacing: 1) {
                    Text(host.name)
                        .font(MobileType.headline)
                        .foregroundStyle(MobilePalette.text)
                        .lineLimit(1)
                    Text(endpointDisplay)
                        .font(MobileType.monoMicro)
                        .foregroundStyle(MobilePalette.secondary)
                        .lineLimit(1)
                }
            }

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
                }
                .accessibilityLabel("更多主机操作")
            }
        }
        .task(id: selectedRange) {
            scrubbedDate = nil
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

    // MARK: - Server Environment Strip

    private var serverEnvironmentStrip: some View {
        let osText = liveMetrics?.host?.operatingSystem.isEmpty == false
            ? (liveMetrics?.host?.operatingSystem ?? "Linux")
            : (FleetHostRow.inferRoleCode(name: host.name) == "MAC" ? "macOS" : "Linux")
        let rightMeta: String = {
            if isOffline {
                return host.sampledAt.map { "最后采样 \(MobileFormat.shortTime($0))" } ?? "无心跳"
            }
            if let up = liveMetrics?.serverUptime, up > 0 {
                return MobileFormat.uptime(up)
            }
            return host.sampledAt.map { "采样 \(MobileFormat.clockTime($0))" } ?? ""
        }()

        return HStack(spacing: 6) {
            Circle()
                .fill(health.color)
                .frame(width: 7, height: 7)
            Text(primaryStatusTitle)
                .font(MobileType.captionStrong)
                .foregroundStyle(health.color)
            Text("· \(osText)")
                .font(MobileType.monoCaption)
                .foregroundStyle(MobilePalette.secondary)
                .lineLimit(1)
            Spacer(minLength: 6)
            Text(rightMeta)
                .font(MobileType.monoCaption)
                .foregroundStyle(MobilePalette.secondary)
                .lineLimit(1)
        }
        .padding(.horizontal, 4)
        .accessibilityElement(children: .combine)
    }

    private var primaryStatusTitle: String {
        switch health {
        case .offline: return FleetHostRow.offlineDurationLabel(sampledAt: host.sampledAt)
        case .noData: return "等待数据"
        case .attention:
            if HostHealth.isMetricAttention(host.cpuPercent) { return "CPU 高负载" }
            if HostHealth.isMetricAttention(host.memoryPercent) { return "内存偏高" }
            if HostHealth.isMetricAttention(host.diskPercent) { return "存储偏紧" }
            return "需要关注"
        case .normal: return "在线运行"
        }
    }

    // MARK: - Integrated Dual-Series Telemetry Chart Card

    private var telemetryChartCard: some View {
        let cpuColor = cpuStrokeColor
        let memColor = isOffline ? MobilePalette.muted.opacity(0.7) : MobilePalette.memory
        let loadText: String = {
            if let loads = liveMetrics?.cpu?.loadAverages, !loads.isEmpty {
                let firstTwo = loads.prefix(2).map { String(format: "%.2f", $0) }.joined(separator: " / ")
                return "Load \(firstTwo)"
            }
            if let cores = liveMetrics?.host?.coreCount, cores > 0 {
                return "\(cores) vCPU"
            }
            return "实时遥测"
        }()

        return VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 10) {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Group {
                            if !isOffline, let cpu = host.cpuPercent, cpu.isFinite {
                                Text(Int(cpu.rounded()), format: .percent)
                                    .contentTransition(.numericText(value: cpu))
                                    .motionAware(MobileMotion.value, value: Int(cpu.rounded()))
                            } else {
                                Text("—")
                            }
                        }
                        .font(.system(size: 36, weight: .bold, design: .monospaced))
                        .foregroundStyle(isOffline ? MobilePalette.muted : (HostHealth.isMetricAttention(host.cpuPercent) ? MobilePalette.amber : MobilePalette.text))
                        .lineLimit(1)

                        Text(loadText)
                            .font(MobileType.monoCaption)
                            .foregroundStyle(MobilePalette.secondary)
                            .lineLimit(1)
                            .minimumScaleFactor(0.8)
                    }

                    if let scrub = scrubbedReading {
                        HStack(spacing: 8) {
                            Text(MobileFormat.clockTime(scrub.date))
                                .foregroundStyle(MobilePalette.text)
                            Text("CPU \(MobileFormat.percent(scrub.cpu))")
                                .foregroundStyle(cpuColor)
                            Text("MEM \(MobileFormat.percent(scrub.memory))")
                                .foregroundStyle(memColor)
                        }
                        .font(MobileType.monoCaptionStrong)
                        .lineLimit(1)
                        .minimumScaleFactor(0.85)
                    } else {
                        HStack(spacing: 12) {
                            legendChip(color: cpuColor, label: "CPU \(MobileFormat.percent(isOffline ? nil : host.cpuPercent))")
                            legendChip(color: memColor, label: "MEM \(MobileFormat.percent(isOffline ? nil : host.memoryPercent))")
                        }
                    }
                }

                Spacer(minLength: 4)

                // Compact integrated 1h / 24h sliding pill
                HStack(spacing: 2) {
                    ForEach(TimeRange.allCases) { range in
                        let selected = selectedRange == range
                        Button {
                            let anim = MobileMotion.resolved(MobileMotion.springSnappy, reduceMotion: reduceMotion)
                            withAnimation(anim) { selectedRange = range }
                        } label: {
                            Text(range.rawValue)
                                .font(MobileType.monoCaptionStrong)
                                .foregroundStyle(selected ? MobilePalette.text : MobilePalette.secondary)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 5)
                                .background {
                                    if selected {
                                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                                            .fill(MobilePalette.segmentActive)
                                            .shadow(color: Color.black.opacity(colorScheme == .dark ? 0.22 : 0.08), radius: 2, y: 1)
                                            .matchedGeometryEffect(id: "detailRangePill", in: rangeNamespace)
                                    }
                                }
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(3)
                .background(MobilePalette.segmentTrack, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                .sensoryFeedback(.selection, trigger: selectedRange)
            }

            if hasChartHistory {
                Chart {
                    RuleMark(y: .value("阈值", 90))
                        .foregroundStyle(MobilePalette.amber.opacity(colorScheme == .dark ? 0.34 : 0.38))
                        .lineStyle(StrokeStyle(lineWidth: 1, dash: [3, 3]))

                    ForEach(chartSeriesData) { point in
                        if point.series == "CPU" {
                            AreaMark(
                                x: .value("时间", point.date),
                                yStart: .value("基线", 0),
                                yEnd: .value("占比", point.value)
                            )
                            .foregroundStyle(
                                LinearGradient(
                                    colors: [cpuColor.opacity(colorScheme == .dark ? 0.22 : 0.14), Color.clear],
                                    startPoint: .top,
                                    endPoint: .bottom
                                )
                            )
                            .interpolationMethod(.monotone)
                        }

                        LineMark(
                            x: .value("时间", point.date),
                            y: .value("占比", point.value),
                            series: .value("指标", point.series)
                        )
                        .foregroundStyle(by: .value("指标", point.series))
                        .lineStyle(StrokeStyle(lineWidth: point.series == "CPU" ? 2.1 : 1.5, lineCap: .round, lineJoin: .round))
                        .interpolationMethod(.monotone)
                    }

                    if let scrub = scrubbedReading {
                        RuleMark(x: .value("选中", scrub.date))
                            .foregroundStyle(MobilePalette.secondary.opacity(0.45))
                            .lineStyle(StrokeStyle(lineWidth: 1, dash: [3, 3]))

                        if let c = scrub.cpu {
                            PointMark(x: .value("时间", scrub.date), y: .value("占比", c))
                                .foregroundStyle(cpuColor)
                                .symbolSize(44)
                        }
                        if let m = scrub.memory {
                            PointMark(x: .value("时间", scrub.date), y: .value("占比", m))
                                .foregroundStyle(memColor)
                                .symbolSize(32)
                        }
                    }
                }
                .chartForegroundStyleScale([
                    "CPU": cpuColor,
                    "MEM": memColor,
                ])
                .chartLegend(.hidden)
                .chartYScale(domain: 0...100)
                .chartXSelection(value: $scrubbedDate)
                .onChange(of: scrubbedDate) { _, newDate in
                    guard let newDate else { return }
                    let bucket = Int(newDate.timeIntervalSince1970 / 3)
                    if bucket != scrubHapticBucket {
                        scrubHapticBucket = bucket
                    }
                }
                .sensoryFeedback(.selection, trigger: scrubHapticBucket)
                .chartYAxis {
                    AxisMarks(position: .trailing, values: [0, 50, 90]) { value in
                        AxisGridLine(stroke: StrokeStyle(lineWidth: 0.65, dash: value.as(Int.self) == 0 ? [] : [3, 4]))
                            .foregroundStyle(MobilePalette.line)
                        AxisValueLabel {
                            if let intVal = value.as(Int.self) {
                                Text("\(intVal)")
                                    .font(MobileType.monoMicro)
                                    .foregroundStyle(intVal == 90 ? MobilePalette.amber.opacity(0.9) : MobilePalette.muted)
                            }
                        }
                    }
                }
                .chartXAxis {
                    AxisMarks(values: .automatic(desiredCount: 3)) { value in
                        AxisValueLabel {
                            if let date = value.as(Date.self) {
                                Text(MobileFormat.shortTime(date))
                                    .font(MobileType.monoMicro)
                                    .foregroundStyle(MobilePalette.muted)
                                    .fixedSize()
                            }
                        }
                    }
                }
                .frame(height: 158)
                .motionAware(MobileMotion.content, value: selectedRange)
                .accessibilityLabel("CPU 与内存双曲线趋势图，支持横向拖动查值")
            } else {
                VStack(spacing: 6) {
                    Text("正在收集采样曲线")
                        .font(MobileType.subheadlineStrong)
                        .foregroundStyle(MobilePalette.secondary)
                    Text("CPU \(MobileFormat.percent(host.cpuPercent)) · MEM \(MobileFormat.percent(host.memoryPercent))")
                        .font(MobileType.monoCaption)
                        .foregroundStyle(MobilePalette.muted)
                }
                .frame(maxWidth: .infinity, minHeight: 136)
            }
        }
        .padding(16)
        .serverCard()
    }

    private func legendChip(color: Color, label: String) -> some View {
        HStack(spacing: 5) {
            Capsule().fill(color).frame(width: 10, height: 2.5)
            Text(label)
                .font(MobileType.monoCaptionStrong)
                .foregroundStyle(color)
        }
    }

    // MARK: - 2×2 Hardware Telemetry Spec Grid

    private var hardwareSpecGrid: some View {
        let memDetail: String = {
            if let mem = liveMetrics?.memory {
                return "\(Self.gibText(mem.usedBytes)) / \(Self.gibText(mem.totalBytes))"
            }
            return "物理内存占用"
        }()

        let diskDetail: String = {
            if let vol = liveMetrics?.volumes.first {
                return "\(Self.gibText(vol.usedBytes)) / \(Self.gibText(vol.totalBytes))"
            }
            return "根挂载分区"
        }()

        let coreTag: String = {
            if let cores = liveMetrics?.host?.coreCount, cores > 0 {
                return "\(cores) vCPU"
            }
            return "THERMAL"
        }()

        let tempSub: String = {
            if let load = liveMetrics?.cpu?.loadAverages.first {
                return String(format: "Load %.2f", load)
            }
            return isOffline ? "节点离线" : "传感器读数"
        }()

        return Group {
            if dynamicTypeSize.isAccessibilitySize {
                VStack(spacing: 10) {
                    progressSpecTile(title: "内存", tag: "RAM", value: host.memoryPercent, detail: memDetail, barTint: MobilePalette.accentText)
                    progressSpecTile(title: "存储", tag: "/ root", value: host.diskPercent, detail: diskDetail, barTint: MobilePalette.text.opacity(0.8))
                    networkSpecTile
                    thermalSpecTile(tag: coreTag, subtitle: tempSub)
                }
            } else {
                VStack(spacing: 10) {
                    HStack(spacing: 10) {
                        progressSpecTile(title: "内存", tag: "RAM", value: host.memoryPercent, detail: memDetail, barTint: MobilePalette.accentText)
                        progressSpecTile(title: "存储", tag: "/ root", value: host.diskPercent, detail: diskDetail, barTint: MobilePalette.text.opacity(0.8))
                    }
                    HStack(spacing: 10) {
                        networkSpecTile
                        thermalSpecTile(tag: coreTag, subtitle: tempSub)
                    }
                }
            }
        }
    }

    private func progressSpecTile(title: String, tag: String, value: Double?, detail: String, barTint: Color) -> some View {
        let hot = !isOffline && HostHealth.isMetricAttention(value)
        let frac: CGFloat = {
            guard !isOffline, let value, value.isFinite else { return 0 }
            return CGFloat(min(100, max(0, value)) / 100.0)
        }()

        return VStack(alignment: .leading, spacing: 5) {
            HStack {
                Text(title)
                    .font(MobileType.captionStrong)
                    .foregroundStyle(MobilePalette.secondary)
                Spacer(minLength: 4)
                Text(tag)
                    .font(MobileType.monoMicro)
                    .foregroundStyle(MobilePalette.muted)
            }

            Group {
                if !isOffline, let value, value.isFinite {
                    Text(Int(value.rounded()), format: .percent)
                        .contentTransition(.numericText(value: value))
                        .motionAware(MobileMotion.value, value: Int(value.rounded()))
                } else {
                    Text("—")
                }
            }
            .font(.system(.title2, design: .monospaced, weight: .bold))
            .foregroundStyle(hot ? MobilePalette.amber : MobilePalette.text)
            .lineLimit(1)

            Text(detail)
                .font(MobileType.monoMicro)
                .foregroundStyle(MobilePalette.secondary)
                .lineLimit(1)
                .minimumScaleFactor(0.8)

            GeometryReader { proxy in
                let w = max(0, proxy.size.width)
                let fillW = frac > 0 ? max(3.5, w * frac) : 0
                ZStack(alignment: .leading) {
                    Capsule().fill(MobilePalette.progressTrack)
                    Capsule()
                        .fill(hot ? MobilePalette.amber : barTint)
                        .frame(width: fillW)
                        .motionAware(MobileMotion.value, value: frac)
                }
            }
            .frame(height: 3.5)
            .padding(.top, 4)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(MobileMetrics.tilePadding)
        .serverCard()
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(title) \(MobileFormat.percent(value))，\(detail)")
    }

    private var networkSpecTile: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                Text("网络吞吐")
                    .font(MobileType.captionStrong)
                    .foregroundStyle(MobilePalette.secondary)
                Spacer(minLength: 4)
                Text("eth0")
                    .font(MobileType.monoMicro)
                    .foregroundStyle(MobilePalette.muted)
            }

            Text("↓ \(MobileFormat.rate(isOffline ? nil : host.receiveBytesPerSecond))")
                .font(.system(.callout, design: .monospaced, weight: .bold))
                .foregroundStyle(MobilePalette.text)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .padding(.top, 2)

            Text("↑ \(MobileFormat.rate(isOffline ? nil : host.sendBytesPerSecond))")
                .font(MobileType.monoCaption)
                .foregroundStyle(MobilePalette.secondary)
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .padding(MobileMetrics.tilePadding)
        .serverCard()
        .accessibilityElement(children: .combine)
        .accessibilityLabel("网络下载 \(MobileFormat.rate(host.receiveBytesPerSecond))，上传 \(MobileFormat.rate(host.sendBytesPerSecond))")
    }

    private func thermalSpecTile(tag: String, subtitle: String) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                Text("核心与温度")
                    .font(MobileType.captionStrong)
                    .foregroundStyle(MobilePalette.secondary)
                Spacer(minLength: 4)
                Text(tag)
                    .font(MobileType.monoMicro)
                    .foregroundStyle(MobilePalette.muted)
            }

            Text(MobileFormat.temperature(isOffline ? nil : host.temperatureCelsius))
                .font(.system(.title2, design: .monospaced, weight: .bold))
                .foregroundStyle(MobilePalette.text)
                .lineLimit(1)

            Text(subtitle)
                .font(MobileType.monoMicro)
                .foregroundStyle(MobilePalette.secondary)
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .padding(MobileMetrics.tilePadding)
        .serverCard()
        .accessibilityElement(children: .combine)
        .accessibilityLabel("核心温度 \(MobileFormat.temperature(host.temperatureCelsius))，\(subtitle)")
    }

    // MARK: - Operations & Workloads Grouped Card

    private var operationsGroupCard: some View {
        let sshStatusText: String = {
            if let target = connectionTarget {
                return "\(target.transport.shortBadge) · 已就绪"
            }
            return "未配置 SSH 凭据"
        }()

        return VStack(spacing: 0) {
            DisclosureGroup(
                isExpanded: Binding(
                    get: { workloadsExpanded },
                    set: { newVal in
                        let anim = MobileMotion.resolved(MobileMotion.springInteractive, reduceMotion: reduceMotion)
                        withAnimation(anim) { workloadsExpanded = newVal }
                    }
                )
            ) {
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
                .padding(.top, 6)
                .padding(.bottom, 12)
            } label: {
                HStack {
                    Text("容器与进程")
                        .font(MobileType.subheadlineStrong)
                        .foregroundStyle(MobilePalette.text)
                    Spacer(minLength: 8)
                    Text(HostWorkloadsBentoCard.summaryText(for: liveMetrics))
                        .font(MobileType.monoCaption)
                        .foregroundStyle(MobilePalette.secondary)
                        .lineLimit(1)
                }
                .padding(.vertical, 13)
            }
            .tint(MobilePalette.muted)
            .padding(.horizontal, 16)

            Divider().overlay(MobilePalette.line).padding(.leading, 16)

            Button {
                showingConfigureSSH = true
            } label: {
                HStack {
                    Text("SSH 通道")
                        .font(MobileType.subheadlineStrong)
                        .foregroundStyle(MobilePalette.text)
                    Spacer(minLength: 8)
                    HStack(spacing: 6) {
                        Circle()
                            .fill(connectionTarget != nil ? MobilePalette.pulse : MobilePalette.muted)
                            .frame(width: 6, height: 6)
                        Text(sshStatusText)
                            .font(MobileType.monoCaption)
                            .foregroundStyle(connectionTarget != nil ? MobilePalette.pulse : MobilePalette.secondary)
                        Image(systemName: "chevron.right")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(MobilePalette.muted)
                    }
                }
                .padding(.vertical, 13)
                .padding(.horizontal, 16)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
        .serverCard()
    }

    // MARK: - Bottom Floating Pro Terminal Action Bar

    private var floatingBottomOpsBar: some View {
        let canConnect = connectionTarget != nil
        let title = canConnect ? "打开 SSH 终端" : "配置 SSH 后连接"

        return HStack(spacing: 10) {
            Button {
                openTerminalTrigger += 1
                if canConnect {
                    _ = model.openTerminalForHost(hostID)
                } else {
                    showingConfigureSSH = true
                }
            } label: {
                HStack(spacing: 8) {
                    Text(canConnect ? ">_" : "KEY")
                        .font(.system(.subheadline, design: .monospaced, weight: .bold))
                    Text(title)
                        .font(MobileType.headline)
                }
                .frame(maxWidth: .infinity)
                .frame(height: MobileMetrics.ctaButtonHeight)
                .background(MobilePalette.ctaFill, in: Capsule())
                .foregroundStyle(MobilePalette.ctaForeground)
                .shadow(
                    color: MobilePalette.ctaFill.opacity(colorScheme == .dark ? 0.32 : 0.24),
                    radius: 14,
                    x: 0,
                    y: 6
                )
            }
            .buttonStyle(PressableButtonStyle())
            .zoomTransitionSource(id: "terminalCover", in: terminalZoomNS)
            .sensoryFeedback(.impact(weight: .medium), trigger: openTerminalTrigger)

            Button {
                manualRefreshTrigger += 1
                Task { await refreshHostNow() }
            } label: {
                Group {
                    if #available(iOS 18.0, *), !reduceMotion {
                        Image(systemName: "arrow.triangle.2.circlepath")
                            .font(.system(size: 17, weight: .semibold))
                            .symbolEffect(.rotate, isActive: isManualRefreshing)
                    } else {
                        Image(systemName: "arrow.triangle.2.circlepath")
                            .font(.system(size: 17, weight: .semibold))
                            .symbolEffect(.pulse, isActive: isManualRefreshing && !reduceMotion)
                    }
                }
                .foregroundStyle(MobilePalette.text)
                .frame(width: MobileMetrics.ctaButtonHeight, height: MobileMetrics.ctaButtonHeight)
                .liquidGlassChrome(in: Circle(), interactive: true)
            }
            .buttonStyle(PressableButtonStyle())
            .disabled(isManualRefreshing)
            .sensoryFeedback(.impact(weight: .light), trigger: manualRefreshTrigger)
            .accessibilityLabel("刷新当前主机遥测数据")
        }
        .padding(.horizontal, MobileMetrics.horizontalPadding)
        .padding(.top, 14)
        .padding(.bottom, MobileMetrics.ctaBottomInset)
        .background {
            LinearGradient(
                stops: [
                    .init(color: MobilePalette.background.opacity(0.0), location: 0.0),
                    .init(color: MobilePalette.background.opacity(0.92), location: 0.28),
                    .init(color: MobilePalette.background, location: 0.56),
                    .init(color: MobilePalette.background, location: 1.0),
                ],
                startPoint: .top,
                endPoint: .bottom
            )
            .ignoresSafeArea(edges: .bottom)
            .allowsHitTesting(false)
        }
    }

    private func deepLinkAlertBanner(_ banner: DeepLinkAlertPayload) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "bell.and.waves.left.and.right.fill")
                .foregroundStyle(MobilePalette.coral)
            VStack(alignment: .leading, spacing: 2) {
                Text("推送告警直达 · \(banner.metric.uppercased())")
                    .font(MobileType.footnoteStrong)
                    .foregroundStyle(MobilePalette.text)
                Text("点击底部「打开 SSH 终端」可立即介入处理")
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
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .serverCard(fill: MobilePalette.surface, border: MobilePalette.coral.opacity(0.32))
    }

    // MARK: - Helpers & Streaming

    private func refreshHostNow() async {
        guard !isManualRefreshing else { return }
        isManualRefreshing = true
        await model.refreshSnapshotsOnce()
        await reloadHistory()
        isManualRefreshing = false
    }

    private func reloadHistory() async {
        guard !previewForceNoHistory else {
            historySamples = []
            return
        }
        historySamples = await fleetStore.queryHistory(hostID: hostID, hours: selectedRange.hours)
    }

    private func nearestPoint(in points: [SnapshotPoint], to date: Date) -> SnapshotPoint? {
        points
            .filter { $0.value?.isFinite == true }
            .min(by: { abs($0.sampledAt.timeIntervalSince(date)) < abs($1.sampledAt.timeIntervalSince(date)) })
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

    private static func gibText(_ bytes: UInt64) -> String {
        let gib = Double(bytes) / 1_073_741_824.0
        if gib >= 100 { return String(format: "%.0f GiB", gib) }
        return String(format: "%.1f GiB", gib)
    }
}

// MARK: - Previews

#if DEBUG
@MainActor
private struct HostDetailPreviewHost: View {
    let model: MobileAppModel
    let hostID: UUID
    let noHistory: Bool

    init(hostIndex: Int, withSSH: Bool = true, noHistory: Bool = false) {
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

#Preview("主机详情 · 深色") { HostDetailPreviewHost(hostIndex: 0).preferredColorScheme(.dark) }
#Preview("主机详情 · 浅色") { HostDetailPreviewHost(hostIndex: 0).preferredColorScheme(.light) }
#Preview("主机详情 · 离线") { HostDetailPreviewHost(hostIndex: 5).preferredColorScheme(.dark) }
#endif
