import SwiftUI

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
                .task(id: "\(scenePhase)-\(model.serverURL)-\(link.isPaired)-\(model.isDemo)") {
                    guard scenePhase == .active, !model.isDemo else { return }
                    WatchLink.shared.activate()
                    while !Task.isCancelled {
                        await model.refresh()
                        do { try await Task.sleep(for: .seconds(15)) } catch { return }
                    }
                }
        }
    }
}
