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
        guard trustContext?.login == trust.login, let savedLayout else { return }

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
            ?? (preferredActive.flatMap { validIDs.contains($0) ? MobileSplitTree(leaf: $0) : nil })
            ?? sessions.first.map { MobileSplitTree(leaf: $0.id) }
        updateLayout(persist: false) { next in
            next.splitTree = finalTree
            next.companionPane = savedLayout.companionPane
            next.companionFraction = savedLayout.companionFraction
            if presentIfRestored { next.isPresenting = true }
        }
        for controller in restoredControllers { controller.start() }
        persistWorkspaceLayoutIfVerified()
    }

    func makeRestoredController(
        read: AirTTYCheckpointRead, checkpoint: TerminalCheckpoint,
        hint: TerminalWorkspaceLayoutSnapshot.SessionHint?, trust: MobileTerminalTrustContext,
        isForegroundVisible: Bool
    ) -> MobileTerminalSessionController? {
        let server = checkpoint.serverID.flatMap(UUID.init(uuidString:)) ?? hint?.serverID
        if let ptyID = checkpoint.ptySessionID {
            guard !ptyID.isEmpty, let peer = verifiedPeers.first(where: { $0.node.id == checkpoint.hostNodeID }) else { return nil }
            let (target, cred, serverID, title, subtitle) = resolvePeerTarget(
                hostNodeID: checkpoint.hostNodeID,
                serverID: server,
                fallbackTitle: hint?.title ?? checkpoint.hostNodeID,
                fallbackSubtitle: hint?.subtitle ?? checkpoint.hostNodeID
            )
            let mode: TerminalRestorationMode = isForegroundVisible && peer.node.online ? .automatic : .deferredAttach
            let decision = AirTTYPTYControlState.resume(
                ptySessionID: ptyID, resumeOffset: 0, archive: checkpoint, confirmed: nil)
            guard decision.screen != nil else { return nil }
            return makeLiveController(
                id: checkpoint.sessionID, title: title, subtitle: subtitle, serverID: serverID,
                target: target, credentialSource: cred, restoring: read, restorationMode: mode,
                opening: .restore(decision.resume), requestSource: .background
            )
        }
        // Direct `.inProcess` checkpoint cannot resume an exited remote shell; open read-only history (§13.9.2).
        guard checkpoint.hostNodeID == trust.selfNodeID else { return nil }
        let resolved = resolveDirectHistory(id: checkpoint.sessionID, server: server, hint: hint)
        return MobileTerminalSessionController(
            id: checkpoint.sessionID, title: hint?.title ?? "直连终端", subtitle: hint?.subtitle ?? "上次画面",
            serverID: resolved.serverID,
            target: resolved.target, credentialSource: resolved.credentialSource,
            transport: InactiveHistoryTerminalTransport(), connectionEvents: nil,
            requestSource: .background, hostView: hostViewFactory(windowRenderProvider),
            appearanceStore: appearanceStore, checkpoints: checkpoints,
            checkpointing: trust.checkpointContext(for: resolved.target, policy: .persist),
            hostingResolver: MobileHostingResolver(target: resolved.target),
            restoring: read, restorationMode: .historyOnly, opening: .new,
            platformAdapter: platformAdapter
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
        do {
            try saveWorkspaceLayout(for: trust)
        } catch {
            Self.recoveryLogger.error("Layout store save failed, code \((error as NSError).code)")
        }
    }

    func saveWorkspaceLayout(for trust: MobileTerminalTrustContext) throws {
        for sess in sessions { recordLayoutHint(for: sess) }
        let snapshot = TerminalWorkspaceLayoutSnapshot(
            splitTree: layout.splitTree,
            companionPane: layout.companionPane,
            companionFraction: layout.companionFraction,
            activeSessionID: activeSession?.id,
            sessionOrder: sessions.map(\.id),
            sessionHints: Array(layoutHintsBySessionID.values)
        )
        try layoutStore.save(snapshot, for: trust.accountID)
    }

    enum CheckpointReadLookupResult {
        case found(AirTTYCheckpointRead, TerminalCheckpoint)
        case notFound
        case failed(any Error)
    }

    // A directory row is a projection, not proof of absence. Both attach and removal
    // resolve the actual archive by the same key used by TerminalSessionDirectory.
    func loadCheckpointRead(for key: TerminalSessionKey, trust: MobileTerminalTrustContext) async -> CheckpointReadLookupResult {
        do {
            var newest: (AirTTYCheckpointRead, TerminalCheckpoint)?
            for read in try await checkpoints.all(for: trust.login) {
                guard let cp = read.checkpoint else { return .failed(TerminalCheckpointStoreError.staleWrite) }
                guard cp.accountID == trust.accountID,
                      cp.ptySessionID != nil || cp.hostNodeID == trust.selfNodeID,
                      TerminalCheckpointRef(cp).key == key else { continue }
                if let newest, newest.1.savedAt >= cp.savedAt { continue }
                newest = (read, cp)
            }
            guard let (read, cp) = newest else { return .notFound }
            return .found(read, cp)
        } catch {
            return .failed(error)
        }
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

    func resolveDirectHistory(
        id: UUID, server: UUID?, hint: TerminalWorkspaceLayoutSnapshot.SessionHint?
    ) -> (target: AirTTYConnectionTarget, credentialSource: (any AirTTYCredentialSource)?, serverID: UUID?) {
        if let resolved = targetResolver(server, nil),
           MobileHostingResolver.resolveTargetHosting(for: resolved.connectionTarget) == .inProcess {
            return (resolved.connectionTarget, resolved.credentialSource, server)
        }
        if let hint {
            return (hint.nonSecretTarget, nil, hint.serverID)
        }
        return (AirTTYConnectionTarget(serverID: server?.uuidString ?? id.uuidString), nil, server)
    }

    func peerDisplayName(for nodeID: String) -> String? {
        peerListProvider().first(where: { $0.node.id == nodeID })?.node.displayName
    }

    func pruneSplitTree(_ tree: MobileSplitTree?, keeping validIDs: Set<UUID>) -> MobileSplitTree? {
        guard var pruned = tree else { return nil }
        for leaf in pruned.leaves where !validIDs.contains(leaf) {
            pruned.remove(leaf)
        }
        return pruned.root != nil ? pruned : nil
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
    func claimControl(forSessionID sessionID: String, expectedGeneration: UInt64, expectedReplayLeg: UInt64, expectedArbitrationEpoch: UInt64, size: TerminalSize, isCurrent: @escaping @Sendable () -> Bool) async throws -> Bool { false }
    @discardableResult
    func resize(_ size: TerminalSize, token: TerminalWriteToken) async -> Bool { false }
    func reconnectNow() async {}
    func detach() async {}
    func close() async {}
}
