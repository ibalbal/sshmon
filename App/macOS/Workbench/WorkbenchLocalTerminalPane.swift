import SSHMonCore
import SwiftUI

/// Solid-canvas local `This Mac` terminal stage hosting `SSHShellView` over netd-managed `LocalPTYSession`.
///
/// Design invariants (`PLAN §5.2`, `terminal-session-state.md`, `interaction-motion.md`):
/// - Terminal canvas stays solid opaque and silent during normal controller use.
/// - Transient/error/control/checkpoint indicators live in a single compact top functional bar
///   (never bottom, never modal alerts, never injecting text into terminal output).
/// - Uses `fade.quick` (`0.15s easeOut`), honoring `accessibilityReduceMotion`, `accessibilityReduceTransparency`,
///   and `colorSchemeContrast`. Reserves `"需要你"` strictly for external approval requests.
struct WorkbenchLocalTerminalPane: View, Equatable {
    let activeSession: LocalPTYSession
    let onRestartSession: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var checkpointPopoverPresented = false

    private static let quickFadeDuration: Double = 0.15

    nonisolated static func == (lhs: WorkbenchLocalTerminalPane, rhs: WorkbenchLocalTerminalPane) -> Bool {
        lhs.activeSession === rhs.activeSession
    }

    private var canvasColor: Color {
        let isDark = (colorScheme == .dark)
        let theme = SSHTerminalAppearance.resolvedTheme(from: activeSession.appearanceStore, isDark: isDark)
        return Color(nsColor: SSHTerminalAppearance.swiftUICanvasColor(theme: theme, appIsDark: isDark))
    }

    private var quickFade: Animation? { reduceMotion ? nil : .easeOut(duration: Self.quickFadeDuration) }

    var body: some View {
        VStack(spacing: 0) {
            if primaryBanner != nil || activeSession.checkpointStatus.failure != nil || oneShotNotice != nil {
                topStatusChrome.padding(.horizontal, 12).padding(.vertical, 6).transition(.opacity)
            }
            TerminalEmulatorSurface(sessionID: activeSession.id, view: activeSession.terminal)
                .equatable()
                .overlay(alignment: .bottomTrailing) {
                    JumpToLatestOverlay(hint: .init(count: activeSession.core?.historyOutputCount)) {
                        activeSession.terminal.returnToLatest()
                        activeSession.terminal.requestFocusWhenAttached()
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(canvasColor)
        .animation(quickFade, value: statusAnimationKey)
        .onChange(of: colorScheme) { _, next in activeSession.refreshAppearance(isDark: next == .dark) }
        .onAppear { activeSession.refreshAppearance(isDark: colorScheme == .dark) }
    }

    // MARK: - Top Functional Chrome

    private var statusAnimationKey: String {
        let p = primaryBanner?.id ?? "none", n = oneShotNotice?.id ?? "none"
        let c = activeSession.checkpointStatus.failure.map { String(describing: $0) } ?? "ok"
        return "\(p)|\(n)|\(c)|\(activeSession.isRequestingControl)"
    }

    private var topStatusChrome: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                if let banner = primaryBanner { primaryStatusStrip(banner) }
                Spacer(minLength: 8)
                if let failure = activeSession.checkpointStatus.failure { checkpointFailurePill(failure) }
            }
            if let notice = oneShotNotice {
                statusStrip(symbol: notice.symbol, tint: MonitorColor.secondary, text: notice.text, cornerRadius: 8) {
                    actionButton("知道了", systemImage: "xmark", action: notice.dismiss)
                }
            }
        }
    }

    enum PrimaryBanner: Equatable, Identifiable {
        case loading(String), reconnecting(Int), reconciledExited(Int32?)
        case createFailed(AirTTYLocalPTYLaunchError), creationAbandoned
        case attachFailed(String), linkFailed(AirTTYConnError), disconnected
        case observer(holder: String?, requesting: Bool, error: String?, mismatchedSize: TerminalSize?), constrainedWritable(remoteSize: TerminalSize), historyOnly
        case lifecycle(AirTTYLocalPTYLifecycleNotice), exited(Int32)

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
            case .constrainedWritable(let sz): "constrained:\(sz.cols)x\(sz.rows)"
            case .historyOnly: "historyOnly"
            case .lifecycle: "lifecycle"
            case .exited(let c): "exited:\(c)"
            }
        }
    }

    var primaryBanner: PrimaryBanner? {
        guard !activeSession.isDemo else { return nil }
        if let notice = activeSession.lastLifecycleNotice { return .lifecycle(notice) }
        if activeSession.isReconciling { return .loading("正在核对后台会话…") }
        if let reconciled = activeSession.reconciledExit { return .reconciledExited(reconciled.exitCode) }
        if let failure = activeSession.createFailure { return .createFailed(failure) }
        if activeSession.isCreationAbandoned { return .creationAbandoned }
        if activeSession.canRetryAttachOnly {
            return .attachFailed(activeSession.linkError?.message ?? "后台终端已创建，但未能建立附着连接。")
        }
        if let linkError = activeSession.linkError { return .linkFailed(linkError) }
        if activeSession.isHistoryOnly { return .historyOnly }
        if activeSession.isConnecting { return .loading("正在启动本机终端…") }
        if case .reconnecting(let attempt, _) = activeSession.sessionState?.link { return .reconnecting(attempt) }
        if case .daemonRestarting = activeSession.sessionState?.link { return .loading("本地后台服务正在重启…") }
        if activeSession.isObserverReadOnly {
            let mismatched = activeSession.hasViewportSizeMismatch ? activeSession.remoteGridSize : nil
            return .observer(
                holder: activeSession.sessionState?.controllerDeviceName,
                requesting: activeSession.isRequestingControl,
                error: activeSession.lastControlClaimError,
                mismatchedSize: mismatched
            )
        }
        if activeSession.hasViewportSizeMismatch, let remote = activeSession.remoteGridSize {
            return .constrainedWritable(remoteSize: remote)
        }
        if !activeSession.isRunning, let code = activeSession.exitCode { return .exited(code) }
        if case .ended(nil, nil) = activeSession.sessionState?.link { return .disconnected }
        return nil
    }

    @ViewBuilder
    private func primaryStatusStrip(_ banner: PrimaryBanner) -> some View {
        switch banner {
        case .loading(let title):
            loadingStrip(title) { EmptyView() }.accessibilityElement(children: .combine)
        case .reconnecting(let attempt):
            loadingStrip("正在重连本机终端（第 \(attempt) 次）…") {
                actionButton("重新连接", systemImage: "arrow.clockwise") { activeSession.reconnectNow() }
            }
        case .reconciledExited(let code):
            let text = code.map { "已退出（退出码 \($0)）" } ?? "已退出（退出码未知）"
            statusStrip(symbol: "terminal", tint: code == 0 ? MonitorColor.secondary : MonitorColor.coral, text: text) { EmptyView() }
        case .createFailed(let error):
            let symbol = switch error {
            case .policyDenied: "lock.shield"
            case .upgradeRequired: "arrow.up.circle"
            default: "exclamationmark.triangle"
            }
            statusStrip(symbol: symbol, tint: MonitorColor.coral, text: error.userFacingSummary) {
                if error.isIndeterminate {
                    actionButton("检查后台会话", systemImage: "magnifyingglass") {
                        Task { _ = await activeSession.reconcileIndeterminateCreation() }
                    }
                    actionButton("放弃创建", systemImage: "xmark.circle") {
                        activeSession.abandonIndeterminateCreation()
                    }
                } else if case .policyDenied = error { EmptyView() }
                else if case .upgradeRequired = error { EmptyView() }
                else { actionButton("新建会话重试", systemImage: "arrow.clockwise", action: onRestartSession) }
            }

        case .creationAbandoned:
            statusStrip(symbol: "terminal", tint: MonitorColor.secondary, text: "已放弃本次创建") {
                actionButton("新建会话", systemImage: "plus.circle", action: onRestartSession)
            }
        case .attachFailed(let message):
            statusStrip(symbol: "exclamationmark.triangle", tint: MonitorColor.coral, text: "后台终端已创建，但附着失败：\(message)") {
                actionButton("重新附着", systemImage: "arrow.triangle.2.circlepath") { activeSession.retryAttach() }
                actionButton("新建会话", systemImage: "plus.circle", action: onRestartSession)
            }
        case .linkFailed(let error):
            let symbol = error.code == .policyDenied ? "lock.shield"
                : (error.code == .upgradeRequired ? "arrow.up.circle" : "exclamationmark.triangle")
            let text = error.message.isEmpty ? "本机终端连接失败" : error.message
            statusStrip(symbol: symbol, tint: MonitorColor.coral, text: text) {
                resumeAction
            }
        case .disconnected:
            statusStrip(symbol: "exclamationmark.triangle", tint: MonitorColor.secondary, text: "本机终端连接已断开") {
                resumeAction
            }
        case .observer(let holder, let requesting, let error, let mismatchedSize):
            let text = TerminalSessionStatusBanner.observerBannerText(
                holder: holder, error: error, mismatchedSize: mismatchedSize
            )
            statusStrip(symbol: "eye", tint: MonitorColor.secondary, text: text) {
                if requesting {
                    HStack(spacing: 5) {
                        progressIndicator(fallbackSymbol: "hourglass")
                        Text("正在申请控制…").font(.system(size: 11.5, weight: .medium))
                    }
                    .foregroundStyle(MonitorColor.secondary).frame(minHeight: 28).accessibilityLabel("正在申请输入控制")
                } else {
                    actionButton(error == nil ? "接管控制" : "重新申请", systemImage: "hand.raised") {
                        Task { _ = await activeSession.requestControl() }
                    }
                }
            }

        case .constrainedWritable(let remoteSize):
            statusStrip(
                symbol: "rectangle.arrowtriangle.2.inward",
                tint: MonitorColor.secondary,
                text: TerminalSessionStatusBanner.constrainedWritableBannerText(remoteSize: remoteSize)
            ) { EmptyView() }

        case .historyOnly:
            statusStrip(symbol: "clock.arrow.circlepath", tint: MonitorColor.secondary, text: "上次画面 · 只读（可阅读、复制与搜索）") {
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
                    if activeSession.createFailure?.isIndeterminate == true {
                        actionButton("检查后台会话", systemImage: "magnifyingglass") {
                            Task { _ = await activeSession.reconcileIndeterminateCreation() }
                        }
                    }
                    actionButton("知道了", systemImage: "xmark") { activeSession.clearLifecycleNotice() }
                }
            case .removalFailed(let hostExitConfirmed):
                let msg = hostExitConfirmed ? "进程已结束，但历史存档删除失败" : "历史存档删除失败"
                statusStrip(symbol: "archivebox", tint: MonitorColor.coral, text: msg) {
                    if let retry = activeSession.terminal.sessionCommands().first(where: { $0.action == .retryRemoval }) {
                        actionButton("重试删除", systemImage: "trash") { retry.perform() }
                    }
                }
            case .targetChanged:
                statusStrip(symbol: "exclamationmark.circle", tint: MonitorColor.secondary, text: "会话已变化，未执行") {
                    actionButton("知道了", systemImage: "xmark") { activeSession.clearLifecycleNotice() }
                }
            }

        case .exited(let code):
            statusStrip(symbol: "terminal", tint: code == 0 ? MonitorColor.secondary : MonitorColor.coral, text: "进程已退出（状态码 \(code)）") {
                resumeAction
            }
        }
    }

    // MARK: - Checkpoint Failure Popover & One-Shot Notices

    @ViewBuilder private var resumeAction: some View {
        if let command = activeSession.terminal.resumeCommand {
            actionButton(command.title, systemImage: "arrow.clockwise", action: command.perform)
        }
    }

    private func checkpointFailurePill(_ failure: TerminalCheckpointFailure) -> some View {
        Button { checkpointPopoverPresented.toggle() } label: {
            Label("存档暂未保存", systemImage: "exclamationmark.circle")
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(MonitorColor.text)
                .padding(.horizontal, 10).padding(.vertical, 4)
        }
        .buttonStyle(WorkbenchPressableStyle(cornerRadius: 10, minWidth: 28, minHeight: 28))
        .modifier(WorkbenchGlassSurface(cornerRadius: 10))
        .help("查看本地终端存档保存失败详情")
        .accessibilityLabel("本地终端存档暂未保存，点按查看详情并重试")
        .popover(isPresented: $checkpointPopoverPresented, arrowEdge: .top) {
            VStack(alignment: .leading, spacing: 10) {
                Label("本地存档暂未保存", systemImage: "archivebox")
                    .font(.system(size: 13, weight: .semibold)).foregroundStyle(MonitorColor.text)
                Text(checkpointDetail(failure))
                    .font(.system(size: 12)).foregroundStyle(MonitorColor.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if let savedAt = activeSession.checkpointStatus.lastSavedAt {
                    Text("上次成功保存：\(savedAt.formatted(date: .omitted, time: .shortened))")
                        .font(.system(size: 11.5)).monospacedDigit().foregroundStyle(MonitorColor.secondary)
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

    // MARK: - Shared Controls

    private func loadingStrip<Actions: View>(_ title: String, @ViewBuilder actions: () -> Actions) -> some View {
        HStack(spacing: 8) {
            progressIndicator(fallbackSymbol: "arrow.triangle.2.circlepath")
            Text(title).font(.system(size: 11.5, weight: .medium)).monospacedDigit().foregroundStyle(MonitorColor.text)
            actions()
        }
        .padding(.horizontal, 10).padding(.vertical, 5)
        .modifier(WorkbenchGlassSurface(cornerRadius: 10))
    }

    private func statusStrip<Actions: View>(
        symbol: String, tint: Color, text: String, cornerRadius: CGFloat = 10,
        @ViewBuilder actions: () -> Actions
    ) -> some View {
        HStack(spacing: 8) {
            Image(systemName: symbol)
                .font(.system(size: 12, weight: .semibold)).foregroundStyle(tint).accessibilityHidden(true)
            Text(text)
                .font(.system(size: 11.5, weight: .medium)).monospacedDigit()
                .foregroundStyle(MonitorColor.text).lineLimit(2)
            actions()
        }
        .padding(.horizontal, 10).padding(.vertical, 4)
        .modifier(WorkbenchGlassSurface(cornerRadius: cornerRadius))
    }

    @ViewBuilder
    private func progressIndicator(fallbackSymbol: String) -> some View {
        if reduceMotion {
            Image(systemName: fallbackSymbol)
                .font(.system(size: 12, weight: .medium)).foregroundStyle(MonitorColor.secondary).accessibilityHidden(true)
        } else {
            ProgressView().controlSize(.small).accessibilityHidden(true)
        }
    }

    private func actionButton(_ title: String, systemImage: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: systemImage)
                .font(.system(size: 11.5, weight: .semibold)).foregroundStyle(MonitorColor.text)
                .padding(.horizontal, 8).padding(.vertical, 4)
        }
        .buttonStyle(WorkbenchPressableStyle(cornerRadius: 8, minWidth: 28, minHeight: 28))
        .accessibilityLabel(title)
    }

    private func checkpointDetail(_ failure: TerminalCheckpointFailure) -> String {
        switch failure {
        case .capacityExceeded: return "本地存档空间已达上限，最新画面暂未保存。请清理不需要的会话历史后重试。"
        case .encoding: return "序列化当前终端画面失败，最新画面暂未保存。"
        case .io: return "写入本地存档文件失败，请检查磁盘空间或目录权限后重试。"
        }
    }
}
