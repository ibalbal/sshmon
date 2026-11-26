import SwiftUI
import WidgetKit

struct MetricBarTile: View {
    @Environment(\.widgetRenderingMode) private var renderingMode
    @Environment(\.colorScheme) private var colorScheme
    let label: String
    let value: Double?
    let kind: MetricKind
    var stale: Bool = false
    var compact: Bool = false

    var body: some View {
        let theme = OpsWidgetTheme(renderingMode: renderingMode, colorScheme: colorScheme)
        let isWarning = (value ?? 0) >= WidgetHostHealth.highLoadThreshold
        let accentMetric = !stale && (kind == .cpu || isWarning)
        VStack(alignment: .leading, spacing: compact ? 2 : 3) {
            Text(label)
                .font(.system(size: compact ? 10 : 10.5, weight: .medium))
                .foregroundStyle(.secondary)
                .lineLimit(1)
            Text(WidgetMetricFormatter.percent(value))
                .font(.system(size: compact ? 19 : 21, weight: .bold, design: .rounded))
                .monospacedDigit()
                .contentTransition(.numericText())
                .minimumScaleFactor(0.72)
                .lineLimit(1)
                .foregroundStyle(theme.valueForeground(for: kind, value: value, stale: stale))
                .widgetAccentable(accentMetric)
            UtilizationBar(value: value, kind: kind, stale: stale, height: compact ? 3.4 : 4.0)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }
}
