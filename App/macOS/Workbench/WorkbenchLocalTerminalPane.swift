import SSHMonCore
import SwiftUI

/// Solid-canvas local `This Mac` terminal pane hosting `SSHShellView` over netd-managed `LocalPTYSession`.
///
/// Design invariants (`PLAN §5.2`, `terminal-session-state.md`, `apple-design` HIG):
/// - Terminal canvas stays 100% full-height, solid opaque, and silent during normal controller use.
/// - All interactive lifecycle, control, shared-guest, checkpoint, and safety controls float in
///   compact Liquid Glass capsules inside `canvasOverlay` (zero height shift, zero `SIGWINCH`).
struct WorkbenchLocalTerminalPane: View, Equatable {
    let activeSession: LocalPTYSession
    let onRestartSession: () -> Void

    @Environment(\.colorScheme) private var colorScheme

    nonisolated static func == (lhs: WorkbenchLocalTerminalPane, rhs: WorkbenchLocalTerminalPane) -> Bool {
        lhs.activeSession === rhs.activeSession
    }

    static func canvasColor(for session: LocalPTYSession, colorScheme: ColorScheme) -> Color {
        let isDark = (colorScheme == .dark)
        let theme = SSHTerminalAppearance.resolvedTheme(from: session.appearanceStore, isDark: isDark)
        return Color(nsColor: SSHTerminalAppearance.swiftUICanvasColor(theme: theme, appIsDark: isDark))
    }

    enum PrimaryBanner: Equatable, Identifiable {
        case loading(String), reconnecting(Int), reconciledExited(Int32?)
        case createFailed(AirTTYLocalPTYLaunchError), creationAbandoned
        case attachFailed(String), linkFailed(AirTTYConnError), disconnected
        case observer(holder: String?, requesting: Bool, error: String?, mismatchedSize: TerminalSize?)
        case sharedGuestControlled
        case historyOnly, lifecycle(AirTTYLocalPTYLifecycleNotice), exited(Int32)

        var id: String {
            switch self {
            case .loading(let s): "loading:\(s)"
            case .reconnecting(let n): "reconnecting:\(n)"
            case .reconciledExited(let c): "reconciledExited:\(c.map(String.init) ?? "nil")"
            case .createFailed(let e): "createFailed:\(e.isIndeterminate)"
            case .creationAbandoned: "creationAbandoned"
            case .attachFailed: "attachFailed"
            case .linkFailed(let e): "linkFailed:\(e.code.rawValue)"
            case .disconnected: "disconnected"
            case .observer(_, let r, let e, let sz): "observer:\(r):\(e != nil):\(sz?.cols ?? 0)x\(sz?.rows ?? 0)"
            case .sharedGuestControlled: "sharedGuestControlled"
            case .historyOnly: "historyOnly"
            case .lifecycle: "lifecycle"
            case .exited(let c): "exited:\(c)"
            }
        }
    }

    static func resolvePrimaryBanner(for session: LocalPTYSession) -> PrimaryBanner? {
        guard !session.isDemo else { return nil }
        if let notice = session.lastLifecycleNotice { return .lifecycle(notice) }
        if session.isReconciling { return .loading("正在核对后台会话…") }
        if let reconciled = session.reconciledExit { return .reconciledExited(reconciled.exitCode) }
        if let failure = session.createFailure { return .createFailed(failure) }
        if session.isCreationAbandoned { return .creationAbandoned }
        if session.canRetryAttachOnly {
            return .attachFailed(session.linkError?.message ?? "后台终端已创建，但未能建立附着连接。")
        }
        if let linkError = session.linkError { return .linkFailed(linkError) }
        if session.isHistoryOnly { return .historyOnly }
        if session.isConnecting && !session.isAwaitingInitialControlClaim {
            return .loading(session.isSharedGuestSession ? "正在连接共享访客会话…" : "正在启动本机终端…")
        }
        if case .reconnecting(let attempt, _) = session.sessionState?.link { return .reconnecting(attempt) }
        if case .daemonRestarting = session.sessionState?.link { return .loading("本地后台服务正在重启…") }
        if session.isObserverReadOnly && !session.isAwaitingInitialControlClaim {
            return .observer(
                holder: session.sessionState?.controllerDeviceName,
                requesting: session.isRequestingControl,
                error: session.lastControlClaimError,
                mismatchedSize: session.viewportFit.constrainedRemoteSize
            )
        }
        if session.isSharedGuestSession {
            if session.isControllerAttached { return .sharedGuestControlled }
            if session.isConnected { return .loading(TerminalSharedGuestBannerCopy.awaitingControl) }
        }
        if !session.isRunning, let code = session.exitCode { return .exited(code) }
        if case .ended(nil, nil) = session.sessionState?.link { return .disconnected }
        return nil
    }

    var primaryBanner: PrimaryBanner? {
        Self.resolvePrimaryBanner(for: activeSession)
    }

    var body: some View {
        TerminalStageLeafHost(
            paneID: activeSession.id,
            terminal: activeSession.terminal,
            canvasColor: Self.canvasColor(for: activeSession, colorScheme: colorScheme),
            isCanvasInteractive: true,
            canvasOverlay: {
                WorkbenchLocalTerminalCanvasOverlays(
                    activeSession: activeSession,
                    onRestartSession: onRestartSession
                )
            }
        )
        .onChange(of: colorScheme) { _, next in activeSession.refreshAppearance(isDark: next == .dark) }
        .onAppear { activeSession.refreshAppearance(isDark: colorScheme == .dark) }
    }
}

/// Compact floating top-right Liquid Glass status & control stack for `LocalPTYSession`.
struct WorkbenchLocalTerminalFloatingStatus: View {
    let activeSession: LocalPTYSession
    let isDark: Bool
    let primaryText: Color
    let secondary: Color
    let onRestartSession: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var checkpointPopoverPresented = false

    private typealias PrimaryBanner = WorkbenchLocalTerminalPane.PrimaryBanner

    private var primaryBanner: PrimaryBanner? {
        WorkbenchLocalTerminalPane.resolvePrimaryBanner(for: activeSession)
    }

    static func hasVisibleContent(for session: LocalPTYSession) -> Bool {
        if WorkbenchLocalTerminalPane.resolvePrimaryBanner(for: session) != nil
            || session.checkpointStatus.failure != nil {
            return true
        }
        guard let state = session.sessionState else { return false }
        return state.restoreGap || state.shellReplacedNotice || state.inputNotice != nil
    }

    private var hasAnyVisibleItem: Bool {
        primaryBanner != nil || activeSession.checkpointStatus.failure != nil || oneShotNotice != nil
    }

    var body: some View {
        if hasAnyVisibleItem {
            VStack(alignment: .trailing, spacing: 6) {
                if let banner = primaryBanner { primaryStatusStrip(banner) }
                if let failure = activeSession.checkpointStatus.failure { checkpointFailurePill(failure) }
                if let notice = oneShotNotice {
                    statusStrip(symbol: notice.symbol, tint: secondary, text: notice.text) {
                        actionButton("知道了", systemImage: "xmark", action: notice.dismiss)
                    }
                }
            }
            .transition(.opacity)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.15), value: hasAnyVisibleItem)
        }
    }

    @ViewBuilder
    private func primaryStatusStrip(_ banner: PrimaryBanner) -> some View {
        switch banner {
        case .loading(let title):
            let canStopShared = activeSession.isSharedGuestSession && activeSession.isTerminateSharedGuestAvailable
            loadingStrip(title, hasActions: canStopShared) {
                if canStopShared, let terminate = activeSession.onTerminateSharedGuest {
                    terminateSharedGuestButton(terminate)
                }
            }
        case .reconnecting(let attempt):
            loadingStrip("正在重连本机终端（第 \(attempt) 次）…") {
                actionButton("重新连接", systemImage: "arrow.clockwise") { activeSession.reconnectNow() }
            }
        case .reconciledExited(let code):
            let text = code.map { "已退出（退出码 \($0)）" } ?? "已退出（退出码未知）"
            statusStrip(symbol: "terminal", tint: code == 0 ? secondary : MonitorColor.coral, text: text, hasActions: false) {
                EmptyView()
            }
        case .createFailed(let error):
            let symbol = switch error {
            case .policyDenied: "lock.shield"
            case .upgradeRequired: "arrow.up.circle"
            default: "exclamationmark.triangle"
            }
            let hasActions: Bool = if error.isIndeterminate { true }
                else if case .policyDenied = error { false }
                else if case .upgradeRequired = error { false }
                else { true }
            statusStrip(symbol: symbol, tint: MonitorColor.coral, text: error.userFacingSummary, hasActions: hasActions) {
                if error.isIndeterminate {
                    HStack(spacing: 4) {
                        actionButton("检查后台会话", systemImage: "magnifyingglass") {
                            Task { _ = await activeSession.reconcileIndeterminateCreation() }
                        }
                        actionButton("放弃创建", systemImage: "xmark.circle") {
                            activeSession.abandonIndeterminateCreation()
                        }
                    }
                } else if case .policyDenied = error { EmptyView() }
                else if case .upgradeRequired = error { EmptyView() }
                else { actionButton("新建会话重试", systemImage: "arrow.clockwise", action: onRestartSession) }
            }
        case .creationAbandoned:
            statusStrip(symbol: "terminal", tint: secondary, text: "已放弃本次创建") {
                actionButton("新建会话", systemImage: "plus.circle", action: onRestartSession)
            }
        case .attachFailed(let message):
            statusStrip(symbol: "exclamationmark.triangle", tint: MonitorColor.coral, text: "后台终端已创建，但附着失败：\(message)") {
                HStack(spacing: 4) {
                    actionButton("重新附着", systemImage: "arrow.triangle.2.circlepath") { activeSession.retryAttach() }
                    actionButton("新建会话", systemImage: "plus.circle", action: onRestartSession)
                }
            }
        case .linkFailed(let error):
            let symbol = error.code == .policyDenied ? "lock.shield"
                : (error.code == .upgradeRequired ? "arrow.up.circle" : "exclamationmark.triangle")
            let text = error.message.isEmpty ? "本机终端连接失败" : error.message
            statusStrip(symbol: symbol, tint: MonitorColor.coral, text: text, hasActions: activeSession.terminal.resumeCommand != nil) {
                resumeAction
            }
        case .disconnected:
            statusStrip(symbol: "exclamationmark.triangle", tint: secondary, text: "本机终端连接已断开", hasActions: activeSession.terminal.resumeCommand != nil) {
                resumeAction
            }
        case .observer(let holder, let requesting, let error, let mismatchedSize):
            let isShared = activeSession.isSharedGuestSession
            let text = isShared
                ? TerminalSharedGuestBannerCopy.observer(holder: holder, error: error, mismatchedSize: mismatchedSize)
                : TerminalSessionStatusBanner.observerBannerText(holder: holder, error: error, mismatchedSize: mismatchedSize)
            statusStrip(symbol: isShared ? "person.2" : "eye", tint: secondary, text: text, fixedSingleLineHeight: 34) {
                HStack(spacing: 4) {
                    if requesting {
                        HStack(spacing: 5) {
                            progressIndicator(fallbackSymbol: "hourglass")
                            Text("正在申请控制…").font(.system(size: 11.5, weight: .medium))
                        }
                        .foregroundStyle(secondary).frame(minHeight: 28).padding(.horizontal, 6)
                        .accessibilityLabel("正在申请输入控制")
                    } else {
                        actionButton(error == nil ? "接管控制" : "重新申请", systemImage: "hand.raised") {
                            Task { _ = await activeSession.requestControl() }
                        }
                    }
                    if isShared, activeSession.isTerminateSharedGuestAvailable, let terminate = activeSession.onTerminateSharedGuest {
                        terminateSharedGuestButton(terminate)
                    }
                }
            }
        case .sharedGuestControlled:
            let canStop = activeSession.isTerminateSharedGuestAvailable
            statusStrip(
                symbol: "person.2.fill",
                tint: MonitorColor.mint,
                text: TerminalSharedGuestBannerCopy.controlled,
                fixedSingleLineHeight: 34,
                hasActions: canStop
            ) {
                if canStop, let terminate = activeSession.onTerminateSharedGuest {
                    terminateSharedGuestButton(terminate)
                }
            }
        case .historyOnly:
            statusStrip(symbol: "clock.arrow.circlepath", tint: secondary, text: "上次画面 · 只读（可阅读、复制与搜索）", hasActions: activeSession.terminal.resumeCommand != nil) {
                resumeAction
            }
        case .lifecycle(let notice):
            switch notice {
            case .closeDenied(let reason):
                statusStrip(symbol: "lock.slash", tint: MonitorColor.coral, text: "仅控制者可结束，可在会话列表结束。\(reason)") {
                    actionButton("知道了", systemImage: "xmark") { activeSession.clearLifecycleNotice() }
                }
            case .terminationUnconfirmed(let message):
                statusStrip(symbol: "exclamationmark.circle", tint: MonitorColor.coral, text: message) {
                    HStack(spacing: 4) {
                        if activeSession.createFailure?.isIndeterminate == true {
                            actionButton("检查后台会话", systemImage: "magnifyingglass") {
                                Task { _ = await activeSession.reconcileIndeterminateCreation() }
                            }
                        }
                        actionButton("知道了", systemImage: "xmark") { activeSession.clearLifecycleNotice() }
                    }
                }
            case .removalFailed(let hostExitConfirmed):
                let msg = hostExitConfirmed ? "进程已结束，但历史存档删除失败" : "历史存档删除失败"
                let retry = activeSession.terminal.sessionCommands().first(where: { $0.action == .retryRemoval })
                statusStrip(symbol: "archivebox", tint: MonitorColor.coral, text: msg, hasActions: retry != nil) {
                    if let retry {
                        actionButton("重试删除", systemImage: "trash") { retry.perform() }
                    }
                }
            case .targetChanged:
                statusStrip(symbol: "exclamationmark.circle", tint: secondary, text: "会话已变化，未执行") {
                    actionButton("知道了", systemImage: "xmark") { activeSession.clearLifecycleNotice() }
                }
            }
        case .exited(let code):
            statusStrip(symbol: "terminal", tint: code == 0 ? secondary : MonitorColor.coral, text: "进程已退出（状态码 \(code)）", hasActions: activeSession.terminal.resumeCommand != nil) {
                resumeAction
            }
        }
    }

    private func terminateSharedGuestButton(_ action: @escaping () -> Void) -> some View {
        TerminalFloatingCapsuleButton(
            title: "中断",
            systemImage: "stop.circle",
            primaryText: primaryText,
            isDark: isDark,
            emphasis: .destructive,
            accessibilityHintText: "中断共享访客会话",
            action: action
        )
    }

    @ViewBuilder private var resumeAction: some View {
        if let command = activeSession.terminal.resumeCommand {
            actionButton(command.title, systemImage: "arrow.clockwise", action: command.perform)
        }
    }

    private func checkpointFailurePill(_ failure: TerminalCheckpointFailure) -> some View {
        Button { checkpointPopoverPresented.toggle() } label: {
            Label("存档暂未保存", systemImage: "exclamationmark.circle")
                .font(.system(size: 11.5, weight: .medium)).foregroundStyle(primaryText)
                .padding(.horizontal, 10).padding(.vertical, 4)
        }
        .buttonStyle(WorkbenchPressableStyle(cornerRadius: 14, minWidth: 28, minHeight: 28))
        .modifier(TerminalFloatingGlassSurface(isDark: isDark, cornerRadius: 14))
        .help("查看本地终端存档保存失败详情")
        .accessibilityLabel("本地终端存档暂未保存，点按查看详情并重试")
        .popover(isPresented: $checkpointPopoverPresented, arrowEdge: .bottom) {
            VStack(alignment: .leading, spacing: 10) {
                Label("本地存档暂未保存", systemImage: "archivebox")
                    .font(.system(size: 13, weight: .semibold)).foregroundStyle(primaryText)
                Text(checkpointDetail(failure))
                    .font(.system(size: 12)).foregroundStyle(secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if let savedAt = activeSession.checkpointStatus.lastSavedAt {
                    Text("上次成功保存：\(savedAt.formatted(date: .omitted, time: .shortened))")
                        .font(.system(size: 11.5)).monospacedDigit().foregroundStyle(secondary)
                }
                actionButton("重试保存", systemImage: "arrow.clockwise") {
                    Task { await activeSession.saveCheckpoint(); checkpointPopoverPresented = false }
                }
            }
            .padding(14).frame(width: 280)
        }
    }

    private struct OneShotNotice: Identifiable {
        let id: String, symbol: String, text: String, dismiss: () -> Void
    }

    private var oneShotNotice: OneShotNotice? {
        guard let core = activeSession.core, let state = activeSession.sessionState else { return nil }
        if state.restoreGap {
            return OneShotNotice(id: "gap", symbol: "exclamationmark.circle", text: "部分历史输出未能恢复") { core.clearRestoreGap() }
        }
        if state.shellReplacedNotice {
            return OneShotNotice(id: "replaced", symbol: "terminal", text: "已建立新终端，断线期间输入未发送") { core.clearShellReplacedNotice() }
        }
        if let inputNotice = state.inputNotice {
            let text = switch inputNotice {
            case .denied(let reason): reason.isEmpty ? "当前处于只读旁观，输入未发送" : reason
            case .discarded(let bytes): "已丢弃 \(bytes) 字节未发送输入"
            case .queueFull(let bytes): "离线输入队列已满，未接收 \(bytes) 字节"
            }
            return OneShotNotice(id: "input", symbol: "keyboard", text: text) { core.clearInputNotice() }
        }
        return nil
    }

    private func loadingStrip<Actions: View>(
        _ title: String,
        hasActions: Bool = true,
        @ViewBuilder actions: () -> Actions
    ) -> some View {
        HStack(spacing: 8) {
            progressIndicator(fallbackSymbol: "arrow.triangle.2.circlepath")
            Text(title).font(.system(size: 11.5, weight: .medium)).monospacedDigit().foregroundStyle(primaryText)
                .lineLimit(1).truncationMode(.tail)
            actions().layoutPriority(1)
        }
        .padding(.leading, 11).padding(.trailing, hasActions ? 6 : 11).padding(.vertical, 5)
        .frame(minHeight: 34)
        .modifier(TerminalFloatingGlassSurface(isDark: isDark))
    }

    private func statusStrip<Actions: View>(
        symbol: String, tint: Color, text: String,
        fixedSingleLineHeight: CGFloat? = nil,
        hasActions: Bool = true,
        @ViewBuilder actions: () -> Actions
    ) -> some View {
        TerminalFloatingCapsuleStrip(
            symbol: symbol, tint: tint, text: text,
            primaryText: primaryText, isDark: isDark,
            fixedSingleLineHeight: fixedSingleLineHeight,
            hasActions: hasActions, actions: actions
        )
    }

    @ViewBuilder
    private func progressIndicator(fallbackSymbol: String) -> some View {
        if reduceMotion {
            Image(systemName: fallbackSymbol).font(.system(size: 12, weight: .medium)).foregroundStyle(secondary).accessibilityHidden(true)
        } else {
            ProgressView().controlSize(.small).accessibilityHidden(true)
        }
    }

    private func actionButton(_ title: String, systemImage: String, action: @escaping () -> Void) -> some View {
        TerminalFloatingCapsuleButton(
            title: title, systemImage: systemImage, primaryText: primaryText, isDark: isDark, action: action
        )
    }

    private func checkpointDetail(_ failure: TerminalCheckpointFailure) -> String {
        switch failure {
        case .capacityExceeded: return "本地存档空间已达上限，最新画面暂未保存。请清理不需要的会话历史后重试。"
        case .encoding: return "序列化当前终端画面失败，最新画面暂未保存。"
        case .io: return "写入本地存档文件失败，请检查磁盘空间或目录权限后重试。"
        }
    }
}
