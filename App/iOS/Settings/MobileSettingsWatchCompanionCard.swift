import SwiftUI
import SSHMonShared

struct MobileSettingsWatchCompanionCard: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private var watchSync: WatchLink { .shared }

    let previewWatchState: WatchLinkState?
    let previewWatchSyncedAt: Date?
    let previewWatchSyncing: Bool

    private var effectiveWatchState: WatchLinkState {
        previewWatchState ?? watchSync.state
    }

    private var effectiveWatchSyncedAt: Date? {
        previewWatchSyncedAt ?? watchSync.lastSyncedAt
    }

    private var watchStatusLabel: String {
        if previewWatchSyncing { return "同步中…" }
        switch effectiveWatchState {
        case .reachable:
            if let syncedAt = effectiveWatchSyncedAt {
                return "已连接 · \(MobileFormat.shortTime(syncedAt))"
            }
            return "已连接"
        case .backgroundOnly:
            if let syncedAt = effectiveWatchSyncedAt {
                return "后台 · \(MobileFormat.shortTime(syncedAt))"
            }
            return "后台同步"
        case .notPaired: return "未配对"
        case .appNotInstalled: return "未安装"
        case .inactive: return "未连接"
        }
    }

    private var watchLEDColor: Color {
        if previewWatchSyncing { return MobilePalette.amber }
        switch effectiveWatchState {
        case .reachable: return MobilePalette.pulse
        case .notPaired, .appNotInstalled: return MobilePalette.amber
        case .backgroundOnly, .inactive: return MobilePalette.muted
        }
    }

    var body: some View {
        NavigationLink {
            WatchSyncSettingsView()
        } label: {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    MobileSettingsMonochromeWell(systemName: "applewatch")
                    Spacer()
                    watchStatusLED
                }

                VStack(alignment: .leading, spacing: 3) {
                    Text("Apple Watch")
                        .font(MobileType.subheadlineStrong)
                        .foregroundStyle(MobilePalette.text)
                        .lineLimit(1)

                    Text(watchStatusLabel)
                        .font(MobileType.monoMicro)
                        .foregroundStyle(effectiveWatchState == .reachable ? MobilePalette.pulse : MobilePalette.secondary)
                        .contentTransition(.interpolate)
                        .lineLimit(1)
                        .minimumScaleFactor(0.85)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(14)
            .serverCard()
        }
        .buttonStyle(BentoCardPressStyle())
    }

    @ViewBuilder
    private var watchStatusLED: some View {
        let dot = Circle()
            .fill(watchLEDColor)
            .frame(width: 7.5, height: 7.5)
            .shadow(color: watchLEDColor.opacity(effectiveWatchState == .reachable ? 0.55 : 0.0), radius: 4)

        if previewWatchSyncing && !reduceMotion {
            dot.phaseAnimator([0.35, 1.0]) { view, opacity in
                view.opacity(opacity)
            } animation: { _ in
                .easeInOut(duration: 0.6)
            }
        } else {
            dot.motionAware(MobileMotion.value, value: watchLEDColor)
        }
    }
}
