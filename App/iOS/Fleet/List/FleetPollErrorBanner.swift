import SwiftUI
import SSHMonShared

/// Poll error banner shown at the top of `FleetDashboardView` when cloud polling fails.
struct FleetPollErrorBanner: View {
    let message: String
    let onRetry: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "wifi.exclamationmark")
                .font(MobileType.subheadlineStrong)
                .foregroundStyle(MobilePalette.amber)
            Text(message)
                .font(MobileType.footnote)
                .foregroundStyle(MobilePalette.text)
                .lineLimit(2)
            Spacer(minLength: 4)
            Button("重试") {
                onRetry()
            }
            .font(MobileType.footnoteStrong)
            .foregroundStyle(MobilePalette.accentText)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .serverCard(fill: MobilePalette.surface, border: MobilePalette.amber.opacity(0.30))
    }
}
