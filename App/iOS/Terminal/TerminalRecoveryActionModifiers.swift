import SSHMonCore
import SwiftUI

/// Single owner for list-row swipe actions, context menus, confirmation execution, and inline
/// removal-retry feedback shared by `CockpitTerminalsView` and `MobileTerminalWorkspaceView`.
@Observable
@MainActor
final class TerminalRecoveryActionCoordinator {
    struct PendingConfirmation: Equatable, Sendable, TerminalLifecycleConfirmationPresenting {
        enum Target: Equatable, Sendable {
            case active(entry: MobileTerminalActiveEntry, expectedAttachment: TerminalAttachmentIdentity?)
            case history(MobileTerminalHistoryEntry)
        }

        let spec: TerminalLifecycleConfirmationSpec
        let target: Target

        var confirmationSpec: TerminalLifecycleConfirmationSpec { spec }
    }

    struct RemovalRetry: Equatable, Sendable {
        enum Target: Equatable, Sendable {
            case openSession(id: UUID)
            case unopenedActive(MobileTerminalActiveEntry)
            case unopenedHistory(MobileTerminalHistoryEntry)
        }

        let target: Target
        let hostExitConfirmed: Bool

        var statusMessage: String {
            hostExitConfirmed ? "进程已结束，本地存档删除失败" : "删除失败"
        }

        var summaryLabel: String {
            hostExitConfirmed ? "进程已结束，本地存档删除失败 · 重试" : "删除失败 · 重试"
        }
    }

    var pendingConfirmation: PendingConfirmation?
    var pendingRemovalRetry: RemovalRetry?
    var errorMessage: String?

    var confirmationSpec: TerminalLifecycleConfirmationSpec? {
        pendingConfirmation?.spec
    }

    func requestTerminate(
        _ entry: MobileTerminalActiveEntry,
        recovery: (any MobileTerminalRecoveryControlling)? = nil
    ) {
        let caps = TerminalRecoveryRowCapabilities.resolve(for: entry)
        guard caps.canTerminate else {
            pendingConfirmation = nil
            return
        }
        var capturedIdentity: TerminalAttachmentIdentity?
        if let openID = entry.openSessionID {
            guard let captured = recovery?.currentAttachmentIdentity(for: openID) else {
                pendingConfirmation = nil
                errorMessage = TerminalSessionLifecycleRouter.targetChangedMessage
                return
            }
            capturedIdentity = captured
        }
        let spec: TerminalLifecycleConfirmationSpec = entry.openSessionID != nil
            ? .closeActive(title: entry.title, canDetach: caps.canDetach)
            : .terminateRemote(title: entry.title)
        pendingConfirmation = PendingConfirmation(
            spec: spec,
            target: .active(entry: entry, expectedAttachment: capturedIdentity)
        )
    }

    func requestForget(
        _ entry: MobileTerminalActiveEntry,
        recovery: (any MobileTerminalRecoveryControlling)? = nil
    ) {
        let caps = TerminalRecoveryRowCapabilities.resolve(for: entry)
        if caps.canForgetRunning {
            if let openID = entry.openSessionID {
                let captured = recovery?.currentAttachmentIdentity(for: openID)
                pendingConfirmation = PendingConfirmation(
                    spec: captured != nil ? .forgetRunning(title: entry.title) : .forgetHistoryOnly(title: entry.title),
                    target: .active(entry: entry, expectedAttachment: captured)
                )
            } else {
                pendingConfirmation = PendingConfirmation(
                    spec: .forgetRunning(title: entry.title),
                    target: .active(entry: entry, expectedAttachment: nil)
                )
            }
        } else if caps.canForgetHistoryOnly {
            pendingConfirmation = PendingConfirmation(
                spec: .forgetHistoryOnly(title: entry.title),
                target: .active(entry: entry, expectedAttachment: nil)
            )
        } else {
            pendingConfirmation = nil
        }
    }

    func requestRevokeShare(_ entry: MobileTerminalActiveEntry) {
        pendingConfirmation = PendingConfirmation(
            spec: .revokeShare(title: entry.title),
            target: .active(entry: entry, expectedAttachment: nil)
        )
    }

    func requestForgetHistory(_ entry: MobileTerminalHistoryEntry) {
        pendingConfirmation = PendingConfirmation(
            spec: .forgetHistory(title: entry.title),
            target: .history(entry)
        )
    }

    /// Executes the confirmed dialog action strictly against the `pending` payload captured when
    /// the dialog opened (never re-reads `pendingConfirmation`).
    func execute(
        _ action: TerminalLifecycleConfirmationSpec.ActionKind,
        pending: PendingConfirmation,
        using recovery: any MobileTerminalRecoveryControlling
    ) async {
        switch action {
        case .confirmCloseAndTerminate, .forgetAndTerminate:
            guard case .active(let active, let capturedIdentity) = pending.target, !active.isPeerOffline else { return }
            if let sid = active.openSessionID {
                guard let expected = capturedIdentity else {
                    errorMessage = TerminalSessionLifecycleRouter.targetChangedMessage
                    return
                }
                reportOutcome(
                    await recovery.forgetSession(id: sid, mode: .terminating(expecting: expected)),
                    retryTarget: .openSession(id: sid)
                )
            } else {
                switch await recovery.terminateRemoteActiveEntry(active) {
                case .success:
                    if active.hasLocalCheckpoint {
                        let outcome = await recovery.forgetHistoryOnlyForUnopenedActiveEntry(active)
                        if case .removalFailed = outcome {
                            reportOutcome(.removalFailed(hostExitConfirmed: true), retryTarget: .unopenedActive(active))
                        } else {
                            reportOutcome(outcome, retryTarget: .unopenedActive(active))
                        }
                    } else {
                        pendingRemovalRetry = nil
                        errorMessage = nil
                    }
                case .failure(let err):
                    errorMessage = err.message
                }
            }
        case .forgetHistoryOnly:
            guard case .active(let active, _) = pending.target else { return }
            if let sid = active.openSessionID {
                reportOutcome(
                    await recovery.forgetSession(id: sid, mode: .historyOnly),
                    retryTarget: .openSession(id: sid)
                )
            } else if active.hasLocalCheckpoint {
                reportOutcome(
                    await recovery.forgetHistoryOnlyForUnopenedActiveEntry(active),
                    retryTarget: .unopenedActive(active)
                )
            }
        case .forgetEndedHistory:
            guard case .history(let history) = pending.target else { return }
            reportOutcome(
                await recovery.forgetUnopenedHistoryEntry(history),
                retryTarget: .unopenedHistory(history)
            )
        case .confirmTerminateRemote, .confirmRevokeShare:
            guard case .active(let active, _) = pending.target, !active.isPeerOffline else { return }
            if case .failure(let err) = await recovery.terminateRemoteActiveEntry(active) {
                errorMessage = err.message
            } else {
                errorMessage = nil
            }
        case .cancel:
            break
        }
    }

    /// Retries ONLY local checkpoint deletion for a previous `.removalFailed` outcome without
    /// re-sending a remote process termination request (§13.8.2).
    func retryPendingRemoval(using recovery: any MobileTerminalRecoveryControlling) async {
        guard let retry = pendingRemovalRetry else { return }
        let outcome: TerminalForgetOutcome
        switch retry.target {
        case .openSession(let id):
            outcome = await recovery.forgetSession(id: id, mode: .historyOnly)
        case .unopenedActive(let entry):
            outcome = await recovery.forgetHistoryOnlyForUnopenedActiveEntry(entry)
        case .unopenedHistory(let entry):
            outcome = await recovery.forgetUnopenedHistoryEntry(entry)
        }
        if case .removalFailed(let confirmed) = outcome {
            pendingRemovalRetry = RemovalRetry(
                target: retry.target,
                hostExitConfirmed: retry.hostExitConfirmed || confirmed
            )
            errorMessage = nil
        } else {
            reportOutcome(outcome, retryTarget: retry.target)
        }
    }

    private func reportOutcome(_ outcome: TerminalForgetOutcome, retryTarget: RemovalRetry.Target) {
        switch outcome {
        case .forgotten:
            pendingRemovalRetry = nil
            errorMessage = nil
        case .denied(let reason):
            errorMessage = reason.isEmpty ? "宿主拒绝结束该会话，已保留原会话与存档。" : reason
        case .terminationUnconfirmed:
            errorMessage = "尚未确认进程已结束，已保留会话与本地存档。"
        case .targetChanged:
            errorMessage = TerminalSessionLifecycleRouter.targetChangedMessage
        case .removalFailed(let hostExitConfirmed):
            pendingRemovalRetry = RemovalRetry(target: retryTarget, hostExitConfirmed: hostExitConfirmed)
            errorMessage = nil
        }
    }
}

/// Shared inline feedback section displaying either a real 「删除失败 · 重试」 retry control
/// or a transient recovery error message for `CockpitTerminalsView` and `MobileTerminalWorkspaceView`.
struct TerminalRecoveryFeedbackSection: View {
    let actions: TerminalRecoveryActionCoordinator
    let recoveryErrorMessage: String?
    let onRetryRemoval: () -> Void

    var body: some View {
        if let retry = actions.pendingRemovalRetry {
            Section {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle")
                        .foregroundStyle(MobilePalette.amber)
                        .accessibilityHidden(true)
                    Text(verbatim: retry.statusMessage)
                        .font(MobileType.footnote)
                        .foregroundStyle(MobilePalette.text)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 4)
                    Button("重试", action: onRetryRemoval)
                        .font(MobileType.captionStrong)
                        .buttonStyle(.borderedProminent)
                        .frame(minWidth: MobileMetrics.minTapSize, minHeight: MobileMetrics.minTapSize)
                }
                .accessibilityElement(children: .contain)
            }
        }
        if let errorText = actions.errorMessage ?? recoveryErrorMessage, !errorText.isEmpty {
            Section {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.circle")
                        .foregroundStyle(MobilePalette.amber)
                        .accessibilityHidden(true)
                    Text(verbatim: errorText)
                        .font(MobileType.footnote)
                        .foregroundStyle(MobilePalette.text)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 4)
                    if actions.errorMessage != nil {
                        Button("关闭") { actions.errorMessage = nil }
                            .font(MobileType.captionStrong)
                            .frame(minWidth: MobileMetrics.minTapSize, minHeight: MobileMetrics.minTapSize)
                    }
                }
            }
        }
    }
}

extension View {
    func terminalRecoveryActiveActions(
        entry: MobileTerminalActiveEntry,
        coordinator: TerminalRecoveryActionCoordinator,
        recovery: any MobileTerminalRecoveryControlling,
        onAttach: @escaping () -> Void,
        onDetach: @escaping (UUID) -> Void
    ) -> some View {
        let caps = TerminalRecoveryRowCapabilities.resolve(for: entry)
        return self
            .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                if caps.canForgetRunning || caps.canForgetHistoryOnly {
                    Button(role: .destructive) { coordinator.requestForget(entry, recovery: recovery) } label: {
                        Label(caps.canForgetRunning ? "忘记" : "仅删历史", systemImage: "trash")
                    }
                }
                if caps.canTerminate {
                    Button(role: .destructive) { coordinator.requestTerminate(entry, recovery: recovery) } label: {
                        Label("结束", systemImage: "stop.circle")
                    }
                }
                if caps.canRevokeShare {
                    Button(role: .destructive) { coordinator.requestRevokeShare(entry) } label: {
                        Label("撤销共享", systemImage: "person.2.slash")
                    }
                }
                if caps.canDetach, let sid = entry.openSessionID {
                    Button { onDetach(sid) } label: {
                        Label("分离", systemImage: "rectangle.portrait.and.arrow.right")
                    }
                    .tint(MobilePalette.accent)
                }
            }
            .contextMenu {
                if caps.canAttachOrFocus {
                    Button(action: onAttach) {
                        Label(entry.openSessionID != nil ? "聚焦会话" : "接回会话", systemImage: "arrow.uturn.left.circle")
                    }
                } else if caps.canViewLastScreen {
                    Button(action: onAttach) {
                        Label("查看上次画面", systemImage: "clock.arrow.circlepath")
                    }
                }
                if caps.canDetach, let sid = entry.openSessionID {
                    Button { onDetach(sid) } label: {
                        Label("分离（保留后台运行）", systemImage: "rectangle.portrait.and.arrow.right")
                    }
                }
                if caps.canRevokeShare || caps.canTerminate || caps.canForgetRunning || caps.canForgetHistoryOnly {
                    Divider()
                }
                if caps.canRevokeShare {
                    Button(role: .destructive) { coordinator.requestRevokeShare(entry) } label: {
                        Label("撤销共享", systemImage: "person.2.slash")
                    }
                }
                if caps.canTerminate {
                    Button(role: .destructive) { coordinator.requestTerminate(entry, recovery: recovery) } label: {
                        Label("结束会话…", systemImage: "stop.circle")
                    }
                }
                if caps.canForgetRunning || caps.canForgetHistoryOnly {
                    Button(role: .destructive) { coordinator.requestForget(entry, recovery: recovery) } label: {
                        Label(caps.canForgetRunning ? "忘记…" : "仅删除历史…", systemImage: "trash")
                    }
                }
            }
    }

    func terminalRecoveryHistoryActions(
        entry: MobileTerminalHistoryEntry,
        coordinator: TerminalRecoveryActionCoordinator,
        onOpen: @escaping () -> Void
    ) -> some View {
        self
            .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                Button(role: .destructive) { coordinator.requestForgetHistory(entry) } label: {
                    Label("忘记", systemImage: "trash")
                }
            }
            .contextMenu {
                Button(action: onOpen) {
                    Label("查看上次画面", systemImage: "clock.arrow.circlepath")
                }
                Divider()
                Button(role: .destructive) { coordinator.requestForgetHistory(entry) } label: {
                    Label("忘记历史画面…", systemImage: "trash")
                }
            }
    }
}
