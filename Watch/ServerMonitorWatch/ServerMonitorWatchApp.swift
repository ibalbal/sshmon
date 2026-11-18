import SwiftUI

@main
struct ServerMonitorWatchApp: App {
    @StateObject private var model = WatchModel()
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            WatchFleetView(model: model)
                .tint(WatchColor.mint)
                .task(id: "\(scenePhase)-\(model.source.rawValue)-\(model.address)-\(model.isDemo)") {
                    guard scenePhase == .active, !model.isDemo else { return }
                    while !Task.isCancelled {
                        await model.refresh()
                        do { try await Task.sleep(for: .seconds(15)) } catch { return }
                    }
                }
        }
    }
}
