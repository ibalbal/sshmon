import AppKit
import Foundation
import QuartzCore
import SwiftUI
import SwiftTerm

struct TerminalEmulatorSurface: View, Equatable {
    let sessionID: UUID
    let view: SSHShellView

    nonisolated static func == (lhs: TerminalEmulatorSurface, rhs: TerminalEmulatorSurface) -> Bool {
        lhs.sessionID == rhs.sessionID && lhs.view === rhs.view
    }

    var body: some View {
        TerminalEmulator(view: view)
            .id(sessionID)
    }
}
