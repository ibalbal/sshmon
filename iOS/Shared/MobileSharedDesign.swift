import SwiftUI
import UIKit
import SSHMonShared

public enum MobileAppearanceMode: String, CaseIterable, Identifiable, Sendable {
    case system = "system"
    case dark = "dark"
    case light = "light"

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .system: return "跟随系统"
        case .dark: return "精密深色"
        case .light: return "石英浅色"
        }
    }

    public var subtitle: String {
        switch self {
        case .system: return "随 iOS 深浅色外观自动切换"
        case .dark: return "黑曜石底盘与电光青柠脉冲"
        case .light: return "石英白卡片与高对比森林绿读数"
        }
    }

    public var colorScheme: ColorScheme? {
        switch self {
        case .system: return nil
        case .dark: return .dark
        case .light: return .light
        }
    }
}

public enum MobilePalette {
    private static func dynamic(dark: UIColor, light: UIColor) -> Color {
        Color(uiColor: UIColor { traits in
            traits.userInterfaceStyle == .dark ? dark : light
        })
    }

    // MARK: - Adaptive Surfaces (Obsidian Dark & Quartz Light)
    public static let background = dynamic(
        dark: UIColor(red: 0.043, green: 0.051, blue: 0.061, alpha: 1.0),   // #0B0D10
        light: UIColor(red: 0.949, green: 0.957, blue: 0.971, alpha: 1.0)   // #F2F4F8
    )

    public static let surface = dynamic(
        dark: UIColor(red: 0.094, green: 0.108, blue: 0.128, alpha: 1.0),   // #181C21
        light: UIColor(red: 1.000, green: 1.000, blue: 1.000, alpha: 1.0)   // #FFFFFF
    )

    public static let cardTop = dynamic(
        dark: UIColor(red: 0.114, green: 0.129, blue: 0.153, alpha: 1.0),
        light: UIColor(red: 1.000, green: 1.000, blue: 1.000, alpha: 1.0)
    )

    public static let cardBottom = dynamic(
        dark: UIColor(red: 0.082, green: 0.094, blue: 0.112, alpha: 1.0),
        light: UIColor(red: 0.982, green: 0.986, blue: 0.994, alpha: 1.0)
    )

    public static let elevated = dynamic(
        dark: UIColor(red: 0.153, green: 0.173, blue: 0.204, alpha: 1.0),   // #272C34
        light: UIColor(red: 0.922, green: 0.933, blue: 0.953, alpha: 1.0)   // #EBEEF3
    )

    public static let line = dynamic(
        dark: UIColor(white: 1.0, alpha: 0.08),
        light: UIColor(red: 0.08, green: 0.12, blue: 0.18, alpha: 0.08)
    )

    public static let strongLine = dynamic(
        dark: UIColor(white: 1.0, alpha: 0.15),
        light: UIColor(red: 0.08, green: 0.12, blue: 0.18, alpha: 0.15)
    )

    // MARK: - Adaptive Typography Ink
    public static let text = dynamic(
        dark: UIColor(red: 0.949, green: 0.969, blue: 0.961, alpha: 1.0),
        light: UIColor(red: 0.063, green: 0.082, blue: 0.106, alpha: 1.0)
    )

    public static let secondary = dynamic(
        dark: UIColor(red: 0.596, green: 0.651, blue: 0.702, alpha: 1.0),
        light: UIColor(red: 0.345, green: 0.396, blue: 0.455, alpha: 1.0)
    )

    public static let muted = dynamic(
        dark: UIColor(red: 0.392, green: 0.439, blue: 0.490, alpha: 1.0),
        light: UIColor(red: 0.533, green: 0.584, blue: 0.643, alpha: 1.0)
    )

    // MARK: - Signature Watch Instrument A Accents (Contrast-Calibrated for Light & Dark)
    /// Signature Instrument Pulse: Electric Lime (#C7F06B) in Dark, Deep Botanical Emerald (#1E7A38) in Light
    public static let pulse = dynamic(
        dark: UIColor(red: 0.780, green: 0.941, blue: 0.420, alpha: 1.0),
        light: UIColor(red: 0.118, green: 0.478, blue: 0.220, alpha: 1.0)
    )

    public static let mint = dynamic(
        dark: UIColor(red: 0.451, green: 0.878, blue: 0.659, alpha: 1.0),
        light: UIColor(red: 0.086, green: 0.533, blue: 0.322, alpha: 1.0)
    )

    public static let cyan = dynamic(
        dark: UIColor(red: 0.502, green: 0.812, blue: 0.859, alpha: 1.0),
        light: UIColor(red: 0.055, green: 0.459, blue: 0.569, alpha: 1.0)
    )

    public static let amber = dynamic(
        dark: UIColor(red: 1.000, green: 0.722, blue: 0.259, alpha: 1.0),
        light: UIColor(red: 0.796, green: 0.420, blue: 0.020, alpha: 1.0)
    )

    public static let coral = dynamic(
        dark: UIColor(red: 0.980, green: 0.412, blue: 0.412, alpha: 1.0),
        light: UIColor(red: 0.847, green: 0.192, blue: 0.216, alpha: 1.0)
    )

    public static let ctaFill = dynamic(
        dark: UIColor(red: 0.780, green: 0.941, blue: 0.420, alpha: 1.0),
        light: UIColor(red: 0.082, green: 0.106, blue: 0.137, alpha: 1.0)
    )

    public static let ctaForeground = dynamic(
        dark: UIColor(red: 0.043, green: 0.055, blue: 0.051, alpha: 1.0),
        light: UIColor(red: 0.980, green: 0.988, blue: 0.984, alpha: 1.0)
    )

    public static let warningFill = dynamic(
        dark: UIColor(red: 1.000, green: 0.722, blue: 0.259, alpha: 1.0),
        light: UIColor(red: 0.855, green: 0.467, blue: 0.024, alpha: 1.0)
    )

    public static let warningForeground = dynamic(
        dark: UIColor(red: 0.055, green: 0.047, blue: 0.031, alpha: 1.0),
        light: UIColor.white
    )

    public static func metricColor(_ percent: Double?, primaryTint: Color = pulse, stale: Bool = false) -> Color {
        if stale { return secondary }
        guard let percent else { return secondary }
        if percent >= 90 { return coral }
        if percent >= 82 { return amber }
        return primaryTint
    }

    public static func statusColor(_ host: HostSnapshot, now: Date = Date()) -> Color {
        switch host.status {
        case .connected:
            if host.isStale(at: now, maximumAge: 45) { return amber }
            let high = [host.cpuPercent, host.memoryPercent, host.diskPercent].contains { ($0 ?? 0) >= 85 }
            return high ? amber : mint
        case .connecting:
            return cyan
        case .disconnected:
            return muted
        case .error:
            return coral
        }
    }
}

// MARK: - Semantic Dynamic Type Typography Tokens (`Font.TextStyle` + `relativeTo:`)

public enum MobileType {
    public static func scaled(
        _ size: CGFloat,
        relativeTo textStyle: Font.TextStyle,
        weight: Font.Weight = .regular,
        design: Font.Design = .default
    ) -> Font {
        if design == .monospaced {
            return Font.custom("Menlo", size: size, relativeTo: textStyle).weight(weight)
        }
        return Font.system(textStyle, design: design, weight: weight)
    }

    // Display & Numeric Instrument Readouts
    public static let heroMetric = Font.system(.largeTitle, design: .rounded, weight: .bold)
    public static let spotlightMetric = Font.system(.title, design: .rounded, weight: .bold)
    public static let tileMetric = Font.system(.title2, design: .rounded, weight: .bold)
    public static let cardMetric = Font.system(.title3, design: .rounded, weight: .bold)

    // Titles & Headings
    public static let pageTitle = Font.system(.title2, design: .default, weight: .bold)
    public static let title3 = Font.system(.title3, design: .default, weight: .bold)
    public static let headline = Font.system(.headline, design: .default, weight: .bold)
    public static let cardTitle = Font.system(.callout, design: .default, weight: .semibold)
    public static let rowTitle = Font.system(.subheadline, design: .default, weight: .medium)

    // Body & Supporting Copy
    public static let body = Font.system(.body, design: .default, weight: .regular)
    public static let bodyStrong = Font.system(.body, design: .default, weight: .semibold)
    public static let callout = Font.system(.callout, design: .default, weight: .medium)
    public static let subheadline = Font.system(.subheadline, design: .default, weight: .regular)
    public static let subheadlineStrong = Font.system(.subheadline, design: .default, weight: .semibold)
    public static let footnote = Font.system(.footnote, design: .default, weight: .regular)
    public static let footnoteMedium = Font.system(.footnote, design: .default, weight: .medium)
    public static let footnoteStrong = Font.system(.footnote, design: .default, weight: .semibold)
    public static let footnoteBold = Font.system(.footnote, design: .default, weight: .bold)

    // Captions & Micro Badges
    public static let caption = Font.system(.caption, design: .default, weight: .regular)
    public static let captionMedium = Font.system(.caption, design: .default, weight: .medium)
    public static let captionStrong = Font.system(.caption, design: .default, weight: .semibold)
    public static let captionBold = Font.system(.caption, design: .default, weight: .bold)
    public static let badge = Font.system(.caption2, design: .rounded, weight: .bold)
    public static let micro = Font.system(.caption2, design: .default, weight: .semibold)

    // Monospaced Technical Readouts (scaled relative to `Font.TextStyle`)
    public static let monoHeadline = Font.system(.callout, design: .monospaced, weight: .bold)
    public static let monoSubheadline = Font.system(.subheadline, design: .monospaced, weight: .semibold)
    public static let monoFootnote = Font.system(.footnote, design: .monospaced, weight: .medium)
    public static let monoFootnoteStrong = Font.system(.footnote, design: .monospaced, weight: .semibold)
    public static let monoCaption = Font.system(.caption, design: .monospaced, weight: .medium)
    public static let monoCaptionStrong = Font.system(.caption, design: .monospaced, weight: .semibold)
    public static let monoMicro = scaled(10, relativeTo: .caption2, weight: .medium, design: .monospaced)
}

public enum MobileFormat {
    public static func percent(_ value: Double?, decimals: Int = 0) -> String {
        guard let value, value.isFinite else { return "—" }
        return String(format: "%.\(decimals)f%%", value)
    }

    public static func numberPart(_ value: Double?, decimals: Int = 1) -> String {
        guard let value, value.isFinite else { return "—" }
        return String(format: "%.\(decimals)f", value)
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

    public static func bytes(_ count: UInt64?, compact: Bool = false) -> String {
        guard let count else { return "—" }
        var v = Double(count)
        let units = compact ? ["B", "K", "M", "G", "T"] : ["B", "KiB", "MiB", "GiB", "TiB"]
        var idx = 0
        while v >= 1024 && idx < units.count - 1 {
            v /= 1024
            idx += 1
        }
        if idx == 0 { return String(format: "%.0f %@", v, units[idx]) }
        return String(format: v >= 100 ? "%.0f %@" : "%.1f %@", v, units[idx])
    }

    public static func temperature(_ celsius: Double?) -> String {
        guard let celsius, celsius.isFinite else { return "—" }
        return String(format: "%.0f°C", celsius)
    }

    public static func uptime(_ seconds: Double?) -> String {
        guard let seconds, seconds > 0 else { return "—" }
        let total = Int(seconds)
        let days = total / 86_400
        let hours = (total % 86_400) / 3_600
        let mins = (total % 3_600) / 60
        if days > 0 { return "Up \(days)d \(hours)h" }
        if hours > 0 { return "Up \(hours)h \(mins)m" }
        return "Up \(max(1, mins))m"
    }

    public static func clockTime(_ date: Date?) -> String {
        guard let date else { return "未采样" }
        return date.formatted(.dateTime.hour(.twoDigits(amPM: .omitted)).minute(.twoDigits).second(.twoDigits))
    }

    public static func shortTime(_ date: Date?) -> String {
        guard let date else { return "—" }
        return date.formatted(.dateTime.hour(.twoDigits(amPM: .omitted)).minute(.twoDigits))
    }

    public static func relativeAge(_ date: Date?, now: Date = Date()) -> String {
        guard let date else { return "未采样" }
        let delta = max(0, Int(now.timeIntervalSince(date)))
        if delta < 5 { return "刚刚" }
        if delta < 60 { return "\(delta)s 前" }
        if delta < 3600 { return "\(delta / 60)m 前" }
        return shortTime(date)
    }
}

// MARK: - Signature Watch Instrument A Triple-Slash Mark

public struct MobileSlashMark: View {
    public var color: Color = MobilePalette.pulse

    public init(color: Color = MobilePalette.pulse) {
        self.color = color
    }

    public var body: some View {
        Canvas { context, size in
            let strokeW = max(1.6, size.width * 0.13)
            for idx in 0..<3 {
                var path = Path()
                let x = CGFloat(idx) * size.width / 3.0
                path.move(to: CGPoint(x: x + 0.8, y: size.height - 1))
                path.addLine(to: CGPoint(x: x + size.width * 0.24, y: 1))
                context.stroke(path, with: .color(color), style: StrokeStyle(lineWidth: strokeW, lineCap: .round))
            }
        }
        .accessibilityHidden(true)
    }
}

// MARK: - Atmospheric Canvas & Specular Bento Glass Surface

public struct MobileAmbientCanvas: View {
    @Environment(\.colorScheme) private var colorScheme
    public var ambientTint: Color?

    public init(ambientTint: Color? = nil) {
        self.ambientTint = ambientTint
    }

    public var body: some View {
        ZStack(alignment: .top) {
            MobilePalette.background.ignoresSafeArea()
            if let ambientTint {
                RadialGradient(
                    colors: [
                        ambientTint.opacity(colorScheme == .dark ? 0.11 : 0.08),
                        Color.clear,
                    ],
                    center: .top,
                    startRadius: 8,
                    endRadius: 280
                )
                .frame(height: 300)
                .ignoresSafeArea()
                .allowsHitTesting(false)
            }
        }
    }
}

public struct MobileGlassCard<Content: View>: View {
    @Environment(\.colorScheme) private var colorScheme
    public var cornerRadius: CGFloat
    public var tintGlow: Color?
    public var padding: CGFloat
    @ViewBuilder public let content: () -> Content

    public init(
        cornerRadius: CGFloat = 18,
        tintGlow: Color? = nil,
        padding: CGFloat = 14,
        @ViewBuilder content: @escaping () -> Content
    ) {
        self.cornerRadius = cornerRadius
        self.tintGlow = tintGlow
        self.padding = padding
        self.content = content
    }

    public var body: some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        content()
            .padding(padding)
            .background {
                ZStack {
                    LinearGradient(
                        colors: [MobilePalette.cardTop, MobilePalette.cardBottom],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                    if let tintGlow {
                        LinearGradient(
                            colors: [
                                tintGlow.opacity(colorScheme == .dark ? 0.13 : 0.09),
                                Color.clear,
                            ],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                    }
                }
                .clipShape(shape)
            }
            .overlay {
                shape.strokeBorder(
                    LinearGradient(
                        colors: borderColors,
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    ),
                    lineWidth: 1
                )
            }
            .shadow(
                color: Color.black.opacity(colorScheme == .dark ? 0.22 : 0.045),
                radius: colorScheme == .dark ? 10 : 8,
                x: 0,
                y: colorScheme == .dark ? 4 : 3
            )
    }

    private var borderColors: [Color] {
        if let tintGlow {
            return [
                tintGlow.opacity(colorScheme == .dark ? 0.45 : 0.38),
                tintGlow.opacity(colorScheme == .dark ? 0.14 : 0.12),
            ]
        }
        if colorScheme == .dark {
            return [Color.white.opacity(0.14), Color.white.opacity(0.04)]
        } else {
            return [Color.black.opacity(0.075), Color.black.opacity(0.04)]
        }
    }
}

public struct MobileBentoHeader: View {
    public let icon: String
    public let title: String
    public var trailing: String?

    public init(icon: String, title: String, trailing: String? = nil) {
        self.icon = icon
        self.title = title
        self.trailing = trailing
    }

    public var body: some View {
        HStack(spacing: 5) {
            Image(systemName: icon)
                .font(MobileType.micro)
            Text(title)
                .font(MobileType.captionStrong)
                .tracking(0.4)
            if let trailing {
                Spacer(minLength: 4)
                Text(trailing)
                    .font(MobileType.monoMicro)
                    .foregroundStyle(MobilePalette.muted)
            }
        }
        .foregroundStyle(MobilePalette.secondary)
    }
}

// MARK: - Calibrated 10-Tick Instrument Rail (Watch Instrument A)

public struct MobileGaugeRail: View {
    @Environment(\.colorScheme) private var colorScheme
    public let value: Double?
    public var tint: Color = MobilePalette.pulse
    public var showTicks: Bool = false
    public var showKnob: Bool = false

    public init(value: Double?, tint: Color = MobilePalette.pulse, showTicks: Bool = false, showKnob: Bool = false) {
        self.value = value
        self.tint = tint
        self.showTicks = showTicks
        self.showKnob = showKnob
    }

    public var body: some View {
        Canvas { context, size in
            let midY = showTicks ? size.height * 0.74 : size.height * 0.5
            let inset: CGFloat = showKnob ? 4 : 2
            let usableW = max(2, size.width - inset * 2)

            if showTicks {
                var ticks = Path()
                for i in 0...10 {
                    let x = inset + usableW * CGFloat(i) / 10.0
                    let h: CGFloat = (i % 5 == 0) ? size.height * 0.34 : size.height * 0.20
                    ticks.move(to: CGPoint(x: x, y: 0))
                    ticks.addLine(to: CGPoint(x: x, y: h))
                }
                let tickInk = colorScheme == .dark ? Color.white.opacity(0.22) : Color.black.opacity(0.18)
                context.stroke(ticks, with: .color(tickInk), lineWidth: 0.75)
            }

            var track = Path()
            track.move(to: CGPoint(x: inset, y: midY))
            track.addLine(to: CGPoint(x: size.width - inset, y: midY))
            let trackInk = colorScheme == .dark ? Color.white.opacity(0.12) : Color.black.opacity(0.09)
            context.stroke(track, with: .color(trackInk), style: StrokeStyle(lineWidth: 2.8, lineCap: .round))

            guard let value, value.isFinite else { return }
            let clamped = min(100, max(0, value))
            let endX = inset + usableW * CGFloat(clamped / 100.0)

            var fill = Path()
            fill.move(to: CGPoint(x: inset, y: midY))
            fill.addLine(to: CGPoint(x: endX, y: midY))
            context.stroke(fill, with: .color(tint), style: StrokeStyle(lineWidth: 2.8, lineCap: .round))

            if showKnob {
                let knobRect = CGRect(x: endX - 3.5, y: midY - 3.5, width: 7, height: 7)
                context.fill(Path(ellipseIn: knobRect), with: .color(MobilePalette.surface))
                context.stroke(Path(ellipseIn: knobRect), with: .color(tint), lineWidth: 1.8)
            }
        }
        .accessibilityHidden(true)
    }
}

// MARK: - Catmull-Rom Spline Sparklines (Apple Stocks / Weather Curve Quality)

public enum MobileSpline {
    public static func build(
        coords: [CGPoint],
        canvasHeight: CGFloat
    ) -> (line: Path, area: Path, last: CGPoint)? {
        guard let first = coords.first, let last = coords.last else { return nil }
        if coords.count == 1 {
            let p = Path(ellipseIn: CGRect(x: first.x - 2, y: first.y - 2, width: 4, height: 4))
            return (p, Path(), first)
        }
        var line = Path()
        line.move(to: first)
        for i in 0..<(coords.count - 1) {
            let p0 = coords[max(0, i - 1)]
            let p1 = coords[i]
            let p2 = coords[i + 1]
            let p3 = coords[min(coords.count - 1, i + 2)]
            let cp1 = CGPoint(x: p1.x + (p2.x - p0.x) / 6.0, y: p1.y + (p2.y - p0.y) / 6.0)
            let cp2 = CGPoint(x: p2.x - (p3.x - p1.x) / 6.0, y: p2.y - (p3.y - p1.y) / 6.0)
            line.addCurve(to: p2, control1: cp1, control2: cp2)
        }
        var area = line
        area.addLine(to: CGPoint(x: last.x, y: canvasHeight))
        area.addLine(to: CGPoint(x: first.x, y: canvasHeight))
        area.closeSubpath()
        return (line, area, last)
    }
}

/// Auto-ranging smooth waveform for Apple Stocks-style Fleet Ticker Cards.
public struct MobileStocksWaveform: View {
    @Environment(\.colorScheme) private var colorScheme
    public let points: [SnapshotPoint]
    public var color: Color = MobilePalette.mint
    public var showEndDot: Bool = true

    public init(points: [SnapshotPoint], color: Color = MobilePalette.mint, showEndDot: Bool = true) {
        self.points = points
        self.color = color
        self.showEndDot = showEndDot
    }

    public var body: some View {
        Canvas { context, size in
            let valid = points.compactMap { pt -> Double? in
                guard let v = pt.value, v.isFinite else { return nil }
                return v
            }
            guard valid.count >= 2 else {
                // Subtle baseline when waiting for second sample
                let midY = size.height * 0.55
                var base = Path()
                base.move(to: CGPoint(x: 2, y: midY))
                base.addLine(to: CGPoint(x: size.width - 2, y: midY))
                context.stroke(base, with: .color(MobilePalette.line), style: StrokeStyle(lineWidth: 1.2, dash: [3, 3]))
                return
            }

            let rawMin = valid.min() ?? 0
            let rawMax = valid.max() ?? 100
            let minV = max(0, rawMin - 8)
            let maxV = min(100, max(minV + 18, rawMax + 8))
            let span = max(5, maxV - minV)

            let topPad: CGFloat = 3.5
            let botPad: CGFloat = 2.5
            let usableH = max(2, size.height - topPad - botPad)
            let usableW = max(2, size.width - (showEndDot ? 5 : 2))

            let coords: [CGPoint] = valid.enumerated().map { idx, val in
                let x = 1 + usableW * CGFloat(idx) / CGFloat(valid.count - 1)
                let norm = min(1.0, max(0.0, (val - minV) / span))
                let y = topPad + usableH * CGFloat(1.0 - norm)
                return CGPoint(x: x, y: y)
            }

            guard let built = MobileSpline.build(coords: coords, canvasHeight: size.height) else { return }

            let fillTopAlpha = colorScheme == .dark ? 0.25 : 0.16
            context.fill(
                built.area,
                with: .linearGradient(
                    Gradient(colors: [color.opacity(fillTopAlpha), color.opacity(0.0)]),
                    startPoint: CGPoint(x: 0, y: 0),
                    endPoint: CGPoint(x: 0, y: size.height)
                )
            )
            context.stroke(
                built.line,
                with: .color(color),
                style: StrokeStyle(lineWidth: 1.75, lineCap: .round, lineJoin: .round)
            )

            if showEndDot {
                let dotRect = CGRect(x: built.last.x - 2.3, y: built.last.y - 2.3, width: 4.6, height: 4.6)
                context.fill(Path(ellipseIn: dotRect), with: .color(color))
            }
        }
        .accessibilityHidden(true)
    }
}

/// Dual-series 0–100% smooth spline chart (CPU solid + gradient area, Memory dashed secondary) for Detail & Widgets.
public struct MobileDualSparkline: View {
    @Environment(\.colorScheme) private var colorScheme
    public let cpuPoints: [SnapshotPoint]
    public let memoryPoints: [SnapshotPoint]
    public var windowSeconds: TimeInterval = 60
    public var stale: Bool = false
    public var cpuTint: Color? = nil

    public init(
        cpuPoints: [SnapshotPoint],
        memoryPoints: [SnapshotPoint] = [],
        windowSeconds: TimeInterval = 60,
        stale: Bool = false,
        cpuTint: Color? = nil
    ) {
        self.cpuPoints = cpuPoints
        self.memoryPoints = memoryPoints
        self.windowSeconds = windowSeconds
        self.stale = stale
        self.cpuTint = cpuTint
    }

    public var body: some View {
        Canvas { context, size in
            let gridInk = colorScheme == .dark ? Color.white.opacity(0.07) : Color.black.opacity(0.065)
            for frac in [0.0, 0.5, 1.0] {
                let y = 4 + max(0, size.height - 8) * CGFloat(frac)
                var grid = Path()
                grid.move(to: CGPoint(x: 0, y: y))
                grid.addLine(to: CGPoint(x: size.width, y: y))
                context.stroke(grid, with: .color(gridInk), style: StrokeStyle(lineWidth: 0.6, dash: [3, 3]))
            }

            let allDates = (cpuPoints + memoryPoints).map(\.sampledAt)
            guard let end = allDates.max() else { return }
            let start = end.addingTimeInterval(-windowSeconds)

            let memColor = stale ? MobilePalette.secondary.opacity(0.55) : MobilePalette.cyan.opacity(0.85)
            let primaryCPUColor = stale ? MobilePalette.secondary : (cpuTint ?? MobilePalette.pulse)

            drawSeries(
                context: context,
                size: size,
                points: memoryPoints,
                start: start,
                end: end,
                color: memColor,
                fillAlpha: 0.0,
                lineWidth: 1.4,
                dashed: true,
                showEndDot: false
            )
            drawSeries(
                context: context,
                size: size,
                points: cpuPoints,
                start: start,
                end: end,
                color: primaryCPUColor,
                fillAlpha: colorScheme == .dark ? 0.26 : 0.16,
                lineWidth: 2.1,
                dashed: false,
                showEndDot: true
            )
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
        lineWidth: CGFloat,
        dashed: Bool,
        showEndDot: Bool
    ) {
        let filtered = points.filter { $0.sampledAt >= start && $0.sampledAt <= end && ($0.value?.isFinite == true) }
        guard !filtered.isEmpty else { return }
        let span = max(1, end.timeIntervalSince(start))
        let usableW = max(2, size.width - 4)

        var coords: [CGPoint] = []
        for pt in filtered {
            guard let val = pt.value else { continue }
            let x = 1 + CGFloat(pt.sampledAt.timeIntervalSince(start) / span) * usableW
            let y = 4 + max(0, size.height - 8) * CGFloat(1.0 - min(100, max(0, val)) / 100.0)
            coords.append(CGPoint(x: x, y: y))
        }

        guard let built = MobileSpline.build(coords: coords, canvasHeight: size.height) else { return }
        if coords.count == 1 {
            context.fill(built.line, with: .color(color))
            return
        }

        if fillAlpha > 0 {
            context.fill(
                built.area,
                with: .linearGradient(
                    Gradient(colors: [color.opacity(fillAlpha), color.opacity(0.0)]),
                    startPoint: CGPoint(x: 0, y: 0),
                    endPoint: CGPoint(x: 0, y: size.height)
                )
            )
        }

        let stroke = dashed
            ? StrokeStyle(lineWidth: lineWidth, lineCap: .round, lineJoin: .round, dash: [4, 3])
            : StrokeStyle(lineWidth: lineWidth, lineCap: .round, lineJoin: .round)
        context.stroke(built.line, with: .color(color), style: stroke)

        if showEndDot {
            let dot = CGRect(x: built.last.x - 2.8, y: built.last.y - 2.8, width: 5.6, height: 5.6)
            context.fill(Path(ellipseIn: dot), with: .color(color))
        }
    }
}
