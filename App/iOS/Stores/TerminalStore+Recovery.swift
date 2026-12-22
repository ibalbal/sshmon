import Foundation
import OSLog
import SSHMonCore
import SwiftTerm

/// Verified two-group recovery control (`MobileTerminalRecoveryControlling`) for `TerminalStore`:
/// deduplicated active/history listing, attach, history-only open, explicit reconnect-as-new,
/// detach, target-bound forget, unopened checkpoint deletion via unstarted Core, and remote termination.
extension TerminalStore: MobileTerminalRecoveryControlling {
    static let recoveryLogger = Logger(subsystem: "com.airtty", category: "terminal-recovery")

    func refreshRecoveryEntries() async {
        recoverySnapshot.isLoadingRemoteSessions = true
        recoverySnapshot.lastErrorMessage = nil

        guard let trust = trustContext else {
            recoverySnapshot = TerminalRecoveryGrouping.deduplicated(
                MobileTerminalRecoverySnapshot(
                    activeEntries: buildOpenActiveEntries(checkpointIDByKey: [:], offlinePeers: []),
                    historyEntries: [],
                    isLoadingRemoteSessions: false,
                    offlinePeerNodeIDs: [],
                    lastErrorMessage: nil
                )
            )
            return
        }

        var checkpointReads: [AirTTYCheckpointRead] = []
        var loadError: String?
        do {
            checkpointReads = try await checkpoints.all(for: trust.login)
        } catch {
            Self.recoveryLogger.error("Checkpoint list failed, code \((error as NSError).code)")
            loadError = "读取本地终端存档失败。"
        }

        var offlinePeers = Set<String>()
        var listedOnlinePeers = Set<String>()
        var remoteLive: [(peerNodeID: String, info: AirTTYPTYSessionInfo)] = []
        var remoteExitedByKey: [String: AirTTYPTYSessionInfo] = [:]
        remoteManagedByKey.removeAll()

        let peers = peerListProvider()
        var cachedService: (any ConnectionService)?
        var attemptedServiceLoad = false

        for peer in peers {
            if !peer.node.online {
                offlinePeers.insert(peer.node.id)
                continue
            }
            guard peer.node.allowHostPTY else { continue }
            if !attemptedServiceLoad {
                attemptedServiceLoad = true
                do { cachedService = try connectionServiceProvider() }
                catch { cachedService = nil }
            }
            guard let service = cachedService else { continue }
            do {
                let listed = try await service.ptySessions.list(peerNodeID: peer.node.id)
                listedOnlinePeers.insert(peer.node.id)
                for info in listed {
                    let key = Self.hostedKey(hostNodeID: peer.node.id, ptySessionID: info.ptySessionID)
                    if info.exited {
                        remoteExitedByKey[key] = info
                    } else {
                        remoteLive.append((peer.node.id, info))
                        remoteManagedByKey[key] = (peer.node.id, info)
                    }
                }
            } catch {
                // Offline peer conservatism (§13.9.2): failure to list preserves offline semantics.
                offlinePeers.insert(peer.node.id)
            }
        }

        for sess in sessions {
            if case .peerDaemon(let nodeID) = sess.hosting, !listedOnlinePeers.contains(nodeID) {
                offlinePeers.insert(nodeID)
            }
        }
        for read in checkpointReads {
            guard let cp = read.checkpoint, let pty = cp.ptySessionID, !pty.isEmpty,
                  cp.hostNodeID != trust.selfNodeID, !listedOnlinePeers.contains(cp.hostNodeID) else { continue }
            offlinePeers.insert(cp.hostNodeID)
        }

        let snapshot = assembleRecoverySnapshot(
            trust: trust,
            reads: checkpointReads,
            remoteLive: remoteLive,
            remoteExitedByKey: remoteExitedByKey,
            listedOnlinePeers: listedOnlinePeers,
            offlinePeers: offlinePeers,
            errorMessage: loadError
        )
        recoverySnapshot = TerminalRecoveryGrouping.deduplicated(snapshot)
    }

    func attachActiveEntry(_ entry: MobileTerminalActiveEntry, presentWorkspace: Bool) async -> UUID? {
        guard !entry.isShareGuest else { return nil }
        if let openID = entry.openSessionID, session(for: openID) != nil {
            _ = selectSession(openID)
            if presentWorkspace { isPresentingWorkspace = true }
            return openID
        }
        guard !entry.isPeerOffline,
              let hostNodeID = TerminalRecoveryGrouping.resolvedHostNodeID(for: entry),
              let ptyID = entry.ptySessionID, !ptyID.isEmpty else { return nil }

        if let existing = sessions.first(where: {
            $0.ptySessionID == ptyID && $0.target.peerNodeID == hostNodeID && !$0.state.isHistoryOnly
        }) {
            _ = selectSession(existing.id)
            if presentWorkspace { isPresentingWorkspace = true }
            return existing.id
        }

        let matchedRead: AirTTYCheckpointRead?
        if let trust = trustContext {
            switch await loadCheckpointRead(
                sessionID: entry.checkpointSessionID,
                hostNodeID: hostNodeID,
                ptySessionID: ptyID,
                trust: trust
            ) {
            case .found(let read):
                matchedRead = read
            case .notFound:
                matchedRead = nil
            case .failed(let error):
                Self.recoveryLogger.error("Checkpoint read before attach failed, code \((error as NSError).code)")
                recoverySnapshot.lastErrorMessage = "读取本地终端存档失败，已直接接回远端会话。"
                matchedRead = nil
            }
        } else {
            matchedRead = nil
        }
        let hint = (matchedRead?.checkpoint?.sessionID).flatMap { layoutHintsBySessionID[$0] }
        let (target, cred, resolvedServerID, title, subtitle) = resolvePeerTarget(
            hostNodeID: hostNodeID,
            serverID: hint?.serverID,
            fallbackTitle: entry.title,
            fallbackSubtitle: entry.subtitle
        )
        let sessionID = matchedRead?.checkpoint?.sessionID ?? UUID()
        let resume = AirTTYPTYResume(
            ptySessionID: ptyID,
            resumeOffset: matchedRead?.checkpoint?.streamOffset ?? 0,
            attachIntent: .observe,
            controlLease: nil
        )
        guard let controller = makeLiveController(
            id: sessionID,
            title: title, subtitle: subtitle, serverID: resolvedServerID,
            target: target, credentialSource: cred,
            restoring: matchedRead, restorationMode: .automatic,
            opening: .restore(resume), requestSource: .foreground
        ) else { return nil }

        _ = registerSession(controller, select: true, presentWorkspace: presentWorkspace)
        controller.start()
        notifyLifecycleChanged()
        return controller.id
    }

    func openHistoryEntry(_ entry: MobileTerminalHistoryEntry, presentWorkspace: Bool) async -> UUID? {
        if let existing = sessions.first(where: { $0.id == entry.id }) {
            _ = selectSession(existing.id)
            if presentWorkspace { isPresentingWorkspace = true }
            return existing.id
        }
        guard let trust = trustContext else {
            recoverySnapshot.lastErrorMessage = "未验证登录状态，无法读取本地终端存档。"
            return nil
        }
        let read: AirTTYCheckpointRead
        switch await loadCheckpointRead(
            sessionID: entry.id,
            hostNodeID: entry.hostNodeID,
            ptySessionID: entry.ptySessionID,
            trust: trust
        ) {
        case .found(let found):
            read = found
        case .notFound:
            recoverySnapshot.lastErrorMessage = "本地终端存档不存在或已被删除。"
            await refreshRecoveryEntries()
            return nil
        case .failed(let error):
            Self.recoveryLogger.error("Checkpoint read before history open failed, code \((error as NSError).code)")
            recoverySnapshot.lastErrorMessage = "读取本地终端存档失败，请重试。"
            return nil
        }

        let hint = layoutHintsBySessionID[entry.id]
        let resolved = resolveTargetForHistory(entry: entry, hint: hint)
        let hostView = hostViewFactory(windowRenderProvider)
        let checkpointing = trust.checkpointContext(for: resolved.target, policy: .persist)
        let controller = MobileTerminalSessionController(
            id: entry.id,
            title: entry.title, subtitle: entry.subtitle, serverID: resolved.serverID,
            target: resolved.target, credentialSource: resolved.credentialSource,
            transport: InactiveHistoryTerminalTransport(), connectionEvents: nil,
            requestSource: .background, hostView: hostView,
            appearanceStore: appearanceStore, checkpoints: checkpoints, checkpointing: checkpointing,
            hostingResolver: MobileHostingResolver(target: resolved.target),
            restoring: read, restorationMode: .historyOnly, opening: .new,
            canReconnectAsNew: entry.canReconnectAsNew,
            platformAdapter: platformAdapter
        )
        _ = registerSession(controller, select: true, presentWorkspace: presentWorkspace)
        controller.start()
        notifyLifecycleChanged()
        return controller.id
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
        guard let fresh = makeLiveController(
            title: source.title, subtitle: source.subtitle, serverID: source.serverID,
            target: target, credentialSource: credentialSource,
            restoring: nil, restorationMode: .automatic,
            opening: .new, requestSource: .foreground,
            canReconnectAsNew: true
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
        rebuildRecoverySnapshotFromLocalState()
        return .success(fresh.id)
    }

    func currentAttachmentIdentity(for sessionID: UUID) -> TerminalAttachmentIdentity? {
        session(for: sessionID)?.currentAttachmentIdentity
    }

    @discardableResult
    func detachSession(id: UUID) async -> Bool {
        guard let target = session(for: id) else { return false }
        await target.detach()
        removeSessionFromWorkspace(id: id)
        persistWorkspaceLayoutIfVerified()
        rebuildRecoverySnapshotFromLocalState()
        return true
    }

    @discardableResult
    func forgetSession(id: UUID, mode: TerminalForgetMode) async -> TerminalForgetOutcome {
        guard let target = session(for: id) else { return .targetChanged }
        let outcome = await target.forget(mode)
        if outcome == .forgotten {
            layoutHintsBySessionID.removeValue(forKey: id)
            removeSessionFromWorkspace(id: id)
            persistWorkspaceLayoutIfVerified()
            await refreshRecoveryEntries()
        }
        return outcome
    }

    @discardableResult
    func forgetUnopenedHistoryEntry(_ entry: MobileTerminalHistoryEntry) async -> TerminalForgetOutcome {
        await forgetUnopenedCheckpoint(sessionID: entry.id, hostNodeID: entry.hostNodeID, hosting: entry.hosting)
    }

    @discardableResult
    func forgetHistoryOnlyForUnopenedActiveEntry(_ entry: MobileTerminalActiveEntry) async -> TerminalForgetOutcome {
        guard let checkpointID = entry.checkpointSessionID,
              let hostNodeID = TerminalRecoveryGrouping.resolvedHostNodeID(for: entry) else {
            return .removalFailed(hostExitConfirmed: false)
        }
        return await forgetUnopenedCheckpoint(sessionID: checkpointID, hostNodeID: hostNodeID, hosting: entry.hosting)
    }

    @discardableResult
    func terminateRemoteActiveEntry(_ entry: MobileTerminalActiveEntry) async -> Result<Void, AirTTYConnError> {
        guard !entry.isPeerOffline,
              let ptyID = entry.ptySessionID, !ptyID.isEmpty else {
            return .failure(AirTTYConnError(code: .unreachable, message: "节点当前离线，无法结束远端进程。"))
        }
        let service: any ConnectionService
        do {
            service = try connectionServiceProvider()
        } catch {
            return .failure(AirTTYConnError(code: .daemonUnavailable, message: "连接服务暂不可用。"))
        }
        do {
            try await service.ptySessions.terminate(
                ptySessionID: ptyID,
                peerNodeID: TerminalRecoveryGrouping.resolvedHostNodeID(for: entry)
            )
            await refreshRecoveryEntries()
            return .success(())
        } catch let connErr as AirTTYConnError {
            return .failure(connErr)
        } catch {
            return .failure(AirTTYConnError(code: .internal, message: error.localizedDescription))
        }
    }

    private func forgetUnopenedCheckpoint(
        sessionID: UUID, hostNodeID: String, hosting: TerminalHosting
    ) async -> TerminalForgetOutcome {
        guard let trust = trustContext else { return .removalFailed(hostExitConfirmed: false) }
        let core: TerminalSessionCore
        if let retained = pendingUnopenedRemovalCores[sessionID] {
            core = retained
        } else {
            let read: AirTTYCheckpointRead
            switch await loadCheckpointRead(sessionID: sessionID, hostNodeID: hostNodeID, ptySessionID: nil, trust: trust) {
            case .found(let found):
                read = found
            case .notFound:
                layoutHintsBySessionID.removeValue(forKey: sessionID)
                persistWorkspaceLayoutIfVerified()
                await refreshRecoveryEntries()
                return .forgotten
            case .failed(let error):
                Self.recoveryLogger.error("Checkpoint read before forget failed, code \((error as NSError).code)")
                return .removalFailed(hostExitConfirmed: false)
            }
            let ctx = TerminalCheckpointContext(login: trust.login, hostNodeID: hostNodeID, policy: .persist)
            // Unstarted `.historyOnly` Core is the single authorized removal owner (pre-card I-1 #4; zero Store bypass).
            core = TerminalSessionCore(
                id: sessionID, transport: InactiveHistoryTerminalTransport(), appearance: appearanceStore,
                checkpoints: checkpoints, checkpointing: ctx, hostingResolver: MobileHostingResolver(hosting: hosting),
                restoring: read, restorationMode: .historyOnly, opening: .new,
                initialSize: TerminalSize(cols: 80, rows: 24)
            )
            pendingUnopenedRemovalCores[sessionID] = core
        }
        let outcome = await core.forget(.historyOnly)
        let sameLogin = (trustContext?.login == trust.login) && !isRevokingAccount
        switch outcome {
        case .forgotten:
            if pendingUnopenedRemovalCores[sessionID] === core {
                pendingUnopenedRemovalCores.removeValue(forKey: sessionID)
            }
            if sameLogin {
                layoutHintsBySessionID.removeValue(forKey: sessionID)
                persistWorkspaceLayoutIfVerified()
                await refreshRecoveryEntries()
            }
        case .removalFailed:
            if sameLogin {
                pendingUnopenedRemovalCores[sessionID] = core
            } else if pendingUnopenedRemovalCores[sessionID] === core {
                pendingUnopenedRemovalCores.removeValue(forKey: sessionID)
            }
        case .denied, .terminationUnconfirmed, .targetChanged:
            if pendingUnopenedRemovalCores[sessionID] === core {
                pendingUnopenedRemovalCores.removeValue(forKey: sessionID)
            }
        }
        return outcome
    }
}
