import AppKit
import Foundation
import SSHMonCore
import SSHMonSSHMac

extension AppModel {
    // MARK: - Terminal Feature Bridges (Command Palette, SFTP Click-Through, Port Forward, Notifications & Cross-Server Splits)

    func wireTerminalFeatureBridges(for session: SSHTerminalSession, hostID: UUID) {
        installGlobalTerminalFocusHandlersIfNeeded()
        let ownerSessionID = session.id

        session.sftpSessionProvider = { [weak self] in
            self?.sftpSession(for: hostID)
        }
        session.existingBoundLocalPortProvider = { [weak self] remotePort in
            self?.existingActiveBoundLocalPort(for: hostID, remotePort: remotePort)
        }
        session.ephemeralPortForwarder = { [weak self] remotePort, _ in
            guard let self else { return remotePort }
            return try await self.establishEphemeralLocalPortForward(
                for: hostID,
                ownerSessionID: ownerSessionID,
                remotePort: remotePort
            )
        }
        session.onCleanupEphemeralPortForwards = { [weak self] in
            self?.cleanupEphemeralLocalPortForwards(for: hostID, ownerSessionID: ownerSessionID)
        }
        session.crossServerSessionFactory = { [weak self] targetServer, _ in
            self?.makeDetachedSplitCompanionSession(for: targetServer.id)
        }
        session.onTerminalNotification = { [weak self] payload in
            guard let self else { return }
            Task { @MainActor [weak self] in
                await self?.services.options.deliverTerminalNotification(payload)
            }
        }
        session.onActivityStateChanged = { [weak self] in
            self?.notifyWorkspaceSessionsChanged()
        }
        session.onOpenCommandPalette = { [weak self, weak session] in
            self?.presentCommandPalette(preferredSession: session)
        }
    }

    func installGlobalTerminalFocusHandlersIfNeeded() {
        services.options.onSelectTerminalNotification = { [weak self] hostID, tabID, paneID in
            self?.focusTerminalTarget(hostID: hostID, tabID: tabID, paneID: paneID)
        }
        TerminalApprovalRegistry.shared.onFocusEntry = { [weak self] entry in
            self?.focusTerminalTarget(hostID: entry.serverID, tabID: entry.rootTabID, paneID: entry.paneID)
        }
    }

    func makeDetachedSplitCompanionSession(for hostID: UUID) -> SSHTerminalSession? {
        guard !isShuttingDown, let state = states[hostID] else { return nil }
        let instance = (nextTerminalInstanceByHost[hostID] ?? 0) + 1
        nextTerminalInstanceByHost[hostID] = instance
        let companion = SSHTerminalSession(
            instanceNumber: instance,
            server: state.server,
            isDemo: isDemo,
            presenter: presenter,
            jumpHost: jumpChannel(for: state.server),
            useSavedCredentials: { [weak state] in state?.useSavedCredentials ?? true },
            netdURLProvider: { SSHAppSupport.netdURL() },
            meshControlSocketProvider: { [weak self] in self?.meshController.controlSocketPath },
            ensureMeshDaemonReady: { [weak self] in
                await self?.meshController.ensureDaemonRunningIfNeeded(silent: true) ?? false
            },
            selfMeshNodeIDProvider: { [weak self] in
                self?.meshController.status.selfNodeId
            }
        )
        if let peerNodeID = state.server.peerNodeID {
            if let livePeer = meshController.peer(for: peerNodeID),
               livePeer.node.online,
               livePeer.linkType != .disconnected {
                companion.meshLinkType = livePeer.linkType
                if livePeer.rttMillis > 0 {
                    companion.latencyMilliseconds = Int(livePeer.rttMillis)
                }
            }
            companion.onPerformDirectUpgrade = { [weak self] in
                guard let self else {
                    return (false, nil, AppLanguageStore.shared.tr("暂无法升级直连，已继续保持当前连接"))
                }
                return await self.performPeerDirectUpgrade(nodeID: peerNodeID)
            }
        }
        companion.didConnect = { [weak self] in
            self?.start(hostID, automatic: true, reveal: false)
        }
        wireTerminalFeatureBridges(for: companion, hostID: hostID)
        return companion
    }

    func presentCommandPalette(
        preferredSession: SSHTerminalSession? = nil,
        activeWorkspace: WorkspaceWindowController? = nil,
        showPanel: Bool = true
    ) {
        TerminalCommandPaletteController.shared.present(
            model: self,
            preferredSession: preferredSession,
            activeWorkspace: activeWorkspace,
            showPanel: showPanel
        )
    }

    // MARK: - Exact Window / Tab / Split-Pane Focus Routing

    func focusTerminalTarget(hostID: UUID?, tabID: UUID?, paneID: UUID?) {
        if let hostID, states[hostID] != nil {
            selectedID = hostID
        }

        // 1. Check standard Workspace windows first (matching exact tabID, paneID, or hostID)
        if let workspace = matchingWorkspaceWindow(hostID: hostID, tabID: tabID, paneID: paneID) {
            let targetTab = resolveTargetTab(in: workspace.openTabs, hostID: hostID, tabID: tabID, paneID: paneID)
            if let targetTab {
                if workspace.terminalSession?.id != targetTab.id {
                    workspace.selectTab(targetTab.id)
                }
                let targetPaneID = paneID ?? targetTab.splitContainer.firstWaitingApprovalPane?.id ?? targetTab.splitContainer.focusedSessionID
                targetTab.splitContainer.focus(targetPaneID, makeFirstResponder: false)
            }
            workspace.bringToFront()
            if let activeTab = workspace.terminalSession {
                let targetPane = activeTab.splitContainer.displaySession
                targetPane.markRead()
                workspace.window.makeFirstResponder(targetPane.terminal)
            }
            NSApp.activate(ignoringOtherApps: true)
            return
        }

        // 2. Primary route: focus or open inside `WorkbenchWindow` (zero duplicate legacy windows).
        let resolvedHostID = hostID
            ?? tabID.flatMap { id in terminalSessions.first(where: { $0.id == id || $0.splitContainer.contains(id) })?.server.id }
            ?? paneID.flatMap { id in terminalSessions.first(where: { $0.splitContainer.contains(id) })?.server.id }
        guard let resolvedHostID else { return }

        if resolvedHostID == WorkbenchNodeItem.localMacNodeID {
            let targetSessionID = tabID ?? paneID
            let wb = openPrimaryWorkbenchWindow(selecting: resolvedHostID, focus: true)
            if let targetSessionID {
                selectWorkbenchSession(nodeID: resolvedHostID, sessionID: targetSessionID, in: wb)
            }
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        guard states[resolvedHostID] != nil else { return }

        let targetTab = resolveTargetTab(in: sessions(for: resolvedHostID), hostID: resolvedHostID, tabID: tabID, paneID: paneID)
        let wb: WorkbenchWindowController
        if let targetTab {
            wb = workbenchRouter.ensureWindow(selecting: resolvedHostID, focus: true)
            selectWorkbenchSession(nodeID: resolvedHostID, sessionID: paneID ?? targetTab.id, in: wb)
            let focusPaneID = paneID ?? targetTab.splitContainer.firstWaitingApprovalPane?.id ?? targetTab.splitContainer.focusedSessionID
            targetTab.splitContainer.focus(focusPaneID, makeFirstResponder: true)
            targetTab.splitContainer.displaySession.markRead()
            wb.window.makeFirstResponder(targetTab.splitContainer.displaySession.terminal)
        } else if let opened = workbenchRouter.openTerminal(for: resolvedHostID, focus: true) {
            wb = opened
            if let paneID,
               let activeID = activeWorkbenchRemoteSessionID(in: wb.state),
               let activeTab = session(byTabID: activeID),
               activeTab.splitContainer.contains(paneID) {
                activeTab.splitContainer.focus(paneID, makeFirstResponder: true)
            }
        }
        NSApp.activate(ignoringOtherApps: true)
    }

    private func matchingWorkspaceWindow(hostID: UUID?, tabID: UUID?, paneID: UUID?) -> WorkspaceWindowController? {
        if let tabID {
            if let exact = workspaceWindows.last(where: { $0.isOpenInDock && $0.hasOpenTab(tabID) })
                ?? workspaceWindows.last(where: { !$0.hasCleanedUp && $0.hasOpenTab(tabID) }) {
                return exact
            }
        }
        if let paneID {
            if let exact = workspaceWindows.last(where: { ws in
                ws.isOpenInDock && ws.openTabs.contains { $0.splitContainer.contains(paneID) }
            }) ?? workspaceWindows.last(where: { ws in
                !ws.hasCleanedUp && ws.openTabs.contains { $0.splitContainer.contains(paneID) }
            }) {
                return exact
            }
        }
        if let hostID {
            return workspaceWindows.last(where: { $0.isOpenInDock && $0.containsHost(hostID) })
                ?? workspaceWindows.last(where: { !$0.hasCleanedUp && $0.containsHost(hostID) })
        }
        return nil
    }

    private func resolveTargetTab(
        in tabs: [SSHTerminalSession],
        hostID: UUID?,
        tabID: UUID?,
        paneID: UUID?
    ) -> SSHTerminalSession? {
        if let tabID, let exact = tabs.first(where: { $0.id == tabID }) {
            return exact
        }
        if let paneID, let owner = tabs.first(where: { $0.splitContainer.contains(paneID) }) {
            return owner
        }
        if let hostID {
            return tabs.first(where: { $0.splitContainer.firstWaitingApprovalPane?.server.id == hostID })
                ?? tabs.first(where: { $0.server.id == hostID })
                ?? tabs.first(where: { $0.splitContainer.allServerIDs.contains(hostID) })
        }
        return tabs.first
    }

    // MARK: - 1-Click Ephemeral Localhost Port-Forwarding

    func existingActiveBoundLocalPort(for serverID: UUID, remotePort: Int) -> Int? {
        guard let server = states[serverID]?.server else { return nil }
        let statuses = portForwardStatusesByServer[serverID] ?? []
        let candidateRules = server.portForwards + EphemeralPortForwardRegistry.shared.rules(for: serverID, model: self)
        for rule in candidateRules where rule.enabled && rule.kind == .local && rule.targetPort == remotePort {
            let normalizedTarget = rule.targetHost.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard normalizedTarget == "127.0.0.1" || normalizedTarget == "localhost" || normalizedTarget == "::1" else {
                continue
            }
            if let status = statuses.first(where: { $0.ruleId == rule.id.uuidString }), status.state == .active {
                if let parsed = Self.parsePortFromBoundAddress(status.boundAddress) {
                    return parsed
                }
                if (1...65_535).contains(rule.bindPort) {
                    return rule.bindPort
                }
            }
        }
        if server.isPeerSelfHost, let peerNodeID = server.peerNodeID, !peerNodeID.isEmpty {
            let tracked = EphemeralPortForwardRegistry.shared.meshForwards(for: serverID, model: self)
            if let existing = tracked.first(where: { $0.peerNodeID == peerNodeID && $0.remotePort == remotePort }),
               (1...65_535).contains(existing.localPort) {
                return existing.localPort
            }
        }
        return nil
    }

    func establishEphemeralLocalPortForward(
        for serverID: UUID,
        ownerSessionID: UUID = UUID(),
        remotePort: Int
    ) async throws -> Int {
        guard (1...65_535).contains(remotePort) else {
            throw SSHError.invalidConfiguration("无效的远端端口：\(remotePort)")
        }
        if let existing = existingActiveBoundLocalPort(for: serverID, remotePort: remotePort) {
            return existing
        }
        guard let server = states[serverID]?.server else {
            throw SSHError.invalidConfiguration("未找到目标服务器配置")
        }

        if !isDemo, server.isPeerSelfHost, let peerNodeID = server.peerNodeID, !peerNodeID.isEmpty {
            let started = try await startMeshDirectPortForwardHandle(peerNodeID: peerNodeID, remotePort: remotePort)
            EphemeralPortForwardRegistry.shared.upsertMeshForward(
                .init(
                    ownerSessionID: ownerSessionID,
                    serverID: serverID,
                    peerNodeID: peerNodeID,
                    remotePort: remotePort,
                    localPort: started.localPort,
                    forwardID: started.forwardID
                ),
                model: self
            )
            return started.localPort
        }

        let usedEphemeralPorts = Set(
            EphemeralPortForwardRegistry.shared.rules(for: serverID, model: self).map(\.bindPort)
            + server.portForwards.map(\.bindPort)
        )
        let preferredPort = usedEphemeralPorts.contains(remotePort) ? 0 : remotePort
        let chosenPort = isDemo
            ? (preferredPort > 0 ? preferredPort : max(10_000, remotePort + 10_000))
            : SSHTerminalSession.chooseAvailableLoopbackPort(preferred: preferredPort)
        let ephemeralRule = SSHPortForwardRule(
            enabled: true,
            label: "终端一键转发 :\(remotePort)",
            kind: .local,
            bindHost: "127.0.0.1",
            bindPort: chosenPort,
            targetHost: "127.0.0.1",
            targetPort: remotePort
        )
        EphemeralPortForwardRegistry.shared.upsert(
            rule: ephemeralRule,
            for: serverID,
            ownerSessionID: ownerSessionID,
            model: self
        )

        var transientServer = server
        let existingIDs = Set(transientServer.portForwards.map(\.id))
        for extra in EphemeralPortForwardRegistry.shared.rules(for: serverID, model: self) where !existingIDs.contains(extra.id) {
            transientServer.portForwards.append(extra)
        }

        do {
            let statuses = try await syncPortForwards(for: transientServer)
            if let ruleStatus = statuses.first(where: { $0.ruleId == ephemeralRule.id.uuidString }) {
                if ruleStatus.state == .error {
                    EphemeralPortForwardRegistry.shared.remove(ruleID: ephemeralRule.id, for: serverID, model: self)
                    throw SSHError.invalidConfiguration(ruleStatus.error.isEmpty ? "本地端口转发启动失败" : ruleStatus.error)
                }
                if let actualPort = Self.parsePortFromBoundAddress(ruleStatus.boundAddress) {
                    return actualPort
                }
            }
            return chosenPort
        } catch {
            EphemeralPortForwardRegistry.shared.remove(ruleID: ephemeralRule.id, for: serverID, model: self)
            throw error
        }
    }

    func cleanupEphemeralLocalPortForwards(for serverID: UUID, ownerSessionID: UUID) {
        let removedMesh = EphemeralPortForwardRegistry.shared.removeAllMeshForwards(
            ownerSessionID: ownerSessionID,
            for: serverID,
            model: self
        )
        if !removedMesh.isEmpty && !isShuttingDown {
            stopTrackedMeshDirectPortForwards(removedMesh)
        }
        guard EphemeralPortForwardRegistry.shared.removeAll(
            ownerSessionID: ownerSessionID,
            for: serverID,
            model: self
        ) else {
            return
        }
        guard !isShuttingDown, states[serverID] != nil else { return }
        Task { @MainActor [weak self] in
            guard let self, !self.isShuttingDown, var base = self.states[serverID]?.server else { return }
            let existingIDs = Set(base.portForwards.map(\.id))
            for extra in EphemeralPortForwardRegistry.shared.rules(for: serverID, model: self) where !existingIDs.contains(extra.id) {
                base.portForwards.append(extra)
            }
            _ = try? await self.syncPortForwards(for: base)
        }
    }

    func stopTrackedMeshDirectPortForwards(_ forwards: [EphemeralPortForwardRegistry.TrackedMeshForward]) {
        guard !forwards.isEmpty else { return }
        let requests = forwards.map { MeshStopLocalForwardRequest(id: $0.forwardID, localPort: $0.localPort) }
        Task { @MainActor [weak self] in
            guard let self else { return }
            for req in requests {
                if let remaining = try? await self.meshController.client.stopLocalForward(req, timeout: 10) {
                    self.meshController.status.localForwards = remaining
                }
            }
        }
    }

    func startMeshDirectPortForward(peerNodeID: String, remotePort: Int) async throws -> Int {
        try await startMeshDirectPortForwardHandle(peerNodeID: peerNodeID, remotePort: remotePort).localPort
    }

    private func startMeshDirectPortForwardHandle(
        peerNodeID: String,
        remotePort: Int
    ) async throws -> (localPort: Int, forwardID: String) {
        let trimmedPeer = peerNodeID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedPeer.isEmpty, (1...65_535).contains(remotePort) else {
            throw SSHError.invalidConfiguration("无效的组网节点或远端端口：\(remotePort)")
        }

        let request = MeshStartLocalForwardRequest(
            peerNodeId: trimmedPeer,
            remotePort: remotePort,
            localPort: 0
        )

        #if SSHMON_MAS
        if meshController.usesInjectedIPCClient {
            return try await startMeshDirectPortForwardViaIPC(request)
        }
        return try await startMeshDirectPortForwardInProcess(request)
        #else
        if !meshController.usesInProcessEngine {
            if !meshController.usesInjectedIPCClient {
                let ready = await meshController.ensureDaemonRunningIfNeeded(silent: true)
                guard ready else {
                    throw SSHError.invalidConfiguration("组网守护进程未就绪，无法建立直连端口转发")
                }
            }
            return try await startMeshDirectPortForwardViaIPC(request)
        }
        return try await startMeshDirectPortForwardInProcess(request)
        #endif
    }

    private func startMeshDirectPortForwardViaIPC(
        _ request: MeshStartLocalForwardRequest
    ) async throws -> (localPort: Int, forwardID: String) {
        let response: MeshLocalForwardsResponse
        do {
            response = try await meshController.client.startLocalForward(request, timeout: 15)
        } catch {
            let reason = SSHOutputSanitizer.clean(error.localizedDescription)
            throw SSHError.invalidConfiguration(reason.isEmpty ? "组网直连端口转发失败" : "组网直连端口转发失败：\(reason)")
        }
        if !response.forwards.isEmpty {
            meshController.status.localForwards = response.forwards
        }
        let matched = response.forward
            ?? response.forwards.first(where: {
                $0.peerNodeId == request.peerNodeId && $0.remotePort == request.remotePort
            })
        guard response.ok, let port = matched?.localPort, (1...65_535).contains(port) else {
            throw SSHError.invalidConfiguration("组网直连端口转发未返回有效本地监听端口")
        }
        return (port, matched?.id ?? "")
    }

    private func startMeshDirectPortForwardInProcess(
        _ request: MeshStartLocalForwardRequest
    ) async throws -> (localPort: Int, forwardID: String) {
        struct LegacyForwardStartResp: Decodable, Sendable {
            struct ForwardItem: Decodable, Sendable {
                let id: String?
                let localPort: Int?
            }
            let ok: Bool?
            let forward: ForwardItem?
            let localPort: Int?
        }

        let payloadData = try JSONEncoder().encode(request)
        let payloadJSON = String(decoding: payloadData, as: UTF8.self)
        guard let client = try? InProcessSSHClient.current() else {
            throw SSHError.invalidConfiguration("组网内置引擎不可用，无法建立直连端口转发")
        }
        let resp = try await client.meshControl(method: "POST", path: "/v1/forwards/start", body: payloadJSON)
        let bodyData = Data(resp.body.utf8)
        if resp.ok,
           let decoded = try? MeshJSON.makeDecoder().decode(MeshLocalForwardsResponse.self, from: bodyData) {
            if !decoded.forwards.isEmpty {
                meshController.status.localForwards = decoded.forwards
            }
            let matched = decoded.forward
                ?? decoded.forwards.first(where: {
                    $0.peerNodeId == request.peerNodeId && $0.remotePort == request.remotePort
                })
            if decoded.ok, let port = matched?.localPort, (1...65_535).contains(port) {
                return (port, matched?.id ?? "")
            }
        }
        if resp.ok,
           let legacy = try? JSONDecoder().decode(LegacyForwardStartResp.self, from: bodyData),
           let port = legacy.forward?.localPort ?? legacy.localPort,
           (1...65_535).contains(port) {
            return (port, legacy.forward?.id ?? "")
        }
        throw SSHError.invalidConfiguration("组网直连端口转发暂不可用")
    }

    nonisolated static func parsePortFromBoundAddress(_ address: String) -> Int? {
        let trimmed = address.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let colonIdx = trimmed.lastIndex(of: ":") else { return nil }
        let portSubstring = trimmed[trimmed.index(after: colonIdx)...]
        guard let port = Int(portSubstring), (1...65_535).contains(port) else { return nil }
        return port
    }
}
