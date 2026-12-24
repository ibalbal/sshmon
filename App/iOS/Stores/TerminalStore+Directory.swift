import Foundation
import SSHMonCore

/// Display metadata only. The directory owns identity, group and capabilities.
struct MobileTerminalEntry: Identifiable {
    let row: TerminalSessionRow
    let title: String
    let subtitle: String
    let terminalTitle: String?
    let routeSource: AirTTYRouteBadgeSource
    let controlRole: TerminalControlRole?
    let canWrite: Bool
    let activity: TerminalActivity

    var id: TerminalSessionKey { row.id }
    var openSessionID: UUID? { row.openTab?.paneID?.rawValue }
    var isPeerOffline: Bool { row.liveness == .unknownOffline }
    var isShareGuest: Bool { row.callerRole == .owner && row.hostInfo?.opener.kind == .share }
    var shareExpiresAt: Date? { row.hostInfo?.opener.shareExpiresAt }
    var startedAt: Date? { row.hostInfo?.createdAt }
    var canOpen: Bool { !row.actions.isDisjoint(with: [.focus, .attach, .viewHistory]) }
    var hostNodeID: String? {
        if case .hosted(_, let node, _) = id { return node }
        return nil
    }
    var ptySessionID: String? {
        if case .hosted(_, _, let pty) = id { return pty }
        return nil
    }

    func matches(_ identifier: String, node: String?, localNode: String?) -> Bool {
        guard !identifier.isEmpty, node == nil || node == (hostNodeID ?? localNode) else { return false }
        if let uuid = UUID(uuidString: identifier), uuid == openSessionID || uuid == row.checkpoint?.sessionID { return true }
        guard let hostNodeID, let ptySessionID else { return false }
        return identifier == ptySessionID || identifier == "\(hostNodeID)|\(ptySessionID)"
    }
}

struct MobileTerminalRecoverySnapshot {
    var activeEntries: [MobileTerminalEntry] = []
    var historyEntries: [MobileTerminalEntry] = []
    var isLoadingRemoteSessions = false
    var offlinePeerNodeIDs: Set<String> = []
    var lastErrorMessage: String?
    var entries: [MobileTerminalEntry] { activeEntries + historyEntries }

    func searchableEntries(matching query: String) -> [MobileTerminalEntry] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return entries.filter { entry in
            entry.canOpen && (trimmed.isEmpty || [entry.title, entry.terminalTitle ?? "", entry.subtitle]
                .contains { $0.localizedCaseInsensitiveContains(trimmed) })
        }
    }
}

struct TerminalDirectorySources {
    var hosts: [String: TerminalHostListResult] = [:]
    var attachments: [UUID: TerminalOpenTab.Attachment] = [:]
    var checkpoints: [TerminalCheckpointRef] = []
    var removals: [TerminalSessionKey: PendingTerminalRemoval] = [:]
    var denials: [TerminalSessionKey: TerminalSessionDenial] = [:]
    var operations: [TerminalSessionKey: String] = [:]
    var refreshID: UUID?
    var error: String?
    var missingSession = false
}

extension TerminalStore {
    var verifiedPeers: [MeshPeerRuntimeStatus] {
        guard let trust = trustContext else { return [] }
        return peerListProvider().filter {
            !$0.node.pendingApproval && $0.node.id != trust.selfNodeID && !$0.node.id.isEmpty
        }
    }

    // Reachability changes trigger listing. Routine last-seen or latency updates do not.
    var availableHosts: [String: TerminalSessionCallerRole] {
        var result: [String: TerminalSessionCallerRole] = [:]
        for peer in verifiedPeers where peer.node.online && peer.node.allowHostPTY {
            result[peer.node.id] = peer.node.isSharedWithMe ? .guest : .owner
        }
        return result
    }

    var recoverySnapshot: MobileTerminalRecoverySnapshot {
        // The local scope supplies only open direct tabs. It grants no Mesh or archive access.
        let account = verifiedAccountID ?? AirTTYCredentialBindingRegistry.localAccountScope
        var hosts = [String: TerminalHostListResult]()
        var offline = Set<String>()
        for peer in verifiedPeers {
            let node = peer.node
            let role: TerminalSessionCallerRole = node.isSharedWithMe ? .guest : .owner
            if node.online, node.allowHostPTY, let host = directory.hosts[node.id],
               case .listed(let recordedRole, _, _) = host, recordedRole == role {
                hosts[node.id] = host
            } else {
                hosts[node.id] = .unreachable(role)
                if node.allowHostPTY && (!node.online || directory.hosts[node.id] != nil) { offline.insert(node.id) }
            }
        }
        let tabs = sessions.compactMap { session -> TerminalOpenTab? in
            guard let key = session.directoryKey(account: verifiedAccountID) else { return nil }
            // An iOS session is one tab and its only pane: both names carry its UUID.
            return TerminalOpenTab(key: key, ref: .init(tabID: TerminalTabID(session.id), paneID: TerminalPaneID(session.id)),
                                   state: session.directoryState,
                                   attachedAt: directory.attachments[session.id]?.attachedAt(in: session.core),
                                   serverID: session.serverID?.uuidString)
        }
        let rows = TerminalSessionDirectory.rows(.init(
            accountID: account, localNodeID: trustContext?.selfNodeID ?? "", hostLists: hosts,
            denials: directory.denials, openTabs: tabs, checkpoints: directory.checkpoints,
            pendingRemovals: directory.removals.mapValues(\.failure)
        ))
        func entries(_ group: TerminalSessionGroup) -> [MobileTerminalEntry] {
            rows[group, default: []].compactMap { row in
                guard row.callerRole == .owner || row.openTab != nil || row.removalFailure != nil else { return nil }
                let tab = row.openTab?.paneID.flatMap { session(for: $0.rawValue) }
                let hint = row.checkpoint.flatMap { layoutHintsBySessionID[$0.sessionID] }
                let info = row.hostInfo
                let node: String
                switch row.id {
                case .direct: node = "直连 SSH"
                case .hosted(_, let id, _): node = peerDisplayName(for: id) ?? id
                }
                let names = [info?.name, tab?.title, hint?.title, row.checkpoint?.title, directory.removals[row.id]?.title]
                let title = names.compactMap { $0 }.first { !$0.isEmpty } ?? node
                let source: AirTTYRouteBadgeSource = info.map { .session(.init(route: $0.route, state: .connected)) }
                    ?? tab?.routeSource ?? .session(nil)
                let role: TerminalControlRole? = if case .attached = tab?.core.state.link { tab?.core.state.controlRole } else { nil }
                return MobileTerminalEntry(row: row, title: title, subtitle: tab?.subtitle ?? hint?.subtitle ?? node,
                    terminalTitle: tab?.core.state.title, routeSource: source, controlRole: role,
                    canWrite: tab?.core.state.canWrite == true, activity: tab?.core.state.activity ?? .idlePrompt)
            }
        }
        return .init(activeEntries: entries(.active), historyEntries: entries(.lastScreen),
                     isLoadingRemoteSessions: directory.refreshID != nil,
                     offlinePeerNodeIDs: offline, lastErrorMessage: directory.error)
    }

    public func directoryActions(for sessionID: UUID) -> Set<TerminalSessionAction> {
        guard let entry = recoverySnapshot.entries.first(where: { $0.openSessionID == sessionID }) else { return [] }
        return entry.row.actions
    }

    func entry(for key: TerminalSessionKey) -> MobileTerminalEntry? {
        recoverySnapshot.entries.first { $0.id == key }
    }

    func uniqueEntry(sessionID: String?, nodeID: String?) -> MobileTerminalEntry? {
        guard let id = sessionID?.trimmingCharacters(in: .whitespacesAndNewlines) else { return nil }
        let node = nodeID?.trimmingCharacters(in: .whitespacesAndNewlines)
        let matches = recoverySnapshot.entries.filter {
            $0.matches(id, node: node == "" ? nil : node, localNode: trustContext?.selfNodeID)
        }
        return matches.count == 1 && matches[0].canOpen ? matches[0] : nil
    }

    public func sessionDidAttach(_ session: MobileTerminalSessionController) {
        // A successful attach supersedes a listing taken before the PTY was created.
        guard case .peerDaemon(let node) = session.hosting, let pty = session.ptySessionID,
              availableHosts[node] != nil, let login = trustContext?.login else { return }
        if case .listed(_, let infos, _) = directory.hosts[node],
           infos.contains(where: { $0.ptySessionID == pty && !$0.exited }) { return }
        directory.hosts[node] = nil
        directory.refreshID = nil
        Task {
            guard trustContext?.login == login else { return }
            await refreshRecoveryEntries()
        }
    }

    func refreshRecoveryEntries() async {
        guard let trust = trustContext else { return }
        let id = UUID()
        directory.refreshID = id
        directory.error = nil
        defer { if directory.refreshID == id { directory.refreshID = nil } }
        do {
            let reads = try await checkpoints.all(for: trust.login)
            guard directory.refreshID == id else { return }
            directory.checkpoints = reads.compactMap {
                guard let cp = $0.checkpoint, cp.accountID == trust.accountID,
                      cp.ptySessionID != nil || cp.hostNodeID == trust.selfNodeID else { return nil }
                return TerminalCheckpointRef(cp)
            }
        } catch {
            guard directory.refreshID == id else { return }
            directory.error = "读取本地终端存档失败，请重试。"
        }
        let peers = verifiedPeers
        directory.hosts = directory.hosts.filter { key, _ in peers.contains { $0.node.id == key && $0.node.online } }
        for peer in peers where peer.node.online && peer.node.allowHostPTY {
            let node = peer.node.id
            let role: TerminalSessionCallerRole = peer.node.isSharedWithMe ? .guest : .owner
            do {
                let service = try connectionServiceProvider().ptySessions
                let requestedAt = ContinuousClock.now
                let infos = try await service.list(peerNodeID: node)
                guard directory.refreshID == id else { return }
                directory.hosts[node] = .listed(role, infos, requestedAt: requestedAt)
                for session in sessions where session.hosting == .peerDaemon(nodeID: node) {
                    if let info = infos.first(where: { $0.ptySessionID == session.ptySessionID }),
                       !info.name.isEmpty, !info.nameIsDefault, role == .guest || info.opener.kind != .share {
                        session.title = info.name
                    }
                }
            } catch {
                guard directory.refreshID == id else { return }
                directory.hosts[node] = .unreachable(role)
                directory.error = "无法获取「\(peer.node.displayName)」的会话，请重试。"
            }
        }
    }
}

extension MobileTerminalSessionController {
    func directoryKey(account: String?) -> TerminalSessionKey? {
        switch hosting {
        case .inProcess: return .direct(sessionID: id)
        case .peerDaemon(let node):
            guard let account, let ptySessionID else { return nil }
            return .hosted(accountID: account, hostNodeID: node, ptySessionID: ptySessionID)
        case .unknown, .localDaemon: return nil
        }
    }

    var directoryState: TerminalOpenTab.State {
        if core.state.isHistoryOnly || core.isAwaitingDeferredAttach { return .history }
        switch core.state.link {
        case .ended(let code?, nil): return .exited(exitCode: code)
        case .ended(_, .some): return .failed
        case .ended: return .disconnected
        default: return .attached
        }
    }
}
