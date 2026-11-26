import SwiftUI
import WidgetKit

struct StatusIndicatorDot: View {
    @Environment(\.widgetRenderingMode) private var renderingMode
    @Environment(\.colorScheme) private var colorScheme
    let health: WidgetHostHealth
    var size: CGFloat = 7.5

    var body: some View {
        let theme = OpsWidgetTheme(renderingMode: renderingMode, colorScheme: colorScheme)
        let color = theme.healthColor(health)
        Group {
            switch health {
            case .online, .highLoad:
                ZStack {
                    if theme.isFullColor {
                        Circle()
                            .fill(color.opacity(0.24))
                            .frame(width: size + 4, height: size + 4)
                    }
                    Circle()
                        .fill(color)
                        .frame(width: size, height: size)
                }
                .widgetAccentable()
            case .connecting:
                Circle()
                    .strokeBorder(color, lineWidth: 1.6)
                    .frame(width: size, height: size)
                    .widgetAccentable()
            case .stale:
                Circle()
                    .strokeBorder(color.opacity(0.75), lineWidth: 1.4)
                    .frame(width: size, height: size)
            case .disconnected:
                ZStack {
                    Circle()
                        .strokeBorder(color.opacity(0.85), lineWidth: 1.4)
                    Capsule()
                        .fill(color.opacity(0.85))
                        .frame(width: size * 0.45, height: 1.3)
                }
                .frame(width: size, height: size)
            case .error:
                Image(systemName: "exclamationmark.circle.fill")
                    .font(.system(size: size + 2, weight: .bold))
                    .foregroundStyle(color)
                    .widgetAccentable(theme.isFullColor)
            }
        }
        .frame(width: size + 3, height: size + 3)
        .accessibilityHidden(true)
    }
}
