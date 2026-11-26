import SwiftUI

struct PanelHeaderStatusDot: View {
    var model: HostState
    var terminalExpanded: Bool = false

    static func shouldRunPeriodicTimer(for model: HostState) -> Bool {
        model.isMonitoring && !model.isDemo
    }

    var body: some View {
        if Self.shouldRunPeriodicTimer(for: model) {
            TimelineView(.periodic(from: .now, by: 2.0)) { context in
                dot(at: context.date)
            }
        } else {
            dot(at: nil)
        }
    }

    private func dot(at date: Date?) -> some View {
        let label = model.isDemo ? "演示数据" : model.connectionMessage
        let helpText = terminalExpanded ? "\(cleanLabel(model.title)) · \(label)" : label
        return Circle()
            .fill(statusColor(at: date))
            .frame(width: 6, height: 6)
            .help(helpText)
            .accessibilityLabel(label)
    }

    private func statusColor(at date: Date?) -> Color {
        if model.isDemo { return MonitorColor.copper }
        if model.connecting { return MonitorColor.copper }
        if model.isMonitoring {
            guard let date else { return MonitorColor.mint }
            return model.isStale(at: date) ? MonitorColor.copper : MonitorColor.mint
        }
        return .gray
    }
}
