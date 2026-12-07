import AppKit
import Foundation
import SSHMonCore
import SSHMonSSHMac

extension SSHSFTPSession {
    var filteredEntries: [SFTPDirectoryEntry] {
        let query = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        return entries
            .filter { entry in
                (showHiddenFiles || !entry.isHidden)
                    && (query.isEmpty || entry.name.localizedCaseInsensitiveContains(query))
            }
            .sorted { lhs, rhs in
                if lhs.navigatesAsDirectory != rhs.navigatesAsDirectory {
                    return lhs.navigatesAsDirectory && !rhs.navigatesAsDirectory
                }
                let ascending = sortAscending
                switch sortField {
                case .name:
                    let cmp = lhs.name.localizedStandardCompare(rhs.name)
                    if cmp != .orderedSame {
                        return ascending ? (cmp == .orderedAscending) : (cmp == .orderedDescending)
                    }
                case .modified:
                    let lDate = lhs.modifiedAt ?? .distantPast
                    let rDate = rhs.modifiedAt ?? .distantPast
                    if lDate != rDate {
                        return ascending ? (lDate < rDate) : (lDate > rDate)
                    }
                case .size:
                    let lSize = lhs.size ?? 0
                    let rSize = rhs.size ?? 0
                    if lSize != rSize {
                        return ascending ? (lSize < rSize) : (lSize > rSize)
                    }
                }
                return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
            }
    }

    // MARK: - Connection Lifecycle & Auto-Reconnect

    func activate() {
        if isDemo {
            showPreview()
            if autoFollowTerminal {
                followTerminalPath(silentIfUnavailable: true)
            }
            return
        }
        if status == .idle || (status == .connected && client?.isConnected != true) {
            start()
        } else if autoFollowTerminal {
            followTerminalPath(silentIfUnavailable: true)
        }
    }

    func showPreview() {
        guard isDemo else { return }
        if demoFileSystem.isEmpty { seedDemoFileSystem() }
        status = .preview
        if !hasInitializedPath {
            hasInitializedPath = true
            currentPath = "/home/deploy"
        }
        entries = demoFileSystem[currentPath] ?? []
        errorMessage = ""
    }

    func start(initialDirectory: String? = nil) {
        if isDemo {
            showPreview()
            if let initialDirectory {
                navigate(to: initialDirectory)
            }
            return
        }
        guard status != .connecting else { return }
        if status == .connected, client?.isConnected == true {
            if let initialDirectory {
                navigate(to: initialDirectory)
            } else {
                refresh()
            }
            return
        }

        stopClientOnly()
        let currentGen = UUID()
        generation = currentGen
        status = .connecting
        errorMessage = ""
        statusMessage = isPeerDirect ? "正在建立组网直连 SFTP 通道…" : "正在建立 SFTP 通道…"

        connectTask = Task { [weak self] in
            guard let self else { return }
            do {
                let connectedClient: SSHSFTPClient
                var warning = false
                var sharedMux = false

                let preferInProcess: Bool
                #if SSHMON_MAS
                preferInProcess = true
                #else
                preferInProcess = self.isPeerDirect || self.server.sshEngineMode == .native
                #endif

                if preferInProcess {
                    #if SSHMON_MAS
                    if !SSHInProcessCoreRegistry.shared.isAvailable { _ = await self.ensureMeshDaemonReady() }
                    #else
                    if self.isPeerDirect {
                        if !SSHInProcessCoreRegistry.shared.isAvailable { _ = await self.ensureMeshDaemonReady() }
                    } else {
                        _ = MacInProcessCoreBridge.bootstrapDirectClientSSHIfNeeded()
                        if !SSHInProcessCoreRegistry.shared.isAvailable && self.server.peerNodeID != nil {
                            _ = await self.ensureMeshDaemonReady()
                        }
                    }
                    #endif
                }
                let fullInProcess = SSHInProcessCoreRegistry.shared.isAvailable
                let canRunInProcess = preferInProcess && (self.isPeerDirect ? fullInProcess : SSHInProcessCoreRegistry.shared.isClientSSHAvailable)
                let bridgeMeshSocket: String? = (!fullInProcess && !self.isPeerDirect && self.server.peerNodeID != nil)
                    ? self.meshControlSocketProvider()
                    : nil
                if canRunInProcess && (self.isPeerDirect || fullInProcess || self.server.peerNodeID == nil || bridgeMeshSocket?.isEmpty == false) {
                    if self.isPeerDirect, let peerNodeID = self.server.peerNodeID {
                        guard MeshNodeIDValidator.isValid(peerNodeID) else {
                            throw SSHError.invalidConfiguration("组网节点标识格式无效。")
                        }
                        connectedClient = try await SSHSFTPClient.connectPeerDirectInProcess(peerNodeID: peerNodeID)
                        sharedMux = false
                    } else {
                        let directBypassTUN = self.server.peerNodeID == nil
                            && self.server.tunBypassPolicy.resolvesToBypass(globalEnabled: RuntimeOptions.preferredSSHBypassTUNEnabled())
                        let presenter = self.presenter
                        let scope = self.authenticationScope
                        let allowSaved = self.useSavedCredentials()
                        var configuration = self.server.sshConfiguration(
                            useSavedCredentials: allowSaved,
                            jumpHost: self.jumpHost,
                            netdURL: nil,
                            meshControlSocket: bridgeMeshSocket,
                            bypassTUN: directBypassTUN
                        )
                        configuration.engineMode = .native
                        configuration.jumpUsesSavedCredentials = allowSaved
                        let result = try await SSHSFTPClient.connectInProcess(
                            configuration: configuration
                        ) { request in
                            await presenter.respond(to: request, hostID: scope)
                        }
                        connectedClient = result.client
                        warning = result.credentialWarning
                        sharedMux = true
                    }
                } else {
                    #if SSHMON_MAS
                    throw InProcessSSHError.backendUnavailable
                    #else
                    if self.isPeerDirect, let peerNodeID = self.server.peerNodeID {
                        guard MeshNodeIDValidator.isValid(peerNodeID) else {
                            throw SSHError.invalidConfiguration("组网节点标识格式无效。")
                        }
                        let ready = await self.ensureMeshDaemonReady()
                        let resolvedNetdURL = self.netdURLProvider()
                        let resolvedControlSocket = self.meshControlSocketProvider()
                        guard ready,
                              let netdURL = resolvedNetdURL, FileManager.default.isExecutableFile(atPath: netdURL.path),
                              let controlSocket = resolvedControlSocket, !controlSocket.isEmpty else {
                            throw SSHError.localPreparationFailed("本地组网守护进程（sshmon-netd）尚未就绪。")
                        }
                        do {
                            connectedClient = try await SSHSFTPClient.connectPeerDirect(
                                peerNodeID: peerNodeID,
                                netdURL: netdURL,
                                controlSocket: controlSocket
                            )
                        } catch SFTPError.localMeshDaemonOutdated {
                            self.statusMessage = "正在升级本地组网守护进程…"
                            let restarted = await self.restartMeshDaemon()
                            let refreshedNetd = self.netdURLProvider() ?? netdURL
                            let refreshedSocket = self.meshControlSocketProvider() ?? controlSocket
                            guard restarted else {
                                throw SFTPError.localMeshDaemonOutdated
                            }
                            connectedClient = try await SSHSFTPClient.connectPeerDirect(
                                peerNodeID: peerNodeID,
                                netdURL: refreshedNetd,
                                controlSocket: refreshedSocket
                            )
                        }
                    } else if self.server.sshEngineMode == .native {
                        let ready = await self.ensureMeshDaemonReady()
                        let resolvedNetdURL = self.netdURLProvider() ?? SSHAppSupport.netdURL()
                        let resolvedControlSocket = self.meshControlSocketProvider()
                        guard ready,
                              let netdURL = resolvedNetdURL, FileManager.default.isExecutableFile(atPath: netdURL.path),
                              let controlSocket = resolvedControlSocket, !controlSocket.isEmpty else {
                            throw SSHError.localPreparationFailed("内建原生 SSH 引擎守护进程（sshmon-netd）尚未就绪。")
                        }
                        let directBypassTUN = self.server.peerNodeID == nil
                            && self.server.tunBypassPolicy.resolvesToBypass(globalEnabled: RuntimeOptions.preferredSSHBypassTUNEnabled())
                        let presenter = self.presenter
                        let scope = self.authenticationScope
                        let allowSaved = self.useSavedCredentials()
                        var configuration = self.server.sshConfiguration(
                            useSavedCredentials: allowSaved,
                            jumpHost: self.jumpHost,
                            netdURL: netdURL,
                            meshControlSocket: controlSocket,
                            bypassTUN: directBypassTUN
                        )
                        configuration.jumpUsesSavedCredentials = allowSaved
                        let result = try await SSHSFTPClient.connectNativeSSH(
                            configuration: configuration,
                            netdURL: netdURL,
                            controlSocket: controlSocket
                        ) { request in
                            await presenter.respond(to: request, hostID: scope)
                        }
                        connectedClient = result.client
                        warning = result.credentialWarning
                        sharedMux = true
                    } else if let reusableConnection = self.activeTerminalProvider?()?.activeInteractiveConnection,
                              let reused = try? await SSHSFTPClient.connectReusing(existingConnection: reusableConnection) {
                        // Instant zero-prompt attachment onto the active terminal's ControlMaster!
                        connectedClient = reused
                        sharedMux = true
                    } else {
                        guard let helper = SSHAppSupport.helperURL() else {
                            throw SSHError.helperUnavailable
                        }
                        var resolvedNetdURL: URL?
                        var resolvedControlSocket: String?
                        if self.server.peerNodeID != nil {
                            let ready = await self.ensureMeshDaemonReady()
                            resolvedNetdURL = self.netdURLProvider()
                            resolvedControlSocket = self.meshControlSocketProvider()
                            guard ready,
                                  let netd = resolvedNetdURL, FileManager.default.isExecutableFile(atPath: netd.path),
                                  let sock = resolvedControlSocket, !sock.isEmpty else {
                                throw SSHError.localPreparationFailed("本地组网守护进程（sshmon-netd）尚未就绪。")
                            }
                        }
                        var directBypassTUN = false
                        if let candidateNetd = await SSHAppSupport.directBypassNetdURL(
                            for: self.server, globalEnabled: RuntimeOptions.preferredSSHBypassTUNEnabled(),
                            netdProvider: { self.netdURLProvider() }) {
                            resolvedNetdURL = candidateNetd
                            directBypassTUN = true
                        }
                        let presenter = self.presenter
                        let scope = self.authenticationScope
                        let allowSaved = self.useSavedCredentials()
                        var configuration = self.server.sshConfiguration(
                            useSavedCredentials: allowSaved,
                            jumpHost: self.jumpHost,
                            netdURL: resolvedNetdURL,
                            meshControlSocket: resolvedControlSocket,
                            bypassTUN: directBypassTUN
                        )
                        configuration.jumpUsesSavedCredentials = allowSaved

                        let result = try await SSHSFTPClient.connect(
                            configuration: configuration,
                            helperURL: helper
                        ) { request in
                            await presenter.respond(to: request, hostID: scope)
                        }
                        connectedClient = result.client
                        warning = result.credentialWarning
                    }
                    #endif
                }
                guard !Task.isCancelled, self.generation == currentGen else {
                    connectedClient.close()
                    return
                }
                self.client = connectedClient
                self.usesSharedTerminalMux = sharedMux
                self.status = .connected
                self.didConnect?()
                self.statusMessage = warning ? "已连接（凭据未能保存到钥匙串）" : ""

                let detectedHome = (try? await connectedClient.realPath(".")) ?? "/"
                self.homeDirectory = SFTPPath.normalize(detectedHome)

                var targetRaw = self.initialDirectoryCandidate(explicit: initialDirectory, detectedHome: detectedHome)
                if initialDirectory == nil,
                   self.autoFollowTerminal,
                   let terminal = self.activeTerminalProvider?(),
                   let terminalDir = await terminal.resolveCurrentRemoteDirectory(),
                   !terminalDir.isEmpty {
                    targetRaw = self.adoptedTerminalDirectoryCandidate(terminalDir, fallback: targetRaw)
                }
                let resolvedPath = (try? await connectedClient.realPath(targetRaw)) ?? SFTPPath.normalize(targetRaw == "." ? "/" : targetRaw)
                guard !Task.isCancelled, self.generation == currentGen else { return }
                self.hasInitializedPath = true
                await self.loadDirectoryInternal(path: resolvedPath, recordHistory: false)
                self.pumpTransferQueue()
            } catch {
                guard !Task.isCancelled, self.generation == currentGen else { return }
                self.stopClientOnly()
                self.status = .failed
                self.statusMessage = ""
                self.errorMessage = SSHOutputSanitizer.clean(error.localizedDescription)
            }
        }
    }

    func stop() {
        pendingUploadConflict = nil
        cancelPendingTextEditorLoad()
        editingDocument = nil
        quickLookController.cleanup()
        externalEditManager.stopAll()
        activeExternalUploadCount = 0
        for queued in queuedTransferJobs {
            queued.onFinish?(.failure(SFTPError.cancelled))
        }
        queuedTransferJobs.removeAll()
        for task in runningTransferTasks.values { task.cancel() }
        runningTransferTasks.removeAll()
        for cb in runningTransferCallbacks.values {
            cb(.failure(SFTPError.cancelled))
        }
        runningTransferCallbacks.removeAll()
        for idx in transfers.indices where transfers[idx].isActive {
            transfers[idx].state = .cancelled
        }
        stopClientOnly()
        releaseSystemSleepAssertion()
        if !isDemo { status = .idle }
    }

    func handleNetworkOrWakeChange() {
        guard !isDemo, status == .connected else { return }
        let resumeDir = hasInitializedPath ? currentPath : nil
        guard let activeClient = client, activeClient.isConnected else {
            stopClientOnly()
            if isPresented {
                status = .idle
                start(initialDirectory: resumeDir)
            } else {
                status = .idle
                statusMessage = "网络变化后待重连"
            }
            return
        }
        let expectedGen = generation
        Task { @MainActor [weak self] in
            let probeOK = (try? await activeClient.realPath(".")) != nil
            guard let self, self.generation == expectedGen, self.status == .connected else { return }
            guard !probeOK else { return }
            self.stopClientOnly()
            if self.isPresented {
                self.status = .idle
                self.start(initialDirectory: resumeDir)
            } else {
                self.status = .idle
                self.statusMessage = "休眠唤醒后待重连"
            }
        }
    }

    func stopClientOnly() {
        generation = UUID()
        directoryToken = UUID()
        connectTask?.cancel(); connectTask = nil
        directoryTask?.cancel(); directoryTask = nil
        presenter.cancel(hostID: authenticationScope)
        client?.close(); client = nil
        activeTestingExternalSyncTransport?.close(); activeTestingExternalSyncTransport = nil
        usesSharedTerminalMux = false
        isLoadingDirectory = false
        releaseSystemSleepAssertion()
    }

    // MARK: - Directory Navigation

    func navigate(to rawPath: String, recordHistory: Bool = true) {
        guard let normalized = resolvedNavigationPath(for: rawPath) else { return }
        if isDemo {
            showPreview()
            let previous = currentPath
            if recordHistory && previous != normalized {
                backHistory.append(previous)
                if backHistory.count > 32 { backHistory.removeFirst() }
            }
            if demoFileSystem[normalized] == nil {
                demoFileSystem[normalized] = []
            }
            currentPath = normalized
            entries = demoFileSystem[normalized] ?? []
            selectedPaths.removeAll()
            errorMessage = ""
            return
        }
        if status != .connected || client?.isConnected != true {
            start(initialDirectory: normalized)
            return
        }
        directoryTask?.cancel()
        let token = UUID()
        directoryToken = token
        directoryTask = Task { [weak self] in
            await self?.loadDirectoryInternal(path: normalized, recordHistory: recordHistory, token: token)
        }
    }

    func goUp() {
        guard canGoUp else { return }
        navigate(to: SFTPPath.parent(of: currentPath))
    }

    func goBack() {
        guard let previous = backHistory.popLast() else { return }
        navigate(to: previous, recordHistory: false)
    }

    func refresh() {
        if isDemo {
            showPreview()
            entries = demoFileSystem[currentPath] ?? []
            return
        }
        if status != .connected || client?.isConnected != true {
            start(initialDirectory: hasInitializedPath ? currentPath : nil)
            return
        }
        directoryTask?.cancel()
        let path = currentPath
        let token = UUID()
        directoryToken = token
        directoryTask = Task { [weak self] in
            await self?.loadDirectoryInternal(path: path, recordHistory: false, token: token)
        }
    }

    func loadDirectoryInternal(path: String, recordHistory: Bool, token: UUID? = nil) async {
        guard let activeClient = client else { return }
        let effectiveToken: UUID
        if let token {
            effectiveToken = token
        } else {
            let fresh = UUID()
            directoryToken = fresh
            effectiveToken = fresh
        }
        defer {
            if directoryToken == effectiveToken {
                isLoadingDirectory = false
                directoryTask = nil
            }
        }
        isLoadingDirectory = true
        errorMessage = ""
        do {
            let resolved = try await canonicalizedLockedDirectory(path, client: activeClient)
            let listed = try await activeClient.listDirectory(resolved)
            guard !Task.isCancelled, directoryToken == effectiveToken else { return }
            if recordHistory && currentPath != resolved && hasInitializedPath {
                backHistory.append(currentPath)
                if backHistory.count > 32 { backHistory.removeFirst() }
            }
            currentPath = resolved
            hasInitializedPath = true
            entries = listed
            selectedPaths.formIntersection(Set(listed.map(\.path)))
        } catch {
            guard !Task.isCancelled, directoryToken == effectiveToken else { return }
            if case SFTPError.disconnected = error {
                if usesSharedTerminalMux {
                    // Shared terminal mux closed; seamlessly reconnect on own transport!
                    usesSharedTerminalMux = false
                    start(initialDirectory: path)
                    return
                }
                status = .failed
            }
            errorMessage = SSHOutputSanitizer.clean(error.localizedDescription)
        }
    }
}
