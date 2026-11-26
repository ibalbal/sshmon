import SSHMonCore
import Charts
import SwiftUI
import SSHMonPersistence
import SSHMonShared

/// Integrated dual-series (CPU + MEM) telemetry chart card with 1h / 24h range pill and scrubbing.
struct HostDetailTelemetryChartCard: View {
    private struct ChartSeriesPoint: Identifiable {
        let id: String
        let series: String
        let date: Date
        let value: Double
    }

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme

    @Namespace private var rangeNamespace

    @Binding var selectedRange: MobileHostDetailView.TimeRange
    @Binding var scrubbedDate: Date?
    let host: HostSnapshot
    let isOffline: Bool
    let liveMetrics: LinuxMetricsSnapshot?
    let cpuLinePoints: [SnapshotPoint]
    let memoryLinePoints: [SnapshotPoint]

    @State private var scrubHapticBucket: Int = -1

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

                rangePill
            }

            if hasChartHistory {
                telemetryChart(cpuColor: cpuColor, memColor: memColor)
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

    // MARK: - Compact integrated 1h / 24h sliding pill

    private var rangePill: some View {
        HStack(spacing: 2) {
            ForEach(MobileHostDetailView.TimeRange.allCases) { range in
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

    // MARK: - Dual-series chart

    private func telemetryChart(cpuColor: Color, memColor: Color) -> some View {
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
    }

    private func legendChip(color: Color, label: String) -> some View {
        HStack(spacing: 5) {
            Capsule().fill(color).frame(width: 10, height: 2.5)
            Text(label)
                .font(MobileType.monoCaptionStrong)
                .foregroundStyle(color)
        }
    }

    private func nearestPoint(in points: [SnapshotPoint], to date: Date) -> SnapshotPoint? {
        points
            .filter { $0.value?.isFinite == true }
            .min(by: { abs($0.sampledAt.timeIntervalSince(date)) < abs($1.sampledAt.timeIntervalSince(date)) })
    }
}
