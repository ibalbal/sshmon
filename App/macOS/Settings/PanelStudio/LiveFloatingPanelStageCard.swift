import SwiftUI
import SSHMonCore

struct LiveFloatingPanelStageCard: View {
    let preferences: PanelPreferences
    let hostName: String
    @Environment(\.colorScheme) private var systemColorScheme

    init(preferences: PanelPreferences, hostName: String) {
        self.preferences = preferences
        self.hostName = hostName
    }

    private var visibleGroups: [[PanelModule]] {
        PanelModuleGrouping.groups(
            order: preferences.moduleOrder,
            hidden: preferences.hiddenModules
        )
    }

    private var scaledWidth: CGFloat {
        let ratio = min(1, max(0, (preferences.width - 280) / 160))
        return round(216 + ratio * 22)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Circle()
                        .fill(MonitorColor.mint)
                        .frame(width: 6.5, height: 6.5)
                    Text(hostName)
                        .font(.system(size: 12, weight: .semibold))
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    Image(systemName: preferences.alwaysOnTop ? "pin.fill" : "pin")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(preferences.alwaysOnTop ? MonitorColor.mint : MonitorColor.secondary)
                    Image(systemName: "ellipsis")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(MonitorColor.secondary)
                }
                Text("Linux · 8 核 · 32 GB · 示意样本")
                    .font(.system(size: 9.5))
                    .foregroundStyle(MonitorColor.secondary)
                    .lineLimit(1)
            }

            if preferences.compact {
                Rectangle().fill(MonitorColor.line).frame(height: 1)
                HStack(spacing: 10) {
                    compactMetricCell(label: "CPU", value: "24.6%", tint: MonitorColor.mint)
                    compactMetricCell(label: "内存", value: "38.2%", tint: MonitorColor.text)
                    compactMetricCell(label: "下行", value: "8.6 MB/s", tint: MonitorColor.blue)
                }
                .padding(.vertical, 2)
            } else if visibleGroups.isEmpty {
                Rectangle().fill(MonitorColor.line).frame(height: 1)
                Text("所有模块已隐藏 · 仅显示标题栏")
                    .font(.system(size: 10))
                    .foregroundStyle(MonitorColor.secondary)
                    .padding(.vertical, 4)
            } else {
                ForEach(Array(visibleGroups.enumerated()), id: \.offset) { _, group in
                    Rectangle().fill(MonitorColor.line).frame(height: 1)
                    if group.count == 2 {
                        HStack(alignment: .top, spacing: 10) {
                            modulePreview(group[0])
                                .frame(maxWidth: .infinity, alignment: .leading)
                            Rectangle()
                                .fill(MonitorColor.line)
                                .frame(width: 1)
                            modulePreview(group[1])
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    } else if let module = group.first {
                        modulePreview(module)
                    }
                }
            }
            Rectangle().fill(MonitorColor.line).frame(height: 1)
            HStack(spacing: 6) {
                Image(systemName: "stop.fill")
                    .font(.system(size: 7.5))
                    .foregroundStyle(MonitorColor.copper)
                Image(systemName: "terminal")
                    .font(.system(size: 9))
                    .foregroundStyle(MonitorColor.secondary)
                Image(systemName: "folder")
                    .font(.system(size: 9))
                    .foregroundStyle(MonitorColor.secondary)
                Image(systemName: "clock.arrow.circlepath")
                    .font(.system(size: 9))
                    .foregroundStyle(MonitorColor.secondary)
                Spacer(minLength: 4)
                Text("3s 前")
                    .font(.system(size: 8.5, design: .monospaced))
                    .foregroundStyle(MonitorColor.secondary)
            }
        }
        .padding(12)
        .frame(width: scaledWidth, alignment: .leading)
        .foregroundStyle(MonitorColor.text)
        .background(MonitorColor.background, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(MonitorColor.border, lineWidth: 1)
        }
        .shadow(color: .black.opacity(systemColorScheme == .dark ? 0.26 : 0.10), radius: 10, y: 4)
        .opacity(preferences.opacity)
        .environment(\.colorScheme, preferences.appearance.colorScheme ?? systemColorScheme)
        .frame(maxWidth: .infinity, alignment: .center)
    }

    private func compactMetricCell(label: String, value: String, tint: Color) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(label)
                .font(.system(size: 9))
                .foregroundStyle(MonitorColor.secondary)
            Text(value)
                .font(.system(size: 12.5, weight: .semibold, design: .monospaced))
                .foregroundStyle(tint)
                .fixedSize()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private func modulePreview(_ module: PanelModule) -> some View {
        switch module {
        case .cpu:
            VStack(alignment: .leading, spacing: 4) {
                Text("CPU")
                    .font(.system(size: 9.5, weight: .medium))
                    .foregroundStyle(MonitorColor.secondary)
                Text("24.6%")
                    .font(.system(size: 18, weight: .semibold, design: .monospaced))
                    .fixedSize()
                StageSparkline(
                    points: [0.22, 0.20, 0.27, 0.24, 0.31, 0.26, 0.29, 0.25],
                    color: MonitorColor.mint
                )
                .frame(height: 13)
                Text("负载 0.84 · 56°C")
                    .font(.system(size: 9))
                    .foregroundStyle(MonitorColor.secondary)
                    .lineLimit(1)
            }
        case .memory:
            VStack(alignment: .leading, spacing: 4) {
                Text("内存")
                    .font(.system(size: 9.5, weight: .medium))
                    .foregroundStyle(MonitorColor.secondary)
                Text("38.2%")
                    .font(.system(size: 18, weight: .semibold, design: .monospaced))
                    .fixedSize()
                Text("12.2 / 32 GB")
                    .font(.system(size: 9.5, design: .monospaced))
                    .foregroundStyle(MonitorColor.secondary)
                    .lineLimit(1)
                StageProgressBar(progress: 0.382, tint: MonitorColor.mint)
                    .padding(.top, 2)
            }
        case .network:
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 4) {
                    Text("网络 · eth0")
                        .font(.system(size: 10, weight: .semibold))
                        .fixedSize()
                    Spacer(minLength: 4)
                    HStack(spacing: 6) {
                        Text("↑ 1.2 MB/s")
                            .foregroundStyle(MonitorColor.mint)
                        Text("↓ 8.6 MB/s")
                            .foregroundStyle(MonitorColor.blue)
                    }
                    .font(.system(size: 9.5, weight: .medium, design: .monospaced))
                    .fixedSize()
                }
                StageDualSparkline(
                    primary: [0.42, 0.50, 0.46, 0.64, 0.55, 0.72, 0.62, 0.68],
                    secondary: [0.16, 0.22, 0.19, 0.25, 0.20, 0.27, 0.23, 0.21]
                )
                .frame(height: 16)
            }
        case .disks:
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 4) {
                    Text("磁盘 · /data")
                        .font(.system(size: 10, weight: .semibold))
                        .fixedSize()
                    Spacer(minLength: 4)
                    Text("148 / 240 GB · 62%")
                        .font(.system(size: 9.5, design: .monospaced))
                        .foregroundStyle(MonitorColor.secondary)
                        .fixedSize()
                }
                StageProgressBar(progress: 0.62, tint: MonitorColor.mint)
            }
        case .containers:
            HStack(spacing: 4) {
                Text("容器 · 18 运行")
                    .font(.system(size: 10, weight: .semibold))
                    .fixedSize()
                Spacer(minLength: 4)
                Text("postgres 12.4% · api 6.8%")
                    .font(.system(size: 9.5, design: .monospaced))
                    .foregroundStyle(MonitorColor.secondary)
                    .lineLimit(1)
            }
        case .processes:
            HStack(spacing: 4) {
                Text("进程 · 142 活跃")
                    .font(.system(size: 10, weight: .semibold))
                    .fixedSize()
                Spacer(minLength: 4)
                Text("node 14.2% · nginx 3.1%")
                    .font(.system(size: 9.5, design: .monospaced))
                    .foregroundStyle(MonitorColor.secondary)
                    .lineLimit(1)
            }
        }
    }

    private struct StageSparkline: View {
        let points: [Double]
        let color: Color

        var body: some View {
            GeometryReader { geo in
                let w = geo.size.width
                let h = geo.size.height
                if points.count >= 2, w > 0, h > 0 {
                    Path { path in
                        for (idx, value) in points.enumerated() {
                            let x = w * CGFloat(idx) / CGFloat(points.count - 1)
                            let y = h * (1 - CGFloat(min(1, max(0, value))))
                            if idx == 0 { path.move(to: CGPoint(x: x, y: y)) }
                            else { path.addLine(to: CGPoint(x: x, y: y)) }
                        }
                    }
                    .stroke(color, style: StrokeStyle(lineWidth: 1.5, lineCap: .round, lineJoin: .round))
                }
            }
        }
    }

    private struct StageDualSparkline: View {
        let primary: [Double]
        let secondary: [Double]

        var body: some View {
            ZStack {
                StageSparkline(points: primary, color: MonitorColor.blue)
                StageSparkline(points: secondary, color: MonitorColor.mint)
            }
        }
    }

    private struct StageProgressBar: View {
        let progress: Double
        let tint: Color

        var body: some View {
            GeometryReader { geo in
                let clamped = min(1, max(0, progress))
                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(MonitorColor.line)
                    Capsule()
                        .fill(tint)
                        .frame(width: max(4, geo.size.width * clamped))
                }
            }
            .frame(height: 4)
        }
    }
}
