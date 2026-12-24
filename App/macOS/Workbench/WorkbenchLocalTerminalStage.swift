import SwiftUI
import SSHMonCore

struct WorkbenchLocalTerminalStage: View {
    let tab: TerminalSplitContainer<LocalPTYSession>
    let restart: (TerminalPaneID) -> Void

    var body: some View {
        if let node = tab.rootNode {
            TerminalSplitTreeView(node: node, splitContainer: tab, mint: .accentColor,
                                  lineSeparator: Color(nsColor: .separatorColor)) { pane in
                VStack(spacing: 0) {
                    LocalTerminalHostChrome(host: pane.host, splitContainer: tab)
                    WorkbenchLocalTerminalPane(activeSession: pane) {
                        restart(pane.id)
                    }
                    .equatable()
                }
                .overlay {
                    if tab.hasSplits && tab.focusedSessionID == pane.id {
                        Rectangle().strokeBorder(Color.accentColor, lineWidth: 1.5).allowsHitTesting(false)
                    }
                }
                .clipped()
                .accessibilityIdentifier(WorkbenchStageAccessibility.terminalIdentifier(for: pane.id))
            }
        }
    }
}
