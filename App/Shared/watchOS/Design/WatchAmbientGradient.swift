import SwiftUI
import SSHMonShared

/// Pure OLED black canvas for Server Ops Watch screens (zero Weather/Health gradient glow).
struct WatchAmbientGradient: View {
    let tint: Color

    var body: some View {
        Color.black.ignoresSafeArea()
    }
}
