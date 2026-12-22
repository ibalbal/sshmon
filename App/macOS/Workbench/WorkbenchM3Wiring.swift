import AppKit
import Foundation
import OSLog
import SSHMonCore
import SSHMonPersistence
import SSHMonSSHMac

private let workbenchWiringLogger = Logger(subsystem: "com.airtty.sshmon", category: "WorkbenchWiring")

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

    /// Lazy `DiffReviewStore` scoped to the initiating Workbench window's `WorkbenchState`.
    func diffReviewStore(for state: WorkbenchState) -> DiffReviewStore {
        if let existing = state.diffReviewStore { return existing }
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
        store.captureActiveWriteTarget = { [weak self, weak state] in
            guard let self, let state else { return nil }
            return self.captureActiveWorkbenchWriteTarget(
                in: state,
                window: self.workbenchWindow(for: state)?.window
            )
        }
        store.sendToBoundTarget = { [weak self] text, boundTarget in
            guard let self else { return .rejected(.closed) }
            return await self.deliverTextToBoundWorkbenchTerminal(text, target: boundTarget)
        }
        state.diffReviewStore = store
        return store
    }

    /// Lazy `SourceControlStore` scoped to the initiating Workbench window's `WorkbenchState`.
    func sourceControlStore(for state: WorkbenchState) -> SourceControlStore {
        if let existing = state.sourceControlStore { return existing }
        let store = SourceControlStore()
        store.captureActiveWriteTarget = { [weak self, weak state] in
            guard let self, let state else { return nil }
            return self.captureActiveWorkbenchWriteTarget(
                in: state,
                window: self.workbenchWindow(for: state)?.window
            )
        }
        store.sendToBoundTarget = { [weak self] text, boundTarget in
            guard let self else { return .rejected(.closed) }
            return await self.deliverTextToBoundWorkbenchTerminal(text, target: boundTarget)
        }
        state.sourceControlStore = store
        return store
    }

    /// Lazy `AutopilotWorkbenchStore` scoped to the initiating Workbench window's `WorkbenchState`.
    func autopilotStore(for state: WorkbenchState) -> AutopilotWorkbenchStore {
        if let existing = state.autopilotStore { return existing }
        let store = AutopilotWorkbenchStore(initialNodes: workbenchNodes)
        store.openDiffHandler = { [weak self, weak state] _ in
            guard let self, let state else { return }
            let controller = self.workbenchState.windowControllers.first(where: { $0.state === state })
            self.openWorkbenchCompanionTab(.diff, in: controller)
        }
        store.drillTerminalHandler = { [weak self, weak state] sessionID, _ in
            guard let self, let state else { return }
            let controller = self.workbenchState.windowControllers.first(where: { $0.state === state })
            if let sessionID {
                self.selectWorkbenchSession(nodeID: state.selectedNodeID, sessionID: sessionID, in: controller)
            }
            state.autopilotVisible = false
        }
        store.mergeOrPRHandler = { [weak self, weak state] _ in
            guard let self, let state else { return }
            let controller = self.workbenchState.windowControllers.first(where: { $0.state === state })
            self.openWorkbenchCompanionTab(.sourceControl, in: controller)
            self.sourceControlStore(for: state).presentPRSheet()
        }
        state.autopilotStore = store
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
                do {
                    let ws = try await WorkspaceStore.open(url: dbURL)
                    _ = try await ws.trustConfigHash(repoKey: repoKey, configSHA256: sha, summary: preset)
                    try await ws.close()
                } catch {
                    workbenchWiringLogger.error("Failed to persist trusted config hash: \(error.localizedDescription, privacy: .public)")
                }
            }
        }
        wb.worktreeStore = store
        return store
    }

    /// Lazy M4 `OrchestrationWorkbenchStore` scoped to the initiating Workbench window's `WorkbenchState`.
    func orchestrationStore(for state: WorkbenchState) -> OrchestrationWorkbenchStore {
        if let existing = state.orchestrationStore {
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
        store.captureActiveWriteTarget = { [weak self, weak state] in
            guard let self, let state else { return nil }
            return self.captureActiveWorkbenchWriteTarget(
                in: state,
                window: self.workbenchWindow(for: state)?.window
            )
        }
        store.onPasteFixToBoundTarget = { [weak self] command, boundTarget in
            guard let self else { return .rejected(.closed) }
            let singleLine = DiffAgentNoteFormatter.sanitizeForTerminal(command, allowNewlines: false)
            return await self.deliverTextToBoundWorkbenchTerminal(singleLine, target: boundTarget)
        }
        store.onDrillNodeTerminal = { [weak self, weak state] nodeLabel, _ in
            guard let self, let state else { return }
            let controller = self.workbenchState.windowControllers.first(where: { $0.state === state })
            if let match = self.workbenchNodes.first(where: {
                $0.name.caseInsensitiveCompare(nodeLabel) == .orderedSame
                    || (nodeLabel == "local-mac" && $0.isLocal)
            }) {
                self.selectWorkbenchNode(match.id, in: controller)
            }
        }
        store.onSleepOldestIdleWorktree = { [weak self, weak state] in
            guard let self, let state else { return }
            let wtStore = self.workbenchWorktreeStore
            if let oldest = wtStore.activeEntries.last {
                Task { @MainActor in await wtStore.sleepWorktree(oldest) }
            } else {
                state.worktreeSheetPresented = true
            }
        }
        store.onPauseNextDAGWave = { [weak store] runID in
            store?.statusNotice = "已标记暂停 \(runID) 的下一 DAG 波次调度。"
        }
        store.onOpenMeshPolicySettings = { [weak self, weak store] in
            guard let self else { return }
            store?.workspaceSheetPresented = false
            self.settingsRoute = .mesh
            self.openSettings?()
        }
        state.orchestrationStore = store
        return store
    }

    func openWorkbenchOrchestration(
        _ destination: OrchestrationDestination = .dagCanvas,
        in controller: WorkbenchWindowController? = nil
    ) {
        let target = controller
            ?? workbenchWindow(for: NSApp.keyWindow)
            ?? workbenchWindowController
            ?? openPrimaryWorkbenchWindow(focus: true)
        target.present(focus: true)
        orchestrationStore(for: target.state).openWorkspace(destination)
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
        let controller = openPrimaryWorkbenchWindow(focus: true)
        let activeNode = workbenchNodes.first { $0.id == controller.state.selectedNodeID }
        let isRemote = activeNode.map { !$0.isLocal } ?? false
        let defaultPath = activeNode.flatMap { activeWorkbenchLocalRepoPath(for: $0, in: controller.state) }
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

    /// Resolves a local repository path for the displayed local session in `state`, or `nil` for remote nodes.
    func activeWorkbenchLocalRepoPath(for node: WorkbenchNodeItem, in state: WorkbenchState) -> String? {
        guard node.isLocal else { return nil }
        let session = resolveWorkbenchStage(in: state).localSessionID.flatMap { id in
            workbenchState.localSessions.first(where: { $0.id == id })
        }
        let rawDir = session?.directory ?? FileManager.default.currentDirectoryPath
        let expanded = LocalPTYSession.resolveWorkingDirectory(rawDir)
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: expanded, isDirectory: &isDir), isDir.boolValue else {
            return nil
        }
        return expanded
    }

    /// Captures the `TerminalWriteTarget` strictly for the terminal resolved by
    /// `WorkbenchStageResolution` in `state`, additionally verifying that its `SSHShellView`
    /// is actually mounted and visible inside `initiatingWindow` (`AGY-CODE-RULES` Confirm-Target Binding).
    func captureActiveWorkbenchWriteTarget(
        in state: WorkbenchState,
        window initiatingWindow: NSWindow?
    ) -> TerminalWriteTarget? {
        guard let initiatingWindow,
              initiatingWindow.isVisible,
              !initiatingWindow.isMiniaturized else {
            return nil
        }
        guard let terminalTarget = resolveWorkbenchStage(in: state).terminal else {
            return nil
        }
        return liveWriteTarget(for: terminalTarget, mountedIn: initiatingWindow)
    }

    private func isTerminalViewMountedAndVisible(
        _ terminal: SSHShellView,
        in initiatingWindow: NSWindow
    ) -> Bool {
        terminal.window === initiatingWindow
            && terminal.superview != nil
            && !terminal.isHiddenOrHasHiddenAncestor
            && terminal.bounds.width > 0
            && terminal.bounds.height > 0
            && !terminal.visibleRect.isEmpty
    }

    private func liveWriteTarget(
        for terminalTarget: WorkbenchStageTerminal,
        mountedIn initiatingWindow: NSWindow
    ) -> TerminalWriteTarget? {
        switch terminalTarget {
        case .local(let sessionID):
            guard let pty = localPTYSession(for: sessionID),
                  pty.isRunning,
                  pty.isConnected,
                  !pty.isDemo,
                  pty.terminal.acceptsShellInput,
                  isTerminalViewMountedAndVisible(pty.terminal, in: initiatingWindow) else {
                return nil
            }
            return pty.core?.writeTarget

        case .remote(let tabID, let paneID):
            guard let remote = session(byTabID: tabID),
                  let pane = remote.splitContainer.session(for: paneID),
                  pane.status == .connected,
                  !pane.isDemo,
                  pane.terminal.acceptsShellInput,
                  isTerminalViewMountedAndVisible(pane.terminal, in: initiatingWindow) else {
                return nil
            }
            return pane.core?.writeTarget
        }
    }

    /// Delivers sanitized text strictly to a previously captured `TerminalWriteTarget`, rejecting
    /// if the session closed, changed, or rotated shell generation since confirmation opened.
    func deliverTextToBoundWorkbenchTerminal(
        _ rawText: String,
        target writeTarget: TerminalWriteTarget
    ) async -> TerminalDeliveryResult {
        let safe = DiffAgentNoteFormatter.sanitizeForTerminal(rawText, allowNewlines: true)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !safe.isEmpty else { return .rejected(.empty) }

        if let pty = localPTYSession(for: writeTarget.sessionID),
           pty.isRunning, pty.isConnected, !pty.isDemo,
           let driver = pty.core {
            return await WorkbenchReviewPaste.deliver(safe, to: driver, target: writeTarget)
        }
        for remote in terminalSessions where !remote.isDemo {
            if let pane = remote.splitContainer.session(for: writeTarget.sessionID),
               let driver = pane.core {
                return await WorkbenchReviewPaste.deliver(safe, to: driver, target: writeTarget)
            }
        }
        return .rejected(.wrongSession)
    }
}
