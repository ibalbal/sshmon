import Foundation
import SSHMonCore
import SwiftUI

/// Compact floating top-right Liquid Glass status & control capsules for remote `SSHTerminalSession`
/// panes (`P2-05C` §3.4, `apple-design` HIG).
///
/// Design invariants:
/// - Silent during normal controller operation (zero permanent clutter on the terminal canvas).
/// - Floats inside `canvasOverlay` (never alters terminal canvas height, zero `SIGWINCH`).
/// - Never reuses `"需要你"` / copper approval styling for session-state, checkpoint, or control notices.
/// - Honors `accessibilityReduceMotion`, `accessibilityReduceTransparency`, `colorSchemeContrast`,
///   and `>= 28×28pt` macOS hit targets.
struct TerminalSessionStatusBanner: View {
    let session: SSHTerminalSession
    let isDark: Bool
    let primaryText: Color
    let secondary: Color
    let mint: Color
    let lineSeparator: Color

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var checkpointPopoverPresented = false

    enum PrimaryState: Equatable, Identifiable {
        case lifecycle(SSHTerminalSession.LifecycleNotice)
        case observer(holder: String?, requesting: Bool, error: String?, mismatchedSize: TerminalSize?)
        case sharedGuestAwaitingControl
        case sharedGuestControlled
        case historyOnly(savedAt: Date?)

        var id: String {
            switch self {
            case .lifecycle(let n): "lifecycle:\(String(describing: n))"
            case .observer(_, let r, let e, let sz): "observer:\(r):\(e != nil):\(sz?.cols ?? 0)x\(sz?.rows ?? 0)"
            case .sharedGuestAwaitingControl: "sharedGuestAwaitingControl"
            case .sharedGuestControlled: "sharedGuestControlled"
            case .historyOnly: "historyOnly"
            }
        }
    }

    static func resolvePrimaryState(for session: SSHTerminalSession) -> PrimaryState? {
        guard !session.isDemo else { return nil }
        if let notice = session.lastLifecycleNotice { return .lifecycle(notice) }
        if session.isHistoryOnly {
            let savedAt: Date? = {
                if case .restored(let d) = session.sessionState?.link { return d }
                return session.checkpointStatus.lastSavedAt
            }()
            return .historyOnly(savedAt: savedAt)
        }
        if session.isObserverReadOnly {
            return .observer(
                holder: session.controllerDeviceName,
                requesting: session.isRequestingControl,
                error: session.lastControlClaimError,
                mismatchedSize: session.viewportFit.constrainedRemoteSize
            )
        }
        if session.isSharedGuestSession {
            if session.isControllerAttached { return .sharedGuestControlled }
            if session.isLiveAttached { return .sharedGuestAwaitingControl }
        }
        return nil
    }

    static func hasVisibleContent(for session: SSHTerminalSession) -> Bool {
        resolvePrimaryState(for: session) != nil
            || session.checkpointStatus.failure != nil
            || session.checkpointPolicyNote != nil
            || (!session.isDemo && session.core != nil
                && (session.restoreGap || session.shellReplacedNotice || session.inputNotice != nil))
    }

    var primaryState: PrimaryState? { Self.resolvePrimaryState(for: session) }

    private struct OneShotNotice: Identifiable {
        let id: String, symbol: String, text: String, dismiss: () -> Void
    }

    private var oneShotNotice: OneShotNotice? {
        guard !session.isDemo, let core = session.core else { return nil }
        if session.restoreGap {
            return OneShotNotice(id: "gap", symbol: "exclamationmark.circle", text: "部分输出未能恢复") { core.clearRestoreGap() }
        }
        if session.shellReplacedNotice {
            return OneShotNotice(id: "replaced", symbol: "terminal", text: "已建立新终端，断线期间输入未发送") { core.clearShellReplacedNotice() }
        }
        if let inputNotice = session.inputNotice {
            let text: String = switch inputNotice {
            case .denied(let reason): reason.isEmpty ? "当前处于只读旁观，输入未发送" : reason
            case .discarded(let bytes): "已丢弃 \(bytes) 字节未发送输入"
            case .queueFull(let bytes): "离线输入队列已满，未接收 \(bytes) 字节"
            }
            return OneShotNotice(id: "input", symbol: "keyboard", text: text) { core.clearInputNotice() }
        }
        return nil
    }

    private var hasAnyVisibleRow: Bool {
        primaryState != nil || session.checkpointStatus.failure != nil
            || oneShotNotice != nil || session.checkpointPolicyNote != nil
    }

    var body: some View {
        if hasAnyVisibleRow {
            VStack(alignment: .trailing, spacing: 6) {
                if let state = primaryState { primaryRow(state) }
                if let failure = session.checkpointStatus.failure {
                    checkpointFailureButton(failure)
                } else if let policyNote = session.checkpointPolicyNote {
                    policyNotePill(policyNote)
                }
                if let notice = oneShotNotice {
                    strip(symbol: notice.symbol, tint: secondary, text: notice.text) {
                        actionButton("知道了", systemImage: "xmark", action: notice.dismiss)
                    }
                }
            }
            .transition(.opacity)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.15), value: hasAnyVisibleRow)
        }
    }

    static func observerBannerText(holder: String?, error: String?, mismatchedSize: TerminalSize?) -> String {
        if let error, !error.isEmpty {
            if let holder, !holder.isEmpty { return "未获得控制权 · \(holder) 仍持有" }
            return "未获得控制权：\(error)"
        }
        if let size = mismatchedSize {
            if let holder, !holder.isEmpty { return "远端尺寸 \(size.cols)×\(size.rows)（由 \(holder) 控制）" }
            return "远端尺寸 \(size.cols)×\(size.rows)（只读旁观）"
        }
        if let holder, !holder.isEmpty { return "旁观 · 只读（\(holder)）" }
        return "旁观 · 只读"
    }

    static func constrainedWritableBannerText(remoteSize: TerminalSize) -> String {
        "实际尺寸 \(remoteSize.cols)×\(remoteSize.rows)"
    }

    @ViewBuilder
    private func primaryRow(_ state: PrimaryState) -> some View {
        switch state {
        case .observer(let holder, let requesting, let error, let mismatchedSize):
            let isShared = session.isSharedGuestSession
            let text = isShared
                ? TerminalSharedGuestBannerCopy.observer(holder: holder, error: error, mismatchedSize: mismatchedSize)
                : Self.observerBannerText(holder: holder, error: error, mismatchedSize: mismatchedSize)
            strip(symbol: isShared ? "person.2" : "eye", tint: secondary, text: text, fixedSingleLineHeight: 34) {
                HStack(spacing: 4) {
                    if requesting {
                        HStack(spacing: 5) {
                            if reduceMotion {
                                Image(systemName: "hourglass").font(.system(size: 11, weight: .medium)).accessibilityHidden(true)
                            } else {
                                ProgressView().controlSize(.small).accessibilityHidden(true)
                            }
                            Text("正在申请控制…").font(.system(size: 11.5, weight: .medium))
                        }
                        .foregroundStyle(secondary).frame(minHeight: 28).padding(.horizontal, 6)
                        .accessibilityLabel("正在申请输入控制")
                    } else {
                        actionButton(error == nil ? "接管控制" : "重新申请", systemImage: "hand.raised") {
                            performTakeoverAction()
                        }
                    }
                    if isShared, session.isTerminateSharedGuestAvailable, let terminate = session.onTerminateSharedGuest {
                        terminateSharedGuestButton(terminate)
                    }
                }
            }

        case .sharedGuestAwaitingControl:
            let canStop = session.isTerminateSharedGuestAvailable
            strip(symbol: "person.2", tint: secondary, text: TerminalSharedGuestBannerCopy.awaitingControl,
                  fixedSingleLineHeight: 34, hasActions: canStop) {
                if canStop, let terminate = session.onTerminateSharedGuest {
                    terminateSharedGuestButton(terminate)
                }
            }

        case .sharedGuestControlled:
            let canStop = session.isTerminateSharedGuestAvailable
            strip(symbol: "person.2.fill", tint: mint, text: TerminalSharedGuestBannerCopy.controlled,
                  fixedSingleLineHeight: 34, hasActions: canStop) {
                if canStop, let terminate = session.onTerminateSharedGuest {
                    terminateSharedGuestButton(terminate)
                }
            }

        case .historyOnly(let savedAt):
            let text = savedAt.map { "上次画面 · \($0.formatted(date: .omitted, time: .shortened))" } ?? "上次画面 · 只读"
            strip(symbol: "clock.arrow.circlepath", tint: secondary, text: text,
                  hasActions: session.terminal.resumeCommand != nil) {
                if let command = session.terminal.resumeCommand {
                    actionButton(command.title, systemImage: "arrow.clockwise", action: command.perform)
                }
            }

        case .lifecycle(let notice):
            switch notice {
            case .closeDenied(let reason):
                strip(symbol: "lock.slash", tint: MonitorColor.coral, text: "仅控制者可结束，可在会话列表结束。\(reason)") {
                    actionButton("知道了", systemImage: "xmark") { session.clearLifecycleNotice() }
                }
            case .terminationUnconfirmed(let message):
                strip(symbol: "exclamationmark.circle", tint: MonitorColor.coral, text: message) {
                    actionButton("知道了", systemImage: "xmark") { session.clearLifecycleNotice() }
                }
            case .removalFailed(let hostExitConfirmed):
                let msg = hostExitConfirmed ? "进程已结束，但历史存档删除失败" : "历史存档删除失败"
                let retry = session.terminal.sessionCommands().first(where: { $0.action == .retryRemoval })
                strip(symbol: "archivebox", tint: MonitorColor.coral, text: msg, hasActions: retry != nil) {
                    if let retry { actionButton("重试删除", systemImage: "trash") { retry.perform() } }
                }
            case .targetChanged:
                strip(symbol: "exclamationmark.circle", tint: secondary, text: "会话已变化，未结束") {
                    actionButton("知道了", systemImage: "xmark") { session.clearLifecycleNotice() }
                }
            }
        }
    }

    func performTakeoverAction() { Task { _ = await session.requestControl() } }

    private func terminateSharedGuestButton(_ action: @escaping () -> Void) -> some View {
        TerminalFloatingCapsuleButton(
            title: "中断", systemImage: "stop.circle", primaryText: primaryText, isDark: isDark,
            emphasis: .destructive, accessibilityHintText: "中断共享访客会话", action: action
        )
    }

    private func checkpointFailureButton(_ failure: TerminalCheckpointFailure) -> some View {
        let labelText: String = if let savedAt = session.checkpointStatus.lastSavedAt {
            "最新画面暂未保存 · \(savedAt.formatted(date: .omitted, time: .shortened))"
        } else {
            "最新画面暂未保存"
        }
        return Button { checkpointPopoverPresented.toggle() } label: {
            Label(labelText, systemImage: "exclamationmark.circle")
                .font(.system(size: 11.5, weight: .medium)).monospacedDigit().foregroundStyle(primaryText)
                .padding(.horizontal, 10).padding(.vertical, 4)
        }
        .buttonStyle(WorkbenchPressableStyle(cornerRadius: 14, minWidth: 28, minHeight: 28))
        .modifier(TerminalFloatingGlassSurface(isDark: isDark, cornerRadius: 14))
        .help("查看本地终端存档保存失败详情")
        .accessibilityLabel("\(labelText)，点按查看详情并重试")
        .popover(isPresented: $checkpointPopoverPresented, arrowEdge: .bottom) {
            VStack(alignment: .leading, spacing: 10) {
                Label("本地存档暂未保存", systemImage: "archivebox").font(.system(size: 13, weight: .semibold))
                Text(checkpointFailureDetail(failure))
                    .font(.system(size: 12)).foregroundStyle(secondary).fixedSize(horizontal: false, vertical: true)
                if let savedAt = session.checkpointStatus.lastSavedAt {
                    Text("上次成功保存：\(savedAt.formatted(date: .omitted, time: .shortened))")
                        .font(.system(size: 11.5)).monospacedDigit().foregroundStyle(secondary)
                }
                actionButton("重试保存", systemImage: "arrow.clockwise") {
                    Task { await session.saveCheckpoint(); checkpointPopoverPresented = false }
                }
            }
            .padding(14).frame(width: 280)
        }
    }

    private func policyNotePill(_ note: String) -> some View {
        Label(note, systemImage: "eye.slash")
            .font(.system(size: 11, weight: .medium)).foregroundStyle(secondary)
            .padding(.horizontal, 10).padding(.vertical, 5)
            .modifier(TerminalFloatingGlassSurface(isDark: isDark, cornerRadius: 14))
            .accessibilityLabel(note)
    }

    private func strip<Actions: View>(
        symbol: String, tint: Color, text: String, fixedSingleLineHeight: CGFloat? = nil,
        hasActions: Bool = true, @ViewBuilder actions: () -> Actions
    ) -> some View {
        TerminalFloatingCapsuleStrip(
            symbol: symbol, tint: tint, text: text, primaryText: primaryText, isDark: isDark,
            fixedSingleLineHeight: fixedSingleLineHeight, hasActions: hasActions, actions: actions
        )
    }

    private func actionButton(_ title: String, systemImage: String, action: @escaping () -> Void) -> some View {
        TerminalFloatingCapsuleButton(
            title: title, systemImage: systemImage, primaryText: primaryText, isDark: isDark, action: action
        )
    }

    private func checkpointFailureDetail(_ failure: TerminalCheckpointFailure) -> String {
        switch failure {
        case .capacityExceeded: return "本地存档空间已达上限，最新画面暂未保存。请清理不需要的会话历史后重试。"
        case .encoding: return "序列化当前终端画面失败，最新画面暂未保存。"
        case .io: return "写入本地存档文件失败，请检查磁盘空间或目录权限后重试。"
        }
    }
}
