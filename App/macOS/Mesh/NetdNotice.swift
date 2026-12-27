import Foundation
import SSHMonShared
import SSHMonSSHMac

/// How this App runs netd (P2-11 patch F.1). Each ensure decides it once.
enum NetdRunMode: Equatable, Sendable {
    /// launchd owns netd through the bundled LaunchAgent.
    case managed
    /// netd is this App's child and exits when the App's end of its stdin pipe closes.
    case withApp
    /// The App only talks to a netd it does not run (MAS, or auto launch off).
    case attachOnly
}

/// Semantic diagnostic cause preserved across lifecycle transitions and live
/// language switches so application-owned templates/codes translate live while
/// external system/log diagnostics remain verbatim.
enum NetdDiagnosticDetail: Equatable, Hashable, Sendable {
    case launchctlExitCode(Int32)
    case launchAgentJobExitCode(Int32)
    case processExitCode(Int32)
    case daemonStartupDeadline
    case ipcError(MeshIPCError)
    case connectionServiceUnavailable
    case loginItemNotEnabled
    case external(String)

    func hash(into hasher: inout Hasher) {
        switch self {
        case .launchctlExitCode(let code):
            hasher.combine(0); hasher.combine(code)
        case .processExitCode(let code):
            hasher.combine(1); hasher.combine(code)
        case .daemonStartupDeadline:
            hasher.combine(2)
        case .ipcError(let ipcError):
            hasher.combine(3)
            switch ipcError {
            case .daemonUnavailable: hasher.combine(0)
            case .socketPermissionDenied: hasher.combine(1)
            case .invalidSocketPath: hasher.combine(2)
            case .peerUIDMismatch: hasher.combine(3)
            case .timedOut: hasher.combine(4)
            case .malformedHTTPResponse: hasher.combine(5)
            case .responseTooLarge: hasher.combine(6)
            case .apiError(let status, let msg): hasher.combine(7); hasher.combine(status); hasher.combine(msg)
            case .totpRequired(let status, let msg): hasher.combine(8); hasher.combine(status); hasher.combine(msg)
            case .decodingFailed(let detail): hasher.combine(9); hasher.combine(detail)
            case .sessionsChanged: hasher.combine(10)
            }
        case .connectionServiceUnavailable:
            hasher.combine(4)
        case .loginItemNotEnabled:
            hasher.combine(5)
        case .external(let raw):
            hasher.combine(6); hasher.combine(raw)
        case .launchAgentJobExitCode(let code):
            hasher.combine(7); hasher.combine(code)
        }
    }

    var localizedText: String {
        switch self {
        case .launchctlExitCode(let code):
            return L10n.format("launchctl 退出码 %d", code)
        case .launchAgentJobExitCode(let code), .processExitCode(let code):
            return L10n.format("进程退出码 %d", code)
        case .daemonStartupDeadline:
            return L10n.tr("守护进程启动后一直未就绪")
        case .ipcError(let ipcError):
            switch ipcError {
            case .decodingFailed(let detail):
                return L10n.format("无法解析组网数据：%@", detail)
            default:
                return L10n.tr(ipcError.localizedDescription)
            }
        case .connectionServiceUnavailable:
            return L10n.tr("连接服务不可用")
        case .loginItemNotEnabled:
            return L10n.tr("登录项未能启用")
        case .external(let raw):
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return L10n.tr("后台连接服务暂不可用，请稍后重试。") }
            return L10n.tr(trimmed)
        }
    }

    static func from(_ error: any Error) -> Self {
        if let startError = error as? AirTTYLaunchAgentStartError {
            switch startError {
            case .exitCode(let code): return .launchctlExitCode(code)
            }
        }
        #if !SSHMON_MAS
        if let startupError = error as? AirTTYDaemonStartupError {
            switch startupError {
            case .exited(.status(let code)): return .processExitCode(code)
            case .deadline: return .daemonStartupDeadline
            }
        }
        #endif
        if let failure = error as? MeshIPCFailure {
            return failure.ipcError.map(Self.ipcError) ?? .connectionServiceUnavailable
        }
        if let ipcError = error as? MeshIPCError {
            return .ipcError(ipcError)
        }
        let cleaned = cleanLabel(error.localizedDescription).trimmingCharacters(in: .whitespacesAndNewlines)
        return .external(cleaned)
    }
}

/// What the App tells the user about netd (P2-11 patches F.1–F.3).
enum NetdNotice: Equatable, Hashable, Sendable {
    /// The LaunchAgent waits for the user's approval in Login Items.
    case needsBackgroundApproval
    /// Registering the LaunchAgent failed; netd runs with the App meanwhile.
    case backgroundUnavailable(reason: NetdDiagnosticDetail)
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
            return L10n.tr("允许 AirTTY 在后台运行，退出 App 后也能保留本机会话。")
        case .backgroundUnavailable(let reason):
            return L10n.format("无法启用后台运行：%@", reason.localizedText)
        case .unresponsive:
            return L10n.tr("后台服务无响应。")
        case .lockedByAnotherProcess:
            return L10n.tr("另一个 AirTTY 后台进程无响应。请在「活动监视器」中结束 sshmon-netd 后重试。")
        case .appUpdateRequired:
            return L10n.tr("请更新 AirTTY。")
        case .restartPending(let sessions, let featuresLimited):
            guard let sessions else {
                return featuresLimited
                    ? L10n.tr("AirTTY 后台服务已更新，将在本机会话结束后自动重启。重启前部分功能不可用。")
                    : L10n.tr("AirTTY 后台服务已更新，将在本机会话结束后自动重启。")
            }
            if sessions.count == 1 {
                return featuresLimited
                    ? L10n.tr("AirTTY 后台服务已更新，将在 1 个本机会话结束后自动重启。重启前部分功能不可用。")
                    : L10n.tr("AirTTY 后台服务已更新，将在 1 个本机会话结束后自动重启。")
            }
            return featuresLimited
                ? L10n.format("AirTTY 后台服务已更新，将在 %lld 个本机会话结束后自动重启。重启前部分功能不可用。", Int64(sessions.count))
                : L10n.format("AirTTY 后台服务已更新，将在 %lld 个本机会话结束后自动重启。", Int64(sessions.count))
        }
    }

    var severity: NetdNoticeSeverity {
        switch self {
        case .needsBackgroundApproval: return .info
        case .backgroundUnavailable, .unresponsive, .lockedByAnotherProcess, .appUpdateRequired, .restartPending:
            return .warning
        }
    }

    /// Stable identifier segment for accessibility and UI verification.
    var accessibilityTag: String {
        switch self {
        case .needsBackgroundApproval: return "needsBackgroundApproval"
        case .backgroundUnavailable: return "backgroundUnavailable"
        case .unresponsive: return "unresponsive"
        case .lockedByAnotherProcess: return "lockedByAnotherProcess"
        case .appUpdateRequired: return "appUpdateRequired"
        case .restartPending: return "restartPending"
        }
    }
}

enum NetdNoticeSeverity: Equatable, Sendable {
    case info
    case warning
}

/// Controller-owned daemon lifecycle feedback with semantic content resolved
/// against the live display language (`L10n`), independent from account/peer
/// `operationBanner` state.
struct NetdLifecycleFeedback: Equatable, Sendable {
    enum Kind: Equatable, Sendable {
        case daemonError
        case staleBundleGuidance
        case restartRefused
    }

    enum Content: Equatable, Sendable {
        case serviceTemporarilyUnavailable
        case unableToStartService(NetdDiagnosticDetail?)
        case serviceStartFailed(NetdDiagnosticDetail)
        case childDaemonStartFailed(cause: NetdDiagnosticDetail, logSnippet: String?)
        case unableToLaunchChildDaemon(NetdDiagnosticDetail)
        case missingNetdComponent
        case daemonFailure(NetdDiagnosticDetail)
        case staleBundleGuidance
        case restartRefusedStateChanged
        case restartRefusedSessionsChanged
        case restartRefusedUnverifiedInstance
        case unableToRestartService(NetdDiagnosticDetail?)

        var localizedMessage: String {
            switch self {
            case .serviceTemporarilyUnavailable:
                return L10n.tr("后台连接服务暂不可用，请稍后重试。")
            case .unableToStartService(let detail):
                guard let detail else { return L10n.tr("无法启动后台服务。") }
                let text = detail.localizedText
                return text.isEmpty ? L10n.tr("无法启动后台服务。") : L10n.format("无法启动后台服务：%@", text)
            case .serviceStartFailed(let detail):
                return L10n.format("后台服务启动失败（%@）", detail.localizedText)
            case .childDaemonStartFailed(let cause, let logSnippet):
                let detail = if let logSnippet, !logSnippet.isEmpty {
                    "\(cause.localizedText) · \(logSnippet)"
                } else {
                    cause.localizedText
                }
                return L10n.format("本地组网守护进程启动失败（%@）", detail)
            case .unableToLaunchChildDaemon(let detail):
                return L10n.format("无法启动本地组网守护进程：%@", detail.localizedText)
            case .missingNetdComponent:
                return L10n.tr("未找到组网组件 sshmon-netd，请通过 scripts/build-app.sh 编译完整应用包。")
            case .daemonFailure(let detail):
                return detail.localizedText
            case .staleBundleGuidance:
                return L10n.tr("已重启后台服务，但运行的仍是旧版本。若本机存在多个 AirTTY 副本，请在「系统设置 → 登录项」关闭旧版本后重试。")
            case .restartRefusedStateChanged:
                return L10n.tr("后台服务状态已变化，未执行重启。")
            case .restartRefusedSessionsChanged:
                return L10n.tr("本机会话已变化，未执行重启。")
            case .restartRefusedUnverifiedInstance:
                return L10n.tr("无法确认当前后台服务实例，未执行重启。请在「活动监视器」确认后重试。")
            case .unableToRestartService(let detail):
                guard let detail else { return L10n.tr("无法重启后台服务。") }
                let text = detail.localizedText
                return text.isEmpty ? L10n.tr("无法重启后台服务。") : L10n.format("无法重启后台服务：%@", text)
            }
        }
    }

    let kind: Kind
    let content: Content

    var message: String { content.localizedMessage }
    var isError: Bool { kind != .restartRefused }
}

/// Immutable restart target captured when the user opens the confirmation
/// dialog (AGY-CODE-RULES confirm-target binding). Sole owner of confirmation
/// dialog title, affirmative button copy, destructive role, and message.
/// Every target is bound to the exact verified service instance, and
/// destructive managed restarts require a positive non-optional
/// `DaemonLaunchAgentJobIdentity`. Stopped jobs cannot be confirmed here and
/// must use normal availability retry.
struct NetdRestartConfirmationTarget: Equatable, Sendable {
    enum TargetIdentity: Equatable, Sendable {
        #if !SSHMON_MAS
        /// Responsive managed launchd job with known sessions, bound to
        /// lifecycle epoch, server instance ID, and positive kernel
        /// `(pid, startTime)` job identity.
        case managedSessions(
            sessions: [String],
            epoch: UInt64,
            instanceID: String,
            job: DaemonLaunchAgentJobIdentity
        )
        /// Running managed launchd job (unresponsive or incompatible) with
        /// positive kernel `(pid, startTime)` identity and observed socket.
        case managedRunning(
            epoch: UInt64,
            job: DaemonLaunchAgentJobIdentity,
            socketIdentity: AirTTYControlSocketIdentity?
        )
        /// Unresponsive or incompatible App-owned child bound to instance
        /// epoch, exact unreaped child handle identity, and observed socket.
        case ownedChild(
            epoch: UInt64,
            childID: ObjectIdentifier,
            socketIdentity: AirTTYControlSocketIdentity?
        )
        #endif
        /// Responsive App-owned child with known sessions, bound to lifecycle
        /// epoch, server instance ID, and exact unreaped child handle identity.
        case ownedChildSessions(
            sessions: [String],
            epoch: UInt64,
            instanceID: String,
            childID: ObjectIdentifier
        )
    }

    let notice: NetdNotice
    let identity: TargetIdentity

    var isDestructive: Bool { true }

    var dialogTitle: String {
        L10n.tr("立即重启 AirTTY 后台服务？")
    }

    var confirmButtonTitle: String {
        L10n.tr("立即重启")
    }

    /// Derived live against the current display language so language switches
    /// never leave stale untranslated confirmation copy.
    var confirmation: String {
        switch identity {
        #if !SSHMON_MAS
        case .managedSessions(let sessions, _, _, _):
            return Self.sessionsConfirmation(count: sessions.count)
        case .managedRunning, .ownedChild:
            return NetdNotice.unknownSessionsConfirmation
        #endif
        case .ownedChildSessions(let sessions, _, _, _):
            return Self.sessionsConfirmation(count: sessions.count)
        }
    }

    private static func sessionsConfirmation(count: Int) -> String {
        count == 1
            ? L10n.tr("将结束 1 个本机会话。")
            : L10n.format("将结束 %lld 个本机会话。", Int64(count))
    }
}

enum NetdRestartConfirmationPreparation: Equatable, Sendable {
    case ready(NetdRestartConfirmationTarget)
    case refused(NetdLifecycleFeedback.Content)
}

/// The one action a notice offers, when the current run mode can perform it.
/// Confirmation wording and destructive semantics belong exclusively to
/// `NetdRestartConfirmationTarget`.
enum NetdNoticeAction: Equatable, Sendable {
    case openLoginItemsSettings
    /// Registers the LaunchAgent again.
    case retryBackgroundRegistration
    /// Prepares and confirms a restart/start of netd.
    case restartNetd(title: String)

    var title: String {
        switch self {
        case .openLoginItemsSettings: return L10n.tr("打开登录项设置")
        case .retryBackgroundRegistration: return L10n.tr("重试")
        case .restartNetd(let title): return title
        }
    }
}

extension NetdNotice {
    static var unknownSessionsConfirmation: String {
        L10n.tr("将结束全部本机会话（数量未知）。")
    }

    func action(in mode: NetdRunMode?, ownsChild: Bool) -> NetdNoticeAction? {
        let canRestart = mode == .managed || (mode == .withApp && ownsChild)
        switch self {
        case .needsBackgroundApproval:
            return .openLoginItemsSettings
        case .backgroundUnavailable:
            return .retryBackgroundRegistration
        case .unresponsive:
            return canRestart ? .restartNetd(title: L10n.tr("重启后台服务…")) : nil
        case .restartPending:
            return canRestart ? .restartNetd(title: L10n.tr("立即重启…")) : nil
        case .lockedByAnotherProcess, .appUpdateRequired:
            return nil
        }
    }
}
