import SwiftUI
import SSHMonShared

struct HostWorkloadsBentoCard: View {
    enum WorkloadTab: String, CaseIterable, Identifiable {
        case containers = "容器"
        case processes = "进程"
        var id: String { rawValue }
    }

    @Binding var workloadTab: WorkloadTab
    let liveMetrics: LinuxMetricsSnapshot?
    let isLiveStreaming: Bool
    let liveStreamStatus: String
    let hasConnectionTarget: Bool
    let isDemoMode: Bool
    let onStartStream: () -> Void
    let onStopStream: () -> Void
    let onLoadDemo: () -> Void
    let onConfigureSSH: () -> Void

    var body: some View {
        MobileGlassCard(cornerRadius: 18, padding: 14) {
            VStack(alignment: .leading, spacing: 11) {
                HStack(spacing: 8) {
                    HStack(spacing: 2) {
                        ForEach(WorkloadTab.allCases) { tab in
                            let selected = workloadTab == tab
                            let countLabel: String = {
                                guard let snap = liveMetrics else { return tab.rawValue }
                                return tab == .containers ? "容器 \(snap.containers.count)" : "进程 \(min(8, snap.processes.count))"
                            }()
                            Button {
                                withAnimation(.easeInOut(duration: 0.16)) { workloadTab = tab }
                            } label: {
                                Text(countLabel)
                                    .font(selected ? MobileType.captionStrong : MobileType.captionMedium)
                                    .monospacedDigit()
                                    .padding(.horizontal, 10)
                                    .frame(minHeight: 36)
                                    .background(selected ? MobilePalette.elevated : Color.clear, in: Capsule())
                                    .foregroundStyle(selected ? MobilePalette.text : MobilePalette.secondary)
                                    .contentShape(Capsule())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(2.5)
                    .background(MobilePalette.background.opacity(0.65), in: Capsule())

                    Spacer(minLength: 4)
                    workloadActionPill
                }

                if let snap = liveMetrics {
                    if workloadTab == .containers {
                        if snap.containers.isEmpty {
                            Text("当前无运行中容器或未启用 Docker")
                                .font(MobileType.footnote)
                                .foregroundStyle(MobilePalette.muted)
                                .padding(.vertical, 6)
                        } else {
                            VStack(spacing: 8) {
                                ForEach(snap.containers.prefix(8)) { c in
                                    workloadMetricRow(
                                        dotColor: c.state == "running" ? MobilePalette.mint : MobilePalette.amber,
                                        name: c.name,
                                        meta: c.status.isEmpty ? c.state : c.status,
                                        cpu: c.cpuPercent,
                                        memoryText: MobileFormat.bytes(c.memoryBytes, compact: true)
                                    )
                                }
                            }
                        }
                    } else if snap.processes.isEmpty {
                        Text("正在计算进程 CPU 时间片增量…")
                            .font(MobileType.footnote)
                            .foregroundStyle(MobilePalette.muted)
                            .padding(.vertical, 6)
                    } else {
                        VStack(spacing: 8) {
                            ForEach(snap.processes.prefix(8)) { p in
                                workloadMetricRow(
                                    dotColor: MobilePalette.metricColor(p.cpuPercent, primaryTint: MobilePalette.mint),
                                    name: p.name,
                                    meta: "#\(p.pid)",
                                    cpu: p.cpuPercent,
                                    memoryText: MobileFormat.bytes(p.residentBytes, compact: true)
                                )
                            }
                        }
                    }
                } else {
                    HStack(spacing: 8) {
                        Image(systemName: "waveform.path.ecg")
                            .font(MobileType.footnoteStrong)
                            .foregroundStyle(MobilePalette.muted)
                        Text(liveStreamStatus)
                            .font(MobileType.footnote)
                            .foregroundStyle(MobilePalette.secondary)
                            .lineLimit(2)
                    }
                    .padding(.vertical, 6)
                }
            }
        }
    }

    @ViewBuilder
    private var workloadActionPill: some View {
        if isLiveStreaming {
            Button("停止采集", action: onStopStream)
                .font(MobileType.captionStrong)
                .padding(.horizontal, 12)
                .frame(minHeight: 38)
                .background(MobilePalette.coral.opacity(0.15), in: Capsule())
                .foregroundStyle(MobilePalette.coral)
                .buttonStyle(.plain)
        } else if hasConnectionTarget {
            Button("实时采集", action: onStartStream)
                .font(MobileType.captionStrong)
                .padding(.horizontal, 12)
                .frame(minHeight: 38)
                .background(MobilePalette.pulse.opacity(0.16), in: Capsule())
                .foregroundStyle(MobilePalette.pulse)
                .buttonStyle(.plain)
        } else if isDemoMode {
            Button("演示视图", action: onLoadDemo)
                .font(MobileType.captionStrong)
                .padding(.horizontal, 12)
                .frame(minHeight: 38)
                .background(MobilePalette.elevated, in: Capsule())
                .foregroundStyle(MobilePalette.text)
                .buttonStyle(.plain)
        } else {
            Button("绑定凭据", action: onConfigureSSH)
                .font(MobileType.captionStrong)
                .padding(.horizontal, 12)
                .frame(minHeight: 38)
                .background(MobilePalette.elevated, in: Capsule())
                .foregroundStyle(MobilePalette.text)
                .buttonStyle(.plain)
        }
    }

    private func workloadMetricRow(
        dotColor: Color,
        name: String,
        meta: String,
        cpu: Double?,
        memoryText: String
    ) -> some View {
        let barFrac = CGFloat(min(1.0, max(0.04, (cpu ?? 0) / 100.0)))
        let barColor = MobilePalette.metricColor(cpu, primaryTint: MobilePalette.pulse)
        return HStack(spacing: 7) {
            Circle().fill(dotColor).frame(width: 5.5, height: 5.5)
            Text(name).font(MobileType.monoCaptionStrong).foregroundStyle(MobilePalette.text).lineLimit(1)
            Text(meta).font(MobileType.monoMicro).foregroundStyle(MobilePalette.muted).lineLimit(1)
            Spacer(minLength: 4)
            Capsule().fill(MobilePalette.line).frame(width: 32, height: 4)
                .overlay(alignment: .leading) { Capsule().fill(barColor).frame(width: 32 * barFrac, height: 4) }
            Text(MobileFormat.percent(cpu, decimals: 1))
                .font(MobileType.monoCaptionStrong).monospacedDigit().foregroundStyle(MobilePalette.text)
                .frame(minWidth: 44, alignment: .trailing)
            Text(memoryText)
                .font(MobileType.monoMicro).monospacedDigit().foregroundStyle(MobilePalette.secondary)
                .frame(minWidth: 40, alignment: .trailing)
        }
    }

    static func makeDemoSnapshot(host: HostSnapshot) -> LinuxMetricsSnapshot {
        LinuxMetricsSnapshot(
            receivedAt: Date(), serverUptime: 3_680_400, sequence: 18,
            host: LinuxHostInfo(hostname: host.name, operatingSystem: "Ubuntu 24.04", kernel: "6.8.0-45-generic", coreCount: 8),
            cpu: LinuxCPUUsage(overallPercent: host.cpuPercent, perCore: [:], loadAverages: [1.42, 1.18, 0.96]),
            memory: LinuxMemoryUsage(
                totalBytes: 16 * 1_073_741_824, availableBytes: 6 * 1_073_741_824, usedBytes: 10 * 1_073_741_824,
                swapTotalBytes: 0, swapUsedBytes: 0, cachedBytes: 2 * 1_073_741_824
            ),
            networks: [], disks: [],
            volumes: [
                LinuxVolumeUsage(filesystem: "/dev/vda1", mountPoint: "/", totalBytes: 200 * 1_073_741_824,
                                 usedBytes: 96 * 1_073_741_824, availableBytes: 104 * 1_073_741_824, capacityPercent: host.diskPercent ?? 48)
            ],
            temperatures: [],
            processes: [
                LinuxProcessUsage(pid: 4120, startTimeTicks: 1, name: "nginx", cpuPercent: 18.4, residentBytes: 412_000_000, state: "R"),
                LinuxProcessUsage(pid: 1892, startTimeTicks: 2, name: "postgres", cpuPercent: 12.1, residentBytes: 2_480_000_000, state: "S"),
                LinuxProcessUsage(pid: 992, startTimeTicks: 3, name: "sshmon-netd", cpuPercent: 0.8, residentBytes: 28_000_000, state: "S"),
            ],
            containers: [
                LinuxContainerUsage(id: "c1", name: "api-gateway", state: "running", status: "Up 9d", cpuPercent: 14.2, memoryBytes: 680_000_000, memoryLimitBytes: 2_147_483_648, memoryPercent: 31.6),
                LinuxContainerUsage(id: "c2", name: "postgres-16", state: "running", status: "Up 21d", cpuPercent: 6.8, memoryBytes: 2_576_980_377, memoryLimitBytes: 8_589_934_592, memoryPercent: 30.0),
                LinuxContainerUsage(id: "c3", name: "redis-cache", state: "running", status: "Up 21d", cpuPercent: 1.1, memoryBytes: 201_326_592, memoryLimitBytes: 1_073_741_824, memoryPercent: 18.7),
            ],
            modules: ["containers": LinuxModuleStatus(.available), "processes": LinuxModuleStatus(.available)]
        )
    }
}
