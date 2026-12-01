import SwiftUI

struct TerminalEmulator: NSViewRepresentable {
    let view: SSHShellView

    func makeNSView(context: Context) -> TerminalContainer {
        TerminalContainer(terminal: view)
    }

    func updateNSView(_ nsView: TerminalContainer, context: Context) {
        nsView.install(terminal: view)
    }

    static func dismantleNSView(_ nsView: TerminalContainer, coordinator: ()) {
        nsView.detachIfOwned()
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: TerminalContainer, context: Context) -> CGSize? {
        CGSize(width: proposal.width ?? 700, height: proposal.height ?? 350)
    }
}
