import SSHMonCore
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
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Picker("工作负载", selection: $workloadTab) {
                    ForEach(WorkloadTab.allCases) { tab in
                        let countLabel: String = {
                            guard let snap = liveMetrics else { return tab.rawValue }
                            return tab == .containers ? "容器 \(snap.containers.count)" : "进程 \(min(8, snap.processes.count))"
                        }()
                        Text(countLabel).tag(tab)
                    }
                }
                .pickerStyle(.segmented)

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
                                    dotColor: c.state == "running" ? MobilePalette.pulse : MobilePalette.amber,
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
                                dotColor: HostHealth.isMetricAttention(p.cpuPercent) ? MobilePalette.amber : MobilePalette.pulse,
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
        .padding(.top, 8)
    }

    @ViewBuilder
    private var workloadActionPill: some View {
        if isLiveStreaming {
            Button("停止", action: onStopStream)
                .font(MobileType.captionStrong)
                .padding(.horizontal, 12)
                .frame(minHeight: 34)
                .background(MobilePalette.coral.opacity(0.16), in: Capsule())
                .foregroundStyle(MobilePalette.coral)
                .buttonStyle(PressableButtonStyle())
        } else if hasConnectionTarget {
            Button("实时采集", action: onStartStream)
                .font(MobileType.captionStrong)
                .padding(.horizontal, 12)
                .frame(minHeight: 34)
                .background(MobilePalette.pulse.opacity(0.16), in: Capsule())
                .foregroundStyle(MobilePalette.pulse)
                .buttonStyle(PressableButtonStyle())
        } else if isDemoMode {
            Button("演示", action: onLoadDemo)
                .font(MobileType.captionStrong)
                .padding(.horizontal, 12)
                .frame(minHeight: 34)
                .background(MobilePalette.line, in: Capsule())
                .foregroundStyle(MobilePalette.text)
                .buttonStyle(PressableButtonStyle())
        } else {
            Button("配置 SSH", action: onConfigureSSH)
                .font(MobileType.captionStrong)
                .padding(.horizontal, 12)
                .frame(minHeight: 34)
                .background(MobilePalette.line, in: Capsule())
                .foregroundStyle(MobilePalette.text)
                .buttonStyle(PressableButtonStyle())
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
        let barColor = HostHealth.isMetricAttention(cpu) ? MobilePalette.amber : MobilePalette.pulse
        return HStack(spacing: 7) {
            Circle().fill(dotColor).frame(width: 6, height: 6)
            Text(name)
                .font(MobileType.footnoteStrong)
                .foregroundStyle(MobilePalette.text)
                .lineLimit(1)
            Text(meta)
                .font(MobileType.caption)
                .foregroundStyle(MobilePalette.muted)
                .lineLimit(1)
            Spacer(minLength: 4)
            Capsule()
                .fill(MobilePalette.line)
                .frame(width: 32, height: 4)
                .overlay(alignment: .leading) {
                    Capsule().fill(barColor).frame(width: 32 * barFrac, height: 4)
                }
            Text(MobileFormat.percent(cpu, decimals: 1))
                .font(MobileType.captionStrong)
                .monospacedDigit()
                .foregroundStyle(MobilePalette.text)
                .frame(minWidth: 44, alignment: .trailing)
            Text(memoryText)
                .font(MobileType.caption)
                .monospacedDigit()
                .foregroundStyle(MobilePalette.secondary)
                .frame(minWidth: 44, alignment: .trailing)
        }
    }

    static func summaryText(for metrics: LinuxMetricsSnapshot?) -> String {
        guard let metrics else { return "展开查看" }
        var parts: [String] = []
        if let top = metrics.processes.max(by: { ($0.cpuPercent ?? 0) < ($1.cpuPercent ?? 0) }) {
            parts.append("\(top.name) \(MobileFormat.percent(top.cpuPercent))")
        }
        if !metrics.containers.isEmpty {
            parts.append("\(metrics.containers.count) 容器")
        }
        return parts.isEmpty ? "展开查看" : parts.joined(separator: " · ")
    }

    static func makeDemoSnapshot(host: HostSnapshot) -> LinuxMetricsSnapshot {
        LinuxMetricsSnapshot(
            receivedAt: Date(), serverUptime: 12 * 86_400, sequence: 18,
            host: LinuxHostInfo(hostname: host.name, operatingSystem: "Ubuntu 22.04", kernel: "5.15.0-generic", coreCount: 8),
            cpu: LinuxCPUUsage(overallPercent: host.cpuPercent, perCore: [:], loadAverages: [7.6, 6.9, 5.4]),
            memory: LinuxMemoryUsage(
                totalBytes: 16 * 1_073_741_824, availableBytes: 9_300_000_000, usedBytes: 7_194_070_220,
                swapTotalBytes: 0, swapUsedBytes: 0, cachedBytes: 2 * 1_073_741_824
            ),
            networks: [], disks: [],
            volumes: [
                LinuxVolumeUsage(
                    filesystem: "/dev/vda1", mountPoint: "/",
                    totalBytes: 200 * 1_073_741_824, usedBytes: 126 * 1_073_741_824,
                    availableBytes: 74 * 1_073_741_824, capacityPercent: host.diskPercent ?? 63
                )
            ],
            temperatures: [],
            processes: [
                LinuxProcessUsage(pid: 2817, startTimeTicks: 1, name: "java", cpuPercent: 71.2, residentBytes: 2_950_000_000, state: "R"),
                LinuxProcessUsage(pid: 4410, startTimeTicks: 2, name: "node", cpuPercent: 9.8, residentBytes: 512_000_000, state: "S"),
                LinuxProcessUsage(pid: 921, startTimeTicks: 3, name: "dockerd", cpuPercent: 4.4, residentBytes: 192_000_000, state: "S"),
                LinuxProcessUsage(pid: 3302, startTimeTicks: 4, name: "postgres", cpuPercent: 2.1, residentBytes: 1_080_000_000, state: "S"),
            ],
            containers: (1...12).map { idx in
                LinuxContainerUsage(
                    id: "c\(idx)",
                    name: idx == 1 ? "api-service" : (idx == 2 ? "postgres-16" : "worker-\(idx)"),
                    state: "running",
                    status: "Up 12d",
                    cpuPercent: idx == 1 ? 18.2 : (idx == 2 ? 4.8 : 0.9),
                    memoryBytes: idx == 1 ? 1_280_000_000 : 320_000_000,
                    memoryLimitBytes: 2_147_483_648,
                    memoryPercent: idx == 1 ? 59.6 : 14.9
                )
            },
            modules: ["containers": LinuxModuleStatus(.available), "processes": LinuxModuleStatus(.available)]
        )
    }
}
