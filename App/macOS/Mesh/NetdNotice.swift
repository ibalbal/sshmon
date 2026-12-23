import Foundation

/// How this App runs netd (P2-11 patch F.1). Each ensure decides it once.
enum NetdRunMode: Equatable, Sendable {
    /// launchd owns netd through the bundled LaunchAgent.
    case managed
    /// netd is this App's child and exits when the App's end of its stdin pipe closes.
    case withApp
    /// The App only talks to a netd it does not run (MAS, or auto launch off).
    case attachOnly
}

/// What the App tells the user about netd (P2-11 patches F.1 and F.2).
enum NetdNotice: Equatable, Sendable {
    /// The LaunchAgent waits for the user's approval in Login Items.
    case needsBackgroundApproval
    /// Nothing answered the control socket before the startup deadline.
    case unresponsive
    /// The launched netd found another netd holding the state directory.
    case lockedByAnotherProcess
    /// netd requires a newer App (`upgradeRequired`, target `app`).
    case appUpdateRequired
    /// netd restarts itself once its PTY sessions end: from `/v1/status`
    /// `pendingRestart`, or, with `featuresLimited`, because an older netd
    /// still runs (`upgradeRequired`, target `localNetd`).
    case restartPending(liveSessions: Int?, featuresLimited: Bool)

    var message: String {
        switch self {
        case .needsBackgroundApproval:
            return "允许 AirTTY 在后台运行，关闭窗口后会话才能保留。"
        case .unresponsive:
            return "后台服务无响应。"
        case .lockedByAnotherProcess:
            return "另一个 AirTTY 后台进程无响应。请在「活动监视器」中结束 sshmon-netd 后重试。"
        case .appUpdateRequired:
            return "请更新 AirTTY。"
        case .restartPending(let liveSessions, let featuresLimited):
            let sessions = liveSessions.map { " \($0) 个" } ?? ""
            let base = "AirTTY 后台服务已更新，将在\(sessions)本机会话结束后自动重启。"
            return featuresLimited ? base + "重启前部分功能不可用。" : base
        }
    }
}

/// The one action a notice offers, when the current run mode can perform it.
enum NetdNoticeAction: Equatable, Sendable {
    case openLoginItemsSettings
    /// Restarts netd after the user confirms `confirmation`.
    case restartNetd(title: String, confirmation: String)

    var title: String {
        switch self {
        case .openLoginItemsSettings: return "打开登录项设置"
        case .restartNetd(let title, _): return title
        }
    }
}

extension NetdNotice {
    /// The action for this notice in `mode`. Restarting needs an owner that
    /// can restart netd without the App signaling it: launchd, or the pipe of
    /// the App's own child.
    func action(in mode: NetdRunMode?, ownsChild: Bool) -> NetdNoticeAction? {
        let canRestart = mode == .managed || (mode == .withApp && ownsChild)
        switch self {
        case .needsBackgroundApproval:
            return .openLoginItemsSettings
        case .unresponsive:
            return canRestart ? .restartNetd(title: "重启后台服务…", confirmation: "将重启 AirTTY 后台服务，并结束其中的本机会话。") : nil
        case .restartPending(let liveSessions, _):
            let confirmation = liveSessions.map { "将结束 \($0) 个本机会话。" } ?? "将结束全部本机会话。"
            return canRestart ? .restartNetd(title: "立即重启…", confirmation: confirmation) : nil
        case .lockedByAnotherProcess, .appUpdateRequired:
            return nil
        }
    }
}
