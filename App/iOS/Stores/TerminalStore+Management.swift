import Foundation
import SSHMonCore
import SwiftTerm

/// A failed read has no Core yet. A failed removal must reuse its original deletion permit.
struct PendingTerminalRemoval {
    let failure: TerminalRemovalFailure
    let title: String
    let serverID: String?
    let checkpoint: TerminalCheckpointRef?
    let core: TerminalSessionCore?
}

struct TerminalManagementTarget: Equatable, Sendable {
    let login: CheckpointLogin?
    let key: TerminalSessionKey
    let pane: UUID?
    let attachment: TerminalAttachmentIdentity?
    let generation: UInt64?
    let checkpoint: UUID?
}

extension TerminalStore {
    func managementTarget(_ entry: MobileTerminalEntry) -> TerminalManagementTarget? {
        guard trustContext != nil || entry.openSessionID != nil else { return nil }
        return .init(login: trustContext?.login, key: entry.id, pane: entry.openSessionID,
                     attachment: entry.openSessionID.flatMap { session(for: $0)?.currentAttachmentIdentity },
                     generation: entry.row.hostInfo?.shellGeneration, checkpoint: entry.row.checkpoint?.sessionID)
    }

    func rename(_ key: TerminalSessionKey, to name: String) async throws {
        guard let trust = trustContext, let entry = entry(for: key), entry.row.actions.contains(.rename),
              let node = entry.hostNodeID, let pty = entry.ptySessionID, directory.operations[key] == nil else {
            throw AirTTYConnError(code: .sessionNotFound, message: TerminalSessionLifecycleRouter.targetChangedMessage)
        }
        directory.operations[key] = "正在重命名…"
        defer { if trustContext?.login == trust.login { directory.operations[key] = nil } }
        do {
            let result = try await connectionServiceProvider().ptySessions.rename(ptySessionID: pty, name: name, peerNodeID: node)
            guard trustContext?.login == trust.login else { return }
            if let pane = entry.openSessionID, let tab = session(for: pane), tab.directoryKey(account: trust.accountID) == key {
                tab.title = result.name
                persistWorkspaceLayoutIfVerified()
            }
            directory.denials[key] = nil
        } catch {
            if trustContext?.login == trust.login {
                directory.denials[key] = .init(reason: "重命名失败。\(Self.managementError(error))")
            }
            throw error
        }
        await refreshRecoveryEntries()
    }

    static func managementError(_ error: Error) -> String {
        if let error = error as? AirTTYConnError, !error.message.isEmpty { return error.message }
        return error.localizedDescription
    }

    @discardableResult
    func manage(_ action: TerminalSessionAction, target: TerminalManagementTarget) async -> TerminalForgetOutcome {
        let key = target.key
        guard let entry = entry(for: key), entry.row.actions.contains(action),
              managementTarget(entry) == target, directory.operations[key] == nil else { return .targetChanged }
        // An open pane owns its local history even when it has no Mesh checkpoint context.
        if action == .forgetHistory, let id = target.pane {
            return await forgetSession(id: id, mode: .historyOnly)
        }
        guard let trust = trustContext else { return .targetChanged }
        directory.operations[key] = action == .terminate ? "正在结束…" : "正在删除…"
        defer { if trustContext?.login == trust.login { directory.operations[key] = nil } }
        let previous = directory.removals[key]
        let pane = target.pane.flatMap { session(for: $0) }
        switch action {
        case .terminate:
            guard let pty = entry.ptySessionID, let node = entry.hostNodeID else { return .targetChanged }
            do {
                try await connectionServiceProvider().ptySessions.terminate(ptySessionID: pty, peerNodeID: node)
            } catch {
                guard trustContext?.login == trust.login else { return .targetChanged }
                let reason = Self.managementError(error)
                directory.denials[key] = .init(reason: "未能结束会话。\(reason)")
                await refreshRecoveryEntries()
                return .denied(reason: reason)
            }
            guard trustContext?.login == trust.login else { return .targetChanged }
        case .forgetHistory, .retryRemoval: break
        default: return .targetChanged
        }
        directory.denials[key] = nil
        if let pane {
            guard session(for: pane.id) === pane else { return .targetChanged }
            return await forgetPane(pane, mode: .historyOnly, confirmed: action == .terminate)
        }
        let confirmed = previous?.failure.hostExitConfirmed == true || action == .terminate
        var checkpoint = previous?.checkpoint ?? entry.row.checkpoint
        var core = previous?.core
        let outcome: TerminalForgetOutcome
        if let core {
            outcome = await core.forget(.historyOnly)
        } else {
            let node = entry.hostNodeID ?? trust.selfNodeID
            let lookup = await loadCheckpointRead(for: key, trust: trust)
            guard trustContext?.login == trust.login else { return .targetChanged }
            switch lookup {
            case .failed: outcome = .removalFailed(hostExitConfirmed: confirmed)
            case .notFound: outcome = .forgotten
            case .found(let read, let cp):
                checkpoint = TerminalCheckpointRef(cp)
                let owner = TerminalSessionCore(
                    id: cp.sessionID, transport: InactiveHistoryTerminalTransport(), appearance: appearanceStore,
                    checkpoints: checkpoints, checkpointing: .init(login: trust.login, hostNodeID: node,
                        serverID: cp.serverID, policy: .persist),
                    hostingResolver: MobileHostingResolver(hosting: key.hosting(localNodeID: trust.selfNodeID)),
                    restoring: read, restorationMode: .historyOnly, opening: .new, initialSize: .init(cols: 80, rows: 24))
                core = owner
                outcome = await owner.forget(.historyOnly)
            }
        }
        guard trustContext?.login == trust.login else { return .targetChanged }
        return await finishRemoval(outcome, key: key, core: core, checkpoint: checkpoint,
                                   title: entry.title, serverID: checkpoint?.serverID, confirmed: confirmed)
    }

    @discardableResult
    func forgetSession(id: UUID, mode: TerminalForgetMode) async -> TerminalForgetOutcome {
        guard let pane = session(for: id) else { return .targetChanged }
        if let account = verifiedAccountID, let key = pane.directoryKey(account: account) {
            guard directory.operations[key] == nil else { return .targetChanged }
            directory.operations[key] = "正在关闭…"
            defer { if verifiedAccountID == account { directory.operations[key] = nil } }
            return await forgetPane(pane, mode: mode, confirmed: false)
        }
        return await forgetPane(pane, mode: mode, confirmed: false)
    }

    private func forgetPane(_ pane: MobileTerminalSessionController, mode: TerminalForgetMode,
                            confirmed: Bool) async -> TerminalForgetOutcome {
        let key = verifiedAccountID.flatMap { pane.directoryKey(account: $0) }
        let outcome = await pane.forget(mode)
        guard session(for: pane.id) === pane else { return .targetChanged }
        switch outcome {
        case .forgotten, .removalFailed:
            removeSessionFromWorkspace(id: pane.id)
            if let key {
                return await finishRemoval(outcome, key: key, core: pane.core,
                    checkpoint: directory.checkpoints.first { $0.sessionID == pane.id },
                    title: pane.title, serverID: pane.serverID?.uuidString, confirmed: confirmed)
            }
            layoutHintsBySessionID[pane.id] = nil
            persistWorkspaceLayoutIfVerified()
        case .denied, .terminationUnconfirmed, .targetChanged: break
        }
        return outcome
    }

    private func finishRemoval(_ outcome: TerminalForgetOutcome, key: TerminalSessionKey,
                               core: TerminalSessionCore?, checkpoint: TerminalCheckpointRef?,
                               title: String, serverID: String?, confirmed: Bool) async -> TerminalForgetOutcome {
        var result = outcome
        switch outcome {
        case .forgotten:
            directory.removals[key] = nil
            if let id = core?.id ?? checkpoint?.sessionID {
                layoutHintsBySessionID[id] = nil
                directory.checkpoints.removeAll { $0.sessionID == id }
            }
        case .removalFailed(let exited):
            directory.removals[key] = .init(failure: .init(hostExitConfirmed: confirmed || exited),
                title: title, serverID: serverID, checkpoint: checkpoint, core: core)
            result = .removalFailed(hostExitConfirmed: confirmed || exited)
        default: return outcome
        }
        persistWorkspaceLayoutIfVerified()
        await refreshRecoveryEntries()
        return result
    }

    func removeHost(_ id: UUID) async throws {
        let trust = trustContext
        for pane in sessions where pane.serverID == id || pane.target.serverID == id.uuidString {
            await pane.detach()
            guard session(for: pane.id) === pane else { continue }
            removeSessionFromWorkspace(id: pane.id)
        }
        guard let trust else { return }
        guard trustContext?.login == trust.login else { throw TerminalCheckpointStoreError.staleWrite }
        try await checkpoints.removeAll(accountID: trust.accountID, serverID: id.uuidString)
        guard trustContext?.login == trust.login else { throw TerminalCheckpointStoreError.staleWrite }
        directory.refreshID = nil
        directory.removals = directory.removals.filter { $0.value.serverID != id.uuidString }
        directory.checkpoints.removeAll { $0.serverID == id.uuidString }
        layoutHintsBySessionID = layoutHintsBySessionID.filter { $0.value.serverID != id }
        try saveWorkspaceLayout(for: trust)
    }
}
