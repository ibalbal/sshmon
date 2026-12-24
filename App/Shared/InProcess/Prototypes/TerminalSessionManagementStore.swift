import Foundation
import SSHMonCore
import SwiftUI

/// Prototype fixtures name panes by plain UUIDs; they are never live tabs or panes.
typealias TerminalSessionManagementSplitTree = TerminalSplitLayout<UUID>

@MainActor
@Observable
final class TerminalSessionManagementStore {
    var localSessions: [TerminalSessionManagementItem]
    var remoteSessions: [TerminalSessionManagementItem]
    var mobileSessions: [TerminalSessionManagementItem]
    var selectedLocalSessionID: UUID?
    var selectedRemoteSessionID: UUID?
    var launchTabs: [TerminalSessionManagementTabFixture]
    var selectedLaunchTabID: UUID
    var splitTree: TerminalSessionManagementSplitTree
    var panesByID: [UUID: TerminalSessionManagementPaneFixture]
    var companionPane: TerminalSessionManagementCompanionKind = .diff
    var activeConfirmation: TerminalSessionManagementConfirmation?
    var renameDraft: String = ""
    var lastActionBanner: String?

    init() {
        let fixtures = TerminalSessionManagementFixtureBank.makeDefault()
        self.localSessions = fixtures.localSessions
        self.remoteSessions = fixtures.remoteSessions
        self.mobileSessions = fixtures.mobileSessions
        self.selectedLocalSessionID = fixtures.localSessions.first?.id
        self.selectedRemoteSessionID = fixtures.remoteSessions.first?.id
        self.launchTabs = fixtures.launchTabs
        self.selectedLaunchTabID = fixtures.launchTabs[0].id
        self.splitTree = fixtures.splitTree
        self.panesByID = fixtures.panesByID
    }

    var focusedPaneID: UUID? { splitTree.focused }
    var paneCount: Int { splitTree.leaves.count }
    var canSplitMore: Bool { paneCount < TerminalSessionManagementSplitTree.maxLeaves }

    func selectLaunchTab(_ id: UUID) {
        selectedLaunchTabID = id
        guard let index = launchTabs.firstIndex(where: { $0.id == id }) else { return }
        if case .backgroundSavedOnly = launchTabs[index].phase {
            launchTabs[index].phase = .foregroundRestored
        }
    }

    func openPrimaryAction(for item: TerminalSessionManagementItem) {
        if item.capabilities.canAttachOrFocus {
            let verb = item.openTabLabel != nil ? "已聚焦" : "已接回"
            lastActionBanner = "\(verb)「\(item.name)」"
        } else if item.capabilities.canViewLastScreen {
            lastActionBanner = "正在查看「\(item.name)」的上次画面"
        }
    }

    func reconnectNewShell(for item: TerminalSessionManagementItem) {
        guard item.capabilities.canReconnectNewShell else { return }
        lastActionBanner = "正在为「\(item.name)」建立新会话"
    }

    func requestRename(for item: TerminalSessionManagementItem) {
        guard item.capabilities.canRename else { return }
        renameDraft = item.name
        activeConfirmation = .rename(itemID: item.id, currentName: item.name)
    }

    func requestTerminate(for item: TerminalSessionManagementItem) {
        guard item.capabilities.canTerminate else { return }
        activeConfirmation = .endSession(
            itemID: item.id,
            name: item.name,
            affectedSummary: "已连接的设备会断开。"
        )
    }

    func requestForget(for item: TerminalSessionManagementItem) {
        guard item.capabilities.canForget else { return }
        activeConfirmation = item.capabilities.canTerminate
            ? .forgetRunning(itemID: item.id, name: item.name)
            : .forgetHistory(itemID: item.id, name: item.name)
    }

    func requestRevokeShare(for item: TerminalSessionManagementItem) {
        guard item.capabilities.canRevokeShare else { return }
        activeConfirmation = .revokeShare(
            itemID: item.id,
            name: item.name,
            guestSummary: item.controlRole.statusText
        )
    }

    func splitFocusedPane(axis: TerminalSessionManagementSplitTree.Axis) {
        guard canSplitMore, let focused = splitTree.focused else { return }
        let newID = UUID()
        let nextIndex = paneCount + 1
        panesByID[newID] = TerminalSessionManagementPaneFixture(
            id: newID,
            title: "shell-\(nextIndex)",
            hostLabel: "Mac Studio",
            route: TerminalSessionManagementFixtureBank.sampleRoute(.lan, rtt: 3, engine: .netd),
            routeState: .observing,
            degradedStatus: nil,
            activePrompt: "y@studio:~/airtty $",
            commandSample: ["y@studio:~/airtty $ pwd", "/Users/y/airtty"]
        )
        splitTree.split(focused, axis: axis, inserting: newID)
    }

    func equalizePanes() {
        splitTree.equalize()
        lastActionBanner = "已等分 \(paneCount) 个窗格"
    }

    func closeFocusedPane() {
        guard paneCount > 1, let focused = splitTree.focused else { return }
        splitTree.remove(focused)
    }

    func focusPane(_ id: UUID) {
        splitTree.focus(id)
    }

    func performDialogAction(
        _ kind: TerminalSessionManagementDialogSpec.ActionKind,
        for confirmation: TerminalSessionManagementConfirmation
    ) {
        switch (confirmation, kind) {
        case (_, .cancel):
            break
        case let (.endSession(id, name, _), .confirmEndSession):
            endSession(id: id, name: name)
        case let (.forgetRunning(id, name), .confirmForgetHistoryOnly):
            forgetSession(id: id, name: name, terminating: false)
        case let (.forgetRunning(id, name), .confirmForgetAndTerminate):
            forgetSession(id: id, name: name, terminating: true)
        case let (.forgetHistory(id, name), .confirmForgetHistoryOnly):
            forgetSession(id: id, name: name, terminating: false)
        case let (.revokeShare(id, name, _), .confirmRevokeShare):
            removeItem(id)
            lastActionBanner = "已撤销「\(name)」的共享"
        default:
            break
        }
        activeConfirmation = nil
    }

    func commitRename(itemID: UUID) {
        let trimmed = renameDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            mutateItem(itemID) { $0.name = trimmed }
            lastActionBanner = "已重命名为「\(trimmed)」"
        }
        activeConfirmation = nil
    }

    func forgetSession(id: UUID, name: String, terminating: Bool) {
        if terminating {
            removeItem(id)
            lastActionBanner = "已结束进程并删除「\(name)」的历史"
            return
        }
        let isRunning = (localSessions + remoteSessions + mobileSessions)
            .first(where: { $0.id == id })
            .map { !$0.isExited } ?? false
        if isRunning {
            mutateItem(id) { $0.hasVerifiedCheckpoint = false }
            lastActionBanner = "已删除「\(name)」的历史（进程继续运行）"
        } else {
            removeItem(id)
            lastActionBanner = "已删除「\(name)」的历史"
        }
    }

    func retryRemoval(for id: UUID) {
        removeItem(id)
        lastActionBanner = "已删除历史画面"
    }

    private func endSession(id: UUID, name: String) {
        mutateItem(id) { item in
            item = TerminalSessionManagementItem(
                id: item.id, name: item.name, commandSummary: item.commandSummary,
                hostLabel: item.hostLabel, hosting: item.hosting, openerKind: item.openerKind,
                openTabLabel: nil, uptimeLabel: nil, observerCount: 0,
                controlRole: .exited(code: 0, savedAtLabel: "刚刚"),
                route: item.route, routeState: .disconnected,
                isExited: true, hasVerifiedCheckpoint: item.hasVerifiedCheckpoint
            )
        }
        lastActionBanner = "已结束「\(name)」"
    }

    private func mutateItem(_ id: UUID, _ update: (inout TerminalSessionManagementItem) -> Void) {
        if let idx = localSessions.firstIndex(where: { $0.id == id }) { update(&localSessions[idx]) }
        if let idx = remoteSessions.firstIndex(where: { $0.id == id }) { update(&remoteSessions[idx]) }
        if let idx = mobileSessions.firstIndex(where: { $0.id == id }) { update(&mobileSessions[idx]) }
    }

    private func removeItem(_ id: UUID) {
        localSessions.removeAll { $0.id == id }
        remoteSessions.removeAll { $0.id == id }
        mobileSessions.removeAll { $0.id == id }
    }
}
