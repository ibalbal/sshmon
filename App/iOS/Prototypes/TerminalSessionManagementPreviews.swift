import SwiftUI

#Preview("iPhone 终端 Tab") {
    TerminalSessionManagementPrototype(scene: .phoneTerminalTab)
        .environment(\.locale, Locale(identifier: "zh_Hans"))
}

#Preview("iPhone 上次画面（只读）") {
    TerminalSessionManagementPrototype(scene: .phoneHistoryReadOnly)
        .environment(\.locale, Locale(identifier: "zh_Hans"))
}

#Preview("iPhone 确认表单与删除重试") {
    TerminalSessionManagementPrototype(scene: .phoneConfirmAndRetry)
        .environment(\.locale, Locale(identifier: "zh_Hans"))
}

#Preview("iPad 多窗格工作区") {
    TerminalSessionManagementPrototype(scene: .ipadMultiPaneWorkspace)
        .environment(\.locale, Locale(identifier: "zh_Hans"))
}

#Preview("iPad 分屏操作面板") {
    TerminalSessionManagementPrototype(scene: .ipadSplitControls)
        .environment(\.locale, Locale(identifier: "zh_Hans"))
}

#Preview("iPad 窄窗口分屏折叠") {
    TerminalSessionManagementPrototype(scene: .ipadNarrowMultitasking)
        .environment(\.locale, Locale(identifier: "zh_Hans"))
}
