import SwiftUI
import UIKit
import SSHMonPersistence
import SSHMonShared

struct MobileHostDetailView: View {
    private enum TrendWindow: String, CaseIterable, Identifiable {
        case live60s = "60s"
        case hour1 = "1h"
        case hour24 = "24h"
        var id: String { rawValue }
    }

    @EnvironmentObject private var model: MobileAppModel
    @Environment(\.dismiss) private var dismiss
    let hostID: UUID

    @State private var trendWindow: TrendWindow = .live60s
    @State private var historySamples: [BasicHistorySample] = []
    @State private var workloadTab: HostWorkloadsBentoCard.WorkloadTab = .containers

    @State private var isLiveStreaming = false
    @State private var liveStreamStatus = "按需建立加密实时流查看容器与进程"
    @State private var liveMetrics: LinuxMetricsSnapshot?
    @State private var livePrompt: MobilePromptEvent?
    @State private var liveStreamTask: Task<Void, Never>?
    @State private var showingConfigureSSH = false
    @State private var showingDeleteConfirm = false
    @State private var sharingText: ShareTextItem?

    private var host: HostSnapshot {
        model.mergedHosts.first(where: { $0.hostID == hostID })
            ?? HostSnapshot(hostID: hostID, name: "目标服务器", status: .disconnected, sampledAt: nil)
    }

    private var localServer: ServerDefinition? {
        model.localServers.first(where: { $0.id == hostID })
    }

    private var connectionTarget: (
        title: String, subtitle: String, transport: MobileChannelTransport,
        sshConfig: MobileBridgeSSHConfig, peerNodeID: String?
    )? {
        model.resolveConnectionTarget(for: hostID)
    }

    private var isStaleOrOffline: Bool { model.isHostOffline(host) }
    private var isHighLoad: Bool { model.isHostHighLoad(host) }

    var body: some View {
        ZStack {
            MobileAmbientCanvas(ambientTint: isHighLoad ? MobilePalette.amber : (isStaleOrOffline ? MobilePalette.coral : MobilePalette.pulse))

            ScrollView(showsIndicators: false) {
                VStack(alignment: .leading, spacing: 12) {
                    if let banner = model.activeDeepLinkBanner, banner.hostID == hostID {
                        deepLinkAlertBanner(banner)
                    }
                    identityAndTerminalActionCard
                    heroTrendCard
                    bentoMetricsGrid
                    HostWorkloadsBentoCard(
                        workloadTab: $workloadTab,
                        liveMetrics: liveMetrics,
                        isLiveStreaming: isLiveStreaming,
                        liveStreamStatus: liveStreamStatus,
                        hasConnectionTarget: connectionTarget != nil,
                        isDemoMode: model.isDemoMode,
                        onStartStream: startLiveStream,
                        onStopStream: stopLiveStream,
                        onLoadDemo: loadDemoDeepSnapshot,
                        onConfigureSSH: { showingConfigureSSH = true }
                    )
                    sshConfigurationCard
                }
                .padding(.horizontal, 16)
                .padding(.top, 6)
                .padding(.bottom, 24)
            }
            .scrollContentBackground(.hidden)
        }
        .navigationTitle(host.name)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Button {
                        if !model.openTerminalForHost(hostID) { showingConfigureSSH = true }
                    } label: { Label("打开终端", systemImage: "terminal") }

                    Button { showingConfigureSSH = true } label: {
                        Label(localServer == nil ? "配置 SSH 凭据" : "编辑 SSH 配置", systemImage: "slider.horizontal.3")
                    }

                    if connectionTarget != nil {
                        Button { isLiveStreaming ? stopLiveStream() : startLiveStream() } label: {
                            Label(isLiveStreaming ? "停止深度采集流" : "开启深度采集流",
                                  systemImage: isLiveStreaming ? "stop.circle" : "waveform.path.ecg")
                        }
                    }

                    Button { sharingText = ShareTextItem(text: model.shareSummary(for: host)) } label: {
                        Label("分享连接摘要", systemImage: "square.and.arrow.up")
                    }

                    Button { Task { await reloadHistory() } } label: {
                        Label("刷新历史采样", systemImage: "arrow.clockwise")
                    }

                    if localServer != nil {
                        Divider()
                        Button(role: .destructive) { showingDeleteConfirm = true } label: {
                            Label("删除此主机…", systemImage: "trash")
                        }
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                        .font(MobileType.bodyStrong)
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel("更多主机操作")
            }
        }
        .task(id: trendWindow) {
            if trendWindow != .live60s { await reloadHistory() }
        }
        .onAppear {
            if model.isDemoMode && liveMetrics == nil && connectionTarget == nil { loadDemoDeepSnapshot() }
        }
        .onDisappear { stopLiveStream() }
        .sheet(item: $livePrompt) { prompt in
            HostKeyVerificationModal(prompt: prompt) { approved in
                MobileBridgeClient.shared.respondToPrompt(promptID: prompt.id, approved: approved)
                livePrompt = nil
            }
        }
        .sheet(isPresented: $showingConfigureSSH) {
            ServerEditorSheet(existing: localServer, prefillID: hostID, prefillName: host.name)
                .environmentObject(model)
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

    private func reloadHistory() async {
        historySamples = await model.queryHistory(hostID: hostID, hours: trendWindow == .hour24 ? 24.0 : 1.0)
    }

    private var identityAndTerminalActionCard: some View {
        MobileGlassCard(cornerRadius: 18, padding: 14) {
            VStack(alignment: .leading, spacing: 11) {
                HStack(alignment: .center, spacing: 8) {
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 6) {
                            MobileSlashMark(color: isHighLoad ? MobilePalette.amber : MobilePalette.pulse)
                                .frame(width: 14, height: 11)
                            Text(host.name)
                                .font(MobileType.headline)
                                .foregroundStyle(MobilePalette.text)
                                .lineLimit(1)
                        }
                        Text(identitySubtitle)
                            .font(MobileType.monoCaption)
                            .monospacedDigit()
                            .foregroundStyle(MobilePalette.secondary)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 6)
                    HStack(spacing: 4) {
                        Circle().fill(MobilePalette.statusColor(host)).frame(width: 6, height: 6)
                        Text(liveStatusBadgeText)
                            .font(MobileType.monoCaptionStrong)
                            .foregroundStyle(MobilePalette.statusColor(host))
                    }
                    .fixedSize()
                }

                HStack(spacing: 10) {
                    Button {
                        UIImpactFeedbackGenerator(style: .light).impactOccurred()
                        if !model.openTerminalForHost(hostID) { showingConfigureSSH = true }
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "terminal.fill").font(MobileType.footnoteBold)
                            Text("打开终端").font(MobileType.subheadlineStrong)
                        }
                        .frame(maxWidth: .infinity, minHeight: 46)
                        .background(MobilePalette.ctaFill, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                        .foregroundStyle(MobilePalette.ctaForeground)
                    }
                    .buttonStyle(.plain)

                    Button { showingConfigureSSH = true } label: {
                        HStack(spacing: 5) {
                            Image(systemName: "key.fill").font(MobileType.captionStrong)
                            Text("SSH 配置").font(MobileType.footnoteStrong)
                        }
                        .padding(.horizontal, 14)
                        .frame(minHeight: 46)
                        .background(MobilePalette.elevated, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                        .foregroundStyle(MobilePalette.text)
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    private var sshConfigurationCard: some View {
        MobileGlassCard(cornerRadius: 18, padding: 14) {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 4) {
                    MobileBentoHeader(icon: "lock.shield", title: "SSH 与通道配置")
                    if let target = connectionTarget {
                        Text("\(target.transport.title) · \(target.subtitle)")
                            .font(MobileType.monoCaption)
                            .foregroundStyle(MobilePalette.text)
                            .lineLimit(1)
                    } else {
                        Text("尚未绑定本机 SSH 凭据（仅存 iOS 钥匙串）")
                            .font(MobileType.footnote)
                            .foregroundStyle(MobilePalette.secondary)
                    }
                }
                Spacer(minLength: 6)
                Button { showingConfigureSSH = true } label: {
                    Text(localServer == nil ? "绑定凭据" : "编辑")
                        .font(MobileType.footnoteStrong)
                        .padding(.horizontal, 13)
                        .frame(minHeight: 44)
                        .background(MobilePalette.elevated, in: Capsule())
                        .foregroundStyle(MobilePalette.text)
                }
                .buttonStyle(.plain)
            }
        }
    }

    private var identitySubtitle: String {
        if let info = liveMetrics?.host {
            var parts: [String] = []
            if !info.operatingSystem.isEmpty { parts.append(info.operatingSystem) }
            if info.coreCount > 0 { parts.append("\(info.coreCount) vCPU") }
            if let up = liveMetrics?.serverUptime { parts.append(MobileFormat.uptime(up)) }
            if !parts.isEmpty { return parts.joined(separator: " · ") }
        }
        let meta = model.hostMetadata(host)
        return "\(meta.endpoint) · 采样 \(MobileFormat.relativeAge(host.sampledAt))"
    }

    private var liveStatusBadgeText: String {
        if isLiveStreaming { return "实时流" }
        if isStaleOrOffline { return host.status == .disconnected ? "已离线" : "快照陈旧" }
        if isHighLoad { return "高负载" }
        return "3s 实时"
    }

    private var heroTrendCard: some View {
        let cpuSeries: [SnapshotPoint] = trendWindow == .live60s
            ? host.cpuHistory
            : historySamples.map { SnapshotPoint(sampledAt: $0.sampledAt, value: $0.cpuPercent) }
        let memSeries: [SnapshotPoint] = trendWindow == .live60s
            ? host.memoryHistory
            : historySamples.map { SnapshotPoint(sampledAt: $0.sampledAt, value: $0.memoryPercent) }
        let windowSecs: TimeInterval = trendWindow == .live60s ? 60 : (trendWindow == .hour1 ? 3600 : 86_400)
        let cpuAccent = MobilePalette.metricColor(host.cpuPercent, primaryTint: MobilePalette.pulse, stale: isStaleOrOffline)
        let peakVal = cpuSeries.compactMap(\.value).max()

        return MobileGlassCard(cornerRadius: 20, padding: 14) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .top, spacing: 8) {
                    VStack(alignment: .leading, spacing: 2) {
                        MobileBentoHeader(icon: "cpu", title: "CPU & 内存趋势")
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            HStack(alignment: .firstTextBaseline, spacing: 1.5) {
                                Text(MobileFormat.numberPart(host.cpuPercent, decimals: 1))
                                    .font(MobileType.heroMetric)
                                    .monospacedDigit()
                                    .minimumScaleFactor(0.7)
                                    .lineLimit(1)
                                if host.cpuPercent != nil { Text("%").font(MobileType.cardMetric) }
                            }
                            .foregroundStyle(cpuAccent)

                            if let load = liveMetrics?.cpu?.loadAverages.first {
                                Text(String(format: "Load %.2f", load))
                                    .font(MobileType.monoCaption)
                                    .monospacedDigit()
                                    .foregroundStyle(MobilePalette.secondary)
                            }
                        }
                    }
                    Spacer(minLength: 4)
                    HStack(spacing: 2) {
                        ForEach(TrendWindow.allCases) { item in
                            let on = trendWindow == item
                            Button {
                                withAnimation(.easeInOut(duration: 0.16)) { trendWindow = item }
                            } label: {
                                Text(item.rawValue)
                                    .font(MobileType.monoCaptionStrong)
                                    .padding(.horizontal, 9)
                                    .frame(minHeight: 34)
                                    .background(on ? MobilePalette.elevated : Color.clear, in: Capsule())
                                    .foregroundStyle(on ? MobilePalette.text : MobilePalette.muted)
                                    .contentShape(Capsule())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(2.5)
                    .background(MobilePalette.background.opacity(0.65), in: Capsule())
                }

                if cpuSeries.isEmpty && memSeries.isEmpty {
                    Text("正在积累采样点（每 3 秒自动归档）…")
                        .font(MobileType.footnote)
                        .foregroundStyle(MobilePalette.secondary)
                        .frame(maxWidth: .infinity, minHeight: 76, alignment: .center)
                } else {
                    HStack(spacing: 6) {
                        MobileDualSparkline(cpuPoints: cpuSeries, memoryPoints: memSeries, windowSeconds: windowSecs, stale: isStaleOrOffline, cpuTint: cpuAccent)
                            .frame(height: 76)
                        VStack { Text("100%"); Spacer(); Text("50%"); Spacer(); Text("0%") }
                            .font(MobileType.monoMicro)
                            .monospacedDigit()
                            .foregroundStyle(MobilePalette.muted)
                            .frame(height: 76)
                    }
                }

                HStack(spacing: 14) {
                    chartLegend(color: cpuAccent, dashed: false, label: "CPU \(MobileFormat.percent(host.cpuPercent, decimals: 1))")
                    chartLegend(color: MobilePalette.cyan, dashed: true, label: "内存 \(MobileFormat.percent(host.memoryPercent, decimals: 1))")
                    Spacer(minLength: 4)
                    if let peakVal {
                        Text(String(format: "峰值 %.1f%%", peakVal))
                            .font(MobileType.monoMicro)
                            .monospacedDigit()
                            .foregroundStyle(MobilePalette.muted)
                    }
                }
            }
        }
    }

    private func chartLegend(color: Color, dashed: Bool, label: String) -> some View {
        HStack(spacing: 5) {
            if dashed {
                HStack(spacing: 1.5) {
                    Rectangle().fill(color).frame(width: 4, height: 2)
                    Rectangle().fill(color).frame(width: 4, height: 2)
                }
            } else {
                Capsule().fill(color).frame(width: 9, height: 2.5)
            }
            Text(label).font(MobileType.monoMicro).monospacedDigit().foregroundStyle(MobilePalette.secondary)
        }
    }

    private var bentoMetricsGrid: some View {
        let memDetail = liveMetrics?.memory.map { "\(MobileFormat.bytes($0.usedBytes, compact: true))/\(MobileFormat.bytes($0.totalBytes, compact: true))" } ?? "RAM"
        let diskDetail = liveMetrics?.volumes.first?.mountPoint ?? "根分区"
        let memTint = MobilePalette.metricColor(host.memoryPercent, primaryTint: MobilePalette.text, stale: isStaleOrOffline)
        let diskTint = MobilePalette.metricColor(host.diskPercent, primaryTint: MobilePalette.text, stale: isStaleOrOffline)

        return VStack(spacing: 10) {
            HStack(spacing: 10) {
                gaugeTile(icon: "memorychip", title: "内存占用", percent: host.memoryPercent, detail: memDetail, tint: memTint)
                gaugeTile(icon: "internaldrive", title: "磁盘容量", percent: host.diskPercent, detail: diskDetail, tint: diskTint)
            }
            HStack(spacing: 10) {
                MobileGlassCard(cornerRadius: 18, padding: 13) {
                    VStack(alignment: .leading, spacing: 6) {
                        MobileBentoHeader(icon: "arrow.up.arrow.down", title: "网络吞吐")
                        HStack(spacing: 4) {
                            Text("↓").font(MobileType.footnoteBold).foregroundStyle(MobilePalette.cyan)
                            Text(MobileFormat.rate(host.receiveBytesPerSecond))
                                .font(MobileType.monoHeadline).monospacedDigit().minimumScaleFactor(0.75)
                                .foregroundStyle(MobilePalette.text).lineLimit(1)
                        }
                        HStack(spacing: 4) {
                            Text("↑").font(MobileType.captionStrong).foregroundStyle(MobilePalette.secondary)
                            Text(MobileFormat.rate(host.sendBytesPerSecond))
                                .font(MobileType.monoFootnote).monospacedDigit().minimumScaleFactor(0.75)
                                .foregroundStyle(MobilePalette.secondary).lineLimit(1)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }

                MobileGlassCard(cornerRadius: 18, padding: 13) {
                    VStack(alignment: .leading, spacing: 6) {
                        MobileBentoHeader(icon: "thermometer.medium", title: "温度与链路")
                        HStack(alignment: .firstTextBaseline) {
                            Text(MobileFormat.temperature(host.temperatureCelsius))
                                .font(MobileType.tileMetric).monospacedDigit().minimumScaleFactor(0.75).lineLimit(1)
                                .foregroundStyle((host.temperatureCelsius ?? 0) >= 80 ? MobilePalette.amber : MobilePalette.text)
                            Spacer(minLength: 4)
                            if let temp = host.temperatureCelsius {
                                Text(temp >= 80 ? "偏高" : "正常")
                                    .font(MobileType.captionStrong)
                                    .foregroundStyle(temp >= 80 ? MobilePalette.amber : MobilePalette.mint)
                            }
                        }
                        Text(connectionTarget?.transport.shortBadge ?? "云端快照同步")
                            .font(MobileType.monoMicro).foregroundStyle(MobilePalette.secondary).lineLimit(1)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
    }

    private func gaugeTile(icon: String, title: String, percent: Double?, detail: String, tint: Color) -> some View {
        MobileGlassCard(cornerRadius: 18, padding: 13) {
            VStack(alignment: .leading, spacing: 7) {
                MobileBentoHeader(icon: icon, title: title)
                HStack(alignment: .firstTextBaseline) {
                    Text(MobileFormat.percent(percent))
                        .font(MobileType.tileMetric).monospacedDigit().minimumScaleFactor(0.7).lineLimit(1)
                        .foregroundStyle(tint)
                    Spacer(minLength: 4)
                    Text(detail).font(MobileType.monoMicro).monospacedDigit().foregroundStyle(MobilePalette.secondary).lineLimit(1)
                }
                MobileGaugeRail(value: percent, tint: tint, showTicks: true, showKnob: true).frame(height: 13)
            }
        }
    }

    private func deepLinkAlertBanner(_ banner: DeepLinkAlertPayload) -> some View {
        MobileGlassCard(cornerRadius: 16, tintGlow: MobilePalette.coral, padding: 12) {
            HStack(spacing: 10) {
                Image(systemName: "bell.and.waves.left.and.right.fill").foregroundStyle(MobilePalette.coral)
                VStack(alignment: .leading, spacing: 2) {
                    Text("推送告警直达 · \(banner.metric.uppercased())").font(MobileType.footnoteBold).foregroundStyle(MobilePalette.text)
                    Text("点击下方「打开终端」可立即介入处理").font(MobileType.caption).foregroundStyle(MobilePalette.secondary)
                }
                Spacer()
                Button { model.activeDeepLinkBanner = nil } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(MobilePalette.muted)
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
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
                    model.recordLocalLiveMetrics(hostID: hostID, name: hostName, metrics: snap)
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
}
