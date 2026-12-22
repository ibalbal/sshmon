import Foundation
import Observation
import SSHMonCore
import SwiftTerm
import SwiftUI

// MARK: - Motion Tokens (interaction-motion.md §2)

/// Single source of truth for terminal peripheral motion tokens (`interaction-motion.md` §2).
/// Terminal content, pane layouts, selection handles, cursor, and high-frequency actions use zero animation.
enum TerminalMotion {
    static let fadeQuickDuration: Double = 0.15
    static let panelSpring = Animation.spring(response: 0.35, dampingFraction: 1.0)
    static let releaseSpring = Animation.spring(response: 0.35, dampingFraction: 0.85)
    static let fadeQuick = Animation.easeOut(duration: fadeQuickDuration)

    static func panel(reduceMotion: Bool) -> Animation { reduceMotion ? fadeQuick : panelSpring }
    static func release(reduceMotion: Bool) -> Animation { reduceMotion ? fadeQuick : releaseSpring }
    static func statusFade(reduceMotion: Bool) -> Animation? { reduceMotion ? nil : fadeQuick }
}

// MARK: - Session Header, Archive & Notice Pure Presentation Models

struct TerminalSessionStatusBadge: Equatable, Sendable {
    let label: String
    let symbol: String
    let showsProgress: Bool
    let isWarning: Bool
    let accessibilityText: String
}

enum TerminalSessionPrimaryAction: Equatable, Sendable {
    case requestControl
    case requestControlAgain
    case reconnectNow
    case reconnectAsNew
}

enum TerminalSessionCloseBehavior: Equatable, Sendable {
    case confirmAndTerminate
    case forgetConfirmedExit
    case preserveUnconfirmedExit
    case closeHistoryOnlyPreservingRecord
}

enum TerminalSessionForgetBehavior: Equatable, Sendable {
    case running
    case historyOnly
    case confirmedEnded
}

struct TerminalSessionArchivePresentation: Equatable, Sendable {
    let compactLabel: String?
    let fullLabel: String
    let symbol: String
    let hasWarning: Bool
    let isPolicyDisabled: Bool
    let showsRetryAction: Bool
    /// Strictly `false` for all checkpoint statuses: external approval requests alone own "需要你" styling.
    let usesNeedsYouAccent: Bool
    let accessibilityLabel: String
}

struct TerminalSessionNotice: Equatable, Sendable {
    enum Kind: Equatable, Sendable {
        case removalFailed(hostExitConfirmed: Bool)
        case closeDenied(reason: String)
        case terminationUnconfirmed
        case readOnlyInputHint
        case restoreGap
        case shellReplaced
        case reconnectFailed(message: String)
        case inputDiscarded(bytes: Int)
    }

    let kind: Kind
    let title: String
    let detail: String?
    let symbol: String
    let isWarning: Bool
    /// Strictly `false`: never reuse external-approval "需要你" visual language for local session notices.
    let usesNeedsYouAccent: Bool
    let primaryActionTitle: String?
    let dismissible: Bool

    var usesProminentAction: Bool {
        switch kind {
        case .removalFailed, .reconnectFailed: true
        default: false
        }
    }
}

struct TerminalSessionHeaderPresentation: Equatable, Sendable {
    let showsRouteBadge: Bool
    let isReconnectingLink: Bool
    let status: TerminalSessionStatusBadge?
    let primaryAction: TerminalSessionPrimaryAction?
    let archive: TerminalSessionArchivePresentation
    let notice: TerminalSessionNotice?
    let streamDenial: AirTTYConnError?
    let canDetach: Bool
    let closeBehavior: TerminalSessionCloseBehavior
    let forgetBehavior: TerminalSessionForgetBehavior
    let canForget: Bool
    let isHistoryOnly: Bool

    var requiresCloseConfirmation: Bool {
        closeBehavior == .confirmAndTerminate
    }

    var closeMenuTitle: String {
        switch closeBehavior {
        case .confirmAndTerminate: "关闭标签（结束进程）…"
        case .closeHistoryOnlyPreservingRecord: "关闭标签（保留历史）"
        case .forgetConfirmedExit, .preserveUnconfirmedExit: "关闭标签"
        }
    }

    var forgetMenuTitle: String {
        forgetBehavior == .historyOnly ? "仅删除历史…" : "忘记会话…"
    }

    @MainActor
    static func make<Session: MobileTerminalSessionDriving>(
        from session: Session,
        closeFeedbackFallback: TerminalForgetOutcome? = nil,
        dismissedCloseNotice: Bool = false,
        dismissedInputDeniedNotice: Bool = false
    ) -> TerminalSessionHeaderPresentation {
        let state = session.state
        let archive = makeArchive(status: state.checkpoint, policy: session.checkpointPolicy)
        let isManagedHosting: Bool = switch session.hosting {
        case .localDaemon, .peerDaemon: true
        case .inProcess, .unknown: false
        }
        let isEndedLink: Bool = if case .ended = state.link { true } else { false }
        let isHostExitConfirmed: Bool = {
            guard !state.isHistoryOnly else { return false }
            if case .ended(let exitCode, let error) = state.link, exitCode != nil, error == nil {
                return true
            }
            return false
        }()
        let isLiveSession: Bool = {
            guard !state.isHistoryOnly else { return false }
            if session.isAwaitingDeferredAttach { return true }
            return !isEndedLink
        }()
        let closeBehavior: TerminalSessionCloseBehavior = if state.isHistoryOnly {
            .closeHistoryOnlyPreservingRecord
        } else if isHostExitConfirmed {
            .forgetConfirmedExit
        } else if isEndedLink {
            .preserveUnconfirmedExit
        } else {
            .confirmAndTerminate
        }
        let forgetBehavior: TerminalSessionForgetBehavior = if state.isHistoryOnly {
            .historyOnly
        } else if isHostExitConfirmed {
            .confirmedEnded
        } else if isEndedLink {
            .historyOnly
        } else {
            .running
        }
        let isPolicyBlockedWithoutHistory: Bool = {
            guard let policy = session.checkpointPolicy, case .doNotPersist = policy else { return false }
            return !state.isHistoryOnly && isHostExitConfirmed && state.checkpoint.lastSavedAt == nil
        }()
        let canForget = !isPolicyBlockedWithoutHistory
            && (state.isHistoryOnly || isLiveSession || state.checkpoint.eligibility != .disabled
                || state.checkpoint.lastSavedAt != nil || isEndedLink)
        let streamDenial: AirTTYConnError? = {
            guard !state.isHistoryOnly, case .ended(_, let err) = state.link, let err, err.code == .policyDenied else {
                return nil
            }
            return err
        }()
        let isReconnectingLink: Bool = switch state.link {
        case .reconnecting, .daemonRestarting: true
        default: false
        }
        let showsRouteBadge: Bool = {
            guard !state.isHistoryOnly, !session.isAwaitingDeferredAttach else { return false }
            if case .restored = state.link { return false }
            return true
        }()
        let (status, primaryAction) = makeStatusAndPrimaryAction(
            state: state,
            isRequestingControl: session.isRequestingControl,
            isAwaitingDeferredAttach: session.isAwaitingDeferredAttach,
            recentFeedbackEvents: session.recentFeedbackEvents
        )
        let notice = makeNotice(
            session: session,
            closeFeedbackFallback: closeFeedbackFallback,
            dismissedCloseNotice: dismissedCloseNotice,
            dismissedInputDeniedNotice: dismissedInputDeniedNotice
        )

        return TerminalSessionHeaderPresentation(
            showsRouteBadge: showsRouteBadge,
            isReconnectingLink: isReconnectingLink,
            status: status,
            primaryAction: primaryAction,
            archive: archive,
            notice: notice,
            streamDenial: streamDenial,
            canDetach: isManagedHosting && isLiveSession && !state.isHistoryOnly,
            closeBehavior: closeBehavior,
            forgetBehavior: forgetBehavior,
            canForget: canForget,
            isHistoryOnly: state.isHistoryOnly
        )
    }

    private static func makeStatusAndPrimaryAction(
        state: TerminalSessionState,
        isRequestingControl: Bool,
        isAwaitingDeferredAttach: Bool,
        recentFeedbackEvents: [TerminalSessionFeedbackEvent]
    ) -> (TerminalSessionStatusBadge?, TerminalSessionPrimaryAction?) {
        if state.isHistoryOnly {
            let label = "上次画面 · 只读"
            return (
                .init(label: label, symbol: "clock.arrow.circlepath",
                      showsProgress: false, isWarning: false, accessibilityText: label),
                .reconnectAsNew
            )
        }
        if isAwaitingDeferredAttach {
            return (.init(label: "本地存档 · 切换后附着", symbol: "archivebox",
                          showsProgress: false, isWarning: false, accessibilityText: "本地存档，切换至前台后自动附着"), nil)
        }

        switch state.link {
        case .restored:
            return (nil, nil) // Silent launch restoration (user ruling 2026-12-22).
        case .connecting:
            return (.init(label: "正在连接…", symbol: "arrow.triangle.2.circlepath",
                          showsProgress: true, isWarning: false, accessibilityText: "正在建立终端连接"), nil)
        case .reconnecting(let attempt, _):
            if case .queueFull = state.inputNotice {
                return (.init(label: "重连中 · 输入队列已满", symbol: "keyboard",
                              showsProgress: false, isWarning: true, accessibilityText: "重连期间输入队列已满"), .reconnectNow)
            }
            if state.pendingInputBytes > 0 {
                return (.init(label: "正在重连 · 输入已排队", symbol: "keyboard",
                              showsProgress: true, isWarning: false, accessibilityText: "正在重连，已排队 \(state.pendingInputBytes) 字节输入"), .reconnectNow)
            }
            let text = attempt > 1 ? "正在重连（第 \(attempt) 次）…" : "正在重连…"
            return (.init(label: text, symbol: "arrow.triangle.2.circlepath",
                          showsProgress: true, isWarning: false, accessibilityText: text), .reconnectNow)
        case .daemonRestarting:
            if case .queueFull = state.inputNotice {
                return (.init(label: "连接服务重启中 · 输入队列已满", symbol: "keyboard",
                              showsProgress: false, isWarning: true, accessibilityText: "连接服务重启期间输入队列已满"), .reconnectNow)
            }
            if state.pendingInputBytes > 0 {
                return (.init(label: "连接服务重启中 · 输入已排队", symbol: "keyboard",
                              showsProgress: true, isWarning: false, accessibilityText: "连接服务重启中，已排队 \(state.pendingInputBytes) 字节输入"), .reconnectNow)
            }
            return (.init(label: "连接服务重启中…", symbol: "arrow.triangle.2.circlepath",
                          showsProgress: true, isWarning: false, accessibilityText: "连接服务重启中"), .reconnectNow)
        case .ended(let exitCode, let error):
            let isConfirmedExit = exitCode != nil && error == nil
            let text: String = if let error {
                error.message.isEmpty ? "连接已断开" : error.message
            } else if let exitCode {
                "会话已结束（退出码 \(exitCode)）"
            } else {
                "连接已断开（未确认退出）"
            }
            let action: TerminalSessionPrimaryAction? = error?.code == .policyDenied ? nil : .reconnectAsNew
            return (.init(label: text, symbol: isConfirmedExit ? "checkmark.circle" : "wifi.slash",
                          showsProgress: false, isWarning: !isConfirmedExit, accessibilityText: text), action)
        case .attached:
            if isRequestingControl {
                return (.init(label: "正在申请控制…", symbol: "hourglass",
                              showsProgress: true, isWarning: false, accessibilityText: "正在向宿主申请控制权"), nil)
            }
            if state.controlRole == .observer {
                if let deniedReason = latestControlDenialReason(in: recentFeedbackEvents) {
                    let label = "未获得控制权 · \(deniedReason)"
                    return (.init(label: label, symbol: "exclamationmark.circle",
                                  showsProgress: false, isWarning: true, accessibilityText: label), .requestControlAgain)
                }
                let controller = state.controllerDeviceName?.trimmingCharacters(in: .whitespacesAndNewlines)
                let label = state.canWrite ? "旁观 · 可输入" : "旁观 · 只读"
                let a11y = (controller?.isEmpty == false) ? "\(label)，当前控制方为 \(controller ?? "")" : label
                return (.init(label: label, symbol: "eye", showsProgress: false, isWarning: false, accessibilityText: a11y), .requestControl)
            }
            return (nil, nil) // Active controller stays quiet.
        }
    }

    private static func latestControlDenialReason(in events: [TerminalSessionFeedbackEvent]) -> String? {
        for event in events.reversed() {
            if case .inputNotice(.denied(let reason)) = event.kind, !reason.isEmpty { return reason }
        }
        return nil
    }

    static func makeArchive(
        status: TerminalCheckpointStatus,
        policy: TerminalCheckpointContext.Policy?
    ) -> TerminalSessionArchivePresentation {
        if let policy, case .doNotPersist(let reason) = policy {
            switch reason {
            case .sensitive:
                return .init(compactLabel: nil, fullLabel: "不存档 · 敏感会话", symbol: "lock.shield",
                             hasWarning: false, isPolicyDisabled: true, showsRetryAction: false,
                             usesNeedsYouAccent: false, accessibilityLabel: "不存档，敏感会话策略生效")
            case .guestOfShare:
                return .init(compactLabel: nil, fullLabel: "不存档 · 访客会话", symbol: "shield",
                             hasWarning: false, isPolicyDisabled: true, showsRetryAction: false,
                             usesNeedsYouAccent: false, accessibilityLabel: "不存档，访客会话策略生效")
            case .unverifiedAccount:
                return .init(compactLabel: nil, fullLabel: "未登录 · 不存档", symbol: "archivebox",
                             hasWarning: false, isPolicyDisabled: true, showsRetryAction: false,
                             usesNeedsYouAccent: false, accessibilityLabel: "未登录账号，不保存本地存档")
            }
        }
        if status.eligibility == .enabled, status.failure != nil {
            let full = status.lastSavedAt.map { "最新画面暂未保存 · 上次保存 \(formattedClock($0))" } ?? "最新画面暂未保存"
            return .init(compactLabel: "暂未保存", fullLabel: full, symbol: "exclamationmark.triangle",
                         hasWarning: true, isPolicyDisabled: false, showsRetryAction: true,
                         usesNeedsYouAccent: false, accessibilityLabel: "\(full)，点按查看原因并重试")
        }
        switch status.eligibility {
        case .pending:
            return .init(compactLabel: nil, fullLabel: "待确认存档", symbol: "archivebox",
                         hasWarning: false, isPolicyDisabled: false, showsRetryAction: false,
                         usesNeedsYouAccent: false, accessibilityLabel: "正在确认本地存档资格")
        case .enabled:
            if let lastSaved = status.lastSavedAt {
                let time = formattedClock(lastSaved)
                return .init(compactLabel: "已保存 \(time)", fullLabel: "已保存 \(time)", symbol: "archivebox",
                             hasWarning: false, isPolicyDisabled: false, showsRetryAction: true,
                             usesNeedsYouAccent: false, accessibilityLabel: "本地画面已保存于 \(time)")
            }
            return .init(compactLabel: "存档就绪", fullLabel: "本地存档已启用", symbol: "archivebox",
                         hasWarning: false, isPolicyDisabled: false, showsRetryAction: true,
                         usesNeedsYouAccent: false, accessibilityLabel: "本地存档已启用")
        case .disabled:
            return .init(compactLabel: nil, fullLabel: "不存档", symbol: "archivebox",
                         hasWarning: false, isPolicyDisabled: true, showsRetryAction: false,
                         usesNeedsYouAccent: false, accessibilityLabel: "此会话不保存本地存档")
        }
    }

    @MainActor
    private static func makeNotice<Session: MobileTerminalSessionDriving>(
        session: Session,
        closeFeedbackFallback: TerminalForgetOutcome?,
        dismissedCloseNotice: Bool,
        dismissedInputDeniedNotice: Bool
    ) -> TerminalSessionNotice? {
        if let retry = session.pendingRemovalRetry {
            let title = retry.hostExitConfirmed ? "进程已结束，历史存档删除失败" : "历史存档删除失败"
            let detail = retry.hostExitConfirmed
                ? "重试仅删除本地存档，不会再次结束进程。"
                : "重试仅删除本地存档，期间不会写入新存档。"
            return .init(kind: .removalFailed(hostExitConfirmed: retry.hostExitConfirmed),
                         title: title, detail: detail, symbol: "exclamationmark.triangle",
                         isWarning: true, usesNeedsYouAccent: false,
                         primaryActionTitle: "重试删除", dismissible: false)
        }
        if !dismissedCloseNotice {
            if let outcome = session.lastCloseOutcome {
                switch outcome {
                case .denied(let reason):
                    return makeCloseDeniedNotice(reason: reason)
                case .attachmentEndedWithoutConfirmedExit:
                    return makeUnconfirmedExitNotice()
                case .confirmedHostExit: break
                }
            } else if let fallback = closeFeedbackFallback {
                switch fallback {
                case .denied(let reason):
                    return makeCloseDeniedNotice(reason: reason)
                case .terminationUnconfirmed:
                    return makeUnconfirmedExitNotice()
                case .forgotten, .removalFailed: break
                }
            }
        }
        if let err = session.lastReconnectFailure {
            return .init(kind: .reconnectFailed(message: err.message), title: "重连失败", detail: err.message,
                         symbol: "exclamationmark.circle", isWarning: true, usesNeedsYouAccent: false,
                         primaryActionTitle: "立即重连", dismissible: true)
        }
        if let inputNotice = session.state.inputNotice {
            switch inputNotice {
            case .denied where !dismissedInputDeniedNotice && session.state.controlRole == .observer && !session.state.canWrite:
                return .init(kind: .readOnlyInputHint, title: "旁观中，申请控制后可输入", detail: nil,
                             symbol: "eye", isWarning: false, usesNeedsYouAccent: false,
                             primaryActionTitle: "申请控制", dismissible: true)
            case .discarded(let bytes):
                return .init(kind: .inputDiscarded(bytes: bytes), title: "断线期间未发送的输入已丢弃", detail: nil,
                             symbol: "keyboard", isWarning: false, usesNeedsYouAccent: false,
                             primaryActionTitle: nil, dismissible: true)
            case .denied, .queueFull: break
            }
        }
        if session.state.restoreGap {
            return .init(kind: .restoreGap, title: "部分历史输出未能恢复", detail: nil,
                         symbol: "exclamationmark.circle", isWarning: false, usesNeedsYouAccent: false,
                         primaryActionTitle: "查看详情", dismissible: true)
        }
        if session.state.shellReplacedNotice {
            return .init(kind: .shellReplaced, title: "已建立新终端 · 断线期间输入未发送", detail: nil,
                         symbol: "terminal", isWarning: false, usesNeedsYouAccent: false,
                         primaryActionTitle: nil, dismissible: true)
        }
        return nil
    }

    private static func makeCloseDeniedNotice(reason: String) -> TerminalSessionNotice {
        .init(kind: .closeDenied(reason: reason),
              title: "无法结束会话 · 已保留标签与存档",
              detail: reason.isEmpty ? "仅当前控制方可结束此进程。" : reason,
              symbol: "lock.slash", isWarning: true, usesNeedsYouAccent: false,
              primaryActionTitle: nil, dismissible: true)
    }

    private static func makeUnconfirmedExitNotice() -> TerminalSessionNotice {
        .init(kind: .terminationUnconfirmed,
              title: "尚未确认进程是否已结束 · 已保留标签与存档",
              detail: "未能确认宿主进程已退出，恢复记录未删除。如需仅删除本地历史，请点「仅删除历史」。",
              symbol: "exclamationmark.circle", isWarning: true, usesNeedsYouAccent: false,
              primaryActionTitle: "仅删除历史", dismissible: true)
    }

    static func formattedClock(_ date: Date) -> String {
        date.formatted(date: .omitted, time: .shortened)
    }
}
