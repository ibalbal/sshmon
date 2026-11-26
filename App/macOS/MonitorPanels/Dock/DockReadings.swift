import SwiftUI
import SSHMonCore

@MainActor
struct DockReadings {
    let fresh: Bool
    let cpu: String
    let memory: String
    let cpuValue: Double?
    let memoryValue: Double?
    let download: String
    let upload: String
    let disk: String
    let diskPercent: Double?
    let interface: String
    let mount: String

    init(state: HostState, at date: Date) {
        let current = state.isDemo || (state.isMonitoring && !state.isStale(at: date))
        fresh = current
        func available(_ module: String, age: TimeInterval = 6) -> Bool {
            guard current, let status = state.snapshot?.modules[module], status.availability == .available,
                  let sampledAt = status.sampledAt else { return false }
            return date.timeIntervalSince(sampledAt) <= age
        }
        let cpuReading = state.isDemo ? (state.demoMaximum ? 100.0 : 24.6) : (available("cpu") ? state.snapshot?.cpu?.overallPercent : nil)
        let memoryReading = state.isDemo ? (state.demoMaximum ? 100.0 : 38.2) : (available("memory") ? state.snapshot?.memory?.usedPercent : nil)
        cpuValue = cpuReading; memoryValue = memoryReading
        cpu = MetricFormat.percent(cpuReading); memory = MetricFormat.percent(memoryReading)
        download = state.isDemo ? (state.demoMaximum ? "999 MB/s" : "8.6 MB/s") : MetricFormat.rate(available("network") ? state.selectedNetwork?.receiveBytesPerSecond : nil)
        upload = state.isDemo ? (state.demoMaximum ? "999 MB/s" : "1.2 MB/s") : MetricFormat.rate(available("network") ? state.selectedNetwork?.transmitBytesPerSecond : nil)
        diskPercent = state.isDemo ? (state.demoMaximum ? 100 : 62) : (available("volumes", age: 90) ? state.selectedVolume?.capacityPercent : nil)
        disk = diskPercent.map { String(format: "%.0f%%", $0) } ?? "—"
        interface = state.isDemo ? "eth0" : (state.selectedNetwork?.name ?? "未选择")
        mount = state.isDemo ? "/" : (state.selectedVolume?.mountPoint ?? "—")
    }

    static func statusColor(_ state: HostState, at date: Date) -> Color {
        if state.isDemo { return MonitorColor.copper }
        if !state.alertMessage.isEmpty || state.connecting { return MonitorColor.copper }
        if state.isMonitoring { return state.isStale(at: date) ? MonitorColor.copper : MonitorColor.mint }
        return MonitorColor.secondary
    }

    static func statusText(_ state: HostState, at date: Date) -> String {
        if state.isDemo { return "DEMO · 示例数据" }
        if state.connecting { return "连接中" }
        if state.isMonitoring { return state.isStale(at: date) ? "数据过期" : (state.alertMessage.isEmpty ? "监控中" : "指标异常") }
        return state.lastChecked == nil ? state.connectionMessage : "未连接 · 保留最后采样"
    }
}
