import Foundation
import SSHMonCore
import SwiftUI

enum TerminalSessionStateMetrics {
    #if os(macOS)
    static let target: CGFloat = 28
    #else
    static let target: CGFloat = 44
    #endif
}

enum TerminalSessionStatePalette {
    static let terminalBackground = Color(red: 0.07, green: 0.09, blue: 0.12)
    static let terminalPrompt = Color(red: 0.51, green: 0.87, blue: 0.75)
    static let destructiveFill = Color(red: 0.72, green: 0.11, blue: 0.14)

    static func warningIcon(_ colorScheme: ColorScheme) -> Color {
        colorScheme == .dark
            ? Color(red: 0.90, green: 0.68, blue: 0.28)
            : Color(red: 0.52, green: 0.33, blue: 0.02)
    }

    static func destructiveText(_ colorScheme: ColorScheme) -> Color {
        colorScheme == .dark
            ? Color(red: 1.00, green: 0.48, blue: 0.45)
            : Color(red: 0.70, green: 0.09, blue: 0.12)
    }

    static func subtleText(_ colorScheme: ColorScheme) -> Color {
        colorScheme == .dark
            ? Color(white: 0.78)
            : Color(white: 0.28)
    }

    static func panelFill(_ colorScheme: ColorScheme) -> Color {
        #if os(macOS)
        Color(nsColor: .textBackgroundColor)
        #else
        Color(uiColor: .secondarySystemGroupedBackground)
        #endif
    }

    static func windowFill(_ colorScheme: ColorScheme) -> Color {
        #if os(macOS)
        Color(nsColor: .windowBackgroundColor)
        #else
        Color(uiColor: .systemGroupedBackground)
        #endif
    }
}

enum TerminalSessionStateScene: String, CaseIterable, Sendable {
    case states
    case terminal
    case lifecycle
    case details

    func title(locale: Locale) -> String {
        let code = locale.identifier
        switch self {
        case .states:
            return AirTTYRouteL10n.text(zhHans: "终端会话状态", en: "Terminal Session States", languageCode: code)
        case .terminal:
            return AirTTYRouteL10n.text(zhHans: "终端上下文", en: "Terminal Context", languageCode: code)
        case .lifecycle:
            return AirTTYRouteL10n.text(zhHans: "关闭、分离与忘记", en: "Close, Detach & Forget", languageCode: code)
        case .details:
            return AirTTYRouteL10n.text(zhHans: "存档详情与策略", en: "Archive Details & Policy", languageCode: code)
        }
    }
}

enum TerminalSessionStateLinkKind: Equatable, Sendable {
    case connecting
    case attached(route: AirTTYRoute)
    case reconnecting(waitedSeconds: Int, queuedBytes: Int, queueFull: Bool)
    case disconnected
    case restoringForeground(savedTime: String)
    case restoredConfirmed(route: AirTTYRoute)
    case backgroundStandby(savedTime: String)
    case historyEnded(savedTime: String)
    case historyUnresumable(savedTime: String)

    var routeBadgeRoute: AirTTYRoute? {
        switch self {
        case let .attached(route), let .restoredConfirmed(route):
            route
        default:
            nil
        }
    }

    var routeBadgeState: AirTTYRouteBadgeState {
        switch self {
        case .connecting, .attached, .restoredConfirmed:
            .observing
        case let .reconnecting(waitedSeconds, _, _):
            .reconnecting(waitedSeconds: waitedSeconds)
        case .disconnected:
            .disconnected
        case .restoringForeground, .backgroundStandby, .historyEnded, .historyUnresumable:
            .hidden
        }
    }

    var isHistoryReadOnly: Bool {
        switch self {
        case .historyEnded, .historyUnresumable: true
        default: false
        }
    }
}

enum TerminalSessionStateControlKind: Equatable, Sendable {
    case controller
    case observerReadOnly(controllerDevice: String)
    case observerSharedWritable(controllerDevice: String)
    case requestingControl(controllerDevice: String)
    case controlGranted
    case controlDenied(reason: String)

    var isReadOnly: Bool {
        switch self {
        case .observerReadOnly, .requestingControl, .controlDenied:
            true
        case .controller, .observerSharedWritable, .controlGranted:
            false
        }
    }
}

enum TerminalSessionStateCheckpointKind: Equatable, Sendable {
    case pending
    case saved(lastSavedTime: String, usedLabel: String)
    case failedIO(lastSavedTime: String?)
    case failedCapacity(lastSavedTime: String?, usedLabel: String)
    case policySensitive
    case policyGuest(ownerDevice: String)

    var hasWarning: Bool {
        switch self {
        case .failedIO, .failedCapacity: true
        default: false
        }
    }

    var isPolicyDisabled: Bool {
        switch self {
        case .policySensitive, .policyGuest: true
        default: false
        }
    }
}

enum TerminalSessionStateNoticeKind: Equatable, Sendable {
    case restoreGap
    case shellReplaced
    case readOnlyInputHint
    case closeDenied(reason: String)
    case terminationUnconfirmed
    case removalFailed(hostExitConfirmed: Bool)
}

struct TerminalSessionStateTabFixture: Identifiable, Equatable, Sendable {
    let id: String
    let name: String
    let subtitle: String
    let isBackgroundStandby: Bool
    let hasArchiveWarning: Bool
}

enum TerminalSessionStateForgetChoice: CaseIterable, Equatable, Sendable {
    case deleteHistoryOnly
    case endProcessAndDelete

    var terminatesProcess: Bool {
        switch self {
        case .deleteHistoryOnly: false
        case .endProcessAndDelete: true
        }
    }
}

struct TerminalSessionStateFixture: Identifiable, Equatable, Sendable {
    let id: String
    let sessionName: String
    let subtitle: String
    var link: TerminalSessionStateLinkKind
    var control: TerminalSessionStateControlKind = .controller
    var checkpoint: TerminalSessionStateCheckpointKind = .saved(lastSavedTime: "14:32", usedLabel: "1.4 MB / 64 MB")
    var notice: TerminalSessionStateNoticeKind? = nil
    var terminalLines: [String] = []

    var requiresCloseConfirmation: Bool {
        !link.isHistoryReadOnly
    }

    var canDetach: Bool {
        !link.isHistoryReadOnly
    }

    var detailContext: AirTTYRouteBadgeDetailContext {
        .init(destination: sessionName, reason: Self.reason(for: link.routeBadgeRoute?.kind))
    }

    private static func reason(for kind: AirTTYRouteKind?) -> String? {
        switch kind {
        case .local: "此会话在本机直接托管运行。"
        case .direct: "已建立到目标 SSH 主机的直连路径。"
        case .lan: "检测到同局域网可达路径，优先走局域网。"
        case .meshDirect: "两台设备已建立点对点 Mesh 直连。"
        case .meshRelay: "无法直连，当前经 Mesh 中继转发。"
        case .jump: "按主机配置经跳板机转发。"
        case nil: nil
        }
    }

    static func sampleRoute(
        _ kind: AirTTYRouteKind,
        rttMs: Int = -1,
        engine: AirTTYEngine = .sshcore,
        via: [String]? = nil,
        bypass: Bool = false
    ) -> AirTTYRoute {
        AirTTYRoute(
            kind: kind,
            engine: kind == .local ? nil : engine,
            via: via,
            rttMs: rttMs,
            bypassTUN: bypass,
            interface: bypass ? "en0" : nil,
            peerService: engine == .netd ? .peer : nil,
            observedAt: Date(timeIntervalSince1970: 1_797_050_400)
        )
    }

    static let directRoute = sampleRoute(.direct, rttMs: 18, bypass: true)
    static let lanRoute = sampleRoute(.lan, rttMs: 3, engine: .netd)
    static let localRoute = sampleRoute(.local)

    static let primaryTerminal = TerminalSessionStateFixture(
        id: "prod-db-2",
        sessionName: "prod-db 2",
        subtitle: "zsh · /srv/releases",
        link: .attached(route: directRoute),
        control: .observerReadOnly(controllerDevice: "Mac Studio"),
        checkpoint: .failedCapacity(lastSavedTime: "14:32", usedLabel: "64 MB / 64 MB"),
        notice: .restoreGap,
        terminalLines: [
            "deploy@prod-db:/srv/releases $ tail -n 4 app.log",
            "14:31:54 INFO  pool=primary active=12 queued=0",
            "14:32:01 INFO  checkpoint=ok wal_lsn=0/1A84C20",
            "14:32:08 WARN  replica lag=42ms recovering",
            "14:32:12 INFO  replica caught up · ready",
        ]
    )

    static let ipadSecondaryPane = TerminalSessionStateFixture(
        id: "staging",
        sessionName: "staging",
        subtitle: "ssh · 直连主机",
        link: .historyEnded(savedTime: "14:18"),
        control: .controller,
        checkpoint: .policySensitive,
        notice: nil,
        terminalLines: [
            "ops@staging:~/deploy $ ./verify.sh --smoke",
            "PASS healthz 200 OK (14 ms)",
            "PASS migrations clean",
            "All 18 checks passed.",
        ]
    )

    static let ipadPrimaryPane = TerminalSessionStateFixture(
        id: "mac-studio-pane",
        sessionName: "prod-db 2",
        subtitle: "Mac Studio · zsh",
        link: .attached(route: lanRoute),
        control: .observerReadOnly(controllerDevice: "Mac Studio"),
        checkpoint: .failedCapacity(lastSavedTime: "14:32", usedLabel: "64 MB / 64 MB"),
        notice: .restoreGap,
        terminalLines: primaryTerminal.terminalLines
    )

    static let macTabs: [TerminalSessionStateTabFixture] = [
        .init(id: "prod-db-2", name: "prod-db 2", subtitle: "未保存 · 上次 14:32", isBackgroundStandby: false, hasArchiveWarning: true),
        .init(id: "build-worker", name: "build-worker", subtitle: "本地存档 · 切换后附着", isBackgroundStandby: true, hasArchiveWarning: false),
        .init(id: "local-shell", name: "这台 Mac", subtitle: "本机 · 已保存 14:32", isBackgroundStandby: false, hasArchiveWarning: false),
    ]

    static let macBackgroundRestoring = TerminalSessionStateFixture(
        id: "build-worker",
        sessionName: "build-worker",
        subtitle: "已切换至前台 · 正在附着原会话",
        link: .restoringForeground(savedTime: "14:10"),
        control: .controller,
        checkpoint: .saved(lastSavedTime: "14:10", usedLabel: "2.1 MB / 64 MB"),
        notice: nil,
        terminalLines: [
            "builder@worker:~/repo $ swift test --parallel",
            "Test Suite 'TerminalSessionCoreTests' passed.",
            "Executed 42 tests, with 0 failures in 1.284 seconds",
        ]
    )

    static func validateFixtures() throws {
        for route in [directRoute, lanRoute, localRoute] {
            try route.validate()
        }
    }
}

struct TerminalSessionStateCopy {
    let locale: Locale
    var code: String { locale.identifier }

    func text(_ zhHans: String, _ en: String) -> String {
        AirTTYRouteL10n.text(zhHans: zhHans, en: en, languageCode: code)
    }

    var connecting: String { text("正在连接…", "Connecting…") }
    var reattaching: String { text("正在续接…", "Reattaching…") }
    var sessionRestored: String { text("已恢复会话", "Session Restored") }
    var backgroundStandby: String { text("本地存档 · 切换后附着", "Saved Screen · Attaches on Switch") }
    var observerReadOnly: String { text("旁观 · 只读", "Observing · Read-Only") }
    var observerShared: String { text("旁观 · 可输入", "Observing · Shared") }
    var readOnlyInputHint: String { text("旁观中，申请控制后可输入", "Observing read-only. Request control to type.") }
    var requestControl: String { text("申请控制", "Request Control") }
    var requestingControl: String { text("正在申请控制…", "Requesting Control…") }
    var controlGranted: String { text("已获得控制", "Control Granted") }
    var requestControlAgain: String { text("重新申请", "Request Again") }
    var reconnectNewShell: String { text("重新连接", "Reconnect") }
    var historyEnded: String { text("上次画面 · 已结束", "Last Screen · Ended") }
    var historyEndedFull: String { text("上次画面 · 会话已结束", "Last Screen · Session Ended") }
    var historyUnresumable: String { text("上次画面 · 只读", "Last Screen · Read-Only") }
    var historyCapabilities: String {
        text(
            "历史画面支持直接复制与搜索（使用现有标准入口）；新开 Shell 须点按「重新连接」。",
            "Copy and search work through standard controls. Choose Reconnect for a new shell."
        )
    }
    var checkpointPending: String { text("待确认存档", "Checking Archive") }
    var checkpointNotSaved: String { text("最新画面未保存", "Latest Screen Not Saved") }
    var policySensitive: String { text("不存档 · 敏感会话", "Not Archived · Sensitive") }
    var policyGuest: String { text("不存档 · 访客会话", "Not Archived · Guest") }
    var restoreGap: String { text("部分历史输出未能恢复", "Part of Session History Could Not Be Restored") }
    var shellReplaced: String { text("已建立新终端 · 断线期间输入未发送", "New Terminal Started · Queued Input Was Discarded") }
    var closeTabActiveMenu: String { text("关闭标签（结束进程）…", "Close Tab (End Process)…") }
    var closeTabEndedMenu: String { text("关闭标签", "Close Tab") }
    var closeTabAndEndAction: String { text("结束进程并关闭", "End Process & Close") }
    var detachSession: String { text("分离（保留后台运行）", "Detach (Keep Running)") }
    var forgetSession: String { text("忘记会话…", "Forget Session…") }
    var deleteHistoryAction: String { text("删除历史", "Delete History") }
    var endAndDeleteAction: String { text("结束进程并删除", "End Process & Delete") }
    var forgetActiveMessage: String {
        text(
            "历史画面将被删除，之后无法恢复上次画面。选择「删除历史」将保留正在运行的进程；选择「结束进程并删除」将先结束进程，确认退出后再删除存档。",
            "Saved history will be deleted and cannot be restored. Choose Delete History to keep the running process, or End Process & Delete to terminate it first."
        )
    }
    var forgetTerminateConfirmMessage: String {
        text(
            "正在运行的进程将被结束且无法恢复；确认宿主进程退出后才会删除本地历史存档。",
            "The running process will be ended and cannot be resumed. Local history is deleted only after host exit is confirmed."
        )
    }

    func forgetDialogTitle(for sessionName: String) -> String {
        text("忘记「\(sessionName)」？", "Forget “\(sessionName)”?")
    }

    func forgetTerminateConfirmTitle(for sessionName: String) -> String {
        text("结束进程并删除「\(sessionName)」？", "End Process & Delete “\(sessionName)”?")
    }

    func title(for choice: TerminalSessionStateForgetChoice, leadsToSecondaryConfirmation: Bool = false) -> String {
        switch choice {
        case .deleteHistoryOnly:
            deleteHistoryAction
        case .endProcessAndDelete:
            leadsToSecondaryConfirmation
                ? text("结束进程并删除…", "End Process & Delete…")
                : endAndDeleteAction
        }
    }
    var retry: String { text("重试", "Retry") }
    var retrySave: String { text("重试保存", "Retry Save") }
    var saveNow: String { text("立即保存", "Save Now") }
    var details: String { text("查看详情", "Details") }
    var dismiss: String { text("知道了", "Dismiss") }
    var close: String { text("关闭", "Close") }
    var cancel: String { text("取消", "Cancel") }

    func controlDenied(_ detail: String) -> String {
        text("未获得控制权 · \(detail)", "Control Not Granted · \(detail)")
    }

    func lastScreen(_ time: String) -> String {
        text("上次画面 · \(time)", "Last Screen · \(time)")
    }

    func savedAt(_ time: String) -> String {
        text("已保存 \(time)", "Saved \(time)")
    }

    func notSavedWithTime(_ time: String?) -> String {
        if let time {
            return text("最新画面未保存 · 上次 \(time)", "Latest Screen Not Saved · Last \(time)")
        }
        return checkpointNotSaved
    }

    func archiveMenuSummary(for status: TerminalSessionStateCheckpointKind) -> String {
        switch status {
        case .pending:
            text("本地存档：待确认…", "Local Archive: Checking…")
        case let .saved(time, _):
            text("本地存档：已保存 \(time)…", "Local Archive: Saved \(time)…")
        case let .failedIO(time), let .failedCapacity(time, _):
            text("本地存档：\(notSavedWithTime(time))…", "Local Archive: \(notSavedWithTime(time))…")
        case .policySensitive:
            text("本地存档：不存档 · 敏感会话…", "Local Archive: Not Archived (Sensitive)…")
        case .policyGuest:
            text("本地存档：不存档 · 访客会话…", "Local Archive: Not Archived (Guest)…")
        }
    }
}
