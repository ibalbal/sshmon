import Foundation
import SSHMonCore

// MARK: - Lifecycle Confirmation Dialog Model (Prototype Defect 1 Guard)

struct TerminalLifecycleConfirmationSpec: Identifiable, Equatable, Sendable {
    enum ActionKind: Equatable, Sendable {
        case confirmCloseAndTerminate
        case forgetHistoryOnly
        case forgetEndedHistory
        case confirmTerminateRemote
        case cancel
    }

    struct Action: Identifiable, Equatable, Sendable {
        let id: String
        let kind: ActionKind
        let title: String
        let isDestructive: Bool
        let isCancel: Bool
    }

    let id: String
    let title: String
    let message: String
    let actions: [Action]

    static func closeActive(title: String, canDetach: Bool = true) -> TerminalLifecycleConfirmationSpec {
        let message = canDetach
            ? "进程将结束，本机历史也将删除，无法恢复。若要保留进程在后台运行，请改用菜单中的「分离」。"
            : "连接将断开，本机历史也将删除，无法恢复。"
        return TerminalLifecycleConfirmationSpec(
            id: "close-active-\(title)",
            title: "关闭「\(title)」并结束进程？",
            message: message,
            actions: [
                Action(id: "close", kind: .confirmCloseAndTerminate, title: "结束进程并关闭", isDestructive: true, isCancel: false),
                Action(id: "cancel", kind: .cancel, title: "取消", isDestructive: false, isCancel: true),
            ]
        )
    }

    static func forgetHistoryOnly(title: String) -> TerminalLifecycleConfirmationSpec {
        TerminalLifecycleConfirmationSpec(
            id: "forget-history-only-\(title)",
            title: "忘记会话「\(title)」？",
            message: "将关闭本机标签并删除本机历史，无法恢复。不会结束宿主进程。",
            actions: [
                Action(id: "delete-history-only", kind: .forgetHistoryOnly, title: "仅删除历史", isDestructive: true, isCancel: false),
                Action(id: "cancel", kind: .cancel, title: "取消", isDestructive: false, isCancel: true),
            ]
        )
    }

    static func forgetHistory(title: String) -> TerminalLifecycleConfirmationSpec {
        TerminalLifecycleConfirmationSpec(
            id: "forget-history-\(title)",
            title: "忘记「\(title)」的历史画面？",
            message: "本地保存的终端历史将被删除且无法恢复。",
            actions: [
                Action(id: "delete-history", kind: .forgetEndedHistory, title: "删除历史", isDestructive: true, isCancel: false),
                Action(id: "cancel", kind: .cancel, title: "取消", isDestructive: false, isCancel: true),
            ]
        )
    }

    static func terminateRemote(title: String) -> TerminalLifecycleConfirmationSpec {
        TerminalLifecycleConfirmationSpec(
            id: "terminate-remote-\(title)",
            title: "结束会话「\(title)」？",
            message: "将终止宿主上正在运行的进程，所有已连接的设备都会断开，未保存的工作可能丢失。本机历史也将删除。",
            actions: [
                Action(id: "terminate", kind: .confirmTerminateRemote, title: "结束会话", isDestructive: true, isCancel: false),
                Action(id: "cancel", kind: .cancel, title: "取消", isDestructive: false, isCancel: true),
            ]
        )
    }

}
