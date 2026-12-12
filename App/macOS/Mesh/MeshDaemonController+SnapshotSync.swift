import Foundation
import SSHMonCore
import SSHMonShared
import SSHMonSSHMac

extension MeshDaemonController {
    // MARK: - Server Sync Feedback & Self-Node Relation

    func markServerSyncStarted() {
        guard !isDemo else { return }
        syncFeedbackClearTask?.cancel()
        syncFeedbackClearTask = nil
        serverSyncState = .syncing
    }

    func completeServerSync(addedCount: Int, totalRemoteCount: Int) {
        syncFeedbackClearTask?.cancel()
        syncFeedbackClearTask = nil
        guard status.loggedIn else {
            serverSyncState = .idle
            return
        }
        if addedCount > 0 || serverSyncState == .syncing {
            serverSyncState = .synced(addedCount: addedCount, totalRemoteCount: totalRemoteCount)
            syncFeedbackClearTask = Task { [weak self] in
                do {
                    try await Task.sleep(for: .milliseconds(3_200))
                } catch {
                    return
                }
                guard !Task.isCancelled, let self else { return }
                if case .synced = self.serverSyncState {
                    self.serverSyncState = .idle
                }
                self.syncFeedbackClearTask = nil
            }
        }
    }

    func resetServerSyncState() {
        syncFeedbackClearTask?.cancel()
        syncFeedbackClearTask = nil
        serverSyncState = .idle
    }

    func nodeRelation(_ node: MeshNodeInfo) -> LocalNodeRelation {
        let selfID = status.selfNodeId.trimmingCharacters(in: .whitespacesAndNewlines)
        let selfPub = status.selfPublicKey.trimmingCharacters(in: .whitespacesAndNewlines)
        let nodeID = node.id.trimmingCharacters(in: .whitespacesAndNewlines)
        let nodePub = node.publicKey.trimmingCharacters(in: .whitespacesAndNewlines)

        if (!selfID.isEmpty && nodeID == selfID) || (!selfPub.isEmpty && !nodePub.isEmpty && nodePub == selfPub) {
            return .exactSelf
        }

        let osLower = node.osType.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if !isDemo, !node.isSharedWithMe, !node.online, (osLower == "darwin" || osLower == "macos") {
            let localHost = Self.normalizedHostToken(ProcessInfo.processInfo.hostName)
            let nodeHost = Self.normalizedHostToken(node.hostname)
            if !localHost.isEmpty && !nodeHost.isEmpty && nodeHost == localHost {
                return .staleLocalGhost
            }
            if nodeHost.isEmpty {
                let localDisplay = cleanLabel(Self.defaultDeviceName()).trimmingCharacters(in: .whitespacesAndNewlines)
                let nodeDisplay = cleanLabel(node.displayName).trimmingCharacters(in: .whitespacesAndNewlines)
                if !localDisplay.isEmpty && nodeDisplay.caseInsensitiveCompare(localDisplay) == .orderedSame {
                    return .staleLocalGhost
                }
            }
        }
        return .remote
    }

    func isSelfOrStaleLocalNode(_ node: MeshNodeInfo) -> Bool {
        nodeRelation(node) != .remote
    }

    var remotePeers: [MeshPeerRuntimeStatus] {
        status.peers.filter { nodeRelation($0.node) == .remote }
    }

    var staleLocalPeers: [MeshPeerRuntimeStatus] {
        status.peers.filter {
            nodeRelation($0.node) == .staleLocalGhost && !hiddenStaleNodeIDs.contains($0.node.id)
        }
    }

    static func normalizedHostToken(_ raw: String) -> String {
        var token = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        for suffix in [".local.", ".local", ".lan.", ".lan", ".home.arpa.", ".home.arpa"] {
            if token.hasSuffix(suffix) {
                token.removeLast(suffix.count)
                break
            }
        }
        return token
    }

    // MARK: - Plan A Adaptive Cloud Snapshot Sync

    var isSnapshotSyncActive: Bool {
        !isDemo && !isShuttingDown && status.loggedIn && cloudSnapshotSyncEnabled && snapshotCollector != nil
    }

    func setCloudSnapshotSyncEnabled(_ enabled: Bool) {
        cloudSnapshotSyncEnabled = enabled
    }

    /// Triggers an immediate debounced push when server connection state or inventory changes.
    func notifyServerStateChanged() {
        if isDemo, let snapshotCollector {
            syncedHostCount = snapshotCollector().count
            if cloudSnapshotSyncEnabled && status.loggedIn {
                lastSnapshotSyncAt = Date()
            }
            return
        }
        guard isSnapshotSyncActive else { return }
        snapshotDebounceTask?.cancel()
        let delay = snapshotDebounceDuration
        snapshotDebounceTask = Task { [weak self] in
            do {
                try await Task.sleep(for: delay)
            } catch {
                return
            }
            guard !Task.isCancelled, let self, self.isSnapshotSyncActive else { return }
            self.triggerImmediateSnapshotSync()
        }
    }

    func triggerImmediateSnapshotSync() {
        if isDemo {
            if let snapshotCollector {
                syncedHostCount = snapshotCollector().count
            }
            if cloudSnapshotSyncEnabled && status.loggedIn {
                lastSnapshotSyncAt = Date()
            }
            return
        }
        guard isSnapshotSyncActive else { return }
        if snapshotSyncTask == nil {
            updateSnapshotSyncLoop()
        } else if let sleeper = syncSleepTask {
            syncSleepTask = nil
            sleeper.cancel()
        } else {
            pendingImmediateResync = true
        }
    }

    func updateSnapshotSyncLoop() {
        guard isSnapshotSyncActive else {
            cancelSnapshotSyncTasks()
            if !status.loggedIn || !cloudSnapshotSyncEnabled {
                snapshotSyncError = ""
                currentSnapshotSyncIntervalSeconds = MeshSnapshotReportResponse.defaultIntervalSeconds
            }
            return
        }
        guard snapshotSyncTask == nil else { return }
        snapshotSyncTask = Task { [weak self] in
            await self?.runSnapshotSyncLoop()
        }
    }

    func cancelSnapshotSyncTasks() {
        syncFeedbackClearTask?.cancel()
        syncFeedbackClearTask = nil
        snapshotDebounceTask?.cancel()
        snapshotDebounceTask = nil
        syncSleepTask?.cancel()
        syncSleepTask = nil
        snapshotSyncTask?.cancel()
        snapshotSyncTask = nil
        pendingImmediateResync = false
    }

    func runSnapshotSyncLoop() async {
        while !Task.isCancelled && isSnapshotSyncActive {
            let nextInterval = await performSingleSnapshotSync()
            guard !Task.isCancelled && isSnapshotSyncActive else { break }
            if pendingImmediateResync {
                pendingImmediateResync = false
                continue
            }
            await sleepUntilNextSyncOrWake(seconds: nextInterval)
        }
        snapshotSyncTask = nil
    }

    func performSingleSnapshotSync() async -> Int {
        guard let snapshotCollector else {
            return MeshSnapshotReportResponse.defaultIntervalSeconds
        }
        let hosts = snapshotCollector()
        let request = MeshSnapshotReportRequest(
            sourceNodeId: status.selfNodeId,
            hosts: hosts
        )
        do {
            let response = try await client.reportSnapshots(request, timeout: 10)
            let clamped = response.clampedNextIntervalSeconds
            syncedHostCount = hosts.count
            lastSnapshotSyncAt = Date()
            snapshotSyncError = ""
            currentSnapshotSyncIntervalSeconds = clamped
            return clamped
        } catch is CancellationError {
            return currentSnapshotSyncIntervalSeconds
        } catch {
            snapshotSyncError = cleanLabel(error.localizedDescription)
            currentSnapshotSyncIntervalSeconds = MeshSnapshotReportResponse.defaultIntervalSeconds
            return MeshSnapshotReportResponse.defaultIntervalSeconds
        }
    }

    func sleepUntilNextSyncOrWake(seconds: Int) async {
        let clamped = MeshSnapshotReportResponse.clampIntervalSeconds(seconds)
        let sleepFn = syncSleepHandler
        let sleeper = Task<Void, Never> {
            do {
                if let sleepFn {
                    try await sleepFn(clamped)
                } else {
                    try await Task.sleep(for: .seconds(clamped))
                }
            } catch {
                // An immediate sync wakes this interval by cancelling the timer.
                return
            }
        }
        syncSleepTask = sleeper
        await sleeper.value
        if syncSleepTask == sleeper {
            syncSleepTask = nil
        }
    }

    // MARK: - Demo Mock Snapshot

    static func makeDemoStatus() -> MeshDaemonStatus {
        let now = Date()
        let demoUser = MeshUserInfo(
            id: "user-demo-1",
            username: "ops-lead",
            role: "admin",
            disabled: false,
            maxNodes: 20,
            relayKbpsCap: 8192,
            createdAt: now.addingTimeInterval(-86_400 * 30)
        )
        let directPeer = MeshPeerRuntimeStatus(
            node: MeshNodeInfo(
                id: "peer-demo-direct",
                ownerUserId: "user-demo-1",
                ownerUsername: "ops-lead",
                name: "办公室 Mac mini 网关",
                hostname: "office-mac-mini.local",
                osType: "darwin",
                version: "0.6.1",
                publicKey: "demo-pk-direct",
                natType: .easyCone,
                online: true,
                lanSubnets: ["192.168.10.0/24"],
                allowHostMetrics: true,
                allowHostPTY: true,
                actAsConnector: true,
                subnetPolicy: MeshSubnetPolicy(mode: .lanAuto, allowedRules: ["192.168.10.0/24"]),
                isSharedWithMe: false,
                lastSeenAt: now,
                createdAt: now.addingTimeInterval(-86_400 * 14)
            ),
            route: AirTTYRoute(kind: .meshDirect, engine: .netd, rttMs: 5, peerService: .peer, observedAt: .now),
            remoteAddr: "192.168.10.8:51820"
        )
        let relayPeer = MeshPeerRuntimeStatus(
            node: MeshNodeInfo(
                id: "peer-demo-relay",
                ownerUserId: "user-demo-2",
                ownerUsername: "partner-sre",
                name: "深圳机房边缘节点",
                hostname: "sz-edge-gw-01",
                osType: "linux",
                version: "0.6.1",
                publicKey: "demo-pk-relay",
                natType: .hardSymmetric,
                online: true,
                lanSubnets: ["10.20.0.0/24"],
                allowHostMetrics: true,
                allowHostPTY: false,
                actAsConnector: true,
                subnetPolicy: MeshSubnetPolicy(mode: .customList, allowedRules: ["10.20.0.0/24:22"]),
                isSharedWithMe: true,
                grantId: "grant-demo-1",
                lastSeenAt: now,
                createdAt: now.addingTimeInterval(-86_400 * 5)
            ),
            route: AirTTYRoute(kind: .meshRelay, engine: .netd, rttMs: 29, peerService: .peer, observedAt: .now),
            remoteAddr: "wss://api.sshmon.com/relay"
        )
        let demoShare = MeshShareCodeInfo(
            id: "share-demo-1",
            code: "\(BrandConstants.shareCodePrefix)8K2P-9X4A",
            shareUrl: BrandConstants.shareURLString(code: "\(BrandConstants.shareCodePrefix)8K2P-9X4A", serverURL: "https://api.sshmon.com"),
            nodeId: "node-mac-studio-local",
            nodeName: "Mac Studio 控制台",
            ownerUserId: "user-demo-1",
            ownerUsername: "ops-lead",
            note: "研发内网数据库只读排障通道",
            allowHostMetrics: true,
            allowHostPTY: false,
            subnetPolicy: MeshSubnetPolicy(mode: .customList, allowedRules: ["192.168.1.50:22"]),
            maxUses: 5,
            usedCount: 2,
            maxSessions: 0,
            expiresAt: now.addingTimeInterval(86_400 * 6),
            createdAt: now.addingTimeInterval(-3_600)
        )
        let demoGrant = MeshShareGrantInfo(
            id: "grant-demo-1",
            shareCodeId: "share-ext-9",
            code: "\(BrandConstants.shareCodePrefix)4T7W-2M9C",
            nodeId: "peer-demo-relay",
            nodeName: "深圳机房边缘节点",
            ownerUserId: "user-demo-2",
            ownerUsername: "partner-sre",
            granteeUserId: "user-demo-1",
            granteeUsername: "ops-lead",
            allowHostMetrics: true,
            allowHostPTY: false,
            subnetPolicy: MeshSubnetPolicy(mode: .customList, allowedRules: ["10.20.0.0/24:22"]),
            maxSessions: 0,
            usedSessions: 1,
            expiresAt: now.addingTimeInterval(86_400 * 7),
            createdAt: now.addingTimeInterval(-86_400 * 2)
        )
        return MeshDaemonStatus(
            running: true,
            loggedIn: true,
            serverUrl: Self.defaultServerURL,
            signalConnected: true,
            selfNodeId: "node-mac-studio-local",
            selfPublicKey: "demo-self-ed25519-pub",
            selfNatType: .easyCone,
            selfPolicy: MeshNodeSelfPolicy(
                allowHostMetrics: true,
                allowHostPTY: false,
                actAsConnector: true,
                subnetPolicy: MeshSubnetPolicy(mode: .lanAuto, allowedRules: [])
            ),
            user: demoUser,
            peers: [directPeer, relayPeer],
            myShares: [demoShare],
            receivedGrants: [demoGrant]
        )
    }
}
