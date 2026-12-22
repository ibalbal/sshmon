import Foundation
import SSHMonCore
import SwiftUI

/// Single source of truth for which actions are genuinely available for a session entry
/// under P2-00 hosting capability rules (zero fake buttons).
struct TerminalSessionManagementCapabilities: Equatable, Sendable {
    let canAttachOrFocus: Bool
    let canViewLastScreen: Bool
    let canReconnectNewShell: Bool
    let canRename: Bool
    let canTerminate: Bool
    let canForget: Bool
    let canRevokeShare: Bool
    let canRetryRemoval: Bool

    var hasMenuActions: Bool {
        canAttachOrFocus || canViewLastScreen || canReconnectNewShell
            || canRename || canTerminate || canForget || canRevokeShare
    }

    static func resolve(
        hosting: TerminalHosting,
        openerKind: AirTTYPTYSessionInfo.Opener.Kind,
        isExited: Bool,
        isHostOffline: Bool = false,
        hasVerifiedCheckpoint: Bool,
        hasPendingRemovalRetry: Bool
    ) -> Self {
        if hasPendingRemovalRetry {
            return Self(
                canAttachOrFocus: false, canViewLastScreen: false, canReconnectNewShell: false,
                canRename: false, canTerminate: false, canForget: false,
                canRevokeShare: false, canRetryRemoval: true
            )
        }
        if isHostOffline {
            return Self(
                canAttachOrFocus: false,
                canViewLastScreen: hasVerifiedCheckpoint && openerKind != .share,
                canReconnectNewShell: false, canRename: false, canTerminate: false,
                canForget: hasVerifiedCheckpoint && openerKind != .share,
                canRevokeShare: false, canRetryRemoval: false
            )
        }
        if openerKind == .share {
            return Self(
                canAttachOrFocus: false, canViewLastScreen: false, canReconnectNewShell: false,
                canRename: false, canTerminate: !isExited, canForget: false,
                canRevokeShare: true, canRetryRemoval: false
            )
        }
        switch hosting {
        case .localDaemon, .peerDaemon:
            return Self(
                canAttachOrFocus: !isExited,
                canViewLastScreen: isExited && hasVerifiedCheckpoint,
                canReconnectNewShell: isExited,
                canRename: !isExited,
                canTerminate: !isExited,
                canForget: hasVerifiedCheckpoint || isExited,
                canRevokeShare: false, canRetryRemoval: false
            )
        case .inProcess:
            return Self(
                canAttachOrFocus: false, canViewLastScreen: hasVerifiedCheckpoint,
                canReconnectNewShell: true, canRename: false, canTerminate: false,
                canForget: hasVerifiedCheckpoint, canRevokeShare: false, canRetryRemoval: false
            )
        case .unknown:
            return Self(
                canAttachOrFocus: false, canViewLastScreen: false, canReconnectNewShell: false,
                canRename: false, canTerminate: false, canForget: false,
                canRevokeShare: false, canRetryRemoval: false
            )
        }
    }
}

enum TerminalSessionManagementControlRole: Equatable, Sendable {
    case localController
    case observingReadOnly(controllerDevice: String)
    case observingShared(controllerDevice: String)
    case sharedGuest(expiresAtLabel: String)
    case historyReadOnly(savedAtLabel: String)
    case exited(code: Int32, savedAtLabel: String)
    case offlineUncertain(lastSeenLabel: String)
    case unverifiedHost

    var statusText: String {
        switch self {
        case .localController: "本机控制"
        case let .observingReadOnly(device): "旁观 · \(device)"
        case let .observingShared(device): "协作 · \(device)"
        case let .sharedGuest(expires): "共享访客 · \(expires) 到期"
        case let .historyReadOnly(saved): "上次画面 · \(saved)"
        case let .exited(code, saved):
            code == 0 ? "已结束 · \(saved)" : "已退出 (\(code)) · \(saved)"
        case let .offlineUncertain(seen): "离线 · \(seen)"
        case .unverifiedHost: "未验证"
        }
    }

    var symbolName: String {
        switch self {
        case .localController: "keyboard"
        case .observingReadOnly: "eye"
        case .observingShared: "person.2"
        case .sharedGuest: "person.badge.clock"
        case .historyReadOnly: "clock.arrow.circlepath"
        case .exited: "checkmark.circle"
        case .offlineUncertain: "wifi.slash"
        case .unverifiedHost: "lock.slash"
        }
    }

    var isLiveProcess: Bool {
        switch self {
        case .localController, .observingReadOnly, .observingShared, .sharedGuest: true
        case .historyReadOnly, .exited, .offlineUncertain, .unverifiedHost: false
        }
    }
}

struct TerminalSessionManagementItem: Identifiable, Equatable, Sendable {
    let id: UUID
    var name: String
    let commandSummary: String?
    let hostLabel: String
    let hosting: TerminalHosting
    let openerKind: AirTTYPTYSessionInfo.Opener.Kind
    let openTabLabel: String?
    let uptimeLabel: String?
    let observerCount: Int
    let controlRole: TerminalSessionManagementControlRole
    let route: AirTTYRoute?
    let routeState: AirTTYRouteBadgeState
    let isExited: Bool
    var isHostOffline: Bool = false
    var hasVerifiedCheckpoint: Bool
    var pendingRemovalRetry: Bool = false
    var removalErrorDetail: String? = nil
    var deniedNotice: String? = nil

    var capabilities: TerminalSessionManagementCapabilities {
        .resolve(
            hosting: hosting,
            openerKind: openerKind,
            isExited: isExited,
            isHostOffline: isHostOffline,
            hasVerifiedCheckpoint: hasVerifiedCheckpoint,
            hasPendingRemovalRetry: pendingRemovalRetry
        )
    }

    var isActiveGroup: Bool {
        if pendingRemovalRetry { return false }
        switch hosting {
        case .localDaemon, .peerDaemon: return !isExited
        case .inProcess, .unknown: return false
        }
    }

    var primaryActionTitle: String? {
        if capabilities.canAttachOrFocus {
            return openTabLabel != nil ? "聚焦" : "接回"
        }
        if capabilities.canViewLastScreen {
            return "查看"
        }
        return nil
    }

    func metadataLine(includeHost: Bool) -> String {
        [
            includeHost ? hostLabel : nil,
            commandSummary,
            uptimeLabel,
        ]
        .compactMap { $0 }
        .joined(separator: " · ")
    }
}

/// Launch restoration is silent for healthy sessions; only degraded or connecting states
/// surface a status cue on the affected pane or tab.
enum TerminalSessionManagementRestorePhase: Equatable, Sendable {
    case foregroundRestored
    case foregroundReattaching
    case backgroundSavedOnly
    case historyOnlyEnded(savedAt: String)

    var degradedLabel: String? {
        switch self {
        case .foregroundRestored, .backgroundSavedOnly: nil
        case .foregroundReattaching: "正在连接…"
        case let .historyOnlyEnded(savedAt): "上次画面 · \(savedAt)"
        }
    }

    var isDegraded: Bool {
        if case .historyOnlyEnded = self { return true }
        return false
    }
}

struct TerminalSessionManagementPaneFixture: Identifiable, Equatable, Sendable {
    let id: UUID
    let title: String
    let hostLabel: String
    let route: AirTTYRoute?
    let routeState: AirTTYRouteBadgeState
    let degradedStatus: String?
    let activePrompt: String?
    let commandSample: [String]

    var isReadOnly: Bool {
        degradedStatus != nil && activePrompt == nil
    }
}

struct TerminalSessionManagementTabFixture: Identifiable, Equatable, Sendable {
    let id: UUID
    let title: String
    let hostLabel: String
    let route: AirTTYRoute?
    let routeState: AirTTYRouteBadgeState
    var phase: TerminalSessionManagementRestorePhase
    let panes: [TerminalSessionManagementPaneFixture]
}

enum TerminalSessionManagementCompanionKind: String, CaseIterable, Identifiable, Sendable {
    case none = "关闭"
    case diff = "Diff"
    case telemetry = "监控"
    case sftp = "SFTP"

    var id: String { rawValue }

    var symbolName: String {
        switch self {
        case .none: "rectangle"
        case .diff: "doc.text.magnifyingglass"
        case .telemetry: "waveform.path.ecg"
        case .sftp: "folder"
        }
    }
}

struct TerminalSessionManagementDialogSpec: Equatable, Sendable {
    enum Role: Equatable, Sendable {
        case cancel
        case defaultAction
        case destructive
    }

    enum ActionKind: Equatable, Sendable {
        case cancel
        case confirmEndSession
        case confirmForgetHistoryOnly
        case confirmForgetAndTerminate
        case confirmRevokeShare
    }

    struct Action: Identifiable, Equatable, Sendable {
        let title: String
        let role: Role
        let kind: ActionKind

        var id: String { title }
    }

    let title: String
    let message: String
    let actions: [Action]
}

enum TerminalSessionManagementConfirmation: Identifiable, Equatable, Sendable {
    case endSession(itemID: UUID, name: String, affectedSummary: String)
    case forgetRunning(itemID: UUID, name: String)
    case forgetHistory(itemID: UUID, name: String)
    case revokeShare(itemID: UUID, name: String, guestSummary: String)
    case rename(itemID: UUID, currentName: String)

    var id: String {
        switch self {
        case let .endSession(id, _, _): "end-\(id)"
        case let .forgetRunning(id, _): "forget-run-\(id)"
        case let .forgetHistory(id, _): "forget-hist-\(id)"
        case let .revokeShare(id, _, _): "revoke-\(id)"
        case let .rename(id, _): "rename-\(id)"
        }
    }

    var dialogSpec: TerminalSessionManagementDialogSpec? {
        switch self {
        case let .endSession(_, name, affected):
            return TerminalSessionManagementDialogSpec(
                title: "结束会话「\(name)」？",
                message: "进程将被结束，\(affected)",
                actions: [
                    .init(title: "取消", role: .cancel, kind: .cancel),
                    .init(title: "结束会话", role: .destructive, kind: .confirmEndSession),
                ]
            )
        case let .forgetRunning(_, name):
            return TerminalSessionManagementDialogSpec(
                title: "忘记会话「\(name)」？",
                message: "本地保存的历史画面将被删除且无法恢复。",
                actions: [
                    .init(title: "取消", role: .cancel, kind: .cancel),
                    .init(title: "仅删除历史（进程继续运行）", role: .defaultAction, kind: .confirmForgetHistoryOnly),
                    .init(title: "结束进程并删除", role: .destructive, kind: .confirmForgetAndTerminate),
                ]
            )
        case let .forgetHistory(_, name):
            return TerminalSessionManagementDialogSpec(
                title: "忘记「\(name)」的历史画面？",
                message: "本地保存的历史画面将被删除且无法恢复。",
                actions: [
                    .init(title: "取消", role: .cancel, kind: .cancel),
                    .init(title: "删除历史", role: .destructive, kind: .confirmForgetHistoryOnly),
                ]
            )
        case let .revokeShare(_, name, guest):
            return TerminalSessionManagementDialogSpec(
                title: "撤销「\(name)」的共享？",
                message: "将立即断开访客连接（\(guest)）。",
                actions: [
                    .init(title: "取消", role: .cancel, kind: .cancel),
                    .init(title: "撤销共享", role: .destructive, kind: .confirmRevokeShare),
                ]
            )
        case .rename:
            return nil
        }
    }
}
