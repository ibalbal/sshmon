import AppKit
import Foundation
import SwiftUI
import SSHMonCore
import SwiftTerm

/// Isolates the mounted `TerminalContainer` from parent SwiftUI invalidations and reuses
/// a single persistent container across tab switches (`install(terminal:)` swaps cleanly
/// without tearing down/recreating the host `NSView` + `CALayer`).
struct TerminalEmulatorSurface: View, Equatable {
    let sessionID: TerminalPaneID
    let view: SSHShellView

    nonisolated static func == (lhs: TerminalEmulatorSurface, rhs: TerminalEmulatorSurface) -> Bool {
        lhs.sessionID == rhs.sessionID && lhs.view === rhs.view
    }

    var body: some View {
        TerminalEmulator(view: view)
    }
}
