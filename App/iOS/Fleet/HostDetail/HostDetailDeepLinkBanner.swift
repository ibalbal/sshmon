import SSHMonCore
import SwiftUI
import SSHMonShared

/// Push-alert deep-link banner shown at the top of `MobileHostDetailView`.
struct HostDetailDeepLinkBanner: View {
    let banner: DeepLinkAlertPayload
    let onDismiss: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "bell.and.waves.left.and.right.fill")
                .foregroundStyle(MobilePalette.coral)
            VStack(alignment: .leading, spacing: 2) {
                Text("推送告警直达 · \(banner.metric.uppercased())")
                    .font(MobileType.footnoteStrong)
                    .foregroundStyle(MobilePalette.text)
                Text("点击底部「打开 SSH 终端」可立即介入处理")
                    .font(MobileType.caption)
                    .foregroundStyle(MobilePalette.secondary)
            }
            Spacer()
            Button {
                onDismiss()
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .foregroundStyle(MobilePalette.muted)
                    .frame(minWidth: MobileMetrics.minTapSize, minHeight: MobileMetrics.minTapSize)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .serverCard(fill: MobilePalette.surface, border: MobilePalette.coral.opacity(0.32))
    }
}
