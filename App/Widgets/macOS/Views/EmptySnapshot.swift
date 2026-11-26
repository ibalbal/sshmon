import SwiftUI
import WidgetKit

struct EmptySnapshot: View {
    @Environment(\.widgetRenderingMode) private var renderingMode
    @Environment(\.colorScheme) private var colorScheme
    let message: String

    var body: some View {
        let theme = OpsWidgetTheme(renderingMode: renderingMode, colorScheme: colorScheme)
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "waveform.path.ecg.rectangle")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(theme.mint)
                    .widgetAccentable()
                Text("服务器快照")
                    .font(.headline)
                    .lineLimit(1)
            }
            Text(message)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            Text("实时查看请打开悬浮面板")
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}
