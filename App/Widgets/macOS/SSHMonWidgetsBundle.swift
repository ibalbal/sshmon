import SwiftUI
import WidgetKit

@main
struct SSHMonWidgets: WidgetBundle {
    var body: some Widget {
        HostWidget()
        FleetWidget()
    }
}
