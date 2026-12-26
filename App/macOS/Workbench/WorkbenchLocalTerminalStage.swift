import SwiftUI
import SSHMonCore

struct WorkbenchLocalTerminalStage: View {
    let tab: TerminalSplitContainer<LocalPTYSession>
    let restart: (TerminalPaneID) -> Void

    var body: some View {
        WorkbenchTerminalStageHost(
            configuration: .local(tab: tab, restart: restart)
        )
    }
}
