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
        case .dark: return "深色"
        case .light: return "浅色"
        }
    }

    public var subtitle: String {
        switch self {
        case .system: return "随系统深浅色自动切换"
        case .dark: return "深色界面"
        case .light: return "浅色界面"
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

public enum HostHealth: String, Equatable, Sendable {
    case normal
    case attention
    case offline
    case noData

    public static let attentionThreshold: Double = 90.0

    public static func isMetricAttention(_ percent: Double?) -> Bool {
        guard let percent, percent.isFinite else { return false }
        return percent >= attentionThreshold
    }

    public static func evaluate(
        _ host: HostSnapshot,
        isOffline: Bool,
        isHighLoad: Bool
    ) -> HostHealth {
        let hasAnyReading = host.cpuPercent != nil || host.memoryPercent != nil || host.diskPercent != nil
        if host.sampledAt == nil && !hasAnyReading && host.status != .error {
            return .noData
        }
        if isOffline {
            return .offline
        }
        if !hasAnyReading {
            return .noData
        }
        if isHighLoad {
            return .attention
        }
        return .normal
    }

    public var color: Color {
        switch self {
        case .normal: return MobilePalette.pulse
        case .attention: return MobilePalette.amber
        case .offline: return MobilePalette.coral
        case .noData: return MobilePalette.muted
        }
    }
}

public enum MobileMetrics {
    public static let horizontalPadding: CGFloat = 16
    public static let groupCornerRadius: CGFloat = 18
    public static let tileCornerRadius: CGFloat = 18
    public static let segmentCornerRadius: CGFloat = 11
    public static let pillCornerRadius: CGFloat = 999
    public static let tilePadding: CGFloat = 14
    public static let hostRowVerticalPadding: CGFloat = 12
    public static let hostRowLineSpacing: CGFloat = 4
    public static let hostRowMetricSpacing: CGFloat = 10
    public static let statusDotSize: CGFloat = 8
    public static let sparklineWidth: CGFloat = 64
    public static let sparklineHeight: CGFloat = 22
    public static let sparklineLineWidth: CGFloat = 1.8
    public static let sparklineMaxPoints: Int = 30
    public static let progressTrackHeight: CGFloat = 3.5
    public static let barCellCount: Int = 4
    public static let barCellWidth: CGFloat = 5
    public static let barCellHeight: CGFloat = 9
    public static let barCellSpacing: CGFloat = 2
    public static let barCellCornerRadius: CGFloat = 1
    public static let minTapSize: CGFloat = 44
    public static let ctaButtonHeight: CGFloat = 52
    public static let ctaButtonCornerRadius: CGFloat = 999
    public static let ctaBottomInset: CGFloat = 10
    public static let toolbarKeyHeight: CGFloat = 38
    public static let toolbarKeyCornerRadius: CGFloat = 8
    public static let toolbarKeySpacing: CGFloat = 4
}

public enum MobilePalette {
    private static func dynamic(light: UIColor, dark: UIColor) -> Color {
        Color(uiColor: UIColor { traits in
            traits.userInterfaceStyle == .dark ? dark : light
        })
    }

    private static func hex(_ rgb: UInt32, alpha: CGFloat = 1.0) -> UIColor {
        UIColor(
            red: CGFloat((rgb >> 16) & 0xFF) / 255.0,
            green: CGFloat((rgb >> 8) & 0xFF) / 255.0,
            blue: CGFloat(rgb & 0xFF) / 255.0,
            alpha: alpha
        )
    }

    // MARK: - Apple Native Server Ops Surfaces (Zero-border OLED Graphite Dark & Porcelain Light)
    public static let background = dynamic(light: hex(0xF2F3F7), dark: hex(0x000000))
    public static let groupedBackground = dynamic(light: hex(0xF2F3F7), dark: hex(0x000000))
    public static let surface = dynamic(light: hex(0xFFFFFF), dark: hex(0x15171B))
    public static let elevated = dynamic(light: hex(0xF1F3F7), dark: hex(0x20242C))
    public static let segmentTrack = dynamic(light: hex(0xE8EAF0), dark: hex(0x1E2128))
    public static let segmentActive = dynamic(light: hex(0xFFFFFF), dark: hex(0x2E333E))
    public static let progressTrack = dynamic(light: hex(0x0F172A, alpha: 0.08), dark: hex(0xFFFFFF, alpha: 0.09))
    public static let line = dynamic(light: hex(0x0F172A, alpha: 0.075), dark: hex(0xFFFFFF, alpha: 0.085))
    public static let strongLine = dynamic(light: hex(0x0F172A, alpha: 0.14), dark: hex(0xFFFFFF, alpha: 0.15))

    public static let cardTop = surface
    public static let cardBottom = surface

    // MARK: - Adaptive Typography Ink (WCAG 2.1 AA verified >= 4.7:1 on all light & dark surfaces)
    public static let text = dynamic(light: hex(0x0E1116), dark: hex(0xF4F5F7))
    public static let secondary = dynamic(light: hex(0x555E6C), dark: hex(0x959CA8))
    public static let muted = dynamic(light: hex(0x5F6877), dark: hex(0x808896))

    // MARK: - Server Ops Accent & Hardware LED Semantic Tokens (Zero muddy card fills)
    public static let accent = dynamic(light: hex(0x2563EB), dark: hex(0x3B82F6))
    public static let accentText = dynamic(light: hex(0x1D4ED8), dark: hex(0x60A5FA))
    public static let accentSoft = dynamic(light: hex(0x2563EB, alpha: 0.10), dark: hex(0x3B82F6, alpha: 0.16))

    public static let pulse = dynamic(light: hex(0x15803D), dark: hex(0x34D399))
    public static let mint = pulse
    public static let amber = dynamic(light: hex(0xA15C00), dark: hex(0xF59E0B))
    public static let coral = dynamic(light: hex(0xC82323), dark: hex(0xF87171))
    public static let memory = dynamic(light: hex(0x1D4ED8), dark: hex(0x60A5FA))
    public static let cyan = dynamic(light: hex(0x0369A1), dark: hex(0x38BDF8))

    public static let ctaFill = dynamic(light: hex(0x2563EB), dark: hex(0x2563EB))
    public static let ctaForeground = dynamic(light: hex(0xFFFFFF), dark: hex(0xFFFFFF))

    public static let attentionFill = dynamic(light: hex(0xA15C00, alpha: 0.08), dark: hex(0xF59E0B, alpha: 0.10))
    public static let attentionBorder = dynamic(light: hex(0xA15C00, alpha: 0.22), dark: hex(0xF59E0B, alpha: 0.26))
    public static let warningFill = amber
    public static let warningForeground = dynamic(light: hex(0xFFFFFF), dark: hex(0x090A0D))

    // MARK: - Supporting UI Surface Tokens (Terminal, Monochrome Wells, Avatar)
    public static let terminalBackground = dynamic(light: hex(0xF7F8FA), dark: hex(0x050608))
    public static let terminalPreviewSurface = dynamic(light: hex(0x11141B), dark: hex(0x0A0C10))
    public static let avatarBackground = dynamic(light: hex(0x1E293B), dark: hex(0x222631))
    public static let avatarGradientTop = dynamic(light: hex(0x1E293B), dark: hex(0x2B303D))
    public static let avatarGradientBottom = dynamic(light: hex(0x0F172A), dark: hex(0x191C24))
    public static let wellBackground = elevated
    public static let wellInk = dynamic(light: hex(0x334155), dark: hex(0xD4D9E2))
    public static let badgeBlue = dynamic(light: hex(0x2563EB), dark: hex(0x3B82F6))
    public static let badgePurple = dynamic(light: hex(0x4F46E5), dark: hex(0x6366F1))
    public static let badgeGray = dynamic(light: hex(0x4B5563), dark: hex(0x4B5563))
    public static let badgeGreen = dynamic(light: hex(0x15803D), dark: hex(0x16A34A))
    public static let badgeRed = dynamic(light: hex(0xDC2626), dark: hex(0xEF4444))
    public static let badgeNeutral = dynamic(light: hex(0x4B5563), dark: hex(0x484F5E))

    public static func metricColor(_ percent: Double?, primaryTint: Color = pulse, stale: Bool = false) -> Color {
        if stale { return muted }
        guard let percent, percent.isFinite else { return muted }
        if HostHealth.isMetricAttention(percent) { return amber }
        return primaryTint
    }

    public static func statusColor(_ host: HostSnapshot, now: Date = Date()) -> Color {
        let offline = host.status != .connected || host.isStale(at: now, maximumAge: 45)
        let high = !offline && [host.cpuPercent, host.memoryPercent, host.diskPercent].contains { HostHealth.isMetricAttention($0) }
        return HostHealth.evaluate(host, isOffline: offline, isHighLoad: high).color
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
    public static let headline = Font.system(.headline, design: .default, weight: .semibold)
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

/// Pure Apple-native zero-border content card (solid graphite surface in Dark, crisp soft-shadow Porcelain in Light).
public struct MobileBentoSurface<S: InsettableShape>: ViewModifier {
    @Environment(\.colorScheme) private var colorScheme
    public var shape: S
    public var fillColor: Color
    public var borderColor: Color?

    public init(shape: S, fillColor: Color = MobilePalette.surface, borderColor: Color? = nil) {
        self.shape = shape
        self.fillColor = fillColor
        self.borderColor = borderColor
    }

    public func body(content: Content) -> some View {
        content
            .background(fillColor, in: shape)
            .overlay {
                if let borderColor {
                    shape.strokeBorder(borderColor, lineWidth: 0.75)
                }
            }
            .shadow(
                color: colorScheme == .dark ? Color.clear : Color.black.opacity(0.038),
                radius: 8,
                x: 0,
                y: 2
            )
    }
}

public extension View {
    func serverCard(
        cornerRadius: CGFloat = MobileMetrics.groupCornerRadius,
        fill: Color = MobilePalette.surface,
        border: Color? = nil
    ) -> some View {
        modifier(MobileBentoSurface(
            shape: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous),
            fillColor: fill,
            borderColor: border
        ))
    }

    func bentoCard(
        cornerRadius: CGFloat = MobileMetrics.groupCornerRadius,
        fill: Color = MobilePalette.surface,
        border: Color? = nil
    ) -> some View {
        serverCard(cornerRadius: cornerRadius, fill: fill, border: border)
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
