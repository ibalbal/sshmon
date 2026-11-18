import SwiftUI

@main
struct SSHMonWatchApp: App {
    @StateObject private var model = WatchModel()
    @Environment(\.scenePhase) private var scenePhase

    init() {
        WatchPhoneSync.shared.activate()
    }

    var body: some Scene {
        WindowGroup {
            WatchFleetView(model: model)
                .tint(WatchColor.mint)
                .task(id: "\(scenePhase)-\(model.serverURL)-\(model.isPaired)-\(model.isDemo)") {
                    guard scenePhase == .active, !model.isDemo else { return }
                    WatchPhoneSync.shared.activate()
                    while !Task.isCancelled {
                        await model.refresh()
                        do { try await Task.sleep(for: .seconds(15)) } catch { return }
                    }
                }
        }
    }
}
