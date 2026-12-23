import SSHMonShared
import AppKit
import Foundation
import Observation
import SSHMonCore
import SSHMonSSHMac
import UniformTypeIdentifiers

@MainActor
@Observable
final class SSHSFTPSession: Identifiable {
    static let maxConcurrentTransfers = 2
    private let defaults: AirTTYPreferences
    static let showHiddenKey = "sftp.show-hidden.v1"
    static let autoFollowKey = "sftp.auto-follow-terminal.v1"

    let id: UUID
    let sessionKey: SFTPSessionKey
    let server: ServerDefinition
    let isDemo: Bool
    @ObservationIgnored let connectionService: (any ConnectionService)?
    let connectionParameters: Result<(AirTTYConnectionTarget, any AirTTYCredentialSource), any Error>

    var status: Status = .idle
    var sessionSnapshot: AirTTYSessionSnapshot?
    @ObservationIgnored var routeObserver: Task<Void, Never>?

    deinit { routeObserver?.cancel() }
    var currentPath: String = "/"
    var entries: [SFTPDirectoryEntry] = []
    var isLoadingDirectory = false
    var statusMessage = ""
    var errorMessage = ""
    var streamDenial: AirTTYConnError?
    var searchQuery = ""
    var showHiddenFiles: Bool {
        didSet {
            if !isDemo, oldValue != showHiddenFiles {
                defaults.set(showHiddenFiles, forKey: Self.showHiddenKey)
            }
        }
    }
    var sortField: SortField = .name
    var sortAscending = true
    var selectedPaths: Set<String> = []
    var autoFollowTerminal: Bool = false {
        didSet {
            if !isDemo, oldValue != autoFollowTerminal {
                defaults.set(autoFollowTerminal, forKey: Self.autoFollowKey)
            }
        }
    }
    var homeDirectory: String = "/"
    var rootAnchorPath: String?
    var isLockedToRoot: Bool = false
    var transfers: [TransferItem] = []
    var pendingUploadConflict: PendingUploadConflict?
    var editingDocument: EditingDocument?
    var isLoadingDocument = false
    private(set) var activeExternalEdits: [ExternalEditItem] = []
    private(set) var isPreventingSystemSleep: Bool = false
    private(set) var isPreparingQuickLookPreview: Bool = false

    @ObservationIgnored let quickLookController: SFTPQuickLookController
    @ObservationIgnored let externalEditManager: SFTPExternalEditManager

    var isPresented = false
    @ObservationIgnored var didConnect: (() -> Void)?
    @ObservationIgnored var activeTerminalProvider: (() -> SSHTerminalSession?)?
    @ObservationIgnored var openTerminalAction: (() -> Void)?

    @ObservationIgnored let sleepAssertion = SystemSleepAssertionHolder()
    @ObservationIgnored var client: SFTPStreamClient?
    @ObservationIgnored var activeTestingExternalSyncTransport: (any SFTPExternalSyncTransport)?
    @ObservationIgnored var connectionFailure: (any Error)?
    @ObservationIgnored var endObserver: Task<Void, Never>?
    @ObservationIgnored var connectTask: Task<Void, Never>?
    @ObservationIgnored var directoryTask: Task<Void, Never>?
    @ObservationIgnored var directoryToken = UUID()
    @ObservationIgnored var queuedTransferJobs: [QueuedTransferJob] = []
    @ObservationIgnored var runningTransferTasks: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored var runningTransferCallbacks: [UUID: (Result<Void, Error>) -> Void] = [:]
    @ObservationIgnored var activeExternalUploadCount = 0
    @ObservationIgnored var generation = UUID()
    @ObservationIgnored var textEditorTask: Task<Void, Never>?
    @ObservationIgnored var textEditorRequestID: UUID?
    @ObservationIgnored var hasInitializedPath = false
    var backHistory: [String] = []
    @ObservationIgnored var demoFileSystem: [String: [SFTPDirectoryEntry]] = [:]
    @ObservationIgnored var demoTextContents: [String: String] = [:]
    @ObservationIgnored var demoBinaryContents: [String: Data] = [:]

    var canReconnect: Bool {
        guard let error = connectionFailure as? AirTTYConnError else { return true }
        return error.reason == nil && error.code != .policyDenied && error.code != .daemonRejected
    }

    var isPeerDirect: Bool { server.isPeerSelfHost && server.peerNodeID != nil }
    var canGoBack: Bool { !backHistory.isEmpty }
    var effectiveRootAnchorPath: String? {
        guard isLockedToRoot else { return nil }
        return SFTPPath.normalize(rootAnchorPath ?? homeDirectory)
    }
    var canGoUp: Bool {
        let current = SFTPPath.normalize(currentPath)
        if let anchor = effectiveRootAnchorPath {
            return current != anchor && LocalWorkspaceFileProvider.isPath(SFTPPath.parent(of: current), insideCanonicalRoot: anchor)
        }
        return current != "/"
    }

    func resolvedNavigationPath(for rawPath: String) -> String? {
        let normalized = SFTPPath.normalize(rawPath)
        guard !normalized.isEmpty else { return nil }
        if let anchor = effectiveRootAnchorPath,
           !LocalWorkspaceFileProvider.isPath(normalized, insideCanonicalRoot: anchor) {
            errorMessage = "当前文件抽屉已锁定在工作区根目录「\(anchor)」内。"
            return nil
        }
        return normalized
    }

    func initialDirectoryCandidate(explicit initialDirectory: String?, detectedHome: String) -> String {
        if let anchor = effectiveRootAnchorPath {
            if let initialDirectory {
                let norm = SFTPPath.normalize(initialDirectory)
                if LocalWorkspaceFileProvider.isPath(norm, insideCanonicalRoot: anchor) {
                    return norm
                }
            }
            if hasInitializedPath {
                let normCurrent = SFTPPath.normalize(currentPath)
                if LocalWorkspaceFileProvider.isPath(normCurrent, insideCanonicalRoot: anchor) {
                    return normCurrent
                }
            }
            return anchor
        }
        return initialDirectory ?? (hasInitializedPath ? currentPath : detectedHome)
    }

    func adoptedTerminalDirectoryCandidate(_ terminalDir: String, fallback: String) -> String {
        let candidate = resolveTerminalPathCandidate(terminalDir)
        if let anchor = effectiveRootAnchorPath,
           !LocalWorkspaceFileProvider.isPath(SFTPPath.normalize(candidate), insideCanonicalRoot: anchor) {
            return fallback
        }
        return candidate
    }

    /// Resolves `path` via remote `REALPATH`. When `isLockedToRoot` is enabled, fails closed if
    /// either the anchor or target cannot be canonicalized or escapes `canonicalAnchor`.
    func canonicalizedLockedDirectory(_ path: String, client activeClient: SFTPStreamClient) async throws -> String {
        guard let anchorRaw = effectiveRootAnchorPath else {
            return try await activeClient.realPath(path)
        }
        let canonicalAnchor = try await activeClient.realPath(anchorRaw)
        let canonicalTarget = try await activeClient.realPath(path)
        guard LocalWorkspaceFileProvider.isPath(canonicalTarget, insideCanonicalRoot: canonicalAnchor) else {
            throw WorkspaceFileProviderError.pathEscapesWorkspaceRoot(requested: path, root: canonicalAnchor)
        }
        return canonicalTarget
    }

    init(
        defaults: AirTTYPreferences,
        id: UUID = UUID(),
        sessionKey: SFTPSessionKey? = nil,
        server: ServerDefinition,
        isDemo: Bool,
        connectionService: (any ConnectionService)? = nil,
        jumpHost: SSHJumpChannel? = nil,
        rootAnchorPath: String? = nil,
        isLockedToRoot: Bool = false,
        useSavedCredentials: @escaping () -> Bool = { true }
    ) {
        self.defaults = defaults
        self.id = id
        self.sessionKey = sessionKey ?? .host(server.id)
        self.server = server
        self.isDemo = isDemo
        self.connectionService = connectionService
        self.rootAnchorPath = rootAnchorPath.map(SFTPPath.normalize)
        self.isLockedToRoot = isLockedToRoot
        // Freeze the authority at creation, before a later edit can rotate credentials under this tab.
        self.connectionParameters = Result {
            let configuration = server.sshConfiguration(
                useSavedCredentials: useSavedCredentials(),
                jumpHost: jumpHost
            )
            let isLocal = server.id == WorkbenchNodeItem.localMacNodeID
            let directPeerID = server.isPeerSelfHost ? server.peerNodeID : nil
            let target = try configuration.connectionTarget(
                local: isLocal,
                peerNodeID: directPeerID
            )
            let source = configuration.credentialSource(
                target: target,
                registry: AirTTYConnectionPresentation.shared.bindingRegistry,
                local: isLocal,
                peerNodeID: directPeerID
            )
            return (target, source)
        }
        self.showHiddenFiles = isDemo ? false : defaults.bool(forKey: Self.showHiddenKey)
        self.autoFollowTerminal = isDemo ? false : defaults.bool(forKey: Self.autoFollowKey)
        self.quickLookController = SFTPQuickLookController(sessionID: id)
        self.externalEditManager = SFTPExternalEditManager(sessionID: id)
        if isDemo {
            self.homeDirectory = "/home/deploy"
            seedDemoFileSystem()
        }
        self.externalEditManager.onItemsChanged = { [weak self] items in
            self?.applyExternalEditItems(items)
        }
        self.quickLookController.onPanelKeyDown = { [weak self] keyCode in
            self?.handleQuickLookPanelKeyCode(keyCode) ?? false
        }
        self.quickLookController.onPreparingPreviewChanged = { [weak self] preparing in
            self?.isPreparingQuickLookPreview = preparing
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
            return "SFTP 已连接"
        case .failed: return "连接失败"
        case .unsupported: return "暂不支持"
        }
    }

    static func defaultDownloadsDirectoryURL() -> URL {
        FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true).appendingPathComponent("Downloads", isDirectory: true)
    }

    func syncSystemSleepAssertion() {
        let hasTransport = (client != nil) || (activeTestingExternalSyncTransport != nil)
        let shouldPrevent = !isDemo && hasTransport && (
            !runningTransferTasks.isEmpty
            || !queuedTransferJobs.isEmpty
            || transfers.contains(where: \.isActive)
            || activeExternalUploadCount > 0
        )
        isPreventingSystemSleep = sleepAssertion.setActive(shouldPrevent)
    }

    func releaseSystemSleepAssertion() {
        isPreventingSystemSleep = sleepAssertion.setActive(false)
    }

    /// Mirrors the manager's items into observable state and surfaces any newly
    /// failed (non-cancelled) auto-upload into `errorMessage`, so a failed save
    /// round-trip is never hidden behind the green "auto upload" badge.
    func applyExternalEditItems(_ items: [ExternalEditItem]) {
        let previousErrors = Dictionary(
            activeExternalEdits.map { ($0.id, $0.lastError) },
            uniquingKeysWith: { first, _ in first }
        )
        activeExternalEdits = items
        let newlyFailed = items.first { item in
            guard let message = item.lastError else { return false }
            return (previousErrors[item.id] ?? nil) != message
        }
        if let newlyFailed, let message = newlyFailed.lastError {
            errorMessage = "外部编辑回传失败「\(cleanLabel(newlyFailed.fileName))」：\(message)"
        }
    }

    func attachConnectedClientForTesting(_ testClient: SFTPStreamClient, currentDirectory: String = "/") async {
        stopClientOnly()
        client = testClient
        observeEnd(of: testClient)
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

    func demoData(for entry: SFTPDirectoryEntry) -> Data {
        if let raw = demoBinaryContents[entry.path] {
            return raw
        }
        let sample = demoTextContents[entry.path] ?? "# SSH Mon DEMO file: \(entry.path)\n"
        return Data(sample.utf8)
    }

    // MARK: - Demo Mock Filesystem

    func seedDemoFileSystem() {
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
