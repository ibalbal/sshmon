import SwiftUI
import SSHMonShared

/// Glanceable capsule progress bar for watchOS Vitals host cards & metric tiles.
struct WatchMetricCapsuleBar: View {
    let value: Double?
    var primaryTint: Color = WatchPalette.accent
    var stale: Bool = false
    var height: CGFloat = 4.5

    private var clampedFraction: CGFloat {
        guard let value, value.isFinite else { return 0 }
        return CGFloat(min(100, max(0, value)) / 100.0)
    }

    private var fillColor: Color {
        WatchPalette.vitalsBarColor(value, primaryTint: primaryTint, stale: stale)
    }

    var body: some View {
        GeometryReader { proxy in
            let w = max(0, proxy.size.width)
            let fillW = clampedFraction > 0 ? max(height, w * clampedFraction) : 0
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(WatchPalette.track)
                Capsule()
                    .fill(fillColor)
                    .frame(width: fillW)
                    .watchMotionAware(WatchMotion.value, value: clampedFraction)
            }
        }
        .frame(height: height)
        .accessibilityHidden(true)
    }
}
