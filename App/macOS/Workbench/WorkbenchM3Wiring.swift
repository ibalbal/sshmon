import Foundation
import SSHMonCore
import SSHMonPersistence
import SSHMonSSHMac

/// Lazily opens `WorkspaceStore` (SQLite schema v2 `diff_comments`) on first diff comment
/// operation. Only explicit demo mode uses volatile persistence; failed opens can be retried.
actor LazyWorkspaceDiffCommentPersistence: DiffCommentPersisting {
    private let databaseURL: URL?
    private let isDemo: Bool
    private let fallback = InMemoryDiffCommentPersistence()
    private var resolved: (any DiffCommentPersisting)?

    init(databaseURL: URL?, isDemo: Bool = false) {
        self.isDemo = isDemo
        self.databaseURL = databaseURL
    }

    private func backend() async throws -> any DiffCommentPersisting {
        if let resolved { return resolved }
        if isDemo {
            resolved = fallback
            return fallback
        }
        guard let databaseURL else { throw CocoaError(.fileNoSuchFile) }
        let store = try await WorkspaceStore.open(url: databaseURL)
        let adapter = WorkspaceStoreDiffCommentPersistence(store: store)
        resolved = adapter
        return adapter
    }

    func listComments(workspaceID: String) async throws -> [DiffReviewComment] {
        try await backend().listComments(workspaceID: workspaceID)
    }

    func upsertComment(_ comment: DiffReviewComment) async throws {
        try await backend().upsertComment(comment)
    }

    func appendReply(commentID: String, reply: DiffReviewReply, resolve: Bool) async throws -> DiffReviewComment? {
        try await backend().appendReply(commentID: commentID, reply: reply, resolve: resolve)
    }

    func updateStatus(ids: [String], status: DiffCommentStatus) async throws {
        try await backend().updateStatus(ids: ids, status: status)
    }

    func deleteComment(id: String) async throws {
        try await backend().deleteComment(id: id)
    }
}

extension AppModel {
    /// Default SQLite location for `WorkspaceStore` (`diff_comments` + `trusted_configs`).
    var defaultWorkspaceDatabaseURL: URL? {
        guard !isDemo else { return nil }
        guard let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            return nil
        }
        return appSupport
            .appendingPathComponent("AirTTY", isDirectory: true)
            .appendingPathComponent("workspace.sqlite")
    }

    /// Lazy `DiffReviewStore` scoped to the Workbench window (created only when the Diff tab is used).
    var workbenchDiffReviewStore: DiffReviewStore {
        let wb = workbenchState
        if let existing = wb.diffReviewStore { return existing }
        let loader: DiffDocumentLoader
        if SourceControlRunnerFactory.isSubprocessAvailable {
            loader = DiffReviewLoaders.localGit(runner: SourceControlRunnerFactory.makeGitRunner())
        } else if let ipc = meshController.client as? MeshIPCClient {
            loader = DiffReviewLoaders.meshIPC(client: ipc)
        } else {
            loader = DiffReviewLoaders.localGit(runner: SourceControlRunnerFactory.makeGitRunner())
        }
        let store = DiffReviewStore(
            diffLoader: loader,
            persistence: LazyWorkspaceDiffCommentPersistence(databaseURL: defaultWorkspaceDatabaseURL, isDemo: isDemo)
        )
        store.sendToTerminal = { [weak self] text in
            guard let self else { return false }
            return await self.sendTextToActiveWorkbenchTerminal(text)
        }
        wb.diffReviewStore = store
        return store
    }

    /// Lazy `SourceControlStore` shared between the `Git / PR` and `CI 检查` companion tabs.
    var workbenchSourceControlStore: SourceControlStore {
        let wb = workbenchState
        if let existing = wb.sourceControlStore { return existing }
        let store = SourceControlStore()
        store.sendToTerminal = { [weak self] text in
            guard let self else { return false }
            return await self.sendTextToActiveWorkbenchTerminal(text)
        }
        wb.sourceControlStore = store
        return store
    }

    /// Lazy `AutopilotWorkbenchStore` wired to open the Diff drawer tab & PR sheet.
    var workbenchAutopilotStore: AutopilotWorkbenchStore {
        let wb = workbenchState
        if let existing = wb.autopilotStore { return existing }
        let store = AutopilotWorkbenchStore(initialNodes: workbenchNodes)
        store.openDiffHandler = { [weak self] _ in
            guard let self else { return }
            self.openWorkbenchCompanionTab(.diff)
        }
        store.drillTerminalHandler = { [weak self] sessionID, _ in
            guard let self else { return }
            if let sessionID {
                self.selectWorkbenchSession(nodeID: self.workbenchState.selectedNodeID, sessionID: sessionID)
            }
            self.workbenchState.autopilotVisible = false
        }
        store.mergeOrPRHandler = { [weak self] _ in
            guard let self else { return }
            self.openWorkbenchCompanionTab(.sourceControl)
            self.workbenchSourceControlStore.presentPRSheet()
        }
        wb.autopilotStore = store
        return store
    }

    /// Lazy `WorktreeWorkbenchStore` wired to `WorkspaceStore+TrustedConfigs`.
    var workbenchWorktreeStore: WorktreeWorkbenchStore {
        let wb = workbenchState
        if let existing = wb.worktreeStore { return existing }
        let store = WorktreeWorkbenchStore()
        let dbURL = defaultWorkspaceDatabaseURL
        store.onTrustConfig = { draft in
            guard let dbURL else { return }
            let repoKey = draft.repoPath
            let sha = draft.configSHA256
            let preset = draft.autoApprovalPreset
            Task.detached(priority: .utility) {
                if let ws = try? await WorkspaceStore.open(url: dbURL) {
                    _ = try? await ws.trustConfigHash(repoKey: repoKey, configSHA256: sha, summary: preset)
                    try? await ws.close()
                }
            }
        }
        wb.worktreeStore = store
        return store
    }

    /// Lazy M4 `OrchestrationWorkbenchStore` wired to `MeshIPCClient` (Direct), offline demo fixtures,
    /// or safe sandbox mode (`#if SSHMON_MAS`), with `WorkbenchReviewPaste` bracketed-paste delivery.
    var workbenchOrchestrationStore: OrchestrationWorkbenchStore {
        let wb = workbenchState
        if let existing = wb.orchestrationStore {
            return existing
        }
        let backend: OrchestrationBackend
        #if SSHMON_MAS
        backend = isDemo ? .demo() : .masSandbox()
        #else
        if isDemo {
            backend = .demo()
        } else if let ipc = meshController.client as? MeshIPCClient {
            let deviceID = meshController.status.selfNodeId.isEmpty
                ? AppModelWorkbenchStorage.cachedLocalHostSubtitle
                : meshController.status.selfNodeId
            backend = .live(client: ipc, fallbackDeviceId: deviceID, stateDirectory: meshController.stateDirectory)
        } else {
            backend = .unavailable()
        }
        #endif
        let store = OrchestrationWorkbenchStore(backend: backend, defaults: isDemo ? nil : defaults)
        if !isDemo {
            store.allowReadOnlyTriageAgent = meshController.status.selfPolicy.allowReadOnlyTriageAgent
            store.readAllowReadOnlyTriagePolicy = { [weak self] in
                self?.meshController.status.selfPolicy.allowReadOnlyTriageAgent ?? false
            }
        }
        store.onPasteFixToTerminal = { [weak self] command in
            guard let self else { return false }
            // Never inject a trailing newline — pastes safely for explicit manual Return confirmation.
            let singleLine = DiffAgentNoteFormatter.sanitizeForTerminal(command, allowNewlines: false)
            return await self.sendTextToActiveWorkbenchTerminal(singleLine)
        }
        store.onDrillNodeTerminal = { [weak self] nodeLabel, _ in
            guard let self else { return }
            if let match = self.workbenchNodes.first(where: {
                $0.name.caseInsensitiveCompare(nodeLabel) == .orderedSame
                    || (nodeLabel == "local-mac" && $0.isLocal)
            }) {
                self.selectWorkbenchNode(match.id)
            }
        }
        store.onSleepOldestIdleWorktree = { [weak self] in
            guard let self else { return }
            let wtStore = self.workbenchWorktreeStore
            if let oldest = wtStore.activeEntries.last {
                Task { @MainActor in await wtStore.sleepWorktree(oldest) }
            } else {
                self.workbenchState.worktreeSheetPresented = true
            }
        }
        store.onPauseNextDAGWave = { [weak self] runID in
            self?.workbenchOrchestrationStore.statusNotice = "已标记暂停 \(runID) 的下一 DAG 波次调度。"
        }
        store.onOpenMeshPolicySettings = { [weak self] in
            guard let self else { return }
            self.workbenchOrchestrationStore.workspaceSheetPresented = false
            self.settingsRoute = .mesh
            self.openSettings?()
        }
        wb.orchestrationStore = store
        return store
    }

    func openWorkbenchOrchestration(_ destination: OrchestrationDestination = .dagCanvas) {
        _ = openPrimaryWorkbenchWindow(focus: true)
        workbenchOrchestrationStore.openWorkspace(destination)
    }

    /// Lazy M5 `EcosystemWorkbenchStore` wired to Direct `MeshIPCClient` + ephemeral governance HTTP client,
    /// offline demo fixtures, or safe MAS App Sandbox mode (`#if SSHMON_MAS`, zero daemon IPC / subprocesses).
    var workbenchEcosystemStore: EcosystemWorkbenchStore {
        let wb = workbenchState
        if let existing = wb.ecosystemStore { return existing }
        let govHTTP = EcosystemGovernanceHTTPClient.fromDaemonState(
            stateDirectory: isDemo ? nil : meshController.stateDirectory
        )
        let backend: EcosystemBackend
        #if SSHMON_MAS
        backend = isDemo ? .demo() : .masSandbox(governanceClient: govHTTP)
        #else
        if isDemo {
            backend = .demo()
        } else if let ipc = meshController.client as? MeshIPCClient {
            backend = .live(client: ipc, governanceClient: govHTTP)
        } else {
            backend = .unavailable(governanceClient: govHTTP)
        }
        #endif
        let store = EcosystemWorkbenchStore(backend: backend)
        wb.ecosystemStore = store
        return store
    }

    func openWorkbenchTranscriptTimeline() {
        _ = openPrimaryWorkbenchWindow(focus: true)
        openWorkbenchCompanionTab(.timeline)
    }

    func openWorkbenchSandboxPlanner() {
        _ = openPrimaryWorkbenchWindow(focus: true)
        let activeNode = workbenchNodes.first { $0.id == workbenchState.selectedNodeID }
        let isRemote = activeNode.map { !$0.isLocal } ?? false
        let defaultPath = activeNode.flatMap { activeWorkbenchLocalRepoPath(for: $0) }
            ?? (isDemo ? EcosystemDemoFixtures.defaultDemoWorkspacePath : FileManager.default.currentDirectoryPath)
        workbenchEcosystemStore.openSandboxPlanner(defaultWorkspacePath: defaultPath, isRemoteNode: isRemote)
    }

    func openWorkbenchTeamGovernance(_ section: TeamGovernanceSection = .members) {
        _ = openPrimaryWorkbenchWindow(focus: true)
        workbenchEcosystemStore.openTeamGovernance(section)
    }

    func openWorkbenchCompanionTab(_ tab: WorkbenchCompanionTab, in controller: WorkbenchWindowController? = nil) {
        let target = controller ?? workbenchWindowController
        let state = target?.state ?? workbenchState
        let isLocal = (state.selectedNodeID == WorkbenchNodeItem.localMacNodeID)
        state.companionTab = WorkbenchCompanionTab.normalizedTab(tab, isLocal: isLocal)
        state.setCompanionVisible(true, windowWidth: target?.window.frame.width)
    }

    /// Resolves a local repository path for the active `This Mac` session, or `nil` for remote nodes.
    func activeWorkbenchLocalRepoPath(for node: WorkbenchNodeItem, in targetState: WorkbenchState? = nil) -> String? {
        guard node.isLocal else { return nil }
        let wb = targetState ?? workbenchState
        let shared = workbenchState
        let session = wb.selectedSessionID.flatMap { id in shared.localSessions.first(where: { $0.id == id }) }
            ?? shared.localSessions.first
        let rawDir = session?.directory ?? FileManager.default.currentDirectoryPath
        let expanded = LocalPTYSession.resolveWorkingDirectory(rawDir)
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: expanded, isDirectory: &isDir), isDir.boolValue else {
            return nil
        }
        return expanded
    }

    /// Injects pre-sanitized multiline text into the currently active Workbench terminal pane.
    /// Returns `true` strictly when a live, input-ready terminal received the payload.
    @discardableResult
    func sendTextToActiveWorkbenchTerminal(_ rawText: String) async -> Bool {
        let safe = DiffAgentNoteFormatter.sanitizeForTerminal(rawText, allowNewlines: true)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !safe.isEmpty else { return false }

        let wb = workbenchState
        if wb.selectedNodeID == WorkbenchNodeItem.localMacNodeID {
            let localItem = wb.selectedSessionID.flatMap { id in wb.localSessions.first(where: { $0.id == id }) }
                ?? wb.localSessions.first
            guard let localItem,
                  let pty = localPTYSession(for: localItem.id),
                  pty.isRunning, pty.isConnected, !pty.isDemo,
                  pty.terminal.acceptsShellInput else {
                return false
            }
            return await WorkbenchReviewPaste.deliver(safe, to: pty.terminal)
        }

        guard let remoteID = activeWorkbenchRemoteSessionID,
              let remote = session(byTabID: remoteID) else {
            return false
        }
        let target = remote.splitContainer.displaySession
        guard target.status == .connected, !target.isDemo, target.terminal.acceptsShellInput else {
            return false
        }
        return await WorkbenchReviewPaste.deliver(safe, to: target.terminal)
    }
}
