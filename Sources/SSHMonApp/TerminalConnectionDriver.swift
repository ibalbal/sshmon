import AppKit
import Foundation
import SSHMonCore

/// Prevents macOS App Nap from suspending SSH Mon while interactive terminal sessions are connecting or connected.
@MainActor
final class TerminalActivityAssertion {
    static let shared = TerminalActivityAssertion()

    private var activeSessionIDs: Set<UUID> = []
    private var activityToken: NSObjectProtocol?

    private init() {}

    var isActive: Bool { activityToken != nil }

    func setActive(_ sessionID: UUID, active: Bool) {
        if active {
            activeSessionIDs.insert(sessionID)
        } else {
            activeSessionIDs.remove(sessionID)
        }
        if !activeSessionIDs.isEmpty && activityToken == nil {
            activityToken = ProcessInfo.processInfo.beginActivity(
                options: .userInitiatedAllowingIdleSystemSleep,
                reason: "Keep active SSH terminal sessions alive"
            )
        } else if activeSessionIDs.isEmpty, let token = activityToken {
            ProcessInfo.processInfo.endActivity(token)
            activityToken = nil
        }
    }
}

/// Manages SSH / Jump Host / Mesh `PEER_PTY` interactive transport lifecycle, wake/network liveness checks, and RTT probes.
@MainActor
final class TerminalConnectionDriver {
    let server: ServerDefinition
    let jumpHost: SSHJumpChannel?
    private let presenter: AuthenticationPresenter
    private let authenticationScope = UUID()
    private let useSavedCredentials: () -> Bool
    private let netdURLProvider: () -> URL?
    private let meshControlSocketProvider: () -> String?
    private let ensureMeshDaemonReady: () async -> Bool

    private(set) var connection: SSHInteractiveConnection?
    private(set) var generation = UUID()
    private(set) var ptySessionID = UUID().uuidString.lowercased()
    private var connectTask: Task<Void, Never>?
    private var wakeCheckTask: Task<Void, Never>?
    private var latencyProbeTask: Task<Void, Never>?
    private var latencyProbeToken = UUID()

    var isPeerDirect: Bool {
        server.isPeerSelfHost && server.peerNodeID != nil
    }

    init(
        server: ServerDefinition,
        jumpHost: SSHJumpChannel?,
        presenter: AuthenticationPresenter,
        useSavedCredentials: @escaping () -> Bool,
        netdURLProvider: @escaping () -> URL?,
        meshControlSocketProvider: @escaping () -> String?,
        ensureMeshDaemonReady: @escaping () async -> Bool
    ) {
        self.server = server
        self.jumpHost = jumpHost
        self.presenter = presenter
        self.useSavedCredentials = useSavedCredentials
        self.netdURLProvider = netdURLProvider
        self.meshControlSocketProvider = meshControlSocketProvider
        self.ensureMeshDaemonReady = ensureMeshDaemonReady
    }

    func cancelAll(terminateTerminal terminal: SSHShellView) {
        generation = UUID()
        ptySessionID = UUID().uuidString.lowercased()
        connectTask?.cancel()
        connectTask = nil
        wakeCheckTask?.cancel()
        wakeCheckTask = nil
        stopLatencyMonitoring()
        presenter.cancel(hostID: authenticationScope)
        terminal.acceptsShellInput = false
        if terminal.process.running {
            terminal.terminate()
        }
        connection?.cancel()
        connection = nil
    }

    func stopLatencyMonitoring() {
        latencyProbeToken = UUID()
        latencyProbeTask?.cancel()
        latencyProbeTask = nil
    }

    func disconnectActiveConnection() {
        connection?.cancel()
        connection = nil
    }

    func startConnection(
        terminal: SSHShellView,
        focusOnConnect: Bool,
        allowsAuthenticationInteraction: Bool = true,
        syncViewportBeforeStart: @escaping @MainActor () -> Void,
        onConnected: @escaping @MainActor (_ credentialWarning: Bool) -> Void,
        onFailed: @escaping @MainActor (_ errorMessage: String) -> Void
    ) {
        let current = UUID()
        generation = current
        if isPeerDirect || server.peerNodeID != nil || LocalNetworkPermissionService.isPrivateLANHost(server.host) {
            LocalNetworkPermissionService.shared.triggerAuthorizationIfNeeded()
        }
        connectTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                if self.isPeerDirect, let peerNodeID = self.server.peerNodeID {
                    guard MeshNodeIDValidator.isValid(peerNodeID) else {
                        throw SSHError.invalidConfiguration("组网节点标识格式无效。")
                    }
                    let ready = await self.ensureMeshDaemonReady()
                    guard ready,
                          let netdURL = self.netdURLProvider(),
                          FileManager.default.isExecutableFile(atPath: netdURL.path),
                          let controlSocket = self.meshControlSocketProvider(),
                          !controlSocket.isEmpty else {
                        throw SSHError.localPreparationFailed("本地组网守护进程（sshmon-netd）尚未就绪。")
                    }
                    guard !Task.isCancelled, self.generation == current else { return }
                    let environment = SSHInteractiveConnection.sanitizedInteractiveEnvironment()
                    syncViewportBeforeStart()
                    terminal.startProcess(
                        executable: netdURL.path,
                        args: [
                            "attach-pty",
                            "--control-socket", controlSocket,
                            "--peer", peerNodeID,
                            "--session-id", self.ptySessionID
                        ],
                        environment: environment
                    )
                    guard terminal.process.running else { throw SSHError.connectionFailed }
                    onConnected(false)
                    if focusOnConnect { terminal.window?.makeFirstResponder(terminal) }
                    return
                }

                guard let helper = SSHAppSupport.helperURL() else { throw SSHError.helperUnavailable }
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
                if self.server.peerNodeID == nil {
                    let globalBypass = RuntimeOptions.preferredSSHBypassTUNEnabled()
                    if self.server.tunBypassPolicy.resolvesToBypass(globalEnabled: globalBypass),
                       let candidateNetd = self.netdURLProvider() ?? SSHAppSupport.netdURL(),
                       FileManager.default.isExecutableFile(atPath: candidateNetd.path) {
                        resolvedNetdURL = candidateNetd
                        directBypassTUN = true
                    }
                }
                let presenter = self.presenter
                let scope = self.authenticationScope
                let allowSaved = self.useSavedCredentials()
                var configuration = self.server.sshConfiguration(
                    useSavedCredentials: allowSaved,
                    allowsAuthenticationInteraction: allowsAuthenticationInteraction,
                    jumpHost: self.jumpHost,
                    netdURL: resolvedNetdURL,
                    meshControlSocket: resolvedControlSocket,
                    bypassTUN: directBypassTUN
                )
                configuration.jumpUsesSavedCredentials = allowSaved
                let transport = try SSHInteractiveConnection(configuration: configuration, helperURL: helper) { request in
                    await presenter.respond(to: request, hostID: scope)
                }
                self.connection = transport
                let launch = try await transport.connect()
                guard !Task.isCancelled, self.generation == current else {
                    transport.cancel()
                    return
                }
                syncViewportBeforeStart()
                terminal.startProcess(executable: "/usr/bin/ssh", args: launch.arguments, environment: launch.environment)
                guard terminal.process.running else { throw SSHError.connectionFailed }
                onConnected(launch.credentialWarning)
                if focusOnConnect { terminal.window?.makeFirstResponder(terminal) }
            } catch {
                guard !Task.isCancelled, self.generation == current else { return }
                self.stopLatencyMonitoring()
                self.disconnectActiveConnection()
                terminal.acceptsShellInput = false
                let cleaned = SSHOutputSanitizer.clean(error.localizedDescription)
                onFailed(cleaned)
            }
        }
    }

    func startLatencyMonitoring(
        isConnected: @escaping @MainActor () -> Bool,
        isPresented: @escaping @MainActor () -> Bool,
        onMeasured: @escaping @MainActor (_ rttMs: Int?, _ linkType: MeshLinkType?) -> Void
    ) {
        latencyProbeTask?.cancel()
        guard isConnected() else { return }
        let expectedGen = generation
        let token = UUID()
        latencyProbeToken = token
        latencyProbeTask = Task { @MainActor [weak self] in
            defer {
                if let self, self.latencyProbeToken == token {
                    self.latencyProbeTask = nil
                }
            }
            var firstSample = true
            while let self, !Task.isCancelled, self.generation == expectedGen, isConnected() {
                let waitDuration: Duration = firstSample ? .milliseconds(350) : .seconds(4)
                firstSample = false
                do {
                    try await Task.sleep(for: waitDuration)
                } catch {
                    return
                }
                guard !Task.isCancelled, self.generation == expectedGen, isConnected() else { return }
                guard isPresented() else { continue }

                var measured: Int?
                var measuredLinkType: MeshLinkType?
                if let peerNodeID = self.server.peerNodeID,
                   let sock = self.meshControlSocketProvider(),
                   !sock.isEmpty {
                    if let runtime = try? await MeshIPCClient(socketPath: sock).pingPeer(nodeID: peerNodeID, timeout: 3) {
                        measuredLinkType = runtime.linkType
                        if runtime.rttMillis > 0 {
                            measured = Int(runtime.rttMillis)
                        }
                    }
                }
                if measured == nil, let activeConn = self.connection {
                    measured = await activeConn.measureRoundTripLatencyMilliseconds()
                }
                guard !Task.isCancelled, self.generation == expectedGen, isConnected() else { return }
                onMeasured(measured, measuredLinkType)
            }
        }
    }

    func handleNetworkOrWakeChange(
        terminal: SSHShellView,
        settleDelay: Duration = .milliseconds(3_500),
        isConnected: @escaping @MainActor () -> Bool,
        onBroken: @escaping @MainActor (_ message: String) -> Void
    ) {
        guard isConnected() else { return }
        if isPeerDirect {
            // `sshmon-netd attach-pty` transparently reconnects and resumes the remote PTY session
            // while the local attach process stays alive; only treat it as broken if it exited.
            guard !terminal.process.running else { return }
            stopLatencyMonitoring()
            terminal.acceptsShellInput = false
            onBroken("网络变化或休眠导致直连终端中断，按回车重连。")
            return
        }
        guard let currentConnection = connection else { return }
        let expectedGeneration = generation
        wakeCheckTask?.cancel()
        wakeCheckTask = Task { @MainActor [weak self] in
            if settleDelay > .zero {
                do {
                    try await Task.sleep(for: settleDelay)
                } catch {
                    return
                }
            }
            guard let self, !Task.isCancelled, self.generation == expectedGeneration, isConnected() else { return }
            let muxAlive = await currentConnection.checkAlive()
            guard !Task.isCancelled, self.generation == expectedGeneration, isConnected() else { return }
            let alive = muxAlive && terminal.process.running
            guard !alive else { return }
            self.stopLatencyMonitoring()
            terminal.acceptsShellInput = false
            if terminal.process.running { terminal.terminate() }
            self.disconnectActiveConnection()
            onBroken("网络变化或休眠导致会话中断，按回车重连。")
        }
    }
}
