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
                    VStack(spacing: 10) {
                        if isDisconnected {
                            statusBanner(text: "节点已离线", tint: WatchPalette.critical)
                        } else if isStale {
                            statusBanner(text: "数据已过期", tint: WatchPalette.warning)
                        }

                        // Three 46pt rings with staggered draw-in (0 / 0.08 / 0.16s)
                        HStack(spacing: 6) {
                            ringColumn(label: "CPU", value: host.cpuPercent, stale: mutedState, delay: 0.0)
                            ringColumn(label: "内存", value: host.memoryPercent, stale: mutedState, delay: 0.08)
                            ringColumn(label: "磁盘", value: host.diskPercent, stale: mutedState, delay: 0.16)
                        }
                        .padding(.top, 2)

                        // Trend + Network / Temperature Card
                        VStack(alignment: .leading, spacing: 6) {
                            if hasTrend {
                                ResourceCurve(cpu: host.cpuHistory, memory: [], stale: mutedState)
                                    .frame(height: 28)
                                    .accessibilityLabel("CPU 近期趋势")
                            } else {
                                Text("暂无趋势曲线数据")
                                    .font(.caption2)
                                    .foregroundStyle(WatchPalette.secondary)
                                    .frame(maxWidth: .infinity, alignment: .center)
                                    .padding(.vertical, 4)
                            }

                            HStack(spacing: 6) {
                                HStack(spacing: 4) {
                                    Text("↓ \(WatchFormat.rate(host.receiveBytesPerSecond, compact: true))")
                                    Text("↑ \(WatchFormat.rate(host.sendBytesPerSecond, compact: true))")
                                }
                                .foregroundStyle(mutedState ? WatchPalette.secondary : WatchPalette.flow)
                                .lineLimit(1)
                                .minimumScaleFactor(0.8)

                                Spacer(minLength: 4)

                                if let temp = host.temperatureCelsius, temp.isFinite {
                                    Text(String(format: "%.0f°C", temp))
                                        .foregroundStyle(mutedState ? WatchPalette.secondary : WatchPalette.text)
                                        .fixedSize()
                                }
                            }
                            .font(.footnote)
                            .monospacedDigit()
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 8)
                        .background(WatchPalette.surface, in: RoundedRectangle(cornerRadius: 10, style: .continuous))

                        // Sampled timestamp
                        Text("更新于 \(clockTimeString(host.sampledAt))")
                            .font(.caption2)
                            .monospacedDigit()
                            .foregroundStyle(WatchPalette.secondary)

                        // Set as watch face default host
                        if !model.isDemo {
                            let isCurrentDefault = model.isWidgetHost(hostID)
                            Button {
                                model.selectWidgetHost(hostID)
                                selectWidgetTrigger += 1
                            } label: {
                                Text(isCurrentDefault ? "表盘主机 ✓" : "设为表盘主机")
                                    .font(.footnote.weight(.semibold))
                                    .foregroundStyle(isCurrentDefault ? WatchPalette.secondary : WatchPalette.text)
                                    .frame(maxWidth: .infinity, minHeight: 40)
                                    .background(WatchPalette.surface, in: Capsule())
                            }
                            .buttonStyle(.plain)
                            .disabled(isCurrentDefault)
                            .padding(.top, 2)
                        }
                    }
                    .padding(.horizontal, 2)
                    .padding(.bottom, 10)
                }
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

    private func ringColumn(label: String, value: Double?, stale: Bool, delay: Double) -> some View {
        VStack(spacing: 4) {
            WatchRing(
                value: value,
                size: 46,
                lineWidth: 5.5,
                showValueLabel: true,
                stale: stale,
                animateOnAppear: true,
                drawDelay: delay
            )
            Text(label)
                .font(.caption2)
                .foregroundStyle(WatchPalette.secondary)
        }
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .ignore)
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
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .frame(maxWidth: .infinity)
        .background(tint.opacity(0.16), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    private func clockTimeString(_ date: Date?) -> String {
        guard let date else { return "—" }
        return date.formatted(.dateTime.hour(.twoDigits(amPM: .omitted)).minute(.twoDigits).second(.twoDigits))
    }
}

// MARK: - Previews (IOS-WATCH-EXECUTION.md §4: All 5 Watch Host Detail States)

#if DEBUG
@MainActor
private enum WatchDetailPreviewFixtures {
    static let sampleID = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!

    static func model(
        name: String = "prod-01",
        cpu: Double? = 94,
        mem: Double? = 42,
        disk: Double? = 63,
        status: SnapshotConnectionStatus = .connected,
        age: TimeInterval = 0,
        withCurve: Bool = true,
        failed: Bool = false
    ) -> WatchModel {
        let sampled = Date().addingTimeInterval(-age)
        let curve: [SnapshotPoint] = withCurve ? (0..<24).map { i in
            let v = min(100, max(5, (cpu ?? 30) - 22 + Double(i) * 1.0))
            return SnapshotPoint(sampledAt: sampled.addingTimeInterval(Double(i - 23) * 2.5), value: v)
        } : []
        let host = HostSnapshot(
            hostID: sampleID,
            name: name,
            status: status,
            sampledAt: sampled,
            cpuPercent: cpu,
            memoryPercent: mem,
            temperatureCelsius: status == .connected ? 52 : nil,
            receiveBytesPerSecond: status == .connected ? 2_400_000 : nil,
            sendBytesPerSecond: status == .connected ? 186_000 : nil,
            diskPercent: disk,
            cpuHistory: curve
        )
        return .makePreview(hosts: [host], refreshFailed: failed)
    }
}

#Preview("手表详情 · 正常") {
    NavigationStack {
        WatchHostDetailView(model: WatchDetailPreviewFixtures.model(name: "mysql-01", cpu: 28, mem: 62, disk: 48), hostID: WatchDetailPreviewFixtures.sampleID)
    }
}

#Preview("手表详情 · 关注") {
    NavigationStack {
        WatchHostDetailView(model: WatchDetailPreviewFixtures.model(name: "prod-01", cpu: 94, mem: 42, disk: 63), hostID: WatchDetailPreviewFixtures.sampleID)
    }
}

#Preview("手表详情 · 离线") {
    NavigationStack {
        WatchHostDetailView(model: WatchDetailPreviewFixtures.model(name: "staging", cpu: nil, mem: nil, disk: nil, status: .disconnected, age: 400, withCurve: false), hostID: WatchDetailPreviewFixtures.sampleID)
    }
}

#Preview("手表详情 · 过期") {
    NavigationStack {
        WatchHostDetailView(model: WatchDetailPreviewFixtures.model(name: "prod-01", cpu: 45, mem: 55, disk: 63, age: 2400, failed: true), hostID: WatchDetailPreviewFixtures.sampleID)
    }
}

#Preview("手表详情 · 无曲线数据") {
    NavigationStack {
        WatchHostDetailView(model: WatchDetailPreviewFixtures.model(name: "edge-gw", cpu: 18, mem: 31, disk: 25, withCurve: false), hostID: WatchDetailPreviewFixtures.sampleID)
    }
}
#endif
