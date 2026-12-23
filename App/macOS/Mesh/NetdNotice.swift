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

/// What the App tells the user about netd (P2-11 patches F.1–F.3).
enum NetdNotice: Equatable, Sendable {
    /// The LaunchAgent waits for the user's approval in Login Items.
    case needsBackgroundApproval
    /// Registering the LaunchAgent failed; netd runs with the App meanwhile.
    case backgroundUnavailable(reason: String)
    /// Nothing answered the control socket before the startup deadline.
    case unresponsive
    /// The launched netd found another netd holding the state directory.
    case lockedByAnotherProcess
    /// netd requires a newer App (`upgradeRequired`, target `app`).
    case appUpdateRequired
    /// netd restarts itself once its PTY sessions end. From `/v1/status`
    /// `pendingRestart`, `sessions` are the live sessions a confirmed restart
    /// names; nil, with `featuresLimited`, when an older netd still runs
    /// (`upgradeRequired`, target `localNetd`) and cannot say which.
    case restartPending(sessions: [String]?, featuresLimited: Bool)

    var message: String {
        switch self {
        case .needsBackgroundApproval:
            return "允许 AirTTY 在后台运行，关闭窗口后会话才能保留。"
        case .backgroundUnavailable(let reason):
            return "无法启用后台运行：\(reason)"
        case .unresponsive:
            return "后台服务无响应。"
        case .lockedByAnotherProcess:
            return "另一个 AirTTY 后台进程无响应。请在「活动监视器」中结束 sshmon-netd 后重试。"
        case .appUpdateRequired:
            return "请更新 AirTTY。"
        case .restartPending(let sessions, let featuresLimited):
            let count = sessions.map { " \($0.count) 个" } ?? ""
            let base = "AirTTY 后台服务已更新，将在\(count)本机会话结束后自动重启。"
            return featuresLimited ? base + "重启前部分功能不可用。" : base
        }
    }
}

/// The one action a notice offers, when the current run mode can perform it.
enum NetdNoticeAction: Equatable, Sendable {
    case openLoginItemsSettings
    /// Registers the LaunchAgent again.
    case retryBackgroundRegistration
    /// Restarts netd after the user confirms `confirmation`.
    case restartNetd(title: String, confirmation: String)

    var title: String {
        switch self {
        case .openLoginItemsSettings: return "打开登录项设置"
        case .retryBackgroundRegistration: return "重试"
        case .restartNetd(let title, _): return title
        }
    }
}

extension NetdNotice {
    /// The confirmation of a restart that cannot name the sessions it ends:
    /// launchd or the App's pipe stops a netd that does not answer.
    static let unknownSessionsConfirmation = "将结束全部本机会话（数量未知）。"

    /// The action for this notice in `mode`. A restart needs an owner that
    /// starts netd again without the App signaling it: launchd, or the App
    /// for its own child.
    func action(in mode: NetdRunMode?, ownsChild: Bool) -> NetdNoticeAction? {
        let canRestart = mode == .managed || (mode == .withApp && ownsChild)
        switch self {
        case .needsBackgroundApproval:
            return .openLoginItemsSettings
        case .backgroundUnavailable:
            return .retryBackgroundRegistration
        case .unresponsive:
            return canRestart ? .restartNetd(title: "重启后台服务…", confirmation: Self.unknownSessionsConfirmation) : nil
        case .restartPending(let sessions, _):
            let confirmation = sessions.map { "将结束 \($0.count) 个本机会话。" } ?? Self.unknownSessionsConfirmation
            return canRestart ? .restartNetd(title: "立即重启…", confirmation: confirmation) : nil
        case .lockedByAnotherProcess, .appUpdateRequired:
            return nil
        }
    }
}
