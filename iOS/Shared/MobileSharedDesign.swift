import SwiftUI
import SSHMonShared

public enum MobilePalette {
    public static let background = Color(red: 0.055, green: 0.067, blue: 0.078)     // #0E1114
    public static let surface = Color(red: 0.090, green: 0.106, blue: 0.122)        // #171B1F
    public static let elevated = Color(red: 0.122, green: 0.145, blue: 0.165)       // #1F252A
    public static let line = Color.white.opacity(0.09)
    public static let strongLine = Color.white.opacity(0.16)

    public static let text = Color(red: 0.94, green: 0.96, blue: 0.95)
    public static let secondary = Color(red: 0.62, green: 0.68, blue: 0.71)
    public static let muted = Color(red: 0.43, green: 0.48, blue: 0.52)

    public static let mint = Color(red: 0.549, green: 0.941, blue: 0.714)           // #8CF0B6
    public static let cyan = Color(red: 0.353, green: 0.784, blue: 0.980)           // #5AC8FA
    public static let amber = Color(red: 1.000, green: 0.702, blue: 0.251)          // #FFB340
    public static let coral = Color(red: 1.000, green: 0.420, blue: 0.420)          // #FF6B6B

    public static func metricColor(_ percent: Double?, primaryTint: Color = mint, stale: Bool = false) -> Color {
        if stale { return secondary }
        guard let percent else { return secondary }
        if percent >= 90 { return coral }
        if percent >= 78 { return amber }
        return primaryTint
    }

    public static func statusColor(_ host: HostSnapshot, now: Date = Date()) -> Color {
        switch host.status {
        case .connected:
            if host.isStale(at: now, maximumAge: 45) { return amber }
            let high = [host.cpuPercent, host.memoryPercent, host.diskPercent].contains { ($0 ?? 0) >= 90 }
            return high ? amber : mint
        case .connecting:
            return cyan
        case .disconnected:
            return secondary
        case .error:
            return coral
        }
    }
}

public enum MobileFormat {
    public static func percent(_ value: Double?, decimals: Int = 0) -> String {
        guard let value, value.isFinite else { return "—" }
        return String(format: "%.\(decimals)f%%", value)
    }

    public static func rate(_ bytesPerSecond: Double?, compact: Bool = false) -> String {
        guard var v = bytesPerSecond, v.isFinite, v >= 0 else { return "—" }
        let units = compact ? ["B/s", "K/s", "M/s", "G/s"] : ["B/s", "KB/s", "MB/s", "GB/s"]
        var idx = 0
        while v >= 1000 && idx < units.count - 1 {
            v /= 1000
            idx += 1
        }
        if idx == 0 || v >= 100 {
            return String(format: "%.0f %@", v, units[idx])
        }
        return String(format: "%.1f %@", v, units[idx])
    }

    public static func bytes(_ count: UInt64?) -> String {
        guard let count else { return "—" }
        var v = Double(count)
        let units = ["B", "KiB", "MiB", "GiB", "TiB"]
        var idx = 0
        while v >= 1024 && idx < units.count - 1 {
            v /= 1024
            idx += 1
        }
        return idx == 0 ? String(format: "%.0f B", v) : String(format: "%.1f %@", v, units[idx])
    }

    public static func temperature(_ celsius: Double?) -> String {
        guard let celsius, celsius.isFinite else { return "—" }
        return String(format: "%.0f°C", celsius)
    }

    public static func clockTime(_ date: Date?) -> String {
        guard let date else { return "未采样" }
        return date.formatted(.dateTime.hour(.twoDigits(amPM: .omitted)).minute(.twoDigits).second(.twoDigits))
    }

    public static func shortTime(_ date: Date?) -> String {
        guard let date else { return "—" }
        return date.formatted(.dateTime.hour(.twoDigits(amPM: .omitted)).minute(.twoDigits))
    }
}

public struct MobileGaugeRail: View {
    public let value: Double?
    public var tint: Color = MobilePalette.mint
    public var showTicks: Bool = false

    public init(value: Double?, tint: Color = MobilePalette.mint, showTicks: Bool = false) {
        self.value = value
        self.tint = tint
        self.showTicks = showTicks
    }

    public var body: some View {
        Canvas { context, size in
            let midY = showTicks ? size.height * 0.72 : size.height * 0.5
            var track = Path()
            track.move(to: CGPoint(x: 2, y: midY))
            track.addLine(to: CGPoint(x: size.width - 2, y: midY))
            context.stroke(track, with: .color(Color.white.opacity(0.12)), style: StrokeStyle(lineWidth: 3, lineCap: .round))

            if showTicks {
                var ticks = Path()
                for i in 0...10 {
                    let x = 2 + (size.width - 4) * CGFloat(i) / 10.0
                    ticks.move(to: CGPoint(x: x, y: 0))
                    ticks.addLine(to: CGPoint(x: x, y: size.height * 0.28))
                }
                context.stroke(ticks, with: .color(Color.white.opacity(0.22)), lineWidth: 0.6)
            }

            guard let value, value.isFinite else { return }
            let clamped = min(100, max(0, value))
            let endX = 2 + (size.width - 4) * CGFloat(clamped / 100.0)
            var fill = Path()
            fill.move(to: CGPoint(x: 2, y: midY))
            fill.addLine(to: CGPoint(x: endX, y: midY))
            context.stroke(fill, with: .color(tint), style: StrokeStyle(lineWidth: 3, lineCap: .round))
        }
        .accessibilityHidden(true)
    }
}

public struct MobileDualSparkline: View {
    public let cpuPoints: [SnapshotPoint]
    public let memoryPoints: [SnapshotPoint]
    public var windowSeconds: TimeInterval = 60
    public var stale: Bool = false

    public init(cpuPoints: [SnapshotPoint], memoryPoints: [SnapshotPoint] = [], windowSeconds: TimeInterval = 60, stale: Bool = false) {
        self.cpuPoints = cpuPoints
        self.memoryPoints = memoryPoints
        self.windowSeconds = windowSeconds
        self.stale = stale
    }

    public var body: some View {
        Canvas { context, size in
            // Subtle horizontal 25 / 50 / 75% reference hairlines
            for frac in [0.25, 0.5, 0.75] {
                let y = size.height * CGFloat(frac)
                var grid = Path()
                grid.move(to: CGPoint(x: 0, y: y))
                grid.addLine(to: CGPoint(x: size.width, y: y))
                context.stroke(grid, with: .color(Color.white.opacity(0.06)), lineWidth: 0.5)
            }

            let allDates = (cpuPoints + memoryPoints).map(\.sampledAt)
            guard let end = allDates.max() else { return }
            let start = end.addingTimeInterval(-windowSeconds)

            drawSeries(context: context, size: size, points: memoryPoints, start: start, end: end,
                       color: stale ? MobilePalette.secondary.opacity(0.6) : MobilePalette.cyan, fillAlpha: 0.06, lineWidth: 1.4)
            drawSeries(context: context, size: size, points: cpuPoints, start: start, end: end,
                       color: stale ? MobilePalette.secondary : MobilePalette.mint, fillAlpha: 0.14, lineWidth: 1.8)
        }
        .accessibilityHidden(true)
    }

    private func drawSeries(
        context: GraphicsContext,
        size: CGSize,
        points: [SnapshotPoint],
        start: Date,
        end: Date,
        color: Color,
        fillAlpha: Double,
        lineWidth: CGFloat
    ) {
        let filtered = points.filter { $0.sampledAt >= start && $0.sampledAt <= end && ($0.value?.isFinite == true) }
        guard !filtered.isEmpty else { return }
        let span = max(1, end.timeIntervalSince(start))

        var coords: [CGPoint] = []
        for pt in filtered {
            guard let val = pt.value else { continue }
            let x = CGFloat(pt.sampledAt.timeIntervalSince(start) / span) * size.width
            let y = 2 + max(0, size.height - 4) * CGFloat(1.0 - min(100, max(0, val)) / 100.0)
            coords.append(CGPoint(x: x, y: y))
        }
        guard let first = coords.first, let last = coords.last else { return }

        if coords.count == 1 {
            context.fill(Path(ellipseIn: CGRect(x: first.x - 2, y: first.y - 2, width: 4, height: 4)), with: .color(color))
            return
        }

        var line = Path()
        line.move(to: first)
        for c in coords.dropFirst() {
            line.addLine(to: c)
        }

        if fillAlpha > 0 {
            var area = line
            area.addLine(to: CGPoint(x: last.x, y: size.height))
            area.addLine(to: CGPoint(x: first.x, y: size.height))
            area.closeSubpath()
            context.fill(area, with: .color(color.opacity(fillAlpha)))
        }
        context.stroke(line, with: .color(color), style: StrokeStyle(lineWidth: lineWidth, lineCap: .round, lineJoin: .round))
    }
}
