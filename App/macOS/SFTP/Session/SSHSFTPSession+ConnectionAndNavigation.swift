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

    // MARK: - Connection Lifecycle

    func activate() {
        if isDemo {
            showPreview()
            if autoFollowTerminal {
                followTerminalPath(silentIfUnavailable: true)
            }
            return
        }
        if status == .idle {
            start()
        } else if status == .connected, autoFollowTerminal {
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
        guard status != .connecting, canReconnect else { return }
        if status == .connected, client?.isConnected == true {
            if let initialDirectory {
                navigate(to: initialDirectory)
            } else {
                refresh()
            }
            return
        }

        stopClientOnly()
        let currentGen = generation
        connectionFailure = nil
        streamDenial = nil
        status = .connecting
        errorMessage = ""
        statusMessage = "正在建立 SFTP 通道…"

        connectTask = Task { [weak self] in
            guard let self else { return }
            do {
                guard let service = self.connectionService else {
                    throw AirTTYConnError(
                        code: .daemonUnavailable, message: "连接服务不可用。", stage: .channel
                    )
                }
                let configuration = self.server.sshConfiguration(
                    useSavedCredentials: self.useSavedCredentials(),
                    jumpHost: self.jumpHost
                )
                let target = try configuration.connectionTarget(
                    local: self.server.id == WorkbenchNodeItem.localMacNodeID,
                    peerNodeID: self.isPeerDirect ? self.server.peerNodeID : nil
                )
                let context = AirTTYConnectionRequestContext(source: .foreground, owner: self.id)
                let handle = try await service.openSFTP(target, requestContext: context)
                let connectedClient = SFTPStreamClient(handle: handle)
                do {
                    try Task.checkCancellation()
                    try await connectedClient.performHandshake()
                    try Task.checkCancellation()
                } catch {
                    connectedClient.close()
                    throw error
                }
                guard self.generation == currentGen else { connectedClient.close(); return }
                self.client = connectedClient
                self.observeEnd(of: connectedClient)
                let sessionID = handle.sessionID
                self.routeObserver = Task { [weak self] in
                    for await snapshot in await service.events.session(sessionID) {
                        guard !Task.isCancelled, let self, self.generation == currentGen else { return }
                        self.sessionSnapshot = snapshot
                    }
                }
                let detectedHome = try await connectedClient.realPath(".")
                guard !Task.isCancelled, self.generation == currentGen else { return }
                self.homeDirectory = SFTPPath.normalize(detectedHome)

                var targetRaw = self.initialDirectoryCandidate(explicit: initialDirectory, detectedHome: detectedHome)
                if initialDirectory == nil,
                   self.autoFollowTerminal,
                   let terminal = self.activeTerminalProvider?(),
                   let terminalDir = await terminal.resolveCurrentRemoteDirectory(),
                   !terminalDir.isEmpty {
                    targetRaw = self.adoptedTerminalDirectoryCandidate(terminalDir, fallback: targetRaw)
                }
                guard !Task.isCancelled, self.generation == currentGen else { return }
                self.status = .connected
                self.statusMessage = ""
                await self.loadDirectoryInternal(path: targetRaw, recordHistory: false)
                guard !Task.isCancelled, self.generation == currentGen else { return }
                self.didConnect?()
            } catch {
                guard !Task.isCancelled, self.generation == currentGen else { return }
                self.failConnection(error)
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
        connectionFailure = nil
        streamDenial = nil
        if !isDemo { status = .idle }
    }

    func observeEnd(of activeClient: SFTPStreamClient) {
        endObserver = Task { [weak self] in
            let error: any Error
            do {
                try await activeClient.waitForEnd()
                error = SFTPError.disconnected
            } catch let endError {
                error = endError
            }
            guard !Task.isCancelled, let self, self.client === activeClient else { return }
            self.failConnection(error)
        }
    }

    private func failConnection(_ error: any Error) {
        let message = Self.presentConnectionError(error)
        if let failure = error as? AirTTYConnError {
            if client == nil {
                AirTTYConnectionPresentation.shared.reportOpenFailure(
                    failure, host: server.displayName, username: server.username, owner: id
                )
            } else if failure.code == .policyDenied {
                streamDenial = failure
                cancelPendingTextEditorLoad()
                editingDocument = nil
                quickLookController.cleanup()
                externalEditManager.stopAll()
                activeExternalUploadCount = 0
            }
        }
        connectionFailure = error
        pendingUploadConflict = nil
        stopClientOnly()
        status = .failed
        statusMessage = ""
        errorMessage = message

        let callbacks = queuedTransferJobs.compactMap(\.onFinish) + Array(runningTransferCallbacks.values)
        queuedTransferJobs.removeAll()
        runningTransferCallbacks.removeAll()
        for task in runningTransferTasks.values { task.cancel() }
        runningTransferTasks.removeAll()
        for index in transfers.indices where transfers[index].isActive {
            transfers[index].speedBytesPerSecond = 0
            transfers[index].state = .failed(message)
        }
        for callback in callbacks { callback(.failure(error)) }
    }

    static func presentConnectionError(_ error: any Error) -> String {
        let message = (error as? AirTTYConnError)?.connectionPresentationMessage ?? error.localizedDescription
        return SSHOutputSanitizer.clean(message)
    }

    func stopClientOnly() {
        generation = UUID()
        directoryToken = UUID()
        connectTask?.cancel(); connectTask = nil
        directoryTask?.cancel(); directoryTask = nil
        endObserver?.cancel(); endObserver = nil
        routeObserver?.cancel()
        routeObserver = nil
        sessionSnapshot = nil
        client?.close(); client = nil
        activeTestingExternalSyncTransport?.close(); activeTestingExternalSyncTransport = nil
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
        if status != .connected {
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
        if status != .connected {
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
            errorMessage = Self.presentConnectionError(error)
        }
    }
}
