import SwiftUI

struct PanelFooterTimestamp: View {
    var model: HostState
    var compactStatus: Bool

    static func shouldRunPeriodicTimer(for model: HostState) -> Bool {
        model.isMonitoring && !model.isDemo
    }

    var body: some View {
        if model.isDemo {
            Text("DEMO")
                .foregroundStyle(MonitorColor.copper)
                .help("DEMO · 静态示例数据")
        } else if Self.shouldRunPeriodicTimer(for: model) {
            TimelineView(.periodic(from: .now, by: 2.0)) { context in
                liveLabel(at: context.date)
            }
        } else if model.isWaitingToRetry {
            HStack(spacing: 4) {
                Text(model.connectionMessage)
                    .foregroundStyle(MonitorColor.copper)
                    .truncationMode(.tail)
                    .help(model.connectionMessage)
                Button("重试") { model.connectSelected?() }
                    .buttonStyle(.plain)
                    .underline()
                    .foregroundStyle(MonitorColor.mint)
                    .fixedSize()
                    .help("立即重新连接")
            }
        } else if model.connecting {
            Text("连接中…")
                .foregroundStyle(MonitorColor.secondary)
                .help(model.connectionMessage)
        } else if let sampledAt = model.lastChecked {
            let timeText = sampledAt.formatted(date: .omitted, time: .shortened)
            Text(compactStatus ? "过期 · \(timeText)" : "已过期 · \(timeText) 采样")
                .monospacedDigit()
                .foregroundStyle(MonitorColor.copper)
                .help(model.connectionMessage)
        } else {
            Text("未监控")
                .foregroundStyle(MonitorColor.secondary)
                .help(model.connectionMessage)
        }
    }

    @ViewBuilder
    private func liveLabel(at date: Date) -> some View {
        if let sampledAt = model.lastChecked {
            let seconds = max(0, Int(date.timeIntervalSince(sampledAt)))
            let stale = model.isStale(at: date)
            Text(
                compactStatus
                    ? "\(stale ? "过期 · " : "")\(seconds)s 前"
                    : "\(stale ? "已过期 · " : "")\(seconds) 秒前采样"
            )
            .monospacedDigit()
            .foregroundStyle(stale ? MonitorColor.copper : MonitorColor.secondary)
            .help(model.connectionMessage)
        } else {
            Text("监控中")
                .foregroundStyle(MonitorColor.secondary)
                .help(model.connectionMessage)
        }
    }
}
