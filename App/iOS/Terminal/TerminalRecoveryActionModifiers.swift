import SSHMonCore
import SwiftUI

@MainActor
@Observable
final class TerminalRecoveryActionCoordinator {
    struct PendingConfirmation: TerminalLifecycleConfirmationPresenting, Sendable, Equatable {
        let target: TerminalManagementTarget
        let confirmationSpec: TerminalLifecycleConfirmationSpec
    }

    var pendingConfirmation: PendingConfirmation?
    var renaming: MobileTerminalEntry?
    var name = ""

    func request(_ action: TerminalSessionAction, entry: MobileTerminalEntry, using store: TerminalStore) {
        guard entry.row.actions.contains(action), let target = store.managementTarget(entry) else { return }
        let spec: TerminalLifecycleConfirmationSpec
        switch action {
        case .terminate: spec = .terminateRemote(title: entry.title)
        case .forgetHistory:
            if case .ended = entry.row.liveness { spec = .forgetHistory(title: entry.title) }
            else { spec = .forgetHistoryOnly(title: entry.title) }
        case .rename:
            name = entry.title
            renaming = entry
            return
        default: return
        }
        pendingConfirmation = .init(target: target, confirmationSpec: spec)
    }

    func execute(_ action: TerminalLifecycleConfirmationSpec.ActionKind, pending: PendingConfirmation,
                 using store: TerminalStore) async {
        guard pending.confirmationSpec.actions.contains(where: { $0.kind == action }), action != .cancel else { return }
        let outcome = await store.manage(action == .confirmTerminateRemote ? .terminate : .forgetHistory,
                                         target: pending.target)
        if outcome == .targetChanged { store.directory.error = TerminalSessionLifecycleRouter.targetChangedMessage }
    }
}

struct TerminalManagementRow: View {
    @Environment(TerminalStore.self) private var store
    let entry: MobileTerminalEntry
    let coordinator: TerminalRecoveryActionCoordinator
    var summary: CockpitAutopilotSummary?
    var isMac = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                if case .ended = entry.row.liveness {
                    TerminalHistoryRecoveryRow(entry: entry, onTap: open)
                } else {
                    TerminalActiveRecoveryRow(entry: entry, diffStatBadge: summary?.diffStatText,
                        quotaSnapshot: summary?.quota, isThisMac: isMac, onTap: open)
                }
                if !entry.row.actions.isDisjoint(with: [.rename, .terminate, .forgetHistory, .detach]) {
                    Menu { commands } label: {
                        Image(systemName: "ellipsis.circle").frame(minWidth: 44, minHeight: 44)
                    }
                    .accessibilityLabel("管理「\(entry.title)」")
                }
            }
            if let progress = store.directory.operations[entry.id] {
                HStack { ProgressView(); Text(progress) }
            } else if let failure = entry.row.removalFailure {
                Label(failure.hostExitConfirmed ? "进程已结束，本机历史删除失败" : "本机历史删除失败",
                      systemImage: "exclamationmark.triangle")
                Button {
                    guard let target = store.managementTarget(entry) else { return }
                    Task { await store.manage(.retryRemoval, target: target) }
                } label: {
                    Label("重试删除", systemImage: "arrow.clockwise").frame(minHeight: 44)
                }
                .accessibilityHint("只删除本机历史，不会再次结束进程")
            } else if let denial = entry.row.lastDenial {
                Label(denial.reason, systemImage: "exclamationmark.triangle")
            }
        }
        .buttonStyle(.borderless)
        .disabled(store.directory.operations[entry.id] != nil)
        .contextMenu { commands }
        .swipeActions(edge: .trailing, allowsFullSwipe: false) { management }
        .swipeActions(edge: .leading, allowsFullSwipe: false) { navigation }
    }

    private func open() {
        Task { await store.recover(entry.id) }
    }

    @ViewBuilder private var commands: some View {
        navigation
        management
    }

    @ViewBuilder private var navigation: some View {
        if entry.canOpen {
            Button(action: open) {
                if entry.row.actions.contains(.attach) {
                    Label("接回", systemImage: "arrow.uturn.left")
                } else if entry.row.actions.contains(.focus) {
                    Label("切换至标签", systemImage: "rectangle.on.rectangle")
                } else {
                    Label("查看上次画面", systemImage: "clock")
                }
            }
        }
        if let id = entry.openSessionID, entry.row.actions.contains(.detach) {
            Button { Task { await store.detachSession(id: id) } } label: {
                Label("分离", systemImage: "rectangle.portrait.and.arrow.right")
            }
        }
    }

    @ViewBuilder private var management: some View {
        if entry.row.actions.contains(.rename) {
            Button { coordinator.request(.rename, entry: entry, using: store) } label: {
                Label("重命名", systemImage: "pencil")
            }
        }
        if entry.row.actions.contains(.forgetHistory) {
            Button(role: .destructive) { coordinator.request(.forgetHistory, entry: entry, using: store) } label: {
                Label("忘记", systemImage: "trash")
            }
        }
        if entry.row.actions.contains(.terminate) {
            Button(role: .destructive) { coordinator.request(.terminate, entry: entry, using: store) } label: {
                Label("结束", systemImage: "stop.circle")
            }
        }
    }
}
