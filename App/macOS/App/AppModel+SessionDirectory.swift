import AppKit
import Observation
import SSHMonCore

/// The account owns the fetched inputs. Windows and menus project them together
/// with the live registry, never maintaining their own list of sessions.
@MainActor @Observable
final class MacSessionCatalog {
    struct Removal {
        let core: TerminalSessionCore
        let failure: TerminalRemovalFailure
        let tab: TerminalOpenTabRef?
        let serverID: String?
    }

    var hosts: [String: TerminalHostListResult] = [:]
    var requests: [String: UUID] = [:]
    var errors: [String: String] = [:]
    var checkpoints: [TerminalCheckpointRef] = []
    var archiveError: String?
    var pending: [TerminalSessionKey: Removal] = [:]
    var denials: [TerminalSessionKey: TerminalSessionDenial] = [:]
    var running: Set<TerminalSessionKey> = []
    var notice: String?
    @ObservationIgnored var events: Task<Void, Never>?

    deinit { events?.cancel() }
}

extension AppModel {
    func observeLocalSessions() {
        guard let connectionService else { return }
        sessionCatalog.events?.cancel()
        sessionCatalog.events = Task { [weak self] in
            let stream = await connectionService.events.updates()
            await self?.readSessionArchives()
            var previous: ConnectionEventState?
            for await update in stream {
                guard !Task.isCancelled, let self, !self.isShuttingDown else { return }
                defer { previous = update }
                guard let local = self.trustedIdentityProvider.selfNodeID,
                      previous?.ptySessions != update.ptySessions || previous?.link != update.link else { continue }
                // SSE deltas invalidate the list. A partial event snapshot cannot prove absence.
                await self.refreshSessions(on: local)
            }
        }
    }

    func readSessionArchives() async {
        guard let login = trustedIdentityProvider.activeLogin else { return }
        let catalog = sessionCatalog
        do {
            let reads = try await terminalCheckpointStore.all(for: login)
            guard trustedIdentityProvider.activeLogin == login else { return }
            catalog.checkpoints = reads.compactMap { read in
                guard let cp = read.checkpoint else { return nil }
                if cp.ptySessionID == nil && cp.hostNodeID != trustedIdentityProvider.selfNodeID { return nil }
                return TerminalCheckpointRef(cp)
            }
            catalog.archiveError = nil
        } catch {
            catalog.archiveError = "无法读取历史。\(error.localizedDescription)"
        }
    }

    var sessionPeers: [String: MeshNodeInfo] {
        Dictionary(meshController.status.peers.compactMap { peer in
            let node = peer.node
            guard !peer.keyConflict, !node.pendingApproval, node.allowHostPTY,
                  !node.id.isEmpty, node.id != trustedIdentityProvider.selfNodeID else { return nil }
            return (node.id, node)
        }, uniquingKeysWith: { first, _ in first })
    }

    func refreshPeerAvailability() {
        guard trustedIdentityProvider.activeLogin != nil else { return }
        let catalog = sessionCatalog
        let online = sessionPeers.filter { $0.value.online && !$0.value.isSharedWithMe }
        for node in Set(catalog.hosts.keys).union(catalog.requests.keys)
            where node != trustedIdentityProvider.selfNodeID && online[node] == nil {
            catalog.requests[node] = nil
            catalog.hosts[node] = nil
            catalog.errors[node] = nil
        }
        for node in online.keys where catalog.hosts[node] == nil && catalog.requests[node] == nil {
            Task { [weak self] in
                guard let self, self.sessionCatalog === catalog, catalog.hosts[node] == nil,
                      catalog.requests[node] == nil else { return }
                await self.refreshSessions(on: node)
            }
        }
    }

    @discardableResult
    func refreshSessions(on node: String) async -> Bool {
        guard let local = trustedIdentityProvider.selfNodeID, trustedIdentityProvider.activeLogin != nil,
              let service = connectionService?.ptySessions else { return false }
        let catalog = sessionCatalog
        let request = UUID()
        catalog.requests[node] = request
        defer { if catalog.requests[node] == request { catalog.requests[node] = nil } }
        let peer = sessionPeers[node]
        if node != local && (peer?.online != true || peer?.isSharedWithMe != false) {
            catalog.hosts[node] = nil
            catalog.errors[node] = nil
            return false
        }
        do {
            let requestedAt = ContinuousClock.now
            let sessions = try await service.list(peerNodeID: node == local ? nil : node)
            guard catalog.requests[node] == request, !Task.isCancelled else { return false }
            catalog.hosts[node] = .listed(.owner, sessions, requestedAt: requestedAt)
            catalog.errors[node] = nil
            return true
        } catch {
            guard catalog.requests[node] == request, !Task.isCancelled else { return false }
            catalog.hosts[node] = .unreachable(.owner)
            catalog.errors[node] = (error as? AirTTYConnError)?.message ?? error.localizedDescription
            return false
        }
    }

    func hostNode(for serverID: UUID) -> String? {
        if let server = states[serverID]?.server, server.isPeerSelfHost { return server.peerNodeID }
        return trustedIdentityProvider.selfNodeID
    }

    func serverID(for row: TerminalSessionRow) -> UUID? {
        if case .hosted(_, let node, _) = row.id, node != trustedIdentityProvider.selfNodeID {
            return servers.first { $0.isPeerSelfHost && $0.peerNodeID == node }?.id
        }
        if let raw = row.serverID, raw != "local", !raw.isEmpty {
            return UUID(uuidString: raw)
        }
        return WorkbenchNodeItem.localMacNodeID
    }

    /// Location describes the PTY host. The SSH configuration remains the launch
    /// and archive owner, including when this Mac hosts SSH to another server.
    func sessionLocation(for row: TerminalSessionRow) -> UUID? {
        if case .hosted(_, let host, _) = row.id, host == trustedIdentityProvider.selfNodeID {
            return WorkbenchNodeItem.localMacNodeID
        }
        return serverID(for: row)
    }

    func locationName(for row: TerminalSessionRow) -> String {
        if case .hosted(_, let host, _) = row.id {
            if host == trustedIdentityProvider.selfNodeID { return "这台 Mac" }
            return sessionPeers[host]?.name ?? host
        }
        return serverID(for: row).flatMap { states[$0]?.server.displayName } ?? "这台 Mac"
    }

    var managedRows: [TerminalSessionRow] {
        directoryRows.filter { $0.callerRole == .owner }
    }

    var directoryRows: [TerminalSessionRow] {
        guard let account = trustedIdentityProvider.activeAccountID, let local = trustedIdentityProvider.selfNodeID,
              trustedIdentityProvider.activeLogin != nil else { return [] }
        let catalog = sessionCatalog
        var hosts = [local: catalog.hosts[local] ?? .unreachable(.owner)]
        for (node, peer) in sessionPeers {
            if peer.isSharedWithMe {
                hosts[node] = .unreachable(.guest)
            } else {
                hosts[node] = peer.online ? catalog.hosts[node] ?? .unreachable(.owner) : .unreachable(.owner)
            }
        }
        let sources = sessionSources(account: account)
        let groups = TerminalSessionDirectory.rows(.init(
            accountID: account, localNodeID: local, hostLists: hosts, denials: sources.denials,
            openTabs: sources.tabs, checkpoints: catalog.checkpoints, pendingRemovals: sources.removals.mapValues(\.failure)))
        return (groups[.active] ?? []) + (groups[.lastScreen] ?? [])
    }

    /// Directory deliberately hides openTab when a host is no longer verified.
    /// The local retry still needs the exact Core that owns the removal permit.
    func pendingRemoval(for key: TerminalSessionKey) -> MacSessionCatalog.Removal? {
        guard let account = trustedIdentityProvider.activeAccountID else { return nil }
        return sessionSources(account: account).removals[key]
    }

    private func sessionSources(account: String) -> (
        tabs: [TerminalOpenTab], denials: [TerminalSessionKey: TerminalSessionDenial],
        removals: [TerminalSessionKey: MacSessionCatalog.Removal]
    ) {
        let catalog = sessionCatalog
        var tabs: [TerminalOpenTab] = []
        var removals = catalog.pending
        var denials = catalog.denials
        func add(_ core: TerminalSessionCore?, attachment: TerminalOpenTab.Attachment?,
                 pty: String?, ref: TerminalOpenTabRef,
                 server: UUID, failure: Bool?, denial: String?, isSharedGuestWatch: Bool) {
            guard let core, let node = hostNode(for: server) else { return }
            let key: TerminalSessionKey
            if !isSharedGuestWatch, let retry = catalog.pending.first(where: { $0.value.core === core }) {
                key = retry.key
            } else if let pty, !pty.isEmpty {
                key = .hosted(accountID: account, hostNodeID: node, ptySessionID: pty)
            } else {
                key = .direct(sessionID: core.id)
            }
            if !isSharedGuestWatch, let failure, removals[key] == nil {
                removals[key] = .init(core: core, failure: .init(hostExitConfirmed: failure), tab: ref,
                                      serverID: server == WorkbenchNodeItem.localMacNodeID ? nil : server.uuidString)
            }
            if let denial { denials[key] = .init(reason: denial) }
            tabs.append(.init(key: key, ref: ref, state: core.directoryState,
                              attachedAt: attachment?.attachedAt(in: core),
                              serverID: server == WorkbenchNodeItem.localMacNodeID ? nil : server.uuidString,
                              isSharedGuestWatch: isSharedGuestWatch))
        }
        for tab in workbenchApp.localTabs.values {
            for session in tab.panes {
                var failed: Bool?
                var denial: String?
                if case .removalFailed(let confirmed) = session.lastLifecycleNotice { failed = confirmed }
                if case .closeDenied(let reason) = session.lastLifecycleNotice { denial = reason }
                add(session.core, attachment: session.directoryAttachment, pty: session.hostedPTYSessionID,
                    ref: .init(tabID: tab.id, paneID: session.id),
                    server: WorkbenchNodeItem.localMacNodeID, failure: failed, denial: denial,
                    isSharedGuestWatch: session.isSharedGuestSession)
            }
        }
        for tab in terminalSessions {
            let window = workspaceWindows.first { $0.hasOpenTab(tab.tabID) }?.id.uuidString
            for pane in tab.splitContainer.panes {
                var failed: Bool?
                var denial: String?
                if case .removalFailed(let confirmed) = pane.lastLifecycleNotice { failed = confirmed }
                if case .closeDenied(let reason) = pane.lastLifecycleNotice { denial = reason }
                add(pane.core, attachment: pane.directoryAttachment, pty: pane.hostedPTYSessionID,
                    ref: .init(windowID: window, tabID: tab.tabID, paneID: pane.id),
                    server: pane.server.id, failure: failed, denial: denial,
                    isSharedGuestWatch: pane.isSharedGuestSession)
            }
        }
        return (tabs, denials, removals)
    }

    /// Local and remote refs both name a tab and one of its panes, by the pane's ID.
    func directoryLocalPane(_ ref: TerminalOpenTabRef) -> LocalPTYSession? {
        guard let id = ref.paneID else { return nil }
        return workbenchApp.localTabs[ref.tabID]?.session(for: id)
    }

    func directoryPane(_ ref: TerminalOpenTabRef) -> SSHTerminalSession? {
        guard let id = ref.paneID else { return nil }
        return session(byTabID: ref.tabID)?.splitContainer.session(for: id)
    }

    func directoryCore(_ ref: TerminalOpenTabRef) -> TerminalSessionCore? {
        if let local = directoryLocalPane(ref) { return local.core }
        return directoryPane(ref)?.core
    }

    func sessionName(_ row: TerminalSessionRow) -> String {
        WorkbenchSessionRowContent.title(for: row, displayTitle: row.openTab.flatMap(directoryDisplayTitle))
    }

    /// The shell or foreground command the open display shows, as its tab does.
    func directoryDisplayTitle(_ ref: TerminalOpenTabRef) -> String? {
        if let local = directoryLocalPane(ref) { return local.title }
        guard let pane = directoryPane(ref) else { return nil }
        return pane.activeCommand.isEmpty ? pane.core?.state.title : pane.activeCommand
    }

    /// This Mac's visible control role in the sidebar, suppressing transient observer state
    /// while a one-shot initial local control claim is in flight.
    func directoryDisplayRole(_ ref: TerminalOpenTabRef) -> AirTTYPTYControlState.Role? {
        if let local = directoryLocalPane(ref), local.isAwaitingInitialControlClaim { return nil }
        guard let core = directoryCore(ref), core.currentAttachmentIdentity != nil else { return nil }
        return core.state.controlState?.role
    }

    /// The workbench tab showing a Directory display, and whether the display is that tab's focused pane.
    func directoryTab(_ ref: TerminalOpenTabRef) -> (id: TerminalTabID, focused: Bool)? {
        if let tab = workbenchApp.localTabs[ref.tabID] {
            return (tab.id, tab.focusedSessionID == ref.paneID)
        }
        guard let tab = session(byTabID: ref.tabID) else { return nil }
        return (tab.tabID, tab.splitContainer.focusedSession?.id == ref.paneID)
    }

    func directoryWorkingDirectory(_ ref: TerminalOpenTabRef) -> String? {
        if let local = directoryLocalPane(ref) {
            return (local.workingDirectory as NSString).abbreviatingWithTildeInPath
        }
        return directoryPane(ref)?.compactDirectoryLabel
    }
}

extension TerminalSessionCore {
    var directoryState: TerminalOpenTab.State {
        if state.isHistoryOnly || isAwaitingDeferredAttach { return .history }
        switch state.link {
        case .ended(let code, let error):
            if error?.code == .sessionNotFound { return .exited(exitCode: nil) }
            if error != nil { return .failed }
            return code.map { .exited(exitCode: $0) } ?? .disconnected
        case .restored: return .history
        case .attached, .connecting, .reconnecting, .daemonRestarting: return .attached
        }
    }
}
