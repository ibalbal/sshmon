import SwiftUI

struct WorkbenchLocalTerminalStage: View {
    let tab: TerminalSplitContainer<LocalPTYSession>
    let restart: (UUID) -> Void

    var body: some View {
        if let node = tab.rootNode {
            TerminalSplitTreeView(node: node, splitContainer: tab, mint: .accentColor,
                                  lineSeparator: Color(nsColor: .separatorColor)) { pane in
                WorkbenchLocalTerminalPane(activeSession: pane) {
                    restart(pane.id)
                }
                .equatable()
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
