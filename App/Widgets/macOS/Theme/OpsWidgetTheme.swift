import SwiftUI
import WidgetKit

struct OpsWidgetTheme {
    let renderingMode: WidgetRenderingMode
    let colorScheme: ColorScheme

    var isFullColor: Bool { renderingMode == .fullColor }
    private var isDark: Bool { colorScheme == .dark }

    var mint: Color {
        guard isFullColor else { return .primary }
        return isDark ? Color(red: 0.22, green: 0.85, blue: 0.62) : Color(red: 0.06, green: 0.52, blue: 0.35)
    }

    var blue: Color {
        guard isFullColor else { return .primary.opacity(0.9) }
        return isDark ? Color(red: 0.34, green: 0.65, blue: 0.98) : Color(red: 0.12, green: 0.42, blue: 0.85)
    }

    var teal: Color {
        guard isFullColor else { return .primary.opacity(0.84) }
        return isDark ? Color(red: 0.36, green: 0.77, blue: 0.89) : Color(red: 0.09, green: 0.47, blue: 0.63)
    }

    var amber: Color {
        guard isFullColor else { return .primary }
        return isDark ? Color(red: 0.96, green: 0.64, blue: 0.08) : Color(red: 0.75, green: 0.41, blue: 0.02)
    }

    var coral: Color {
        guard isFullColor else { return .primary }
        return isDark ? Color(red: 0.97, green: 0.42, blue: 0.42) : Color(red: 0.78, green: 0.18, blue: 0.18)
    }

    var track: Color {
        guard isFullColor else { return .primary.opacity(0.16) }
        return isDark ? Color.white.opacity(0.10) : Color.black.opacity(0.08)
    }

    var hairline: Color {
        guard isFullColor else { return .primary.opacity(0.13) }
        return isDark ? Color.white.opacity(0.08) : Color.black.opacity(0.07)
    }

    var rowSurface: Color {
        guard isFullColor else { return .primary.opacity(0.06) }
        return isDark ? Color.white.opacity(0.045) : Color.black.opacity(0.035)
    }

    func healthColor(_ health: WidgetHostHealth) -> Color {
        guard isFullColor else {
            return health.isLive || health == .error ? .primary : .secondary
        }
        switch health {
        case .online: return mint
        case .highLoad, .connecting: return amber
        case .stale: return .secondary
        case .disconnected, .error: return coral
        }
    }

    func barTint(for kind: MetricKind, value: Double?, stale: Bool) -> Color {
        if stale {
            return isFullColor ? .secondary.opacity(0.55) : .primary.opacity(0.42)
        }
        guard let value, value.isFinite else {
            return isFullColor ? .secondary.opacity(0.4) : .primary.opacity(0.35)
        }
        if value >= WidgetHostHealth.highLoadThreshold { return amber }
        switch kind {
        case .cpu: return mint
        case .memory: return blue
        case .disk: return teal
        }
    }

    func valueForeground(for kind: MetricKind, value: Double?, stale: Bool, emphasizePrimary: Bool = true) -> Color {
        if stale {
            return isFullColor ? .secondary : .primary.opacity(0.62)
        }
        if let value, value.isFinite, value >= WidgetHostHealth.highLoadThreshold {
            return amber
        }
        if kind == .cpu && emphasizePrimary {
            return isFullColor ? mint : .primary
        }
        return .primary
    }

    @ViewBuilder
    var containerSurface: some View {
        if isFullColor {
            LinearGradient(
                colors: isDark
                    ? [Color(red: 0.105, green: 0.118, blue: 0.138), Color(red: 0.078, green: 0.086, blue: 0.102)]
                    : [Color(red: 0.988, green: 0.990, blue: 0.996), Color(red: 0.953, green: 0.961, blue: 0.976)],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
        } else {
            Color.clear
        }
    }
}
