import AppKit
import Combine
import Foundation
import SSHMonCore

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

    struct TransferItem: Identifiable, Equatable {
        enum Direction: String, Equatable {
            case upload
            case download
        }

        enum State: Equatable {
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

        var progressFraction: Double? {
            guard let totalBytes, totalBytes > 0 else { return nil }
            return min(1.0, max(0.0, Double(transferredBytes) / Double(totalBytes)))
        }
    }

    private static let showHiddenKey = "sftp.show-hidden.v1"

    let id: UUID
    let server: ServerDefinition
    let isDemo: Bool
    private let presenter: AuthenticationPresenter
    private let jumpHost: SSHJumpChannel?
    private let useSavedCredentials: () -> Bool
    private let netdURLProvider: () -> URL?
    private let meshControlSocketProvider: () -> String?
    private let ensureMeshDaemonReady: () async -> Bool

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
    @Published var autoFollowTerminal = false
    @Published private(set) var transfers: [TransferItem] = []

    var isPresented = false
    var didConnect: (() -> Void)?
    var activeTerminalProvider: (() -> SSHTerminalSession?)?
    var openTerminalAction: (() -> Void)?

    private let authenticationScope = UUID()
    private var client: SSHSFTPClient?
    private var connectTask: Task<Void, Never>?
    private var directoryTask: Task<Void, Never>?
    private var transferTasks: [UUID: Task<Void, Never>] = [:]
    private var generation = UUID()
    private var hasInitializedPath = false
    private var backHistory: [String] = []
    private var demoFileSystem: [String: [SFTPDirectoryEntry]] = [:]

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
        ensureMeshDaemonReady: @escaping () async -> Bool = { true }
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
        self.showHiddenFiles = isDemo ? false : UserDefaults.standard.bool(forKey: Self.showHiddenKey)
        if isDemo {
            seedDemoFileSystem()
        }
    }

    var statusText: String {
        switch status {
        case .idle: return "未连接"
        case .preview: return "DEMO · 示例目录"
        case .connecting: return "正在连接…"
        case .connected: return isPeerDirect ? "直连 SFTP 已连接" : "SFTP 已连接"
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
            return
        }
        if status == .idle || (status == .connected && client?.isConnected != true) {
            start()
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
                    connectedClient = try await SSHSFTPClient.connectPeerDirect(
                        peerNodeID: peerNodeID,
                        netdURL: netdURL,
                        controlSocket: controlSocket
                    )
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
                    let presenter = self.presenter
                    let scope = self.authenticationScope
                    let allowSaved = self.useSavedCredentials()
                    var configuration = self.server.sshConfiguration(
                        useSavedCredentials: allowSaved,
                        jumpHost: self.jumpHost,
                        netdURL: resolvedNetdURL,
                        meshControlSocket: resolvedControlSocket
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
                self.status = .connected
                self.didConnect?()
                self.statusMessage = warning ? "已连接（凭据未能保存到钥匙串）" : ""

                let targetRaw = initialDirectory ?? (self.hasInitializedPath ? self.currentPath : ".")
                let resolvedPath = (try? await connectedClient.realPath(targetRaw)) ?? SFTPPath.normalize(targetRaw == "." ? "/" : targetRaw)
                guard !Task.isCancelled, self.generation == currentGen else { return }
                self.hasInitializedPath = true
                await self.loadDirectoryInternal(path: resolvedPath, recordHistory: false)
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
        for task in transferTasks.values { task.cancel() }
        transferTasks.removeAll()
        for idx in transfers.indices where transfers[idx].isRunning {
            transfers[idx].state = .cancelled
        }
        stopClientOnly()
        if !isDemo { status = .idle }
    }

    private func stopClientOnly() {
        generation = UUID()
        connectTask?.cancel(); connectTask = nil
        directoryTask?.cancel(); directoryTask = nil
        presenter.cancel(hostID: authenticationScope)
        client?.close(); client = nil
        isLoadingDirectory = false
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
                // Dynamically synthesize an empty directory if navigating to an arbitrary path in Demo mode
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
        directoryTask = Task { [weak self] in
            await self?.loadDirectoryInternal(path: normalized, recordHistory: recordHistory)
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
        directoryTask = Task { [weak self] in
            await self?.loadDirectoryInternal(path: path, recordHistory: false)
        }
    }

    func followTerminalPath() {
        Task { @MainActor [weak self] in
            guard let self else { return }
            guard let terminal = self.activeTerminalProvider?() else {
                self.errorMessage = "尚未开启此服务器的 SSH 终端，无法获取终端当前目录。"
                return
            }
            if !terminal.isDemo && terminal.status != .connected && terminal.fullRemoteDirectory.isEmpty {
                self.errorMessage = "SSH 终端尚未连接，请先连接终端后再同步目录。"
                return
            }
            let previousStatus = self.statusMessage
            self.statusMessage = "正在读取终端路径…"
            guard let directory = await terminal.resolveCurrentRemoteDirectory(), !directory.isEmpty else {
                self.statusMessage = previousStatus
                self.errorMessage = "暂时无法读取终端当前路径。"
                return
            }
            self.errorMessage = ""
            self.statusMessage = "已同步终端路径：\(directory)"
            self.navigate(to: directory)
        }
    }

    func handleTerminalDirectoryChanged(_ path: String) {
        guard autoFollowTerminal, isPresented, !path.isEmpty else { return }
        let normalized = SFTPPath.normalize(path)
        guard normalized != currentPath else { return }
        statusMessage = "自动跟随：\(normalized)"
        navigate(to: normalized)
    }

    private func loadDirectoryInternal(path: String, recordHistory: Bool) async {
        guard let activeClient = client else { return }
        isLoadingDirectory = true
        errorMessage = ""
        do {
            let resolved = (try? await activeClient.realPath(path)) ?? SFTPPath.normalize(path)
            let listed = try await activeClient.listDirectory(resolved)
            guard !Task.isCancelled else { isLoadingDirectory = false; return }
            if recordHistory && currentPath != resolved && hasInitializedPath {
                backHistory.append(currentPath)
                if backHistory.count > 32 { backHistory.removeFirst() }
            }
            currentPath = resolved
            hasInitializedPath = true
            entries = listed
            selectedPaths.formIntersection(Set(listed.map(\.path)))
            isLoadingDirectory = false
        } catch {
            guard !Task.isCancelled else { isLoadingDirectory = false; return }
            isLoadingDirectory = false
            if case SFTPError.disconnected = error {
                status = .failed
            }
            errorMessage = SSHOutputSanitizer.clean(error.localizedDescription)
        }
    }

    // MARK: - File Management Actions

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

    func deleteEntries(_ targets: [SFTPDirectoryEntry]) async -> Bool {
        guard !targets.isEmpty else { return true }
        if isDemo {
            let removedSet = Set(targets.map(\.path))
            var list = demoFileSystem[currentPath] ?? []
            list.removeAll { removedSet.contains($0.path) }
            demoFileSystem[currentPath] = list
            for item in targets where item.kind == .directory {
                demoFileSystem.removeValue(forKey: item.path)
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

    // MARK: - Upload & Download Queue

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
                self?.uploadURLs(urls, destinationDirectory: targetDir)
            }
        }
    }

    func uploadURLs(_ urls: [URL], destinationDirectory: String? = nil) {
        let remoteDir = SFTPPath.normalize(destinationDirectory ?? currentPath)
        let validURLs = urls.filter { $0.isFileURL }
        guard !validURLs.isEmpty else { return }

        if isDemo {
            for url in validURLs {
                let name = url.lastPathComponent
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
            statusMessage = "DEMO · 已模拟上传 \(validURLs.count) 项至 \(remoteDir)"
            return
        }

        guard status == .connected, let activeClient = client else {
            errorMessage = "请先连接 SFTP 后再拖拽上传文件。"
            return
        }

        for url in validURLs {
            let itemID = UUID()
            let name = url.lastPathComponent
            let remotePath = SFTPPath.join(remoteDir, name)
            let initialTotal = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize).map { UInt64(max(0, $0)) }
            let item = TransferItem(
                id: itemID,
                name: name,
                direction: .upload,
                remotePath: remotePath,
                localURL: url,
                transferredBytes: 0,
                totalBytes: initialTotal,
                speedBytesPerSecond: 0,
                state: .running,
                startedAt: Date()
            )
            transfers.insert(item, at: 0)
            trimTransfersIfNeeded()

            let task = Task { [weak self] in
                let startedTime = ProcessInfo.processInfo.systemUptime
                do {
                    try await activeClient.uploadItem(localURL: url, remoteParentDirectory: remoteDir) { [weak self] current, total in
                        let elapsed = max(0.05, ProcessInfo.processInfo.systemUptime - startedTime)
                        let speed = Double(current) / elapsed
                        Task { @MainActor [weak self] in
                            self?.updateTransferProgress(id: itemID, transferred: current, total: total, speed: speed)
                        }
                    }
                    await MainActor.run { [weak self] in
                        guard let self else { return }
                        self.finishTransfer(id: itemID, state: .completed(localURL: url))
                        self.statusMessage = "上传完成：\(name)"
                        if self.currentPath == remoteDir {
                            self.refresh()
                        }
                    }
                } catch {
                    await MainActor.run { [weak self] in
                        guard let self else { return }
                        if case SFTPError.cancelled = error {
                            self.finishTransfer(id: itemID, state: .cancelled)
                        } else if error is CancellationError {
                            self.finishTransfer(id: itemID, state: .cancelled)
                        } else {
                            let clean = SSHOutputSanitizer.clean(error.localizedDescription)
                            self.finishTransfer(id: itemID, state: .failed(clean))
                            self.errorMessage = clean
                        }
                    }
                }
            }
            transferTasks[itemID] = task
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

    func downloadSingleEntry(_ entry: SFTPDirectoryEntry, toExactLocalURL destinationURL: URL) {
        if isDemo {
            let size = entry.size ?? 2_048
            do {
                if entry.navigatesAsDirectory {
                    try FileManager.default.createDirectory(at: destinationURL, withIntermediateDirectories: true)
                } else {
                    try FileManager.default.createDirectory(at: destinationURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                    let sampleText = "# SSH Mon DEMO downloaded file: \(entry.path)\n"
                    try Data(sampleText.utf8).write(to: destinationURL, options: .atomic)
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
            } catch {
                errorMessage = "本地写入失败：\(error.localizedDescription)"
            }
            return
        }

        guard status == .connected, let activeClient = client else {
            errorMessage = "SFTP 尚未连接。"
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
            state: .running,
            startedAt: Date()
        )
        transfers.insert(item, at: 0)
        trimTransfersIfNeeded()

        let task = Task { [weak self] in
            let startedTime = ProcessInfo.processInfo.systemUptime
            do {
                if entry.navigatesAsDirectory {
                    try await activeClient.downloadDirectory(remotePath: entry.path, localDirectoryURL: destinationURL) { [weak self] current, total in
                        let elapsed = max(0.05, ProcessInfo.processInfo.systemUptime - startedTime)
                        let speed = Double(current) / elapsed
                        Task { @MainActor [weak self] in
                            self?.updateTransferProgress(id: itemID, transferred: current, total: total, speed: speed)
                        }
                    }
                } else {
                    try await activeClient.downloadFile(remotePath: entry.path, expectedSize: entry.size, localURL: destinationURL) { [weak self] current, total in
                        let elapsed = max(0.05, ProcessInfo.processInfo.systemUptime - startedTime)
                        let speed = Double(current) / elapsed
                        Task { @MainActor [weak self] in
                            self?.updateTransferProgress(id: itemID, transferred: current, total: total, speed: speed)
                        }
                    }
                }
                await MainActor.run { [weak self] in
                    guard let self else { return }
                    self.finishTransfer(id: itemID, state: .completed(localURL: destinationURL))
                    self.statusMessage = "已下载：\(entry.name)"
                }
            } catch {
                await MainActor.run { [weak self] in
                    guard let self else { return }
                    if case SFTPError.cancelled = error {
                        self.finishTransfer(id: itemID, state: .cancelled)
                    } else if error is CancellationError {
                        self.finishTransfer(id: itemID, state: .cancelled)
                    } else {
                        let clean = SSHOutputSanitizer.clean(error.localizedDescription)
                        self.finishTransfer(id: itemID, state: .failed(clean))
                        self.errorMessage = clean
                    }
                }
            }
        }
        transferTasks[itemID] = task
    }

    func cancelTransfer(_ id: UUID) {
        transferTasks[id]?.cancel()
        transferTasks.removeValue(forKey: id)
        if let idx = transfers.firstIndex(where: { $0.id == id }) {
            transfers[idx].state = .cancelled
        }
    }

    func clearFinishedTransfers() {
        transfers.removeAll { !$0.isRunning }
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

    private func finishTransfer(id: UUID, state: TransferItem.State) {
        transferTasks.removeValue(forKey: id)
        guard let idx = transfers.firstIndex(where: { $0.id == id }) else { return }
        if case .completed = state, let total = transfers[idx].totalBytes {
            transfers[idx].transferredBytes = max(transfers[idx].transferredBytes, total)
        }
        transfers[idx].speedBytesPerSecond = 0
        transfers[idx].state = state
    }

    private func trimTransfersIfNeeded() {
        guard transfers.count > 40 else { return }
        while transfers.count > 40, let lastFinished = transfers.lastIndex(where: { !$0.isRunning }) {
            transfers.remove(at: lastFinished)
        }
    }

    // MARK: - Demo Mock Filesystem

    private func seedDemoFileSystem() {
        let now = Date()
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
