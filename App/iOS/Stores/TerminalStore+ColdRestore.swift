import Foundation
import SSHMonCore
import SwiftTerm

/// Silent cold-launch restoration, background checkpoint flushing, account logout revocation,
/// layout persistence, and recovery snapshot assembly helpers for `TerminalStore`.
extension TerminalStore {
    /// Activates checkpoint trust strictly for a live-verified account, silently restores the saved
    /// workspace layout (foreground visible tabs `.automatic`, hidden tabs `.deferredAttach`,
    /// direct `.inProcess` tabs `.historyOnly`), and refreshes recovery listings.
    public func activateVerifiedAccount(
        _ trust: MobileTerminalTrustContext?,
        presentIfRestored: Bool = false
    ) async {
        guard let trust else {
            if trustContext != nil {
                await revokeAllSessionsForLogout(deleteCheckpoints: false)
            }
            return
        }
        if let current = trustContext {
            if current.accountID == trust.accountID {
                trustContext = trust
                await refreshRecoveryEntries()
                return
            }
            await revokeAllSessionsForLogout(deleteCheckpoints: false)
        }
        trustContext = trust
        await restoreWorkspace(using: trust, presentIfRestored: presentIfRestored)
        await refreshRecoveryEntries()
    }

    /// Saves checkpoints for all live non-history sessions and persists non-secret workspace layout.
    public func saveAllCheckpoints() async {
        persistWorkspaceLayoutIfVerified()
        for session in sessions where !session.state.isHistoryOnly {
            await session.saveCheckpoint()
        }
    }

    /// Synchronously revokes all live render surfaces and sessions on `@MainActor`, clears layout metadata,
    /// and removes account checkpoints when `deleteCheckpoints == true` (§13.9.1 / Q3).
    public func revokeAllSessionsForLogout(deleteCheckpoints: Bool = true) async {
        isRevokingAccount = true
        defer { isRevokingAccount = false }

        let previousTrust = trustContext
        trustContext = nil
        clearAllSessionsForAccountRevocation()

        guard let previousTrust else { return }
        if deleteCheckpoints {
            do {
                try await checkpoints.removeAll(for: previousTrust.login)
            } catch {
                Self.recoveryLogger.error("Checkpoint logout purge failed, code \((error as NSError).code)")
            }
        }
        do {
            try layoutStore.clear(for: previousTrust.accountID)
        } catch {
            Self.recoveryLogger.error("Layout store logout clear failed, code \((error as NSError).code)")
        }
    }

    // MARK: - Cold Restoration & Layout Persistence

    private func restoreWorkspace(using trust: MobileTerminalTrustContext, presentIfRestored: Bool) async {
        isRestoringWorkspace = true
        defer { isRestoringWorkspace = false }

        let savedLayout: TerminalWorkspaceLayoutSnapshot?
        do {
            savedLayout = try layoutStore.load(for: trust.accountID)
        } catch {
            Self.recoveryLogger.error("Layout store load failed, code \((error as NSError).code)")
            savedLayout = nil
        }

        let reads: [AirTTYCheckpointRead]
        do {
            reads = try await checkpoints.all(for: trust.login)
        } catch {
            Self.recoveryLogger.error("Cold restore checkpoint read failed, code \((error as NSError).code)")
            return
        }
        guard !reads.isEmpty, let savedLayout else { return }

        let hintsByID = Dictionary(uniqueKeysWithValues: savedLayout.sessionHints.map { ($0.sessionID, $0) })
        layoutHintsBySessionID = hintsByID
        var readsByID: [UUID: AirTTYCheckpointRead] = [:]
        for read in reads {
            if let sid = read.checkpoint?.sessionID { readsByID[sid] = read }
        }

        var orderedIDs: [UUID] = []
        var seen = Set<UUID>()
        for id in savedLayout.sessionOrder where readsByID[id] != nil && seen.insert(id).inserted {
            orderedIDs.append(id)
        }
        for id in (savedLayout.splitTree?.leaves ?? []) where readsByID[id] != nil && seen.insert(id).inserted {
            orderedIDs.append(id)
        }
        guard !orderedIDs.isEmpty else { return }

        let prunedTree = pruneSplitTree(savedLayout.splitTree, keeping: Set(orderedIDs))
        let preferredActive = savedLayout.activeSessionID.flatMap { seen.contains($0) ? $0 : nil }
            ?? prunedTree?.focused ?? orderedIDs.first
        let foregroundVisibleIDs: Set<UUID> = {
            if layout.isCompactWidth || savedLayout.companionPane != nil {
                return preferredActive.map { [$0] } ?? []
            }
            if let prunedTree { return Set(prunedTree.leaves.prefix(maxTerminalLeaves)) }
            return preferredActive.map { [$0] } ?? []
        }()

        var restoredControllers: [MobileTerminalSessionController] = []
        for id in orderedIDs where !sessions.contains(where: { $0.id == id }) {
            guard let read = readsByID[id], let cp = read.checkpoint else { continue }
            let hint = hintsByID[id]
            if let controller = makeRestoredController(
                read: read, checkpoint: cp, hint: hint, trust: trust,
                isForegroundVisible: foregroundVisibleIDs.contains(id)
            ) {
                if let offset = hint?.temporaryFontSizeOffset, abs(offset) >= 0.25 {
                    controller.restoreTemporaryFontSizeOffset(CGFloat(offset))
                }
                wireSession(controller)
                sessions.append(controller)
                restoredControllers.append(controller)
            }
        }
        guard !restoredControllers.isEmpty else { return }

        let validIDs = Set(sessions.map(\.id))
        let finalTree = pruneSplitTree(prunedTree, keeping: validIDs)
            ?? (preferredActive.flatMap { validIDs.contains($0) ? TerminalSplitTree(leaf: $0) : nil })
            ?? sessions.first.map { TerminalSplitTree(leaf: $0.id) }
        updateLayout(persist: false) { next in
            next.splitTree = finalTree
            next.companionPane = savedLayout.companionPane
            next.companionFraction = savedLayout.companionFraction
            if presentIfRestored { next.isPresenting = true }
        }
        for controller in restoredControllers { controller.start() }
        persistWorkspaceLayoutIfVerified()
    }

    private func makeRestoredController(
        read: AirTTYCheckpointRead, checkpoint: TerminalCheckpoint,
        hint: TerminalWorkspaceLayoutSnapshot.SessionHint?, trust: MobileTerminalTrustContext,
        isForegroundVisible: Bool
    ) -> MobileTerminalSessionController? {
        if let ptyID = checkpoint.ptySessionID?.trimmingCharacters(in: .whitespacesAndNewlines), !ptyID.isEmpty,
           checkpoint.hostNodeID != trust.selfNodeID {
            let (target, cred, serverID, title, subtitle) = resolvePeerTarget(
                hostNodeID: checkpoint.hostNodeID,
                serverID: hint?.serverID,
                fallbackTitle: hint?.title ?? checkpoint.hostNodeID,
                fallbackSubtitle: hint?.subtitle ?? checkpoint.hostNodeID
            )
            let mode: TerminalRestorationMode = isForegroundVisible ? .automatic : .deferredAttach
            let resume = AirTTYPTYResume(ptySessionID: ptyID, resumeOffset: checkpoint.streamOffset, attachIntent: .observe, controlLease: nil)
            return makeLiveController(
                id: checkpoint.sessionID, title: title, subtitle: subtitle, serverID: serverID,
                target: target, credentialSource: cred, restoring: read, restorationMode: mode,
                opening: .restore(resume), requestSource: .background
            )
        }
        // Direct `.inProcess` checkpoint cannot resume an exited remote shell; open read-only history (§13.9.2).
        let entry = MobileTerminalHistoryEntry(
            id: checkpoint.sessionID, hostNodeID: checkpoint.hostNodeID, ptySessionID: nil,
            title: hint?.title ?? "直连终端", subtitle: hint?.subtitle ?? "上次画面",
            savedAt: checkpoint.savedAt, hosting: .inProcess, isHostExitConfirmed: false, canReconnectAsNew: true
        )
        let resolved = resolveTargetForHistory(entry: entry, hint: hint)
        return MobileTerminalSessionController(
            id: checkpoint.sessionID, title: entry.title, subtitle: entry.subtitle, serverID: resolved.serverID,
            target: resolved.target, credentialSource: resolved.credentialSource,
            transport: InactiveHistoryTerminalTransport(), connectionEvents: nil,
            requestSource: .background, hostView: hostViewFactory(windowRenderProvider),
            appearanceStore: appearanceStore, checkpoints: checkpoints,
            checkpointing: trust.checkpointContext(for: resolved.target, policy: .persist),
            hostingResolver: MobileHostingResolver(target: resolved.target),
            restoring: read, restorationMode: .historyOnly, opening: .new,
            canReconnectAsNew: true, platformAdapter: platformAdapter
        )
    }

    func recordLayoutHint(for session: MobileTerminalSessionController) {
        let hostNodeID: String = switch session.hosting {
        case .peerDaemon(let nodeID): nodeID
        case .inProcess: trustContext?.selfNodeID ?? ""
        case .localDaemon, .unknown: ""
        }
        guard !hostNodeID.isEmpty else { return }
        layoutHintsBySessionID[session.id] = TerminalWorkspaceLayoutSnapshot.SessionHint(
            sessionID: session.id,
            title: session.title, subtitle: session.subtitle,
            serverID: session.serverID,
            host: session.target.host, port: session.target.port, username: session.target.username,
            peerNodeID: session.target.peerNodeID, peerService: session.target.peerService,
            hostNodeID: hostNodeID, ptySessionID: session.ptySessionID,
            temporaryFontSizeOffset: Double(session.temporaryFontSizeOffset)
        )
    }

    func persistWorkspaceLayoutIfVerified() {
        guard !isRestoringWorkspace, !isRevokingAccount, let trust = trustContext else { return }
        for sess in sessions { recordLayoutHint(for: sess) }
        let snapshot = TerminalWorkspaceLayoutSnapshot(
            splitTree: layout.splitTree,
            companionPane: layout.companionPane,
            companionFraction: layout.companionFraction,
            activeSessionID: activeSession?.id,
            sessionOrder: sessions.map(\.id),
            sessionHints: Array(layoutHintsBySessionID.values)
        )
        do {
            try layoutStore.save(snapshot, for: trust.accountID)
        } catch {
            Self.recoveryLogger.error("Layout store save failed, code \((error as NSError).code)")
        }
    }

    // MARK: - Recovery Snapshot Assembly & Target Resolution

    func rebuildRecoverySnapshotFromLocalState() {
        let existingOffline = recoverySnapshot.offlinePeerNodeIDs
        let openEntries = buildOpenActiveEntries(checkpointIDByKey: [:], offlinePeers: existingOffline)
        let remoteEntries = remoteManagedByKey.values.map { item in
            makeRemoteActiveEntry(peerNodeID: item.peerNodeID, info: item.info, checkpointID: nil)
        }
        recoverySnapshot = TerminalRecoveryGrouping.deduplicated(
            MobileTerminalRecoverySnapshot(
                activeEntries: openEntries + remoteEntries,
                historyEntries: recoverySnapshot.historyEntries,
                isLoadingRemoteSessions: recoverySnapshot.isLoadingRemoteSessions,
                offlinePeerNodeIDs: existingOffline,
                lastErrorMessage: recoverySnapshot.lastErrorMessage
            )
        )
    }

    enum CheckpointReadLookupResult {
        case found(AirTTYCheckpointRead)
        case notFound
        case failed(any Error)
    }

    func loadCheckpointRead(
        sessionID: UUID?, hostNodeID: String, ptySessionID: String?,
        trust: MobileTerminalTrustContext
    ) async -> CheckpointReadLookupResult {
        let reads: [AirTTYCheckpointRead]
        do {
            reads = try await checkpoints.all(for: trust.login)
        } catch {
            return .failed(error)
        }
        var sawInvalidatedRead = false
        var fallbackByPTY: AirTTYCheckpointRead?
        for read in reads {
            guard let cp = read.checkpoint else {
                sawInvalidatedRead = true
                continue
            }
            if let sessionID, cp.sessionID == sessionID, cp.hostNodeID == hostNodeID {
                return .found(read)
            }
            if fallbackByPTY == nil,
               let ptySessionID, !ptySessionID.isEmpty,
               cp.hostNodeID == hostNodeID, cp.ptySessionID == ptySessionID {
                fallbackByPTY = read
            }
        }
        if let fallbackByPTY { return .found(fallbackByPTY) }
        if sawInvalidatedRead { return .failed(TerminalCheckpointStoreError.staleWrite) }
        return .notFound
    }

    func assembleRecoverySnapshot(
        trust: MobileTerminalTrustContext,
        reads: [AirTTYCheckpointRead],
        remoteLive: [(peerNodeID: String, info: AirTTYPTYSessionInfo)],
        remoteExitedByKey: [String: AirTTYPTYSessionInfo],
        listedOnlinePeers: Set<String>,
        offlinePeers: Set<String>,
        errorMessage: String?
    ) -> MobileTerminalRecoverySnapshot {
        var cpIDByKey: [String: UUID] = [:]
        var cpIDBySessionID: [UUID: UUID] = [:]
        for read in reads {
            guard let cp = read.checkpoint else { continue }
            cpIDBySessionID[cp.sessionID] = cp.sessionID
            if let pty = cp.ptySessionID, !pty.isEmpty {
                cpIDByKey[Self.hostedKey(hostNodeID: cp.hostNodeID, ptySessionID: pty)] = cp.sessionID
            }
        }

        var activeEntries = buildOpenActiveEntries(checkpointIDByKey: cpIDByKey, checkpointIDs: cpIDBySessionID, offlinePeers: offlinePeers)
        for item in remoteLive {
            let key = Self.hostedKey(hostNodeID: item.peerNodeID, ptySessionID: item.info.ptySessionID)
            activeEntries.append(makeRemoteActiveEntry(peerNodeID: item.peerNodeID, info: item.info, checkpointID: cpIDByKey[key]))
        }

        let liveRemoteKeys = Set(remoteLive.map { Self.hostedKey(hostNodeID: $0.peerNodeID, ptySessionID: $0.info.ptySessionID) })
        var historyEntries: [MobileTerminalHistoryEntry] = []

        for read in reads {
            guard let cp = read.checkpoint else { continue }
            let hint = layoutHintsBySessionID[cp.sessionID]
            if let pty = cp.ptySessionID, !pty.isEmpty, cp.hostNodeID != trust.selfNodeID {
                let key = Self.hostedKey(hostNodeID: cp.hostNodeID, ptySessionID: pty)
                if offlinePeers.contains(cp.hostNodeID) {
                    let peerTitle = peerDisplayName(for: cp.hostNodeID) ?? hint?.title ?? cp.hostNodeID
                    activeEntries.append(MobileTerminalActiveEntry(
                        id: key, openSessionID: nil, checkpointSessionID: cp.sessionID,
                        hostNodeID: cp.hostNodeID, ptySessionID: pty,
                        title: hint?.title ?? peerTitle, terminalTitle: nil,
                        subtitle: hint?.subtitle ?? peerTitle, hosting: .peerDaemon(nodeID: cp.hostNodeID),
                        routeSource: .session(nil), controlRole: nil, canWrite: false,
                        isShareGuest: false, shareExpiresAt: nil, isPeerOffline: true,
                        startedAt: cp.savedAt, activity: .idlePrompt
                    ))
                    continue
                }
                if !liveRemoteKeys.contains(key) {
                    let exitedInfo = remoteExitedByKey[key]
                    let confirmedExit = listedOnlinePeers.contains(cp.hostNodeID) && exitedInfo?.exitCode != nil
                    let peerTitle = peerDisplayName(for: cp.hostNodeID) ?? hint?.title ?? cp.hostNodeID
                    historyEntries.append(MobileTerminalHistoryEntry(
                        id: cp.sessionID, hostNodeID: cp.hostNodeID, ptySessionID: pty,
                        title: hint?.title ?? exitedInfo?.name ?? peerTitle,
                        subtitle: hint?.subtitle ?? peerTitle, savedAt: cp.savedAt,
                        hosting: .peerDaemon(nodeID: cp.hostNodeID),
                        isHostExitConfirmed: confirmedExit,
                        canReconnectAsNew: listedOnlinePeers.contains(cp.hostNodeID)
                    ))
                }
            } else {
                historyEntries.append(MobileTerminalHistoryEntry(
                    id: cp.sessionID, hostNodeID: cp.hostNodeID, ptySessionID: nil,
                    title: hint?.title ?? "直连终端", subtitle: hint?.subtitle ?? "本地存档",
                    savedAt: cp.savedAt, hosting: .inProcess,
                    isHostExitConfirmed: false, canReconnectAsNew: hint != nil
                ))
            }
        }

        return MobileTerminalRecoverySnapshot(
            activeEntries: activeEntries, historyEntries: historyEntries,
            isLoadingRemoteSessions: false, offlinePeerNodeIDs: offlinePeers, lastErrorMessage: errorMessage
        )
    }

    func buildOpenActiveEntries(
        checkpointIDByKey: [String: UUID],
        checkpointIDs: [UUID: UUID] = [:],
        offlinePeers: Set<String>
    ) -> [MobileTerminalActiveEntry] {
        sessions.compactMap { sess -> MobileTerminalActiveEntry? in
            guard !sess.state.isHistoryOnly else { return nil }
            if case .ended(let code, let err) = sess.state.link, code != nil, err == nil { return nil }
            let hostNodeID: String? = switch sess.hosting {
            case .peerDaemon(let nodeID): nodeID
            case .inProcess: trustContext?.selfNodeID
            case .localDaemon, .unknown: nil
            }
            let cpID: UUID? = checkpointIDs[sess.id] ?? {
                guard let hostNodeID, let pty = sess.ptySessionID, !pty.isEmpty else { return nil }
                return checkpointIDByKey[Self.hostedKey(hostNodeID: hostNodeID, ptySessionID: pty)]
            }() ?? (sess.state.checkpoint.lastSavedAt != nil ? sess.id : nil)
            let isOffline = hostNodeID.map { offlinePeers.contains($0) } ?? false
            let rowID: String = if let hostNodeID, let pty = sess.ptySessionID, !pty.isEmpty {
                Self.hostedKey(hostNodeID: hostNodeID, ptySessionID: pty)
            } else {
                "open|\(sess.id.uuidString)"
            }
            let isAttachedLink: Bool = if case .attached = sess.state.link { true } else { false }
            return MobileTerminalActiveEntry(
                id: rowID, openSessionID: sess.id, checkpointSessionID: cpID,
                hostNodeID: hostNodeID, ptySessionID: sess.ptySessionID,
                title: sess.title, terminalTitle: sess.state.title.isEmpty ? nil : sess.state.title,
                subtitle: sess.subtitle, hosting: sess.hosting, routeSource: sess.routeSource,
                controlRole: isAttachedLink ? sess.state.controlRole : nil, canWrite: sess.state.canWrite,
                isShareGuest: false, shareExpiresAt: nil, isPeerOffline: isOffline,
                startedAt: nil, activity: sess.state.activity
            )
        }
    }

    func makeRemoteActiveEntry(
        peerNodeID: String, info: AirTTYPTYSessionInfo, checkpointID: UUID?
    ) -> MobileTerminalActiveEntry {
        let peerName = peerDisplayName(for: peerNodeID) ?? peerNodeID
        let rowTitle = info.name.isEmpty ? peerName : info.name
        let isGuest = info.opener.kind == .share
        return MobileTerminalActiveEntry(
            id: Self.hostedKey(hostNodeID: peerNodeID, ptySessionID: info.ptySessionID),
            openSessionID: nil, checkpointSessionID: isGuest ? nil : checkpointID,
            hostNodeID: peerNodeID, ptySessionID: info.ptySessionID,
            title: rowTitle, terminalTitle: nil, subtitle: peerName,
            hosting: .peerDaemon(nodeID: peerNodeID),
            routeSource: .session(.init(route: info.route, state: .connected)),
            controlRole: nil, canWrite: false,
            isShareGuest: isGuest, shareExpiresAt: info.opener.shareExpiresAt,
            isPeerOffline: false, startedAt: info.createdAt, activity: .idlePrompt
        )
    }

    func resolvePeerTarget(
        hostNodeID: String, serverID: UUID?, fallbackTitle: String, fallbackSubtitle: String
    ) -> (target: AirTTYConnectionTarget, cred: (any AirTTYCredentialSource)?, serverID: UUID?, title: String, subtitle: String) {
        if let resolved = targetResolver(serverID, hostNodeID),
           resolved.connectionTarget.peerService == .peer,
           resolved.connectionTarget.peerNodeID == hostNodeID {
            return (resolved.connectionTarget, resolved.credentialSource, serverID,
                    fallbackTitle.isEmpty ? resolved.title : fallbackTitle, resolved.subtitle)
        }
        let target = AirTTYConnectionTarget(
            serverID: serverID?.uuidString ?? hostNodeID, local: false,
            peerNodeID: hostNodeID, peerService: .peer
        )
        return (target, nil, serverID, fallbackTitle.isEmpty ? hostNodeID : fallbackTitle, fallbackSubtitle)
    }

    func resolveTargetForHistory(
        entry: MobileTerminalHistoryEntry, hint: TerminalWorkspaceLayoutSnapshot.SessionHint?
    ) -> (target: AirTTYConnectionTarget, credentialSource: (any AirTTYCredentialSource)?, serverID: UUID?) {
        if case .peerDaemon(let nodeID) = entry.hosting {
            let peer = resolvePeerTarget(hostNodeID: nodeID, serverID: hint?.serverID, fallbackTitle: entry.title, fallbackSubtitle: entry.subtitle)
            return (peer.target, peer.cred, peer.serverID)
        }
        if let resolved = targetResolver(hint?.serverID, nil),
           MobileHostingResolver.resolveTargetHosting(for: resolved.connectionTarget) == .inProcess {
            return (resolved.connectionTarget, resolved.credentialSource, hint?.serverID)
        }
        if let hint {
            return (hint.nonSecretTarget, nil, hint.serverID)
        }
        let placeholder = AirTTYConnectionTarget(serverID: entry.id.uuidString, host: "history.local", port: 22, username: "user")
        return (placeholder, nil, nil)
    }

    func peerDisplayName(for nodeID: String) -> String? {
        peerListProvider().first(where: { $0.node.id == nodeID })?.node.displayName
    }

    func pruneSplitTree(_ tree: TerminalSplitTree?, keeping validIDs: Set<UUID>) -> TerminalSplitTree? {
        guard var pruned = tree else { return nil }
        for leaf in pruned.leaves where !validIDs.contains(leaf) {
            pruned.remove(leaf)
        }
        return pruned.root != nil ? pruned : nil
    }

    static func hostedKey(hostNodeID: String, ptySessionID: String) -> String {
        "\(hostNodeID)|\(ptySessionID)"
    }
}

/// Non-connecting transport used strictly by `.historyOnly` read-only sessions and unstarted
/// history-only checkpoint deletion Cores (never opens a network or PTY connection).
final class InactiveHistoryTerminalTransport: TerminalPTYTransport, Sendable {
    var events: AsyncStream<AirTTYTerminalEvent> { AsyncStream { $0.finish() } }
    @discardableResult
    func start(_ intent: AirTTYTerminalOpenIntent, permit: AirTTYTerminalStartPermit) async -> AirTTYTerminalStartResult { .revoked }
    func write(_ data: Data, token: TerminalWriteToken) async {}
    func writeImmediately(_ data: Data, forSessionID sessionID: String, token: TerminalWriteToken) async throws -> Bool { false }
    func claimControl(forSessionID sessionID: String, expectedGeneration: UInt64, size: TerminalSize) async throws -> Bool { false }
    func resize(_ size: TerminalSize) async {}
    func reconnectNow() async {}
    func detach() async {}
    func close() async {}
}
