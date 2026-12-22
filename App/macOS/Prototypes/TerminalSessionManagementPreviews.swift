import SwiftUI

#Preview("Mac 启动恢复（静默分屏）") {
    TerminalSessionManagementPrototype(scene: .macLaunchRestore)
        .frame(width: 960, height: 640)
        .environment(\.locale, Locale(identifier: "zh_Hans"))
}

#Preview("Mac 这台 Mac 上的会话") {
    TerminalSessionManagementPrototype(scene: .macThisMacSessions)
        .frame(width: 960, height: 640)
        .environment(\.locale, Locale(identifier: "zh_Hans"))
}

#Preview("Mac 远端节点托管会话") {
    TerminalSessionManagementPrototype(scene: .macRemoteNodeSessions)
        .frame(width: 960, height: 640)
        .environment(\.locale, Locale(identifier: "zh_Hans"))
}

#Preview("Mac 确认弹窗与删除重试") {
    TerminalSessionManagementPrototype(scene: .macConfirmAndRetry)
        .frame(width: 960, height: 760)
        .environment(\.locale, Locale(identifier: "zh_Hans"))
}
