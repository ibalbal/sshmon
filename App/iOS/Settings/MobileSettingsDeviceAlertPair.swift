import SwiftUI
import SSHMonShared

// MARK: - 2. 2-Column Hardware & Alert Guard Bento Cards

struct MobileSettingsDeviceAlertPair: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    let previewWatchState: WatchLinkState?
    let previewWatchSyncedAt: Date?
    let previewWatchSyncing: Bool
    let onOpenAlertPolicy: () -> Void

    var body: some View {
        if dynamicTypeSize.isAccessibilitySize {
            VStack(spacing: 10) {
                watchCard
                pushCard
            }
        } else {
            HStack(spacing: 10) {
                watchCard
                pushCard
            }
        }
    }

    private var watchCard: some View {
        MobileSettingsWatchCompanionCard(
            previewWatchState: previewWatchState,
            previewWatchSyncedAt: previewWatchSyncedAt,
            previewWatchSyncing: previewWatchSyncing
        )
    }

    private var pushCard: some View {
        MobileSettingsPushAlertCard(onTap: onOpenAlertPolicy)
    }
}
