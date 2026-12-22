import SSHMonCore
import SwiftUI

/// Single owner for list-row swipe actions, context menus, and confirmation execution shared by
/// `CockpitTerminalsView` and `MobileTerminalWorkspaceView`, eliminating duplicate menu/dialog logic.
@Observable
@MainActor
final class TerminalRecoveryActionCoordinator {
    var confirmationSpec: TerminalLifecycleConfirmationSpec?
    var errorMessage: String?

    @ObservationIgnored private var pendingActiveEntry: MobileTerminalActiveEntry?
    @ObservationIgnored private var pendingHistoryEntry: MobileTerminalHistoryEntry?

    func requestTerminate(_ entry: MobileTerminalActiveEntry) {
        pendingHistoryEntry = nil
        let caps = TerminalRecoveryRowCapabilities.resolve(for: entry)
        guard caps.canTerminate else {
            pendingActiveEntry = nil
            confirmationSpec = nil
            return
        }
        pendingActiveEntry = entry
        confirmationSpec = entry.openSessionID != nil
            ? .closeActive(title: entry.title, canDetach: caps.canDetach)
            : .terminateRemote(title: entry.title)
    }

    func requestForget(_ entry: MobileTerminalActiveEntry) {
        let caps = TerminalRecoveryRowCapabilities.resolve(for: entry)
        pendingHistoryEntry = nil
        if caps.canForgetRunning {
            pendingActiveEntry = entry
            confirmationSpec = .forgetRunning(title: entry.title)
        } else if caps.canForgetHistoryOnly {
            pendingActiveEntry = entry
            confirmationSpec = .forgetHistoryOnly(title: entry.title)
        } else {
            pendingActiveEntry = nil
            confirmationSpec = nil
        }
    }

    func requestRevokeShare(_ entry: MobileTerminalActiveEntry) {
        pendingHistoryEntry = nil
        pendingActiveEntry = entry
        confirmationSpec = .revokeShare(title: entry.title)
    }

    func requestForgetHistory(_ entry: MobileTerminalHistoryEntry) {
        pendingActiveEntry = nil
        pendingHistoryEntry = entry
        confirmationSpec = .forgetHistory(title: entry.title)
    }

    func execute(
        _ action: TerminalLifecycleConfirmationSpec.ActionKind,
        using recovery: any MobileTerminalRecoveryControlling
    ) async {
        let active = pendingActiveEntry
        let history = pendingHistoryEntry
        pendingActiveEntry = nil
        pendingHistoryEntry = nil

        switch action {
        case .confirmCloseAndTerminate, .forgetAndTerminate:
            guard let active, !active.isPeerOffline else { return }
            if let sid = active.openSessionID {
                reportOutcome(await recovery.forgetSession(id: sid, terminating: true))
            } else {
                switch await recovery.terminateRemoteActiveEntry(active) {
                case .success:
                    if active.hasLocalCheckpoint {
                        reportOutcome(await recovery.forgetHistoryOnlyForUnopenedActiveEntry(active))
                    } else {
                        errorMessage = nil
                    }
                case .failure(let err):
                    errorMessage = err.message
                }
            }
        case .forgetHistoryOnly:
            guard let active else { return }
            if let sid = active.openSessionID {
                reportOutcome(await recovery.forgetSession(id: sid, terminating: false))
            } else if active.hasLocalCheckpoint {
                reportOutcome(await recovery.forgetHistoryOnlyForUnopenedActiveEntry(active))
            }
        case .forgetEndedHistory:
            guard let history else { return }
            reportOutcome(await recovery.forgetUnopenedHistoryEntry(history))
        case .confirmTerminateRemote, .confirmRevokeShare:
            guard let active, !active.isPeerOffline else { return }
            if case .failure(let err) = await recovery.terminateRemoteActiveEntry(active) {
                errorMessage = err.message
            } else {
                errorMessage = nil
            }
        case .cancel:
            break
        }
    }

    private func reportOutcome(_ outcome: TerminalForgetOutcome) {
        switch outcome {
        case .forgotten:
            errorMessage = nil
        case .denied(let reason):
            errorMessage = reason.isEmpty ? "宿主拒绝结束该会话，已保留原会话与存档。" : reason
        case .terminationUnconfirmed:
            errorMessage = "尚未确认进程已结束，已保留会话与本地存档。"
        case .removalFailed(let hostExitConfirmed):
            errorMessage = hostExitConfirmed
                ? "进程已结束，但本地存档删除失败，请重试。"
                : "本地存档删除失败，请重试。"
        }
    }
}

extension View {
    func terminalRecoveryActiveActions(
        entry: MobileTerminalActiveEntry,
        coordinator: TerminalRecoveryActionCoordinator,
        onAttach: @escaping () -> Void,
        onDetach: @escaping (UUID) -> Void
    ) -> some View {
        let caps = TerminalRecoveryRowCapabilities.resolve(for: entry)
        return self
            .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                if caps.canForgetRunning || caps.canForgetHistoryOnly {
                    Button(role: .destructive) { coordinator.requestForget(entry) } label: {
                        Label(caps.canForgetRunning ? "忘记" : "仅删历史", systemImage: "trash")
                    }
                }
                if caps.canTerminate {
                    Button(role: .destructive) { coordinator.requestTerminate(entry) } label: {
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
                    Button(role: .destructive) { coordinator.requestTerminate(entry) } label: {
                        Label("结束会话…", systemImage: "stop.circle")
                    }
                }
                if caps.canForgetRunning || caps.canForgetHistoryOnly {
                    Button(role: .destructive) { coordinator.requestForget(entry) } label: {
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
