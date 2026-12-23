import CryptoKit
import Foundation
import SSHMonCore
import SSHMonSSHMac

/// Deterministic UUIDv5 (SHA-1 OID namespace `"sshmon-node:" + nodeID`) matching
/// `mesh/server/snapshots.go:NodeHostUUID` and iOS `DeterministicNodeUUID`.
enum MeshPeerServerUUID {
    private static let oidNamespaceBytes: [UInt8] = [
        0x6b, 0xa7, 0xb8, 0x12, 0x9d, 0xad, 0x11, 0xd1,
        0x80, 0xb4, 0x00, 0xc0, 0x4f, 0xd4, 0x30, 0xc8,
    ]

    static func uuid(forNodeID rawNodeID: String) -> UUID {
        let trimmed = rawNodeID.trimmingCharacters(in: .whitespacesAndNewlines)
        if let direct = UUID(uuidString: trimmed) {
            return direct
        }
        var input = oidNamespaceBytes
        input.append(contentsOf: ("sshmon-node:" + trimmed).utf8)
        let digest = Array(Insecure.SHA1.hash(data: Data(input)))
        var bytes = Array(digest.prefix(16))
        bytes[6] = (bytes[6] & 0x0F) | 0x50
        bytes[8] = (bytes[8] & 0x3F) | 0x80
        return UUID(uuid: (
            bytes[0], bytes[1], bytes[2], bytes[3],
            bytes[4], bytes[5], bytes[6], bytes[7],
            bytes[8], bytes[9], bytes[10], bytes[11],
            bytes[12], bytes[13], bytes[14], bytes[15]
        ))
    }
}

extension AppModel {
    // MARK: - Silent Mesh Peer-to-Server Sync & Self-Node Purge

    enum MeshSyncEntryKind: Equatable {
        /// Zero-SSHD `PEER_PTY` / `PEER_METRICS` entry (`isPeerSelfHost`).
        case peerSelf
        /// SSH entry routed through the peer's own Remote Login via `HOST_SSH`.
        case hostSSH
    }

    /// Peers offering zero-SSHD PTY (or monitoring without HOST_SSH) keep the peer-self entry;
    /// peers that only expose their Remote Login (e.g. Mac App Store sandbox builds) get a HOST_SSH entry.
    static func meshSyncEntryKind(for node: MeshNodeInfo) -> MeshSyncEntryKind {
        if node.allowHostPTY { return .peerSelf }
        if node.allowHostSSH { return .hostSSH }
        return .peerSelf
    }

    private func fillMissingSyncedName(at index: Int, node: MeshNodeInfo) -> Bool {
        let trimmedExisting = servers[index].name.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanNodeDisplay = cleanLabel(node.displayName).trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmedExisting.isEmpty && !cleanNodeDisplay.isEmpty else { return false }
        servers[index].name = cleanNodeDisplay
        states[servers[index].id]?.updateServer(servers[index])
        return true
    }

    static let dismissedAutoSyncPeersDefaultsKey = "mesh.dismissed-auto-peers.v1"

    var dismissedAutoSyncPeerIDs: Set<String> {
        get {
            guard !isDemo else { return [] }
            return Set(defaults.stringArray(forKey: Self.dismissedAutoSyncPeersDefaultsKey) ?? [])
        }
        set {
            guard !isDemo else { return }
            defaults.set(Array(newValue).sorted(), forKey: Self.dismissedAutoSyncPeersDefaultsKey)
        }
    }

    func markPeerDismissedFromAutoSync(_ nodeID: String) {
        let trimmed = nodeID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !isDemo else { return }
        var next = dismissedAutoSyncPeerIDs
        if next.insert(trimmed).inserted {
            dismissedAutoSyncPeerIDs = next
        }
    }

    func clearPeerDismissedFromAutoSync(_ nodeID: String) {
        let trimmed = nodeID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !isDemo else { return }
        var next = dismissedAutoSyncPeerIDs
        if next.remove(trimmed) != nil {
            dismissedAutoSyncPeerIDs = next
        }
    }

    /// Idempotently wires `meshController.onPeersUpdatedForSync` to `AppModel` so login, 2FA,
    /// cold-start session restore, and share redemption automatically purge local self-entries
    /// and silently populate authorized remote Mesh nodes into `servers`.
    func installMeshServerSyncHooksIfNeeded() {
        if meshController.onPeersUpdatedForSync == nil {
            meshController.onPeersUpdatedForSync = { [weak self] in
                self?.reconcileMeshPeerServers()
            }
        }
        if meshController.onPeerDeleted == nil {
            meshController.onPeerDeleted = { [weak self] deletedNodeID in
                self?.purgeSyncedPeerServers(forNodeID: deletedNodeID)
            }
        }
        purgeSelfServersFromFleet()
        if !isDemo && meshController.status.loggedIn {
            reconcileMeshPeerServers()
        }
    }

    func isSelfPeerNodeID(_ rawPeerNodeID: String) -> Bool {
        let trimmed = rawPeerNodeID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let selfID = meshController.status.selfNodeId.trimmingCharacters(in: .whitespacesAndNewlines)
        if !selfID.isEmpty && trimmed == selfID {
            return true
        }
        if let rawMatch = meshController.status.peers.first(where: { $0.node.id == trimmed }) {
            return meshController.isSelfOrStaleLocalNode(rawMatch.node)
        }
        return false
    }

    /// Removes any historical self-node (or offline stale local ghost) records that were
    /// previously added to `servers` as connectable `isPeerSelfHost` entries.
    @discardableResult
    func purgeSelfServersFromFleet() -> Int {
        guard !isShuttingDown, !isUpdatingServers else { return 0 }
        let selfID = meshController.status.selfNodeId.trimmingCharacters(in: .whitespacesAndNewlines)
        let selfDeterministicUUID = selfID.isEmpty ? nil : MeshPeerServerUUID.uuid(forNodeID: selfID)

        let staleOrSelfServers = servers.filter { server in
            guard server.isPeerSelfHost || server.usesPeerHostSSH else { return false }
            if let selfDeterministicUUID, server.id == selfDeterministicUUID {
                return true
            }
            guard let peerID = server.peerNodeID?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !peerID.isEmpty else {
                return false
            }
            if !selfID.isEmpty && peerID == selfID {
                return true
            }
            if let entry = meshController.status.peers.first(where: { $0.node.id == peerID }),
               meshController.isSelfOrStaleLocalNode(entry.node),
               states[server.id]?.isMonitoring != true {
                return true
            }
            return false
        }

        return removeSyncedPeerServers(staleOrSelfServers)
    }

    /// Immediately removes auto-synced peer-self / `HOST_SSH` entries when a peer node is deleted.
    @discardableResult
    func purgeSyncedPeerServers(forNodeID rawNodeID: String) -> Int {
        guard !isShuttingDown, !isUpdatingServers else { return 0 }
        let trimmed = rawNodeID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return 0 }
        let targets = servers.filter { server in
            (server.isPeerSelfHost || server.usesPeerHostSSH)
                && server.peerNodeID?.trimmingCharacters(in: .whitespacesAndNewlines) == trimmed
        }
        clearPeerDismissedFromAutoSync(trimmed)
        let removed = removeSyncedPeerServers(targets)
        if removed > 0 {
            notifyLowFrequencyStateChanged()
            refreshDetailVisibility()
        }
        return removed
    }

    @discardableResult
    private func removeSyncedPeerServers(_ targets: [ServerDefinition]) -> Int {
        guard !targets.isEmpty else { return 0 }

        for target in targets {
            let cleanup = removeTerminalHost(target.id)
            connections[target.id]?.disconnect()
            let removedConn = connections.removeValue(forKey: target.id)
            states[target.id]?.connectionState.onLowFrequencyChange = nil
            states.removeValue(forKey: target.id)
            lastObservedHostStatus.removeValue(forKey: target.id)
            servers.removeAll { $0.id == target.id }
            detachedHostIDs.remove(target.id)
            restoreHostIDs.remove(target.id)
            panelPreferences.remove(hostID: target.id)
            updateDockPreferences {
                $0.favorites.remove(target.id)
                $0.rotationExcluded.remove(target.id)
                $0.order.removeAll { $0 == target.id }
                if $0.selectedHostID == target.id { $0.selectedHostID = nil }
            }
            if !isDemo {
                defaults.removeObject(forKey: "panel.frame.\(target.id).v1")
                defaults.removeObject(forKey: "panel.visible.\(target.id)")
            }
            let targetID = target.id
            Task { [weak self] in
                do { try await cleanup.value }
                catch { self?.sessionCatalog.notice = "节点历史未清理。\(error.localizedDescription)" }
                await removedConn?.shutdown()
                _ = await self?.services.removeHost(hostID: targetID)
            }
        }

        if !isDemo {
            persistDetachedPanels()
            defaults.set(restoreHostIDs.map(\.uuidString).sorted(), forKey: "monitoring.restore-hosts.v1")
        }
        if let currentSelected = selectedID, !servers.contains(where: { $0.id == currentSelected }) {
            selectedID = servers.first?.id
        }
        panelPreferencesRevision &+= 1
        persist()
        synchronizeStripIfNeeded()
        return targets.count
    }

    /// Silently reconciles authorized remote Mesh peers into `servers` WITHOUT starting
    /// background monitoring collection (`start(...)` is strictly never called here) and
    /// WITHOUT popping open floating panels or dock overlays.
    func reconcileMeshPeerServers() {
        guard !isDemo, !isShuttingDown else { return }
        if isUpdatingServers {
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(180))
                self?.reconcileMeshPeerServers()
            }
            return
        }

        _ = purgeSelfServersFromFleet()
        guard meshController.status.loggedIn else { return }

        var didMutate = false
        if meshController.status.signalConnected {
            let livePeerIDs = Set(
                meshController.status.peers
                    .map { $0.node.id.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty }
            )
            let disappeared = servers.filter { server in
                guard server.isPeerSelfHost || server.usesPeerHostSSH,
                      let peerID = server.peerNodeID?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !peerID.isEmpty else {
                    return false
                }
                return !livePeerIDs.contains(peerID)
            }
            if !disappeared.isEmpty {
                _ = removeSyncedPeerServers(disappeared)
                for target in disappeared {
                    if let peerID = target.peerNodeID {
                        clearPeerDismissedFromAutoSync(peerID)
                    }
                }
                didMutate = true
            }
        }

        let eligiblePeers = meshController.remotePeers.filter { peer in
            let node = peer.node
            return !node.pendingApproval
                && !peer.keyConflict
                && !meshController.isSelfOrStaleLocalNode(node)
                && node.offersHostAccess
        }

        let dismissed = dismissedAutoSyncPeerIDs
        var addedCount = 0

        for peer in eligiblePeers {
            let node = peer.node
            switch Self.meshSyncEntryKind(for: node) {
            case .peerSelf:
                if let existingIndex = servers.firstIndex(where: { $0.isPeerSelfHost && $0.peerNodeID == node.id }) {
                    if fillMissingSyncedName(at: existingIndex, node: node) { didMutate = true }
                    continue
                }
                if let hostSSHIndex = servers.firstIndex(where: { $0.usesPeerHostSSH && $0.peerNodeID == node.id }) {
                    if node.allowHostPTY {
                        // Peer upgraded from sandbox HOST_SSH to Direct Developer ID (`allowHostPTY == true`):
                        // migrate the existing entry in-place to zero-SSHD `PEER_PTY` + `PEER_METRICS` + `PEER_SFTP`
                        // without duplicating the server card or losing panel/dock/selection state.
                        var upgraded = servers[hostSSHIndex]
                        if upgraded.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            upgraded.name = cleanLabel(node.displayName)
                        }
                        upgraded.host = "peer.local"
                        upgraded.port = 22
                        upgraded.username = ""
                        upgraded.authentication = .agent
                        upgraded.privateKeyPath = ""
                        upgraded.privateKeyBookmarkBase64 = nil
                        upgraded.identityID = nil
                        upgraded.usesSSHConfig = false
                        upgraded.isPeerSelfHost = true
                        upgraded.peerRouteMode = .subnet
                        servers[hostSSHIndex] = upgraded
                        states[upgraded.id]?.server = servers[hostSSHIndex]
                        let hasActiveTerminal = terminalSessions.contains {
                            $0.server.id == upgraded.id && ($0.status == .connected || $0.status == .connecting)
                        }
                        let hasActiveSFTP = existingSFTPSessions(forHost: upgraded.id).contains {
                            $0.status == .connected || $0.status == .connecting
                        }
                        if !hasActiveTerminal && !hasActiveSFTP {
                            discardTerminal(for: upgraded.id)
                        }
                        didMutate = true
                    } else if fillMissingSyncedName(at: hostSSHIndex, node: node) {
                        didMutate = true
                    }
                    continue
                }
                guard !dismissed.contains(node.id) else { continue }

                var serverID = MeshPeerServerUUID.uuid(forNodeID: node.id)
                if servers.contains(where: { $0.id == serverID }) {
                    serverID = UUID()
                }

                let syncedServer = ServerDefinition(
                    id: serverID,
                    name: cleanLabel(node.displayName),
                    host: "peer.local",
                    port: 22,
                    username: "",
                    authentication: .agent,
                    usesSSHConfig: false,
                    peerNodeID: node.id,
                    isPeerSelfHost: true
                )

                // Register session in idle/disconnected state; NEVER auto-start monitoring collection!
                createSession(syncedServer, existing: true)
                lastObservedHostStatus[syncedServer.id] = "disconnected"
                servers.append(syncedServer)
                addedCount += 1
                didMutate = true

            case .hostSSH:
                // Sandboxed Macs (allowHostPTY == false) are reached through their own Remote Login via HOST_SSH.
                if let existingIndex = servers.firstIndex(where: { $0.usesPeerHostSSH && $0.peerNodeID == node.id }) {
                    if fillMissingSyncedName(at: existingIndex, node: node) { didMutate = true }
                    let existingUser = servers[existingIndex].username.trimmingCharacters(in: .whitespacesAndNewlines)
                    if existingUser.isEmpty, servers[existingIndex].identityID == nil, let advisory = node.sanitizedHostSSHUser {
                        servers[existingIndex].username = advisory
                        states[servers[existingIndex].id]?.updateServer(servers[existingIndex])
                        didMutate = true
                    }
                    continue
                }
                guard !dismissed.contains(node.id) else { continue }

                var serverID = MeshPeerServerUUID.uuid(forNodeID: node.id + "#host-ssh")
                if servers.contains(where: { $0.id == serverID }) {
                    serverID = UUID()
                }
                let syncedServer = Self.makePeerHostSSHServer(for: node, id: serverID)
                createSession(syncedServer, existing: true)
                lastObservedHostStatus[syncedServer.id] = "disconnected"
                servers.append(syncedServer)
                addedCount += 1
                didMutate = true
            }
        }

        if selectedID == nil, let firstID = servers.first?.id {
            selectedID = firstID
        }

        if didMutate {
            persist()
            notifyLowFrequencyStateChanged()
            refreshDetailVisibility()
        }

        meshController.completeServerSync(
            addedCount: addedCount,
            totalRemoteCount: eligiblePeers.count
        )
    }
}
