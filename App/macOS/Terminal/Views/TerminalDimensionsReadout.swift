import SwiftUI

struct TerminalDimensionsReadout: View {
    let dimensionsState: SSHTerminalSession.ViewportDimensionsState

    var body: some View {
        Text("\(dimensionsState.columns) × \(dimensionsState.rows)")
            .monospacedDigit()
            .fixedSize(horizontal: true, vertical: false)
    }
}
