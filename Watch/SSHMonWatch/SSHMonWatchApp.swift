import SwiftUI
import SSHMonShared

@main
struct SSHMonWatchApp: App {
    @StateObject private var model = WatchModel()
    @ObservedObject private var link = WatchLink.shared
    @Environment(\.scenePhase) private var scenePhase

    init() {
        WatchLink.shared.activate()
    }

    var body: some Scene {
        WindowGroup {
            WatchFleetView(model: model)
                .tint(WatchColor.mint)
                .task(id: "\(scenePhase)-\(model.isDemo)") {
                    guard scenePhase == .active, !model.isDemo else { return }
                    WatchLink.shared.activate()
                    // O3: Pull once on open / foreground activation, then check cache age every 60s.
                    await model.refresh()
                    while !Task.isCancelled {
                        do {
                            try await Task.sleep(for: .seconds(WatchSyncContract.watchForegroundCheckInterval))
                        } catch {
                            return
                        }
                        if WatchSyncContract.shouldRefreshInForeground(lastUpdatedAt: model.effectiveCacheUpdatedAt) {
                            await model.refresh()
                        }
                    }
                }
        }
    }
}
