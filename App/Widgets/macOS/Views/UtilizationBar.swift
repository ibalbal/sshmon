import SwiftUI
import WidgetKit

struct UtilizationBar: View {
    @Environment(\.widgetRenderingMode) private var renderingMode
    @Environment(\.colorScheme) private var colorScheme
    let value: Double?
    let kind: MetricKind
    var stale: Bool = false
    var height: CGFloat = 3.8

    private var clampedFraction: CGFloat {
        guard let value, value.isFinite else { return 0 }
        return CGFloat(min(100, max(0, value)) / 100)
    }

    var body: some View {
        let theme = OpsWidgetTheme(renderingMode: renderingMode, colorScheme: colorScheme)
        let fill = theme.barTint(for: kind, value: value, stale: stale)
        GeometryReader { proxy in
            let totalWidth = max(0, proxy.size.width)
            let fillWidth = clampedFraction > 0 ? max(height, totalWidth * clampedFraction) : 0
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(theme.track)
                if fillWidth > 0 {
                    Capsule()
                        .fill(fill)
                        .frame(width: fillWidth)
                        .widgetAccentable(!stale)
                }
            }
        }
        .frame(height: height)
        .accessibilityHidden(true)
    }
}
