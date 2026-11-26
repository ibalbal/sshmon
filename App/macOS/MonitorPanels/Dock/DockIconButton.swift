import SwiftUI

struct DockIconButton: View {
    let title: String
    let symbol: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: 11, weight: .medium))
        }
        .buttonStyle(MonitorControlStyle(icon: true))
        .help(title)
        .accessibilityLabel(title)
    }
}
