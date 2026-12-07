import SwiftUI
import UIKit
import SSHMonShared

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
    public static let muted = dynamic(light: hex(0x5F6877), dark: hex(0x868F9E))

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
    /// Dark ink on `pulse` (`#34D399` dark = 10.30:1; `#15803D` light w/ white = 5.02:1).
    public static let onPulse = dynamic(light: hex(0xFFFFFF), dark: hex(0x090A0D))
    /// High-contrast opaque emerald CTA fill supporting white ink (5.02:1 in both appearances).
    public static let successFill = dynamic(light: hex(0x15803D), dark: hex(0x15803D))
    /// High-contrast opaque crimson CTA fill supporting white ink (5.64:1 in both appearances).
    public static let destructiveFill = dynamic(light: hex(0xC82323), dark: hex(0xC82323))
    public static let destructiveForeground = dynamic(light: hex(0xFFFFFF), dark: hex(0xFFFFFF))
    /// Subtle top inner hairline highlight for elevated cards and sheets.
    public static let cardHighlight = dynamic(light: hex(0xFFFFFF, alpha: 0.72), dark: hex(0xFFFFFF, alpha: 0.08))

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
    public static let badgePurple = dynamic(light: hex(0x4F46E5), dark: hex(0x818CF8))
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
