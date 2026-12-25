import Foundation
import OSLog
import SSHMonCore
import SwiftTerm

extension TerminalStore {
    static let recoveryLogger = Logger(subsystem: "com.airtty", category: "terminal-recovery")

    @discardableResult
    func recover(_ key: TerminalSessionKey, presentWorkspace: Bool = true) async -> UUID? {
        guard let entry = entry(for: key), entry.canOpen, directory.operations[key] == nil else { return nil }
        let existing = entry.openSessionID.flatMap { session(for: $0) }
        let attaching = entry.row.actions.contains(.attach)
        if let existing, !attaching {
            return focus(existing.id, presentWorkspace: presentWorkspace)
        }

        guard let trust = trustContext else { return nil }
        directory.operations[key] = attaching ? "正在接回…" : "正在打开…"
        defer { if trustContext?.login == trust.login { directory.operations[key] = nil } }
        if let existing, existing.core.isAwaitingDeferredAttach {
            guard await resume(existing, login: trust.login) else { return nil }
            return focus(existing.id, presentWorkspace: presentWorkspace)
        }

        let archive: (read: AirTTYCheckpointRead, checkpoint: TerminalCheckpoint)?
        switch await loadCheckpointRead(for: key, trust: trust) {
        case .found(let read, let checkpoint): archive = (read, checkpoint)
        case .notFound: archive = nil
        case .failed:
            guard trustContext?.login == trust.login else { return nil }
            directory.error = "读取本地终端存档失败，请重试。"
            return nil
        }
        guard trustContext?.login == trust.login, let current = self.entry(for: key),
              current.openSessionID == entry.openSessionID, current.canOpen else { return nil }
        let id = existing?.id ?? archive?.checkpoint.sessionID ?? UUID()
        if let existing {
            // A transport that reached EOF has spent its Core start permit. A staged history
            // uses attachIfDeferred above and never replaces its Core.
            guard session(for: id) === existing, current.row.actions.contains(.attach) else { return nil }
        }
        let hint = layoutHintsBySessionID[id]
        let server = (archive?.checkpoint.serverID ?? current.row.serverID).flatMap(UUID.init(uuidString:)) ?? hint?.serverID
        let controller: MobileTerminalSessionController
        if let node = current.hostNodeID, let pty = current.ptySessionID,
           current.row.actions.contains(.attach) || current.isPeerOffline {
            guard archive != nil || current.row.actions.contains(.attach) else {
                directory.error = "本地终端存档不存在或已被删除。"
                return nil
            }
            let target = resolvePeerTarget(hostNodeID: node, serverID: server ?? DeterministicNodeUUID.uuid(forNodeID: node),
                                           fallbackTitle: current.title, fallbackSubtitle: current.subtitle)
            let decision = AirTTYPTYControlState.resume(
                ptySessionID: pty, resumeOffset: 0, archive: archive?.checkpoint, confirmed: nil)
            guard let live = makeLiveController(
                id: id, title: current.title, subtitle: target.subtitle, serverID: target.serverID,
                target: target.target, credentialSource: target.cred,
                restoring: decision.screen == nil ? nil : archive?.read,
                restorationMode: .deferredAttach,
                opening: .restore(decision.resume), requestSource: .foreground
            ) else { return nil }
            controller = live
        } else if let (read, cp) = archive {
            if let node = current.hostNodeID {
                let peer = resolvePeerTarget(hostNodeID: node, serverID: server, fallbackTitle: current.title,
                                             fallbackSubtitle: current.subtitle)
                controller = MobileTerminalSessionController(
                    id: id, title: current.title, subtitle: peer.subtitle, serverID: server,
                    target: peer.target, credentialSource: peer.cred, transport: InactiveHistoryTerminalTransport(),
                    connectionEvents: nil, requestSource: .background, hostView: hostViewFactory(windowRenderProvider),
                    appearanceStore: appearanceStore, checkpoints: checkpoints,
                    checkpointing: trust.checkpointContext(for: peer.target),
                    hostingResolver: MobileHostingResolver(target: peer.target), restoring: read, restorationMode: .historyOnly,
                    opening: .new, platformAdapter: platformAdapter)
            } else {
                guard let history = makeRestoredController(read: read, checkpoint: cp, hint: hint,
                    trust: trust, isForegroundVisible: true) else { return nil }
                controller = history
            }
        } else {
            directory.error = "本地终端存档不存在或已被删除。"
            return nil
        }
        if let existing {
            guard let index = sessions.firstIndex(where: { $0 === existing }) else { return nil }
            existing.workspaceDelegate = nil
            wireSession(controller)
            sessions[index] = controller
            _ = selectSession(id)
            if presentWorkspace { isPresentingWorkspace = true }
            persistWorkspaceLayoutIfVerified()
        } else {
            guard session(for: id) == nil else { return nil }
            registerSession(controller, select: true, presentWorkspace: presentWorkspace)
        }
        controller.start()
        notifyLifecycleChanged()
        if current.row.actions.contains(.attach) {
            // Keep the disconnected display's checkpoint binding alive until Core has
            // consumed the replacement start permit. Releasing it earlier fences the read.
            let started = await resume(controller, login: trust.login)
            await existing?.detach()
            guard started else { return nil }
        }
        return id
    }

    private func focus(_ id: UUID, presentWorkspace: Bool) -> UUID? {
        guard selectSession(id) else { return nil }
        if presentWorkspace { isPresentingWorkspace = true }
        return id
    }

    private func resume(_ controller: MobileTerminalSessionController, login: CheckpointLogin) async -> Bool {
        let result = await controller.attachIfDeferred()
        guard trustContext?.login == login, session(for: controller.id) === controller else { return false }
        guard result == .started || result == .alreadyStarted else {
            directory.error = "无法接回原会话，请刷新后重试。"
            return false
        }
        return true
    }

    func reconnectAsNewSession(from sessionID: UUID) async -> Result<UUID, AirTTYConnError> {
        guard let source = session(for: sessionID) else {
            return .failure(AirTTYConnError(code: .sessionNotFound, message: "未找到原终端会话。"))
        }
        guard source.canReconnectAsNew else {
            return .failure(AirTTYConnError(code: .unreachable, message: "目标节点当前离线，暂无法开启新会话。"))
        }
        let resolved = targetResolver(source.serverID, source.target.peerNodeID)
        let target: AirTTYConnectionTarget
        let credentialSource: (any AirTTYCredentialSource)?
        if let resolved,
           MobileHostingResolver.resolveTargetHosting(for: resolved.connectionTarget) == source.hosting {
            target = resolved.connectionTarget
            credentialSource = resolved.credentialSource
        } else {
            target = source.target
            credentialSource = source.credentialSource
        }
        guard source.hosting != .inProcess || !target.host.isEmpty else {
            return .failure(AirTTYConnError(code: .sessionNotFound, message: "找不到原 SSH 主机配置，请从「新建终端」选择主机。"))
        }
        guard let fresh = makeLiveController(
            title: source.title, subtitle: source.subtitle, serverID: source.serverID,
            target: target, credentialSource: credentialSource,
            restoring: nil, restorationMode: .automatic,
            opening: .new, requestSource: .foreground
        ) else {
            return .failure(AirTTYConnError(code: .daemonUnavailable, message: "连接服务暂不可用，请稍后重试。"))
        }

        wireSession(fresh)
        sessions.append(fresh)
        recordLayoutHint(for: fresh)
        if var tree = layout.splitTree, tree.leaves.contains(sessionID) {
            _ = tree.replaceLeaf(sessionID, with: fresh.id)
            updateLayout { $0.splitTree = tree }
        } else {
            _ = selectSession(fresh.id)
        }
        await source.detach()
        removeSessionFromWorkspace(id: sessionID)
        fresh.start()
        persistWorkspaceLayoutIfVerified()
        await refreshRecoveryEntries()
        return .success(fresh.id)
    }


    @discardableResult
    func detachSession(id: UUID) async -> Bool {
        guard let target = session(for: id) else { return false }
        await target.detach()
        guard session(for: id) === target else { return false }
        removeSessionFromWorkspace(id: id)
        persistWorkspaceLayoutIfVerified()
        await refreshRecoveryEntries()
        return true
    }
}
