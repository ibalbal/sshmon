import SwiftUI

struct WatchFleetView: View {
    var model: WatchModel

    var body: some View {
        WatchHomeView(model: model)
    }
}
