import AppKit
import Combine
import Foundation
import UniformTypeIdentifiers
import SSHMonCore

private final class SystemSleepAssertionHolder: @unchecked Sendable {
    private let lock = NSLock()
    private var token: NSObjectProtocol?

    func setActive(_ active: Bool) -> Bool {
        lock.withLock {
            if active {
                if token == nil {
                    token = ProcessInfo.processInfo.beginActivity(
                        options: [.idleSystemSleepDisabled, .userInitiated],
                        reason: "SSH Mon SFTP Active File Transfer"
                    )
                }
            } else if let existing = token {
                ProcessInfo.processInfo.endActivity(existing)
                token = nil
            }
            return token != nil
        }
    }

    deinit {
        if let existing = token {
            ProcessInfo.processInfo.endActivity(existing)
        }
    }
}

@MainActor
protocol SFTPExternalSyncTransport: AnyObject {
    var isConnected: Bool { get }
    func downloadExternallyEdited(remotePath: String, expectedSize: UInt64?, localURL: URL) async throws
    func uploadExternallyEdited(localURL: URL, remotePath: String) async throws
    func applyPermissions(_ permissions: UInt32, remotePath: String) async throws
    func close()
}

extension SFTPExternalSyncTransport {
    func downloadExternallyEdited(remotePath: String, expectedSize: UInt64?, localURL: URL) async throws {
        throw SFTPError.disconnected
    }
}

@MainActor
private final class LiveSFTPExternalSyncTransport: SFTPExternalSyncTransport {
    let client: SSHSFTPClient

    init(client: SSHSFTPClient) {
        self.client = client
    }

    var isConnected: Bool {
        client.isConnected
    }

    func uploadExternallyEdited(localURL: URL, remotePath: String) async throws {
        try await client.uploadFile(localURL: localURL, remotePath: remotePath)
    }

    func applyPermissions(_ permissions: UInt32, remotePath: String) async throws {
        try await client.setPermissions(remotePath, permissions: permissions)
    }

    func close() {
        client.close()
    }
}

@MainActor
final class SSHSFTPSession: ObservableObject, Identifiable {
    enum Status: Equatable {
        case idle
        case preview
        case connecting
        case connected
        case failed
        case unsupported
    }

    enum SortField: String, CaseIterable {
        case name = "名称"
        case modified = "修改时间"
        case size = "大小"
    }

    enum UploadConflictResolution: Equatable {
        case overwrite
        case keepBoth
        case skipExisting
    }

    struct PendingUploadConflict: Equatable {
        let urls: [URL]
        let destinationDirectory: String
        let conflictingNames: [String]
    }

    struct EditingDocument: Equatable {
        let entry: SFTPDirectoryEntry
        var originalText: String
        var draftText: String
        let permissions: UInt32?
        var isSaving: Bool = false

        var isModified: Bool { draftText != originalText }
    }

    struct TransferItem: Identifiable, Equatable {
        enum Direction: String, Equatable {
            case upload
            case download
        }

        enum State: Equatable {
            case queued
            case running
            case completed(localURL: URL?)
            case failed(String)
            case cancelled
        }

        let id: UUID
        let name: String
        let direction: Direction
        let remotePath: String
        var localURL: URL?
        var transferredBytes: UInt64
        var totalBytes: UInt64?
        var speedBytesPerSecond: Double
        var state: State
        let startedAt: Date

        var isRunning: Bool {
            if case .running = state { return true }
            return false
        }

        var isActive: Bool {
            switch state {
            case .queued, .running: return true
            default: return false
            }
        }

        var progressFraction: Double? {
            guard let totalBytes, totalBytes > 0 else { return nil }
            return min(1.0, max(0.0, Double(transferredBytes) / Double(totalBytes)))
        }
    }

    static let maxConcurrentTransfers = 2
    private static let showHiddenKey = "sftp.show-hidden.v1"
    private static let autoFollowKey = "sftp.auto-follow-terminal.v1"

    let id: UUID
    let server: ServerDefinition
    let isDemo: Bool
    private let presenter: AuthenticationPresenter
    private let jumpHost: SSHJumpChannel?
    private let useSavedCredentials: () -> Bool
    private let netdURLProvider: () -> URL?
    private let meshControlSocketProvider: () -> String?
    private let ensureMeshDaemonReady: () async -> Bool
    private let restartMeshDaemon: () async -> Bool

    @Published private(set) var status: Status = .idle
    @Published private(set) var currentPath: String = "/"
    @Published private(set) var entries: [SFTPDirectoryEntry] = []
    @Published private(set) var isLoadingDirectory = false
    @Published var statusMessage = ""
    @Published var errorMessage = ""
    @Published var searchQuery = ""
    @Published var showHiddenFiles: Bool {
        didSet {
            if !isDemo, oldValue != showHiddenFiles {
                UserDefaults.standard.set(showHiddenFiles, forKey: Self.showHiddenKey)
            }
        }
    }
    @Published var sortField: SortField = .name
    @Published var sortAscending = true
    @Published var selectedPaths: Set<String> = []
    @Published var autoFollowTerminal: Bool = false {
        didSet {
            if !isDemo, oldValue != autoFollowTerminal {
                UserDefaults.standard.set(autoFollowTerminal, forKey: Self.autoFollowKey)
            }
        }
    }
    @Published private(set) var homeDirectory: String = "/"
    @Published private(set) var transfers: [TransferItem] = []
    @Published var pendingUploadConflict: PendingUploadConflict?
    @Published var editingDocument: EditingDocument?
    @Published private(set) var isLoadingDocument = false
    @Published private(set) var activeExternalEdits: [ExternalEditItem] = []
    private(set) var isPreventingSystemSleep: Bool = false

    let quickLookController: SFTPQuickLookController
    let externalEditManager: SFTPExternalEditManager

    var isPresented = false
    var didConnect: (() -> Void)?
    var activeTerminalProvider: (() -> SSHTerminalSession?)?
    var openTerminalAction: (() -> Void)?

    private struct QueuedTransferJob {
        let id: UUID
        let execute: @MainActor () -> Task<Void, Never>
        var onFinish: ((Result<Void, Error>) -> Void)?
    }

    private let authenticationScope = UUID()
    private let sleepAssertion = SystemSleepAssertionHolder()
    private var client: SSHSFTPClient?
    var externalSyncTransportConnectOverride: (@MainActor () async throws -> any SFTPExternalSyncTransport)?
    private var activeTestingExternalSyncTransport: (any SFTPExternalSyncTransport)?
    private(set) var usesSharedTerminalMux = false
    private var connectTask: Task<Void, Never>?
    private var directoryTask: Task<Void, Never>?
    private var directoryToken = UUID()
    private var queuedTransferJobs: [QueuedTransferJob] = []
    private var runningTransferTasks: [UUID: Task<Void, Never>] = [:]
    private var runningTransferCallbacks: [UUID: (Result<Void, Error>) -> Void] = [:]
    private var activeExternalUploadCount = 0
    private var generation = UUID()
    private var hasInitializedPath = false
    private var backHistory: [String] = []
    private var demoFileSystem: [String: [SFTPDirectoryEntry]] = [:]
    private var demoTextContents: [String: String] = [:]
    private var demoBinaryContents: [String: Data] = [:]

    var isPeerDirect: Bool { server.isPeerSelfHost && server.peerNodeID != nil }
    var canGoBack: Bool { !backHistory.isEmpty }
    var canGoUp: Bool { SFTPPath.normalize(currentPath) != "/" }

    init(
        id: UUID = UUID(),
        server: ServerDefinition,
        isDemo: Bool,
        presenter: AuthenticationPresenter,
        jumpHost: SSHJumpChannel? = nil,
        useSavedCredentials: @escaping () -> Bool = { true },
        netdURLProvider: @escaping () -> URL? = { SSHAppSupport.netdURL() },
        meshControlSocketProvider: @escaping () -> String? = { nil },
        ensureMeshDaemonReady: @escaping () async -> Bool = { true },
        restartMeshDaemon: @escaping () async -> Bool = { false }
    ) {
        self.id = id
        self.server = server
        self.isDemo = isDemo
        self.presenter = presenter
        self.jumpHost = jumpHost
        self.useSavedCredentials = useSavedCredentials
        self.netdURLProvider = netdURLProvider
        self.meshControlSocketProvider = meshControlSocketProvider
        self.ensureMeshDaemonReady = ensureMeshDaemonReady
        self.restartMeshDaemon = restartMeshDaemon
        self.showHiddenFiles = isDemo ? false : UserDefaults.standard.bool(forKey: Self.showHiddenKey)
        self.autoFollowTerminal = isDemo ? false : UserDefaults.standard.bool(forKey: Self.autoFollowKey)
        self.quickLookController = SFTPQuickLookController(sessionID: id)
        self.externalEditManager = SFTPExternalEditManager(sessionID: id)
        if isDemo {
            self.homeDirectory = "/home/deploy"
            seedDemoFileSystem()
        }
        self.externalEditManager.onItemsChanged = { [weak self] items in
            self?.activeExternalEdits = items
        }
        self.quickLookController.onPanelKeyDown = { [weak self] keyCode in
            self?.handleQuickLookPanelKeyCode(keyCode) ?? false
        }
    }

    var isLiveFollowingActive: Bool {
        autoFollowTerminal && isPresented
    }

    var statusText: String {
        switch status {
        case .idle: return "未连接"
        case .preview: return "DEMO · 示例目录"
        case .connecting: return "正在连接…"
        case .connected:
            if isPeerDirect { return "直连 SFTP 已连接" }
            return usesSharedTerminalMux ? "SFTP · 共享终端通道" : "SFTP 已连接"
        case .failed: return "连接失败"
        case .unsupported: return "暂不支持"
        }
    }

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

    static func defaultDownloadsDirectoryURL() -> URL {
        FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true).appendingPathComponent("Downloads", isDirectory: true)
    }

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

                var targetRaw = initialDirectory ?? (self.hasInitializedPath ? self.currentPath : detectedHome)
                if initialDirectory == nil,
                   self.autoFollowTerminal,
                   let terminal = self.activeTerminalProvider?(),
                   let terminalDir = await terminal.resolveCurrentRemoteDirectory(),
                   !terminalDir.isEmpty {
                    targetRaw = self.resolveTerminalPathCandidate(terminalDir)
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

    private func stopClientOnly() {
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

    // MARK: - Navigation & Follow Terminal Path

    func navigate(to rawPath: String, recordHistory: Bool = true) {
        let normalized = SFTPPath.normalize(rawPath)
        guard !normalized.isEmpty else { return }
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

    func toggleAutoFollowTerminal() {
        setAutoFollowTerminal(!autoFollowTerminal)
    }

    func setAutoFollowTerminal(_ enabled: Bool) {
        guard autoFollowTerminal != enabled else {
            if enabled {
                followTerminalPath(silentIfUnavailable: false)
            }
            return
        }
        autoFollowTerminal = enabled
        errorMessage = ""
        if enabled {
            statusMessage = "已开启跟随终端目录"
            followTerminalPath(silentIfUnavailable: true)
        } else {
            statusMessage = "已关闭跟随终端目录"
        }
    }

    func resolveTerminalPathCandidate(_ rawPath: String) -> String {
        let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return currentPath }
        if trimmed == "-" {
            return backHistory.last ?? currentPath
        }
        if trimmed == "~" {
            return SFTPPath.normalize(homeDirectory)
        }
        if trimmed.hasPrefix("~/") || trimmed.hasPrefix("~\\") {
            let suffix = String(trimmed.dropFirst(2)).replacingOccurrences(of: "\\", with: "/")
            return SFTPPath.join(homeDirectory, suffix)
        }
        let normalized = SFTPPath.normalize(trimmed)
        if normalized.hasPrefix("/") {
            return normalized
        }
        return SFTPPath.join(currentPath, trimmed.replacingOccurrences(of: "\\", with: "/"))
    }

    func followTerminalPath(silentIfUnavailable: Bool = false) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            guard let terminal = self.activeTerminalProvider?() else {
                if silentIfUnavailable {
                    self.statusMessage = "已开启跟随（打开终端后自动同步目录）"
                } else {
                    self.errorMessage = "尚未开启此服务器的 SSH 终端，无法获取终端当前目录。"
                }
                return
            }
            if !terminal.isDemo && terminal.status != .connected && terminal.fullRemoteDirectory.isEmpty {
                if silentIfUnavailable {
                    self.statusMessage = "已开启跟随（终端连接后自动同步目录）"
                } else {
                    self.errorMessage = "SSH 终端尚未连接，请先连接终端后再同步目录。"
                }
                return
            }
            let previousStatus = self.statusMessage
            if !silentIfUnavailable {
                self.statusMessage = "正在读取终端路径…"
            }
            guard let directory = await terminal.resolveCurrentRemoteDirectory(), !directory.isEmpty else {
                if silentIfUnavailable {
                    self.statusMessage = self.autoFollowTerminal ? "跟随终端已开启" : previousStatus
                } else {
                    self.statusMessage = previousStatus
                    self.errorMessage = "暂时无法读取终端当前路径。"
                }
                return
            }
            let resolved = self.resolveTerminalPathCandidate(directory)
            self.errorMessage = ""
            self.statusMessage = self.autoFollowTerminal ? "跟随中：\(resolved)" : "已同步终端路径：\(resolved)"
            self.navigate(to: resolved)
        }
    }

    func handleTerminalDirectoryChanged(_ path: String, verified: Bool = true) {
        guard autoFollowTerminal, isPresented, !path.isEmpty else { return }
        let resolved = resolveTerminalPathCandidate(path)
        guard !resolved.isEmpty, resolved != currentPath else { return }
        if isDemo || verified {
            statusMessage = "跟随中：\(resolved)"
            navigate(to: resolved)
            if !verified {
                activeTerminalProvider?()?.recordSyncedDirectoryFromSFTP(resolved)
            }
            return
        }
        // Unverified heuristic `cd <arg>` (e.g. minimal PEER_PTY shell without OSC 7):
        // verify the target directory actually exists before navigating so failed `cd` commands never show errors.
        guard status == .connected, let activeClient = client, activeClient.isConnected else { return }
        directoryTask?.cancel()
        let token = UUID()
        directoryToken = token
        directoryTask = Task { [weak self] in
            guard let self else { return }
            guard let canonical = try? await activeClient.realPath(resolved),
                  let attrs = try? await activeClient.stat(canonical, followSymlinks: true),
                  attrs.isDirectory,
                  !Task.isCancelled,
                  self.directoryToken == token,
                  canonical != self.currentPath else {
                return
            }
            self.statusMessage = "跟随中：\(canonical)"
            self.activeTerminalProvider?()?.recordSyncedDirectoryFromSFTP(canonical)
            await self.loadDirectoryInternal(path: canonical, recordHistory: true, token: token)
        }
    }

    private func loadDirectoryInternal(path: String, recordHistory: Bool, token: UUID? = nil) async {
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
            let resolved = (try? await activeClient.realPath(path)) ?? SFTPPath.normalize(path)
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

    // MARK: - File Management Actions (Folder, Rename, Delete, Chmod, Text Editor)

    func createFolder(named rawName: String) async -> Bool {
        let validName: String
        do {
            validName = try SFTPPath.validateSingleName(rawName)
        } catch {
            errorMessage = error.localizedDescription
            return false
        }
        let targetPath = SFTPPath.join(currentPath, validName)
        if isDemo {
            var list = demoFileSystem[currentPath] ?? []
            guard !list.contains(where: { $0.name == validName }) else {
                errorMessage = "同名项目「\(validName)」已存在。"
                return false
            }
            let created = SFTPDirectoryEntry(
                name: validName,
                path: targetPath,
                kind: .directory,
                targetIsDirectory: true,
                size: nil,
                permissions: 0o040755,
                modifiedAt: Date()
            )
            list.append(created)
            demoFileSystem[currentPath] = list
            demoFileSystem[targetPath] = []
            entries = list
            selectedPaths = [targetPath]
            errorMessage = ""
            statusMessage = "已新建文件夹「\(validName)」"
            return true
        }
        guard let activeClient = client, status == .connected else {
            errorMessage = "SFTP 尚未连接。"
            return false
        }
        do {
            try await activeClient.makeDirectory(targetPath)
            await loadDirectoryInternal(path: currentPath, recordHistory: false)
            selectedPaths = [targetPath]
            statusMessage = "已新建文件夹「\(validName)」"
            return true
        } catch {
            errorMessage = SSHOutputSanitizer.clean(error.localizedDescription)
            return false
        }
    }

    func renameEntry(_ entry: SFTPDirectoryEntry, to rawNewName: String) async -> Bool {
        let validName: String
        do {
            validName = try SFTPPath.validateSingleName(rawNewName)
        } catch {
            errorMessage = error.localizedDescription
            return false
        }
        guard validName != entry.name else { return true }
        let parentDir = SFTPPath.parent(of: entry.path)
        let newPath = SFTPPath.join(parentDir, validName)
        if isDemo {
            var list = demoFileSystem[parentDir] ?? []
            guard !list.contains(where: { $0.name == validName }) else {
                errorMessage = "同名项目「\(validName)」已存在。"
                return false
            }
            if let index = list.firstIndex(where: { $0.path == entry.path }) {
                list[index] = SFTPDirectoryEntry(
                    name: validName,
                    path: newPath,
                    kind: entry.kind,
                    targetIsDirectory: entry.targetIsDirectory,
                    size: entry.size,
                    permissions: entry.permissions,
                    modifiedAt: Date()
                )
                demoFileSystem[parentDir] = list
                if entry.kind == .directory, let children = demoFileSystem.removeValue(forKey: entry.path) {
                    demoFileSystem[newPath] = children
                }
                if let text = demoTextContents.removeValue(forKey: entry.path) {
                    demoTextContents[newPath] = text
                }
                if parentDir == currentPath { entries = list }
                selectedPaths = [newPath]
            }
            errorMessage = ""
            statusMessage = "已重命名为「\(validName)」"
            return true
        }
        guard let activeClient = client, status == .connected else {
            errorMessage = "SFTP 尚未连接。"
            return false
        }
        do {
            try await activeClient.rename(from: entry.path, to: newPath)
            await loadDirectoryInternal(path: currentPath, recordHistory: false)
            selectedPaths = [newPath]
            statusMessage = "已重命名为「\(validName)」"
            return true
        } catch {
            errorMessage = SSHOutputSanitizer.clean(error.localizedDescription)
            return false
        }
    }

    func changePermissions(for entry: SFTPDirectoryEntry, octalString: String) async -> Bool {
        guard let parsed = SFTPDirectoryEntry.parseOctalPermissions(octalString) else {
            errorMessage = "请输入有效的八进制权限（如 644、755、0600）。"
            return false
        }
        if isDemo {
            let parentDir = SFTPPath.parent(of: entry.path)
            if var list = demoFileSystem[parentDir],
               let index = list.firstIndex(where: { $0.path == entry.path }) {
                let typeBits = (entry.permissions ?? (entry.kind == .directory ? 0o040000 : 0o100000)) & 0o170000
                list[index] = SFTPDirectoryEntry(
                    name: entry.name,
                    path: entry.path,
                    kind: entry.kind,
                    targetIsDirectory: entry.targetIsDirectory,
                    size: entry.size,
                    permissions: typeBits | parsed,
                    modifiedAt: entry.modifiedAt
                )
                demoFileSystem[parentDir] = list
                if parentDir == currentPath { entries = list }
            }
            errorMessage = ""
            statusMessage = "已更新「\(entry.name)」权限为 \(String(format: "%03o", parsed))"
            return true
        }
        guard let activeClient = client, status == .connected else {
            errorMessage = "SFTP 尚未连接。"
            return false
        }
        do {
            try await activeClient.setPermissions(entry.path, permissions: parsed)
            await loadDirectoryInternal(path: currentPath, recordHistory: false)
            statusMessage = "已更新「\(entry.name)」权限为 \(String(format: "%03o", parsed))"
            return true
        } catch {
            errorMessage = SSHOutputSanitizer.clean(error.localizedDescription)
            return false
        }
    }

    func openTextEditor(for entry: SFTPDirectoryEntry) {
        guard !entry.navigatesAsDirectory else { return }
        if let sz = entry.size, sz > SSHSFTPClient.maxEditableTextBytes {
            errorMessage = SFTPError.fileTooLargeForEditor(SSHSFTPClient.maxEditableTextBytes).localizedDescription
            return
        }
        if isDemo {
            let content = demoTextContents[entry.path] ?? "# \(entry.name)\n# Path: \(entry.path)\n"
            editingDocument = EditingDocument(
                entry: entry,
                originalText: content,
                draftText: content,
                permissions: entry.permissions
            )
            errorMessage = ""
            return
        }
        guard let activeClient = client, status == .connected else {
            errorMessage = "SFTP 尚未连接。"
            return
        }
        isLoadingDocument = true
        errorMessage = ""
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let (text, perms) = try await activeClient.readTextFile(entry.path)
                self.isLoadingDocument = false
                self.editingDocument = EditingDocument(
                    entry: entry,
                    originalText: text,
                    draftText: text,
                    permissions: perms ?? entry.permissions
                )
            } catch {
                self.isLoadingDocument = false
                self.errorMessage = SSHOutputSanitizer.clean(error.localizedDescription)
            }
        }
    }

    func saveEditingDocument() async -> Bool {
        guard var doc = editingDocument, !doc.isSaving else { return false }
        doc.isSaving = true
        editingDocument = doc
        let content = doc.draftText
        let targetEntry = doc.entry
        if isDemo {
            demoTextContents[targetEntry.path] = content
            let byteCount = UInt64(content.utf8.count)
            let parentDir = SFTPPath.parent(of: targetEntry.path)
            if var list = demoFileSystem[parentDir],
               let idx = list.firstIndex(where: { $0.path == targetEntry.path }) {
                list[idx] = SFTPDirectoryEntry(
                    name: targetEntry.name,
                    path: targetEntry.path,
                    kind: targetEntry.kind,
                    targetIsDirectory: targetEntry.targetIsDirectory,
                    size: byteCount,
                    permissions: targetEntry.permissions,
                    modifiedAt: Date()
                )
                demoFileSystem[parentDir] = list
                if parentDir == currentPath { entries = list }
            }
            doc.originalText = content
            doc.isSaving = false
            editingDocument = doc
            statusMessage = "已保存：\(targetEntry.name)"
            return true
        }
        guard let activeClient = client, status == .connected else {
            doc.isSaving = false
            editingDocument = doc
            errorMessage = "SFTP 尚未连接。"
            return false
        }
        do {
            try await activeClient.writeTextFile(content, to: targetEntry.path, permissions: doc.permissions)
            doc.originalText = content
            doc.isSaving = false
            editingDocument = doc
            statusMessage = "已保存写回：\(targetEntry.name)"
            await loadDirectoryInternal(path: currentPath, recordHistory: false)
            return true
        } catch {
            doc.isSaving = false
            editingDocument = doc
            errorMessage = SSHOutputSanitizer.clean(error.localizedDescription)
            return false
        }
    }

    func closeTextEditor() {
        editingDocument = nil
    }

    func deleteEntries(_ targets: [SFTPDirectoryEntry]) async -> Bool {
        guard !targets.isEmpty else { return true }
        if isDemo {
            let removedSet = Set(targets.map(\.path))
            var list = demoFileSystem[currentPath] ?? []
            list.removeAll { removedSet.contains($0.path) }
            demoFileSystem[currentPath] = list
            for item in targets {
                demoTextContents.removeValue(forKey: item.path)
                if item.kind == .directory {
                    demoFileSystem.removeValue(forKey: item.path)
                }
            }
            entries = list
            selectedPaths.subtract(removedSet)
            errorMessage = ""
            statusMessage = "已删除 \(targets.count) 项"
            return true
        }
        guard let activeClient = client, status == .connected else {
            errorMessage = "SFTP 尚未连接。"
            return false
        }
        do {
            for item in targets {
                if item.kind == .directory {
                    try await activeClient.removeDirectoryRecursive(item.path)
                } else {
                    try await activeClient.removeFile(item.path)
                }
            }
            await loadDirectoryInternal(path: currentPath, recordHistory: false)
            statusMessage = "已删除 \(targets.count) 项"
            return true
        } catch {
            await loadDirectoryInternal(path: currentPath, recordHistory: false)
            errorMessage = SSHOutputSanitizer.clean(error.localizedDescription)
            return false
        }
    }

    // MARK: - Upload Conflict Protection & Bounded Transfer Queue

    func promptUploadPicker(in window: NSWindow?) {
        NSApp.activate(ignoringOtherApps: true)
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.title = "选择要上传的文件或文件夹"
        panel.message = "上传至远端目录：\(currentPath)"
        panel.prompt = "上传"
        panel.level = .modalPanel
        let targetDir = currentPath
        panel.begin { [weak self] response in
            guard response == .OK else { return }
            let urls = panel.urls
            Task { @MainActor [weak self] in
                self?.requestUploadURLs(urls, destinationDirectory: targetDir)
            }
        }
    }

    /// Checks for existing remote entries in the target directory before uploading;
    /// presents an inline confirmation bar if any filenames collide.
    func requestUploadURLs(_ urls: [URL], destinationDirectory: String? = nil) {
        let remoteDir = SFTPPath.normalize(destinationDirectory ?? currentPath)
        let validURLs = urls.filter { $0.isFileURL }
        guard !validURLs.isEmpty else { return }

        if remoteDir == currentPath {
            let existingNames = Set(entries.map(\.name))
            let conflicts = validURLs.map(\.lastPathComponent).filter { existingNames.contains($0) }
            if !conflicts.isEmpty {
                pendingUploadConflict = PendingUploadConflict(
                    urls: validURLs,
                    destinationDirectory: remoteDir,
                    conflictingNames: conflicts
                )
                return
            }
            uploadURLs(validURLs, destinationDirectory: remoteDir)
            return
        }

        if isDemo {
            let existingNames = Set((demoFileSystem[remoteDir] ?? []).map(\.name))
            let conflicts = validURLs.map(\.lastPathComponent).filter { existingNames.contains($0) }
            if !conflicts.isEmpty {
                pendingUploadConflict = PendingUploadConflict(
                    urls: validURLs,
                    destinationDirectory: remoteDir,
                    conflictingNames: conflicts
                )
                return
            }
            uploadURLs(validURLs, destinationDirectory: remoteDir)
            return
        }

        guard status == .connected, let activeClient = client else {
            errorMessage = "请先连接 SFTP 后再拖拽上传文件。"
            return
        }
        Task { @MainActor [weak self] in
            guard let self else { return }
            let remoteItems = (try? await activeClient.listDirectory(remoteDir)) ?? []
            let existingNames = Set(remoteItems.map(\.name))
            let conflicts = validURLs.map(\.lastPathComponent).filter { existingNames.contains($0) }
            if !conflicts.isEmpty {
                self.pendingUploadConflict = PendingUploadConflict(
                    urls: validURLs,
                    destinationDirectory: remoteDir,
                    conflictingNames: conflicts
                )
            } else {
                self.uploadURLs(validURLs, destinationDirectory: remoteDir)
            }
        }
    }

    func resolveUploadConflict(_ resolution: UploadConflictResolution) {
        guard let conflict = pendingUploadConflict else { return }
        pendingUploadConflict = nil

        switch resolution {
        case .overwrite:
            uploadURLs(conflict.urls, destinationDirectory: conflict.destinationDirectory)

        case .skipExisting:
            let conflictSet = Set(conflict.conflictingNames)
            let remaining = conflict.urls.filter { !conflictSet.contains($0.lastPathComponent) }
            if remaining.isEmpty {
                statusMessage = "已跳过同名文件"
            } else {
                uploadURLs(remaining, destinationDirectory: conflict.destinationDirectory)
            }

        case .keepBoth:
            var occupied: Set<String>
            if conflict.destinationDirectory == currentPath {
                occupied = Set(entries.map(\.name))
            } else if isDemo {
                occupied = Set((demoFileSystem[conflict.destinationDirectory] ?? []).map(\.name))
            } else {
                occupied = Set(conflict.conflictingNames)
            }
            var overrides: [URL: String] = [:]
            for url in conflict.urls {
                let original = url.lastPathComponent
                let unique = SFTPDirectoryEntry.uniqueNonConflictingName(original, existingNames: occupied)
                occupied.insert(unique)
                if unique != original {
                    overrides[url] = unique
                }
            }
            uploadURLs(conflict.urls, destinationDirectory: conflict.destinationDirectory, overrideNames: overrides)
        }
    }

    func dismissUploadConflict() {
        pendingUploadConflict = nil
    }

    func uploadURLs(
        _ urls: [URL],
        destinationDirectory: String? = nil,
        overrideNames: [URL: String] = [:]
    ) {
        let remoteDir = SFTPPath.normalize(destinationDirectory ?? currentPath)
        let validURLs = urls.filter { $0.isFileURL }
        guard !validURLs.isEmpty else { return }

        if isDemo {
            for url in validURLs {
                let name = overrideNames[url] ?? url.lastPathComponent
                let isDir = (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
                let size = UInt64(max(0, (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 4_096))
                let remotePath = SFTPPath.join(remoteDir, name)
                let transferID = UUID()
                transfers.insert(TransferItem(
                    id: transferID,
                    name: name,
                    direction: .upload,
                    remotePath: remotePath,
                    localURL: url,
                    transferredBytes: size,
                    totalBytes: size,
                    speedBytesPerSecond: 0,
                    state: .completed(localURL: url),
                    startedAt: Date()
                ), at: 0)
                if !isDir, let text = try? String(contentsOf: url, encoding: .utf8) {
                    demoTextContents[remotePath] = text
                }
                var list = demoFileSystem[remoteDir] ?? []
                list.removeAll { $0.name == name }
                list.append(SFTPDirectoryEntry(
                    name: name,
                    path: remotePath,
                    kind: isDir ? .directory : .regularFile,
                    targetIsDirectory: isDir,
                    size: isDir ? nil : size,
                    permissions: isDir ? 0o040755 : 0o100644,
                    modifiedAt: Date()
                ))
                demoFileSystem[remoteDir] = list
                if isDir && demoFileSystem[remotePath] == nil {
                    demoFileSystem[remotePath] = []
                }
                if remoteDir == currentPath {
                    entries = list
                }
            }
            statusMessage = "DEMO · 已上传 \(validURLs.count) 项至 \(remoteDir)"
            return
        }

        guard status == .connected, client != nil else {
            errorMessage = "请先连接 SFTP 后再拖拽上传文件。"
            return
        }

        for url in validURLs {
            let itemID = UUID()
            let customName = overrideNames[url]
            let displayName = customName ?? url.lastPathComponent
            let remotePath = SFTPPath.join(remoteDir, displayName)
            let initialTotal = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize).map { UInt64(max(0, $0)) }
            let item = TransferItem(
                id: itemID,
                name: displayName,
                direction: .upload,
                remotePath: remotePath,
                localURL: url,
                transferredBytes: 0,
                totalBytes: initialTotal,
                speedBytesPerSecond: 0,
                state: .queued,
                startedAt: Date()
            )
            transfers.insert(item, at: 0)
            trimTransfersIfNeeded()

            enqueueTransferJob(id: itemID, onFinish: nil) { [weak self] in
                Task { [weak self] in
                    guard let self, let activeClient = self.client else {
                        await MainActor.run { [weak self] in
                            self?.finishTransfer(id: itemID, state: .failed("SFTP 连接已断开。"), error: SFTPError.disconnected)
                        }
                        return
                    }
                    let throttler = TransferProgressThrottler()
                    do {
                        try await activeClient.uploadItem(
                            localURL: url,
                            remoteParentDirectory: remoteDir,
                            overrideName: customName
                        ) { [weak self] current, total in
                            guard let sample = throttler.record(transferred: current, total: total) else { return }
                            Task { @MainActor [weak self] in
                                self?.updateTransferProgress(id: itemID, transferred: sample.bytes, total: sample.total, speed: sample.speed)
                            }
                        }
                        await MainActor.run { [weak self] in
                            guard let self else { return }
                            self.finishTransfer(id: itemID, state: .completed(localURL: url), error: nil)
                            self.statusMessage = "上传完成：\(displayName)"
                            if self.currentPath == remoteDir {
                                self.refresh()
                            }
                        }
                    } catch {
                        await MainActor.run { [weak self] in
                            self?.handleTransferTaskError(id: itemID, error: error)
                        }
                    }
                }
            }
        }
    }

    func promptAndDownload(entries targets: [SFTPDirectoryEntry], in window: NSWindow?) {
        guard !targets.isEmpty else { return }
        NSApp.activate(ignoringOtherApps: true)
        let defaultDir = Self.defaultDownloadsDirectoryURL()

        if targets.count == 1, let single = targets.first, !single.navigatesAsDirectory {
            let savePanel = NSSavePanel()
            savePanel.directoryURL = defaultDir
            savePanel.nameFieldStringValue = single.name
            savePanel.canCreateDirectories = true
            savePanel.title = "下载文件到本地"
            savePanel.message = "默认保存至「下载」文件夹，可直接确定下载或修改保存位置"
            savePanel.prompt = "确定下载"
            savePanel.level = .modalPanel
            savePanel.begin { [weak self] response in
                guard response == .OK, let destinationURL = savePanel.url else { return }
                Task { @MainActor [weak self] in
                    self?.downloadSingleEntry(single, toExactLocalURL: destinationURL)
                }
            }
        } else {
            let openPanel = NSOpenPanel()
            openPanel.directoryURL = defaultDir
            openPanel.canChooseFiles = false
            openPanel.canChooseDirectories = true
            openPanel.canCreateDirectories = true
            openPanel.allowsMultipleSelection = false
            openPanel.title = "选择下载保存文件夹"
            if targets.count == 1, let single = targets.first {
                openPanel.message = "将文件夹「\(single.name)」下载到所选位置（默认：下载文件夹）"
            } else {
                openPanel.message = "将选中的 \(targets.count) 个项目下载到所选位置（默认：下载文件夹）"
            }
            openPanel.prompt = "确定下载"
            openPanel.level = .modalPanel
            openPanel.begin { [weak self] response in
                guard response == .OK, let parentFolderURL = openPanel.url else { return }
                Task { @MainActor [weak self] in
                    self?.downloadEntries(targets, intoDirectory: parentFolderURL)
                }
            }
        }
    }

    func downloadEntries(_ targets: [SFTPDirectoryEntry], intoDirectory directoryURL: URL) {
        for entry in targets {
            let dest = directoryURL.appendingPathComponent(entry.name, isDirectory: entry.navigatesAsDirectory)
            downloadSingleEntry(entry, toExactLocalURL: dest)
        }
    }

    /// Used by `NSFilePromiseProvider` when a user drags a file directly out of SFTP onto Finder/Desktop.
    func downloadEntryForFilePromise(_ entry: SFTPDirectoryEntry, toExactLocalURL destinationURL: URL) async throws {
        try await withCheckedThrowingContinuation { continuation in
            downloadSingleEntry(entry, toExactLocalURL: destinationURL) { result in
                continuation.resume(with: result)
            }
        }
    }

    func downloadSingleEntry(
        _ entry: SFTPDirectoryEntry,
        toExactLocalURL destinationURL: URL,
        completion: ((Result<Void, Error>) -> Void)? = nil
    ) {
        if isDemo {
            let size = entry.size ?? 2_048
            do {
                if entry.navigatesAsDirectory {
                    try writeDemoDirectoryRecursive(remotePath: entry.path, localURL: destinationURL)
                } else {
                    try FileManager.default.createDirectory(at: destinationURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                    let payload = demoData(for: entry)
                    try payload.write(to: destinationURL, options: .atomic)
                }
                transfers.insert(TransferItem(
                    id: UUID(),
                    name: entry.name,
                    direction: .download,
                    remotePath: entry.path,
                    localURL: destinationURL,
                    transferredBytes: size,
                    totalBytes: size,
                    speedBytesPerSecond: 0,
                    state: .completed(localURL: destinationURL),
                    startedAt: Date()
                ), at: 0)
                statusMessage = "DEMO · 已下载至 \(destinationURL.lastPathComponent)"
                completion?(.success(()))
            } catch {
                errorMessage = "本地写入失败：\(error.localizedDescription)"
                completion?(.failure(error))
            }
            return
        }

        guard status == .connected, client != nil else {
            let err = SFTPError.disconnected
            errorMessage = "SFTP 尚未连接。"
            completion?(.failure(err))
            return
        }

        let itemID = UUID()
        let item = TransferItem(
            id: itemID,
            name: entry.name,
            direction: .download,
            remotePath: entry.path,
            localURL: destinationURL,
            transferredBytes: 0,
            totalBytes: entry.size,
            speedBytesPerSecond: 0,
            state: .queued,
            startedAt: Date()
        )
        transfers.insert(item, at: 0)
        trimTransfersIfNeeded()

        enqueueTransferJob(id: itemID, onFinish: completion) { [weak self] in
            Task { [weak self] in
                guard let self, let activeClient = self.client else {
                    await MainActor.run { [weak self] in
                        self?.finishTransfer(id: itemID, state: .failed("SFTP 连接已断开。"), error: SFTPError.disconnected)
                    }
                    return
                }
                let throttler = TransferProgressThrottler()
                do {
                    if entry.navigatesAsDirectory {
                        try await activeClient.downloadDirectory(remotePath: entry.path, localDirectoryURL: destinationURL) { [weak self] current, total in
                            guard let sample = throttler.record(transferred: current, total: total) else { return }
                            Task { @MainActor [weak self] in
                                self?.updateTransferProgress(id: itemID, transferred: sample.bytes, total: sample.total, speed: sample.speed)
                            }
                        }
                    } else {
                        try await activeClient.downloadFile(remotePath: entry.path, expectedSize: entry.size, localURL: destinationURL) { [weak self] current, total in
                            guard let sample = throttler.record(transferred: current, total: total) else { return }
                            Task { @MainActor [weak self] in
                                self?.updateTransferProgress(id: itemID, transferred: sample.bytes, total: sample.total, speed: sample.speed)
                            }
                        }
                    }
                    await MainActor.run { [weak self] in
                        guard let self else { return }
                        self.finishTransfer(id: itemID, state: .completed(localURL: destinationURL), error: nil)
                        self.statusMessage = "已下载：\(entry.name)"
                    }
                } catch {
                    await MainActor.run { [weak self] in
                        self?.handleTransferTaskError(id: itemID, error: error)
                    }
                }
            }
        }
    }

    private func enqueueTransferJob(
        id: UUID,
        onFinish: ((Result<Void, Error>) -> Void)?,
        execute: @escaping @MainActor () -> Task<Void, Never>
    ) {
        queuedTransferJobs.append(QueuedTransferJob(id: id, execute: execute, onFinish: onFinish))
        syncSystemSleepAssertion()
        pumpTransferQueue()
    }

    private func pumpTransferQueue() {
        while runningTransferTasks.count < Self.maxConcurrentTransfers, !queuedTransferJobs.isEmpty {
            let nextJob = queuedTransferJobs.removeFirst()
            guard let idx = transfers.firstIndex(where: { $0.id == nextJob.id }),
                  transfers[idx].state == .queued else {
                nextJob.onFinish?(.failure(SFTPError.cancelled))
                continue
            }
            transfers[idx].state = .running
            if let cb = nextJob.onFinish {
                runningTransferCallbacks[nextJob.id] = cb
            }
            runningTransferTasks[nextJob.id] = nextJob.execute()
        }
        syncSystemSleepAssertion()
    }

    private func handleTransferTaskError(id: UUID, error: Error) {
        if case SFTPError.cancelled = error {
            finishTransfer(id: id, state: .cancelled, error: SFTPError.cancelled)
        } else if error is CancellationError {
            finishTransfer(id: id, state: .cancelled, error: SFTPError.cancelled)
        } else {
            let clean = SSHOutputSanitizer.clean(error.localizedDescription)
            finishTransfer(id: id, state: .failed(clean), error: error)
            errorMessage = clean
        }
    }

    func cancelTransfer(_ id: UUID) {
        if let qIdx = queuedTransferJobs.firstIndex(where: { $0.id == id }) {
            let removed = queuedTransferJobs.remove(at: qIdx)
            removed.onFinish?(.failure(SFTPError.cancelled))
        }
        runningTransferTasks[id]?.cancel()
        runningTransferTasks.removeValue(forKey: id)
        if let cb = runningTransferCallbacks.removeValue(forKey: id) {
            cb(.failure(SFTPError.cancelled))
        }
        if let idx = transfers.firstIndex(where: { $0.id == id }) {
            transfers[idx].speedBytesPerSecond = 0
            transfers[idx].state = .cancelled
        }
        pumpTransferQueue()
        syncSystemSleepAssertion()
    }

    func clearFinishedTransfers() {
        transfers.removeAll { !$0.isActive }
        syncSystemSleepAssertion()
    }

    private func writeDemoDirectoryRecursive(remotePath: String, localURL: URL) throws {
        try FileManager.default.createDirectory(at: localURL, withIntermediateDirectories: true)
        for child in demoFileSystem[remotePath] ?? [] {
            let childLocal = localURL.appendingPathComponent(child.name, isDirectory: child.navigatesAsDirectory)
            if child.navigatesAsDirectory {
                try writeDemoDirectoryRecursive(remotePath: child.path, localURL: childLocal)
            } else {
                try demoData(for: child).write(to: childLocal, options: .atomic)
            }
        }
    }

    func revealInFinder(_ url: URL) {
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    private func updateTransferProgress(id: UUID, transferred: UInt64, total: UInt64?, speed: Double) {
        guard let idx = transfers.firstIndex(where: { $0.id == id }), transfers[idx].isRunning else { return }
        transfers[idx].transferredBytes = transferred
        if let total { transfers[idx].totalBytes = total }
        transfers[idx].speedBytesPerSecond = speed
    }

    private func finishTransfer(id: UUID, state: TransferItem.State, error: Error?) {
        runningTransferTasks.removeValue(forKey: id)
        let callback = runningTransferCallbacks.removeValue(forKey: id)
        if let idx = transfers.firstIndex(where: { $0.id == id }) {
            if case .completed = state, let total = transfers[idx].totalBytes {
                transfers[idx].transferredBytes = max(transfers[idx].transferredBytes, total)
            }
            transfers[idx].speedBytesPerSecond = 0
            transfers[idx].state = state
        }
        if let error {
            callback?(.failure(error))
        } else {
            callback?(.success(()))
        }
        pumpTransferQueue()
        syncSystemSleepAssertion()
    }

    private func trimTransfersIfNeeded() {
        guard transfers.count > 60 else { return }
        while transfers.count > 60, let lastFinished = transfers.lastIndex(where: { !$0.isActive }) {
            transfers.remove(at: lastFinished)
        }
    }

    // MARK: - System Sleep Prevention, Quick Look & External Local Editor

    private func syncSystemSleepAssertion() {
        let hasTransport = (client != nil) || (activeTestingExternalSyncTransport != nil)
        let shouldPrevent = !isDemo && hasTransport && (
            !runningTransferTasks.isEmpty
            || !queuedTransferJobs.isEmpty
            || transfers.contains(where: \.isActive)
            || activeExternalUploadCount > 0
        )
        isPreventingSystemSleep = sleepAssertion.setActive(shouldPrevent)
    }

    private func releaseSystemSleepAssertion() {
        isPreventingSystemSleep = sleepAssertion.setActive(false)
    }

    func attachConnectedClientForTesting(_ testClient: SSHSFTPClient, currentDirectory: String = "/") async {
        stopClientOnly()
        client = testClient
        status = .connected
        hasInitializedPath = true
        await loadDirectoryInternal(path: currentDirectory, recordHistory: false)
    }

    func attachTestingExternalSyncTransport(
        _ testTransport: any SFTPExternalSyncTransport,
        currentDirectory: String = "/"
    ) {
        stopClientOnly()
        activeTestingExternalSyncTransport = testTransport
        status = testTransport.isConnected ? .connected : .idle
        currentPath = SFTPPath.normalize(currentDirectory)
        hasInitializedPath = true
    }

    var isQuickLookVisible: Bool {
        quickLookController.isPanelVisible
    }

    func toggleQuickLook(for entry: SFTPDirectoryEntry, presentPanel: Bool = true) {
        guard !entry.navigatesAsDirectory else { return }
        if presentPanel && quickLookController.shouldCloseOnToggle(for: entry) {
            quickLookController.closePanel()
            return
        }
        Task { @MainActor [weak self] in
            _ = await self?.previewInQuickLook(entry, presentPanel: presentPanel)
        }
    }

    @discardableResult
    func previewInQuickLook(_ entry: SFTPDirectoryEntry, presentPanel: Bool = true) async -> URL? {
        guard !entry.navigatesAsDirectory else { return nil }
        if let knownSize = entry.size, knownSize > SFTPQuickLookController.maxQuickLookBytes {
            errorMessage = SFTPQuickLookController.fileTooLargeMessage
            return nil
        }
        if !isDemo {
            guard status == .connected, client != nil else {
                errorMessage = "SFTP 尚未连接。"
                return nil
            }
        }
        errorMessage = ""
        let previousStatus = statusMessage
        if !isDemo {
            statusMessage = "正在准备预览：\(entry.name)…"
        }
        let staged = await quickLookController.beginPreviewRequest(
            for: entry,
            displayTitle: "\(entry.name) — \(server.displayName)",
            presentPanel: presentPanel,
            downloader: { [weak self] target, localURL in
                guard let self else { throw SFTPError.cancelled }
                try await self.downloadFileForStaging(
                    target,
                    to: localURL,
                    maxBytes: SFTPQuickLookController.maxQuickLookBytes,
                    oversizeError: SFTPStagingSecurityError.fileTooLargeForQuickLook(SFTPQuickLookController.maxQuickLookBytes)
                )
            },
            onError: { [weak self] error in
                guard let self else { return }
                self.statusMessage = previousStatus
                self.errorMessage = SSHOutputSanitizer.clean(error.localizedDescription)
            }
        )
        if staged != nil {
            statusMessage = "快速预览：\(entry.name)"
        }
        return staged
    }

    func updateQuickLookIfVisible(for entry: SFTPDirectoryEntry) {
        guard quickLookController.isPanelVisible,
              !entry.navigatesAsDirectory,
              quickLookController.currentPreviewRemotePath != entry.path else {
            return
        }
        Task { @MainActor [weak self] in
            _ = await self?.previewInQuickLook(entry, presentPanel: true)
        }
    }

    func closeQuickLook() {
        quickLookController.closePanel()
    }

    private func handleQuickLookPanelKeyCode(_ keyCode: UInt16) -> Bool {
        switch keyCode {
        case 126: // Up arrow
            stepSelectionInSession(by: -1)
            if let next = selectedRegularEntryForQuickLook {
                updateQuickLookIfVisible(for: next)
            }
            return true
        case 125: // Down arrow
            stepSelectionInSession(by: 1)
            if let next = selectedRegularEntryForQuickLook {
                updateQuickLookIfVisible(for: next)
            }
            return true
        default:
            return false
        }
    }

    private var selectedRegularEntryForQuickLook: SFTPDirectoryEntry? {
        filteredEntries.first { selectedPaths.contains($0.path) && !$0.navigatesAsDirectory }
    }

    private func stepSelectionInSession(by delta: Int) {
        let list = filteredEntries
        guard !list.isEmpty else { return }
        if let current = list.first(where: { selectedPaths.contains($0.path) }),
           let idx = list.firstIndex(where: { $0.path == current.path }) {
            let nextIdx = min(max(0, idx + delta), list.count - 1)
            selectedPaths = [list[nextIdx].path]
        } else {
            selectedPaths = [list[delta >= 0 ? 0 : list.count - 1].path]
        }
    }

    @discardableResult
    func openInExternalEditor(
        _ entry: SFTPDirectoryEntry,
        applicationURL: URL? = nil,
        launchApplication: Bool = true
    ) async -> ExternalEditItem? {
        guard !entry.navigatesAsDirectory else { return nil }
        if let knownSize = entry.size, knownSize > SFTPExternalEditManager.maxExternalEditBytes {
            errorMessage = SFTPExternalEditManager.fileTooLargeMessage
            return nil
        }
        if !isDemo {
            guard status == .connected, (client != nil || activeTestingExternalSyncTransport != nil) else {
                errorMessage = "SFTP 尚未连接。"
                return nil
            }
        }
        errorMessage = ""
        statusMessage = "正在拉取文件至本机编辑器：\(entry.name)…"
        do {
            let item = try await externalEditManager.startStreamingExternalEdit(
                for: entry,
                applicationURL: applicationURL,
                launchApplication: launchApplication,
                downloader: { [weak self] target, localURL in
                    guard let self else { throw SFTPError.cancelled }
                    try await self.downloadFileForStaging(
                        target,
                        to: localURL,
                        maxBytes: SFTPExternalEditManager.maxExternalEditBytes,
                        oversizeError: SFTPStagingSecurityError.fileTooLargeForExternalEdit(SFTPExternalEditManager.maxExternalEditBytes)
                    )
                },
                fileUploader: { [weak self] target, localURL, byteCount in
                    guard let self else { throw SFTPError.cancelled }
                    try await self.uploadExternallyEditedFile(target, localURL: localURL, byteCount: byteCount)
                }
            )
            statusMessage = "已用本机应用打开（保存自动回传）：\(entry.name)"
            return item
        } catch {
            statusMessage = ""
            errorMessage = SSHOutputSanitizer.clean(error.localizedDescription)
            return nil
        }
    }

    func promptOpenWithApplicationAndEdit(_ entry: SFTPDirectoryEntry, in window: NSWindow?) {
        guard !entry.navigatesAsDirectory else { return }
        NSApp.activate(ignoringOtherApps: true)
        let panel = NSOpenPanel()
        panel.directoryURL = URL(fileURLWithPath: "/Applications", isDirectory: true)
        panel.allowedContentTypes = [.applicationBundle, .application]
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.title = "选择本机应用打开编辑"
        panel.message = "打开「\(entry.name)」，保存后将自动回传至 \(entry.path)"
        panel.prompt = "打开编辑"
        panel.level = .modalPanel
        panel.begin { [weak self] response in
            guard response == .OK, let appURL = panel.url else { return }
            Task { @MainActor [weak self] in
                _ = await self?.openInExternalEditor(entry, applicationURL: appURL)
            }
        }
    }

    func stopExternalEdit(_ id: UUID) {
        let name = activeExternalEdits.first(where: { $0.id == id })?.fileName
        externalEditManager.stopWatching(id)
        if let name {
            statusMessage = "已停止自动回传监听：\(name)"
        }
    }

    func stopAllExternalEdits() {
        guard !activeExternalEdits.isEmpty else { return }
        externalEditManager.stopAll()
        statusMessage = "已停止全部外部编辑监听"
    }

    private func downloadFileForStaging(
        _ entry: SFTPDirectoryEntry,
        to destinationURL: URL,
        maxBytes: UInt64,
        oversizeError: Error
    ) async throws {
        if isDemo {
            let payload = demoData(for: entry)
            if UInt64(payload.count) > maxBytes {
                throw oversizeError
            }
            try FileManager.default.createDirectory(
                at: destinationURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try payload.write(to: destinationURL, options: .atomic)
            return
        }

        if let testTransport = activeTestingExternalSyncTransport {
            guard status == .connected, testTransport.isConnected else {
                throw SFTPError.disconnected
            }
            if let knownSize = entry.size, knownSize > maxBytes {
                throw oversizeError
            }
            activeExternalUploadCount += 1
            syncSystemSleepAssertion()
            defer {
                activeExternalUploadCount = max(0, activeExternalUploadCount - 1)
                syncSystemSleepAssertion()
            }
            try await testTransport.downloadExternallyEdited(
                remotePath: entry.path,
                expectedSize: entry.size,
                localURL: destinationURL
            )
            return
        }

        guard status == .connected, let activeClient = client, activeClient.isConnected else {
            throw SFTPError.disconnected
        }

        var resolvedExpectedSize = entry.size
        if resolvedExpectedSize == nil,
           let attrs = try? await activeClient.stat(entry.path, followSymlinks: true) {
            resolvedExpectedSize = attrs.size
        }
        if let resolvedExpectedSize, resolvedExpectedSize > maxBytes {
            throw oversizeError
        }

        activeExternalUploadCount += 1
        syncSystemSleepAssertion()
        defer {
            activeExternalUploadCount = max(0, activeExternalUploadCount - 1)
            syncSystemSleepAssertion()
        }

        let downloadTask = Task {
            try await activeClient.downloadFile(
                remotePath: entry.path,
                expectedSize: resolvedExpectedSize,
                localURL: destinationURL
            ) { transferred, total in
                if transferred > maxBytes || (total ?? 0) > maxBytes {
                    withUnsafeCurrentTask { $0?.cancel() }
                }
            }
        }
        do {
            try await downloadTask.value
        } catch SFTPError.cancelled where !Task.isCancelled {
            throw oversizeError
        }
    }

    private func ensureConnectedClientForExternalSync() async throws -> SSHSFTPClient {
        if status == .connected, let activeClient = client, activeClient.isConnected {
            return activeClient
        }
        guard !isDemo, status != .unsupported else {
            throw SFTPError.disconnected
        }
        if status != .connecting {
            start()
        }
        await connectTask?.value
        try Task.checkCancellation()
        guard status == .connected, let activeClient = client, activeClient.isConnected else {
            throw SFTPError.disconnected
        }
        return activeClient
    }

    private func ensureExternalSyncTransport() async throws -> any SFTPExternalSyncTransport {
        if let overrideConnect = externalSyncTransportConnectOverride {
            if status == .connected,
               let active = activeTestingExternalSyncTransport,
               active.isConnected {
                return active
            }
            guard !isDemo, status != .unsupported else {
                throw SFTPError.disconnected
            }
            stopClientOnly()
            status = .connecting
            do {
                let connected = try await overrideConnect()
                try Task.checkCancellation()
                guard connected.isConnected else {
                    status = .failed
                    throw SFTPError.disconnected
                }
                activeTestingExternalSyncTransport = connected
                status = .connected
                return connected
            } catch {
                activeTestingExternalSyncTransport?.close()
                activeTestingExternalSyncTransport = nil
                status = .failed
                throw error
            }
        }
        let activeClient = try await ensureConnectedClientForExternalSync()
        return LiveSFTPExternalSyncTransport(client: activeClient)
    }

    private static func isDisconnectedUploadFailure(_ error: Error, transportIsConnected: Bool) -> Bool {
        if error is CancellationError { return false }
        if case SFTPError.cancelled = error { return false }
        if !transportIsConnected { return true }
        if case SFTPError.disconnected = error { return true }
        return false
    }

    func uploadExternallyEditedFile(
        _ entry: SFTPDirectoryEntry,
        localURL: URL,
        byteCount: UInt64
    ) async throws {
        let parentDir = SFTPPath.parent(of: entry.path)

        if isDemo {
            let localPath = localURL.path
            let maxBytes = SFTPExternalEditManager.maxExternalEditBytes
            let data = try await Task.detached(priority: .utility) {
                try SFTPExternalEditFileInspector.readVerifiedData(at: localPath, maxBytes: maxBytes)
            }.value
            let actualByteCount = UInt64(data.count)
            demoBinaryContents[entry.path] = data
            if let decoded = String(data: data, encoding: .utf8) {
                demoTextContents[entry.path] = decoded
            } else {
                demoTextContents.removeValue(forKey: entry.path)
            }
            if var list = demoFileSystem[parentDir],
               let idx = list.firstIndex(where: { $0.path == entry.path }) {
                list[idx] = SFTPDirectoryEntry(
                    name: entry.name,
                    path: entry.path,
                    kind: entry.kind,
                    targetIsDirectory: entry.targetIsDirectory,
                    size: actualByteCount,
                    permissions: entry.permissions,
                    modifiedAt: Date()
                )
                demoFileSystem[parentDir] = list
                if SFTPPath.normalize(currentPath) == parentDir {
                    entries = list
                }
            }
            errorMessage = ""
            statusMessage = "已自动回传远端：\(entry.name)"
            return
        }

        activeExternalUploadCount += 1
        syncSystemSleepAssertion()
        defer {
            activeExternalUploadCount = max(0, activeExternalUploadCount - 1)
            syncSystemSleepAssertion()
        }

        var transport = try await ensureExternalSyncTransport()
        syncSystemSleepAssertion()
        do {
            try await transport.uploadExternallyEdited(localURL: localURL, remotePath: entry.path)
        } catch {
            guard Self.isDisconnectedUploadFailure(error, transportIsConnected: transport.isConnected) else {
                throw error
            }
            stopClientOnly()
            if status == .connected {
                status = .idle
            }
            transport = try await ensureExternalSyncTransport()
            syncSystemSleepAssertion()
            try await transport.uploadExternallyEdited(localURL: localURL, remotePath: entry.path)
        }

        if let perms = entry.permissions {
            try? await transport.applyPermissions(perms & 0o7777, remotePath: entry.path)
        }
        if SFTPPath.normalize(currentPath) == parentDir, client != nil {
            await loadDirectoryInternal(path: currentPath, recordHistory: false)
        }
        errorMessage = ""
        statusMessage = "已自动回传远端：\(entry.name)"
    }

    private func demoData(for entry: SFTPDirectoryEntry) -> Data {
        if let raw = demoBinaryContents[entry.path] {
            return raw
        }
        let sample = demoTextContents[entry.path] ?? "# SSH Mon DEMO file: \(entry.path)\n"
        return Data(sample.utf8)
    }

    // MARK: - Demo Mock Filesystem

    private func seedDemoFileSystem() {
        let now = Date()
        demoTextContents = [
            "/home/deploy/docker-compose.yml": """
            services:
              api:
                image: ghcr.io/acme/api:2026.11
                restart: always
                ports:
                  - "8080:8080"
                env_file: ./app/.env.production
              redis:
                image: redis:7-alpine
            """,
            "/home/deploy/deploy.sh": """
            #!/usr/bin/env bash
            set -euo pipefail
            cd /home/deploy
            docker compose pull && docker compose up -d
            """,
            "/home/deploy/app/.env.production": """
            NODE_ENV=production
            PORT=8080
            LOG_LEVEL=info
            """,
            "/home/deploy/app/config.yaml": """
            server:
              listen: 0.0.0.0:8080
              workers: 4
            """,
            "/etc/nginx/nginx.conf": """
            worker_processes auto;
            events { worker_connections 4096; }
            http {
                sendfile on;
                keepalive_timeout 65;
            }
            """,
            "/srv/app/README.md": """
            # Production Release Bundle
            Managed via SSH Mon SFTP Workspace.
            """
        ]
        demoFileSystem = [
            "/": [
                SFTPDirectoryEntry(name: "etc", path: "/etc", kind: .directory, targetIsDirectory: true, permissions: 0o040755, modifiedAt: now.addingTimeInterval(-86_400 * 10)),
                SFTPDirectoryEntry(name: "home", path: "/home", kind: .directory, targetIsDirectory: true, permissions: 0o040755, modifiedAt: now.addingTimeInterval(-86_400 * 30)),
                SFTPDirectoryEntry(name: "srv", path: "/srv", kind: .directory, targetIsDirectory: true, permissions: 0o040755, modifiedAt: now.addingTimeInterval(-86_400 * 5)),
                SFTPDirectoryEntry(name: "var", path: "/var", kind: .directory, targetIsDirectory: true, permissions: 0o040755, modifiedAt: now.addingTimeInterval(-3_600))
            ],
            "/home": [
                SFTPDirectoryEntry(name: "deploy", path: "/home/deploy", kind: .directory, targetIsDirectory: true, permissions: 0o040750, modifiedAt: now.addingTimeInterval(-600))
            ],
            "/home/deploy": [
                SFTPDirectoryEntry(name: ".bashrc", path: "/home/deploy/.bashrc", kind: .regularFile, size: 3_771, permissions: 0o100644, modifiedAt: now.addingTimeInterval(-86_400 * 14)),
                SFTPDirectoryEntry(name: ".ssh", path: "/home/deploy/.ssh", kind: .directory, targetIsDirectory: true, permissions: 0o040700, modifiedAt: now.addingTimeInterval(-86_400 * 20)),
                SFTPDirectoryEntry(name: "app", path: "/home/deploy/app", kind: .directory, targetIsDirectory: true, permissions: 0o040755, modifiedAt: now.addingTimeInterval(-120)),
                SFTPDirectoryEntry(name: "backups", path: "/home/deploy/backups", kind: .directory, targetIsDirectory: true, permissions: 0o040755, modifiedAt: now.addingTimeInterval(-7_200)),
                SFTPDirectoryEntry(name: "docker-compose.yml", path: "/home/deploy/docker-compose.yml", kind: .regularFile, size: 2_480, permissions: 0o100644, modifiedAt: now.addingTimeInterval(-1_800)),
                SFTPDirectoryEntry(name: "deploy.sh", path: "/home/deploy/deploy.sh", kind: .regularFile, size: 1_190, permissions: 0o100755, modifiedAt: now.addingTimeInterval(-5_400))
            ],
            "/home/deploy/app": [
                SFTPDirectoryEntry(name: ".env.production", path: "/home/deploy/app/.env.production", kind: .regularFile, size: 612, permissions: 0o100600, modifiedAt: now.addingTimeInterval(-3_200)),
                SFTPDirectoryEntry(name: "config.yaml", path: "/home/deploy/app/config.yaml", kind: .regularFile, size: 4_096, permissions: 0o100644, modifiedAt: now.addingTimeInterval(-300)),
                SFTPDirectoryEntry(name: "server.bin", path: "/home/deploy/app/server.bin", kind: .regularFile, size: 28_451_840, permissions: 0o100755, modifiedAt: now.addingTimeInterval(-120))
            ],
            "/home/deploy/backups": [
                SFTPDirectoryEntry(name: "postgres-2026-11.sql.gz", path: "/home/deploy/backups/postgres-2026-11.sql.gz", kind: .regularFile, size: 142_606_336, permissions: 0o100640, modifiedAt: now.addingTimeInterval(-7_200))
            ],
            "/home/deploy/.ssh": [
                SFTPDirectoryEntry(name: "authorized_keys", path: "/home/deploy/.ssh/authorized_keys", kind: .regularFile, size: 742, permissions: 0o100600, modifiedAt: now.addingTimeInterval(-86_400 * 20))
            ],
            "/srv": [
                SFTPDirectoryEntry(name: "app", path: "/srv/app", kind: .symlink, targetIsDirectory: true, permissions: 0o120777, modifiedAt: now.addingTimeInterval(-86_400))
            ],
            "/srv/app": [
                SFTPDirectoryEntry(name: "release.tar.gz", path: "/srv/app/release.tar.gz", kind: .regularFile, size: 19_415_040, permissions: 0o100644, modifiedAt: now.addingTimeInterval(-900)),
                SFTPDirectoryEntry(name: "README.md", path: "/srv/app/README.md", kind: .regularFile, size: 1_824, permissions: 0o100644, modifiedAt: now.addingTimeInterval(-3_600))
            ],
            "/etc": [
                SFTPDirectoryEntry(name: "nginx", path: "/etc/nginx", kind: .directory, targetIsDirectory: true, permissions: 0o040755, modifiedAt: now.addingTimeInterval(-86_400 * 5))
            ],
            "/etc/nginx": [
                SFTPDirectoryEntry(name: "nginx.conf", path: "/etc/nginx/nginx.conf", kind: .regularFile, size: 2_912, permissions: 0o100644, modifiedAt: now.addingTimeInterval(-86_400 * 2))
            ],
            "/var": [
                SFTPDirectoryEntry(name: "log", path: "/var/log", kind: .directory, targetIsDirectory: true, permissions: 0o040755, modifiedAt: now.addingTimeInterval(-60))
            ],
            "/var/log": [
                SFTPDirectoryEntry(name: "syslog", path: "/var/log/syslog", kind: .regularFile, size: 1_548_288, permissions: 0o100640, modifiedAt: now.addingTimeInterval(-30)),
                SFTPDirectoryEntry(name: "nginx", path: "/var/log/nginx", kind: .directory, targetIsDirectory: true, permissions: 0o040755, modifiedAt: now.addingTimeInterval(-90))
            ],
            "/var/log/nginx": [
                SFTPDirectoryEntry(name: "access.log", path: "/var/log/nginx/access.log", kind: .regularFile, size: 8_912_400, permissions: 0o100640, modifiedAt: now.addingTimeInterval(-15)),
                SFTPDirectoryEntry(name: "error.log", path: "/var/log/nginx/error.log", kind: .regularFile, size: 42_180, permissions: 0o100640, modifiedAt: now.addingTimeInterval(-420))
            ]
        ]
    }
}

/// Throttles high-frequency chunk progress callbacks (~80 ms cadence) and computes
/// an exponentially smoothed transfer rate so gigabit SFTP streams do not flood `@MainActor`.
final class TransferProgressThrottler: @unchecked Sendable {
    struct Sample: Sendable {
        let bytes: UInt64
        let total: UInt64?
        let speed: Double
    }

    private let lock = NSLock()
    private let minInterval: TimeInterval
    private var startedAt: TimeInterval
    private var lastEmitAt: TimeInterval = 0
    private var lastEmitBytes: UInt64 = 0
    private var smoothedSpeed: Double = 0

    init(minInterval: TimeInterval = 0.08) {
        self.minInterval = minInterval
        self.startedAt = ProcessInfo.processInfo.systemUptime
    }

    func record(transferred: UInt64, total: UInt64?) -> Sample? {
        let now = ProcessInfo.processInfo.systemUptime
        return lock.withLock {
            let isComplete = total.map { $0 > 0 && transferred >= $0 } ?? false
            let dt = now - lastEmitAt
            guard lastEmitAt == 0 || dt >= minInterval || isComplete else {
                return nil
            }
            let instantSpeed: Double
            if lastEmitAt > 0, dt > 0.005, transferred >= lastEmitBytes {
                instantSpeed = Double(transferred - lastEmitBytes) / dt
            } else {
                let totalElapsed = max(0.02, now - startedAt)
                instantSpeed = Double(transferred) / totalElapsed
            }
            if smoothedSpeed <= 0 {
                smoothedSpeed = instantSpeed
            } else {
                smoothedSpeed = smoothedSpeed * 0.65 + instantSpeed * 0.35
            }
            lastEmitAt = now
            lastEmitBytes = transferred
            return Sample(bytes: transferred, total: total, speed: smoothedSpeed)
        }
    }
}
