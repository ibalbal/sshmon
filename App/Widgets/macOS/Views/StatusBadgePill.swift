import SwiftUI
import WidgetKit

struct StatusBadgePill: View {
    @Environment(\.widgetRenderingMode) private var renderingMode
    @Environment(\.colorScheme) private var colorScheme
    let text: String
    let health: WidgetHostHealth

    var body: some View {
        let theme = OpsWidgetTheme(renderingMode: renderingMode, colorScheme: colorScheme)
        let tint = theme.healthColor(health)
        let shouldAccent = health.isLive || health == .error
        Text(text)
            .font(.system(size: 10, weight: .semibold, design: .rounded))
            .lineLimit(1)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .foregroundStyle(theme.isFullColor ? tint : (shouldAccent ? .primary : .secondary))
            .background {
                Capsule()
                    .fill(theme.isFullColor ? tint.opacity(0.14) : Color.primary.opacity(shouldAccent ? 0.14 : 0.08))
            }
            .widgetAccentable(shouldAccent)
    }
}
