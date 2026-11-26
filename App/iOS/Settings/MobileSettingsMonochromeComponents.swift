import SwiftUI

/// Monochrome SF Symbol well used by the settings bento cards and nav rows.
struct MobileSettingsMonochromeWell: View {
    let systemName: String

    var body: some View {
        Image(systemName: systemName)
            .font(.system(size: 14, weight: .medium))
            .foregroundStyle(MobilePalette.wellInk)
            .frame(width: 30, height: 30)
            .background(MobilePalette.wellBackground, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
            .accessibilityHidden(true)
    }
}

/// Grouped settings navigation row: well + title + count badge + chevron.
struct MobileSettingsMonochromeNavRow: View {
    let symbol: String
    let title: String
    let count: Int

    var body: some View {
        HStack(spacing: 12) {
            MobileSettingsMonochromeWell(systemName: symbol)
            Text(title)
                .font(MobileType.subheadlineStrong)
                .foregroundStyle(MobilePalette.text)
                .lineLimit(1)
            Spacer(minLength: 8)
            Text("\(count)")
                .font(MobileType.monoCaptionStrong)
                .foregroundStyle(MobilePalette.text)
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(MobilePalette.wellBackground, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            Image(systemName: "chevron.right")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(MobilePalette.muted)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 11)
        .frame(minHeight: MobileMetrics.minTapSize)
        .contentShape(Rectangle())
    }
}
