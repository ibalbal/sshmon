import SSHMonCore
import SwiftUI
import SSHMonShared

/// Top server ops summary card: online count, 1-tap SSH resume pill, and 3-column ops filter strip.
struct FleetOpsSummaryCard: View {
    @Environment(MobileAppModel.self) private var model
    @Environment(FleetStore.self) private var fleetStore
    @Environment(TerminalStore.self) private var terminalStore
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    let onSelectFilter: (FleetFilterMode) -> Void
    let onOpenHostTerminal: (HostSnapshot) -> Void

    @State private var resumeTerminalTrigger = 0

    private var summary: (online: Int, attention: Int, offline: Int) {
        fleetStore.fleetSummary
    }

    private var totalHostsCount: Int {
        fleetStore.mergedHosts.count
    }

    private var aggregateInboundBytesPerSec: Double? {
        let rates = fleetStore.mergedHosts
            .filter { !fleetStore.isHostOffline($0) }
            .compactMap(\.receiveBytesPerSecond)
            .filter { $0.isFinite && $0 >= 0 }
        guard !rates.isEmpty else { return nil }
        return rates.reduce(0, +)
    }

    private var quickResumeTarget: (title: String, sessionID: UUID?, host: HostSnapshot?, isLiveSession: Bool)? {
        if let activeID = terminalStore.selectedSessionID,
           let session = terminalStore.sessions.first(where: { $0.id == activeID }) {
            return (session.title, session.id, nil, true)
        }
        if let firstSession = terminalStore.sessions.first {
            return (firstSession.title, firstSession.id, nil, true)
        }
        if let primaryHost = fleetStore.mergedHosts.first(where: { !fleetStore.isHostOffline($0) }) ?? fleetStore.mergedHosts.first {
            return (primaryHost.name, nil, primaryHost, false)
        }
        return nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .center, spacing: 10) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    HStack(alignment: .firstTextBaseline, spacing: 1) {
                        Text("\(summary.online)")
                            .font(.system(.title, design: .monospaced, weight: .bold))
                            .foregroundStyle(MobilePalette.text)
                            .contentTransition(.numericText(value: Double(summary.online)))
                            .motionAware(MobileMotion.value, value: summary.online)
                        Text("/\(totalHostsCount)")
                            .font(.system(.subheadline, design: .monospaced, weight: .semibold))
                            .foregroundStyle(MobilePalette.muted)
                    }
                    Text("在线节点")
                        .font(MobileType.footnoteStrong)
                        .foregroundStyle(MobilePalette.secondary)
                }

                Spacer(minLength: 8)

                if let target = quickResumeTarget, !dynamicTypeSize.isAccessibilitySize {
                    Button {
                        resumeTerminalTrigger += 1
                        if let sid = target.sessionID {
                            terminalStore.selectedSessionID = sid
                            model.isPresentingTerminal = true
                        } else if let host = target.host {
                            onOpenHostTerminal(host)
                        }
                    } label: {
                        HStack(spacing: 6) {
                            Circle()
                                .fill(target.isLiveSession ? MobilePalette.pulse : MobilePalette.accentText)
                                .frame(width: 6, height: 6)
                            Text(">_ \(target.title)")
                                .font(MobileType.monoCaptionStrong)
                                .foregroundStyle(MobilePalette.accentText)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(MobilePalette.accentSoft, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    }
                    .buttonStyle(PressableButtonStyle())
                    .sensoryFeedback(.impact(weight: .medium), trigger: resumeTerminalTrigger)
                    .accessibilityLabel("快速进入 \(target.title) 终端")
                }
            }

            Divider().overlay(MobilePalette.line)

            if dynamicTypeSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: 10) {
                    opsMetricButton(
                        title: "异常负载",
                        value: summary.attention > 0 ? "\(summary.attention) 台 ≥90%" : "0 台",
                        valueColor: summary.attention > 0 ? MobilePalette.amber : MobilePalette.text,
                        selected: fleetStore.filterMode == .attention,
                        alignment: .leading
                    ) {
                        onSelectFilter(fleetStore.filterMode == .attention ? .all : .attention)
                    }
                    opsMetricButton(
                        title: "离线节点",
                        value: summary.offline > 0 ? "\(summary.offline) 台中断" : "0 台",
                        valueColor: summary.offline > 0 ? MobilePalette.coral : MobilePalette.text,
                        selected: fleetStore.filterMode == .offline,
                        alignment: .leading
                    ) {
                        onSelectFilter(fleetStore.filterMode == .offline ? .all : .offline)
                    }
                    opsMetricButton(
                        title: "聚合下行",
                        value: aggregateInboundBytesPerSec.map { "↓ \(MobileFormat.rate($0, compact: true))" } ?? "—",
                        valueColor: MobilePalette.text,
                        selected: fleetStore.filterMode == .all,
                        alignment: .leading
                    ) {
                        onSelectFilter(.all)
                    }
                }
            } else {
                HStack(spacing: 8) {
                    opsMetricButton(
                        title: "异常负载",
                        value: summary.attention > 0 ? "\(summary.attention) 台 ≥90%" : "0 台平稳",
                        valueColor: summary.attention > 0 ? MobilePalette.amber : MobilePalette.text,
                        selected: fleetStore.filterMode == .attention,
                        alignment: .leading
                    ) {
                        onSelectFilter(fleetStore.filterMode == .attention ? .all : .attention)
                    }

                    opsMetricButton(
                        title: "离线节点",
                        value: summary.offline > 0 ? "\(summary.offline) 台中断" : "全部在线",
                        valueColor: summary.offline > 0 ? MobilePalette.coral : MobilePalette.pulse,
                        selected: fleetStore.filterMode == .offline,
                        alignment: .leading
                    ) {
                        onSelectFilter(fleetStore.filterMode == .offline ? .all : .offline)
                    }

                    opsMetricButton(
                        title: "聚合下行",
                        value: aggregateInboundBytesPerSec.map { "↓ \(MobileFormat.rate($0, compact: true))" } ?? "—",
                        valueColor: MobilePalette.text,
                        selected: false,
                        alignment: .trailing
                    ) {
                        onSelectFilter(.all)
                    }
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
    }

    private func opsMetricButton(
        title: String,
        value: String,
        valueColor: Color,
        selected: Bool,
        alignment: HorizontalAlignment,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            VStack(alignment: alignment, spacing: 3) {
                HStack(spacing: 4) {
                    Text(title)
                        .font(MobileType.micro)
                        .foregroundStyle(selected ? MobilePalette.accentText : MobilePalette.muted)
                    if selected {
                        Circle()
                            .fill(MobilePalette.accentText)
                            .frame(width: 4.5, height: 4.5)
                    }
                }
                Text(value)
                    .font(MobileType.monoFootnoteStrong)
                    .foregroundStyle(valueColor)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                    .contentTransition(.numericText())
            }
            .frame(maxWidth: .infinity, alignment: alignment == .trailing ? .trailing : .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(PressableButtonStyle())
    }
}
