import SwiftUI
import SSHMonShared

struct WatchHostDetailView: View {
    @ObservedObject var model: WatchModel
    let hostID: UUID

    @State private var attentionWarningTrigger = 0
    @State private var selectWidgetTrigger = 0

    private var host: HostSnapshot? {
        model.hosts.first(where: { $0.hostID == hostID })
    }

    var body: some View {
        if let host {
            TimelineView(.periodic(from: .now, by: 15)) { context in
                let isDisconnected = host.status == .disconnected || host.status == .error
                let isStale = model.refreshFailed || host.isStale(at: context.date)
                let mutedState = isDisconnected || isStale
                let hasAttention = !mutedState && [host.cpuPercent, host.memoryPercent, host.diskPercent].contains { ($0 ?? -1) >= WatchHostHealth.attentionThreshold }
                let hasTrend = host.cpuHistory.compactMap(\.value).count >= 2

                ScrollView {
                    VStack(spacing: 7) {
                        if isDisconnected {
                            statusBanner(text: "节点已离线", tint: WatchPalette.critical)
                        } else if isStale {
                            statusBanner(text: "数据已过期", tint: WatchPalette.warning)
                        }

                        // Hero CPU Load Card + Crisp Curve
                        heroCPUCard(host: host, mutedState: mutedState, hasTrend: hasTrend)

                        // 2-Column MEM / DISK Hardware Cards
                        HStack(spacing: 6) {
                            specTile(label: "MEM", value: host.memoryPercent, tint: WatchPalette.opsBlueText, muted: mutedState)
                            specTile(label: "DISK", value: host.diskPercent, tint: WatchPalette.text, muted: mutedState)
                        }

                        // Network & Temperature Strip
                        HStack(spacing: 6) {
                            HStack(spacing: 4) {
                                Text("↓\(WatchFormat.rate(host.receiveBytesPerSecond, compact: true))")
                                Text("↑\(WatchFormat.rate(host.sendBytesPerSecond, compact: true))")
                            }
                            .foregroundStyle(WatchPalette.secondary)
                            .lineLimit(1)
                            .minimumScaleFactor(0.75)

                            Spacer(minLength: 4)

                            if let temp = host.temperatureCelsius, temp.isFinite {
                                Text(String(format: "%.0f°C", temp))
                                    .foregroundStyle(mutedState ? WatchPalette.secondary : WatchPalette.text)
                                    .fixedSize()
                            }
                        }
                        .font(.system(.caption2, design: .monospaced).weight(.semibold))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 8)
                        .background(WatchPalette.card, in: RoundedRectangle(cornerRadius: 13, style: .continuous))

                        Text("更新于 \(clockTimeString(host.sampledAt))")
                            .font(.system(.caption2, design: .monospaced))
                            .foregroundStyle(WatchPalette.secondary)

                        if !model.isDemo {
                            let isCurrentDefault = model.isWidgetHost(hostID)
                            Button {
                                model.selectWidgetHost(hostID)
                                selectWidgetTrigger += 1
                            } label: {
                                Text(isCurrentDefault ? "当前表盘主机" : "设为表盘主机")
                                    .font(.footnote.weight(.semibold))
                                    .foregroundStyle(isCurrentDefault ? WatchPalette.secondary : Color.white)
                                    .frame(maxWidth: .infinity, minHeight: 40)
                                    .background(isCurrentDefault ? WatchPalette.card : WatchPalette.opsBlue, in: Capsule())
                            }
                            .buttonStyle(.plain)
                            .disabled(isCurrentDefault)
                            .padding(.top, 2)
                        }
                    }
                    .padding(.horizontal, 2)
                    .padding(.bottom, 10)
                }
                .containerBackground(for: .navigation) { Color.black }
                .navigationTitle(host.name)
                .navigationBarTitleDisplayMode(.inline)
                .onAppear {
                    if hasAttention {
                        attentionWarningTrigger += 1
                    }
                }
                .sensoryFeedback(.warning, trigger: attentionWarningTrigger)
                .sensoryFeedback(.success, trigger: selectWidgetTrigger)
            }
        } else {
            Text("该服务器暂不可用")
                .font(.footnote)
                .foregroundStyle(WatchPalette.secondary)
        }
    }

    private func heroCPUCard(host: HostSnapshot, mutedState: Bool, hasTrend: Bool) -> some View {
        let isHot = !mutedState && (host.cpuPercent ?? -1) >= WatchHostHealth.attentionThreshold
        let valueColor = mutedState ? WatchPalette.secondary : (isHot ? WatchPalette.warning : WatchPalette.text)

        return VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline) {
                Text("CPU LOAD")
                    .font(.system(.caption2, design: .monospaced).weight(.semibold))
                    .foregroundStyle(WatchPalette.secondary)
                Spacer(minLength: 4)
                Group {
                    if !mutedState, let cpu = host.cpuPercent, cpu.isFinite {
                        Text(Int(cpu.rounded()), format: .percent)
                            .contentTransition(.numericText(value: cpu))
                            .watchMotionAware(WatchMotion.value, value: Int(cpu.rounded()))
                    } else {
                        Text("—")
                    }
                }
                .font(.system(size: 26, weight: .bold, design: .monospaced))
                .foregroundStyle(valueColor)
            }

            if hasTrend {
                ResourceCurve(cpu: host.cpuHistory, memory: [], stale: mutedState, filledGradient: true)
                    .frame(height: 28)
                    .accessibilityLabel("CPU 近期趋势")
            } else {
                WatchMetricCapsuleBar(
                    value: mutedState ? nil : host.cpuPercent,
                    primaryTint: WatchPalette.opsBlueText,
                    stale: mutedState,
                    height: 4
                )
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 9)
        .background(WatchPalette.card, in: RoundedRectangle(cornerRadius: 15, style: .continuous))
        .accessibilityElement(children: .combine)
        .accessibilityLabel("CPU 负载 \(WatchFormat.percent(host.cpuPercent))")
    }

    private func specTile(label: String, value: Double?, tint: Color, muted: Bool) -> some View {
        let isHot = !muted && (value ?? -1) >= WatchHostHealth.attentionThreshold
        let ink = muted ? WatchPalette.secondary : (isHot ? WatchPalette.warning : tint)

        return VStack(alignment: .leading, spacing: 3) {
            Text(label)
                .font(.system(.caption2, design: .monospaced).weight(.semibold))
                .foregroundStyle(WatchPalette.secondary)
            Group {
                if !muted, let value, value.isFinite {
                    Text(Int(value.rounded()), format: .percent)
                        .contentTransition(.numericText(value: value))
                        .watchMotionAware(WatchMotion.value, value: Int(value.rounded()))
                } else {
                    Text("—")
                }
            }
            .font(.system(.headline, design: .monospaced).bold())
            .foregroundStyle(ink)
            .lineLimit(1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(WatchPalette.card, in: RoundedRectangle(cornerRadius: 13, style: .continuous))
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(label) \(WatchFormat.percent(value))")
    }

    private func statusBanner(text: String, tint: Color) -> some View {
        HStack(spacing: 5) {
            Image(systemName: "exclamationmark.circle.fill")
                .font(.caption2)
            Text(text)
                .font(.caption2.weight(.semibold))
        }
        .foregroundStyle(tint)
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .frame(maxWidth: .infinity)
        .background(tint.opacity(0.16), in: Capsule())
    }

    private func clockTimeString(_ date: Date?) -> String {
        guard let date else { return "—" }
        return date.formatted(.dateTime.hour(.twoDigits(amPM: .omitted)).minute(.twoDigits).second(.twoDigits))
    }
}

#if DEBUG
@MainActor
private enum WatchDetailPreviewFixtures {
    static let sampleID = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
    static func model() -> WatchModel {
        let sampled = Date()
        let curve = (0..<20).map { i in SnapshotPoint(sampledAt: sampled.addingTimeInterval(Double(i - 19) * 3), value: 55 + Double(i) * 2.0) }
        let host = HostSnapshot(hostID: sampleID, name: "prod-01", status: .connected, sampledAt: sampled, cpuPercent: 94, memoryPercent: 42, temperatureCelsius: 52, receiveBytesPerSecond: 2_400_000, sendBytesPerSecond: 186_000, diskPercent: 63, cpuHistory: curve)
        return .makePreview(hosts: [host])
    }
}

#Preview("Watch Detail · Server Ops") {
    NavigationStack {
        WatchHostDetailView(model: WatchDetailPreviewFixtures.model(), hostID: WatchDetailPreviewFixtures.sampleID)
    }
}
#endif
