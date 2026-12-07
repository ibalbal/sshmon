import AppKit
import Foundation
import SSHMonCore
import SSHMonSSHMac

/// Manages SSH / Jump Host / Mesh `PEER_PTY` interactive transport lifecycle, wake/network liveness checks, and RTT probes.
@MainActor
final class TerminalConnectionDriver {
    let server: ServerDefinition
    let jumpHost: SSHJumpChannel?
    let presenter: AuthenticationPresenter
    let authenticationScope = UUID()
    let useSavedCredentials: () -> Bool
    private let netdURLProvider: () -> URL?
    private let meshControlSocketProvider: () -> String?
    private let ensureMeshDaemonReady: () async -> Bool
    private let selfMeshNodeIDProvider: () -> String?

    private(set) var connection: SSHInteractiveConnection?
    private(set) var nativeHandle: NativeSSHTerminalSessionHandle?
    var inProcessSession: InProcessSSHTerminalSession?
    var inProcessOutputCoalescer: TerminalOutputCoalescer?
    var authoritativeStreamLinkType: MeshLinkType?
    private(set) var generation = UUID()
    private(set) var ptySessionID = UUID().uuidString.lowercased()
    private var connectTask: Task<Void, Never>?
    var wakeCheckTask: Task<Void, Never>?
    private var latencyProbeTask: Task<Void, Never>?
    private var latencyProbeToken = UUID()

    static let initialLatencyProbeDelay: Duration = .milliseconds(350)
    static let meshDirectLatencyInterval: Duration = .seconds(12)
    static let meshRelayStatusInterval: Duration = .seconds(5)
    static let directSSHLatencyInterval: Duration = .seconds(10)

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
        ensureMeshDaemonReady: @escaping () async -> Bool,
        selfMeshNodeIDProvider: @escaping () -> String? = { nil }
    ) {
        self.server = server
        self.jumpHost = jumpHost
        self.presenter = presenter
        self.useSavedCredentials = useSavedCredentials
        self.netdURLProvider = netdURLProvider
        self.meshControlSocketProvider = meshControlSocketProvider
        self.ensureMeshDaemonReady = ensureMeshDaemonReady
        self.selfMeshNodeIDProvider = selfMeshNodeIDProvider
    }

    /// Returns `true` when the requested target refers to `This Mac` and should attach to a direct
    /// local PTY (via `airtty-netd` `c.sock` Multi-Attach in M1a Wave 2) instead of dialing a remote
    /// QUIC tunnel back into our own node ID.
    static func shouldRouteToLocalPTY(isLocalMac: Bool, peerNodeID: String?, selfNodeID: String?) -> Bool {
        if isLocalMac { return true }
        let peer = peerNodeID?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let selfID = selfNodeID?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return !peer.isEmpty && !selfID.isEmpty && peer == selfID
    }

    static func validateNotSelfMeshNode(peerNodeID: String?, selfNodeID: String?) throws {
        // Prevents remote QUIC loopback tunneling when dialing over Mesh.
        // Local execution on `This Mac` is first-class and bypasses Mesh tunneling;
        // M1a Wave 2 plugs direct local PTY spawning into `shouldRouteToLocalPTY(...)`.
        let peer = peerNodeID?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let selfID = selfNodeID?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !peer.isEmpty && !selfID.isEmpty && peer == selfID {
            throw SSHError.invalidConfiguration(
                AppLanguageStore.shared.tr("本机节点「This Mac」将通过本地 PTY 直接运行，无需经远端组网隧道回环。")
            )
        }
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
        terminal.stopActiveSession()
        inProcessOutputCoalescer?.invalidate()
        inProcessOutputCoalescer = nil
        inProcessSession?.close()
        inProcessSession = nil
        authoritativeStreamLinkType = nil
        connection?.cancel()
        connection = nil
        nativeHandle?.cancel()
        nativeHandle = nil
    }

    func stopLatencyMonitoring() {
        latencyProbeToken = UUID()
        latencyProbeTask?.cancel()
        latencyProbeTask = nil
    }

    func disconnectActiveConnection() {
        inProcessOutputCoalescer?.invalidate()
        inProcessOutputCoalescer = nil
        inProcessSession?.close()
        inProcessSession = nil
        authoritativeStreamLinkType = nil
        connection?.cancel()
        connection = nil
        nativeHandle?.cancel()
        nativeHandle = nil
    }

    func startConnection(
        terminal: SSHShellView,
        focusOnConnect: Bool,
        allowsAuthenticationInteraction: Bool = true,
        syncViewportBeforeStart: @escaping @MainActor () -> Void,
        onConnected: @escaping @MainActor (_ credentialWarning: Bool) -> Void,
        onLinkTypeChanged: (@MainActor (_ linkType: MeshLinkType) -> Void)? = nil,
        onFailed: @escaping @MainActor (_ errorMessage: String) -> Void,
        onDisconnected: (@MainActor (_ exitCode: Int32, _ errorMessage: String?) -> Void)? = nil
    ) {
        let current = UUID()
        generation = current
        authoritativeStreamLinkType = nil
        if isPeerDirect || server.peerNodeID != nil || LocalNetworkPermissionService.isPrivateLANHost(server.host) {
            LocalNetworkPermissionService.shared.triggerAuthorizationIfNeeded()
        }
        connectTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                try Self.validateNotSelfMeshNode(
                    peerNodeID: self.server.peerNodeID,
                    selfNodeID: self.selfMeshNodeIDProvider()
                )
                let preferInProcess: Bool
                #if SSHMON_MAS
                preferInProcess = true
                #else
                preferInProcess = self.isPeerDirect || self.server.sshEngineMode == .native
                #endif

                var cachedMeshDaemonReady: Bool?

                if preferInProcess {
                    #if SSHMON_MAS
                    if !SSHInProcessCoreRegistry.shared.isAvailable {
                        cachedMeshDaemonReady = await self.ensureMeshDaemonReady()
                    }
                    #else
                    if self.isPeerDirect {
                        if !SSHInProcessCoreRegistry.shared.isAvailable {
                            cachedMeshDaemonReady = await self.ensureMeshDaemonReady()
                        }
                    } else {
                        _ = MacInProcessCoreBridge.bootstrapDirectClientSSHIfNeeded()
                        if !SSHInProcessCoreRegistry.shared.isAvailable && self.server.peerNodeID != nil {
                            cachedMeshDaemonReady = await self.ensureMeshDaemonReady()
                        }
                    }
                    #endif
                    guard !Task.isCancelled, self.generation == current else { return }
                    try Self.validateNotSelfMeshNode(
                        peerNodeID: self.server.peerNodeID,
                        selfNodeID: self.selfMeshNodeIDProvider()
                    )
                    let fullInProcess = SSHInProcessCoreRegistry.shared.isAvailable
                    let canRunInProcess = self.isPeerDirect ? fullInProcess : SSHInProcessCoreRegistry.shared.isClientSSHAvailable
                    let bridgeMeshSocket: String? = (!fullInProcess && !self.isPeerDirect && self.server.peerNodeID != nil)
                        ? self.meshControlSocketProvider()
                        : nil
                    if canRunInProcess && (self.isPeerDirect || fullInProcess || self.server.peerNodeID == nil || bridgeMeshSocket?.isEmpty == false) {
                        try self.startInProcessConnection(
                            generation: current,
                            terminal: terminal,
                            focusOnConnect: focusOnConnect,
                            allowsAuthenticationInteraction: allowsAuthenticationInteraction,
                            meshControlSocket: bridgeMeshSocket,
                            syncViewportBeforeStart: syncViewportBeforeStart,
                            onConnected: onConnected,
                            onLinkTypeChanged: onLinkTypeChanged,
                            onFailed: onFailed,
                            onDisconnected: onDisconnected
                        )
                        return
                    }
                    #if SSHMON_MAS
                    throw InProcessSSHError.backendUnavailable
                    #endif
                }

                #if !SSHMON_MAS
                if self.isPeerDirect, let peerNodeID = self.server.peerNodeID {
                    guard MeshNodeIDValidator.isValid(peerNodeID) else {
                        throw SSHError.invalidConfiguration("组网节点标识格式无效。")
                    }
                    let ready: Bool
                    if let cached = cachedMeshDaemonReady {
                        ready = cached
                    } else {
                        ready = await self.ensureMeshDaemonReady()
                        cachedMeshDaemonReady = ready
                    }
                    guard ready,
                          let netdURL = self.netdURLProvider(),
                          FileManager.default.isExecutableFile(atPath: netdURL.path),
                          let controlSocket = self.meshControlSocketProvider(),
                          !controlSocket.isEmpty else {
                        throw SSHError.localPreparationFailed("本地组网守护进程（sshmon-netd）尚未就绪。")
                    }
                    guard !Task.isCancelled, self.generation == current else { return }
                    var resolvedSelfID = self.selfMeshNodeIDProvider()?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    if resolvedSelfID.isEmpty {
                        resolvedSelfID = (try? await MeshIPCClient(socketPath: controlSocket).status(timeout: 0.8).selfNodeId)?
                            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    }
                    try Self.validateNotSelfMeshNode(peerNodeID: peerNodeID, selfNodeID: resolvedSelfID)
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
                    if focusOnConnect { terminal.requestFocusWhenAttached() }
                    return
                }

                if self.server.sshEngineMode == .native {
                    let ready: Bool
                    if let cached = cachedMeshDaemonReady {
                        ready = cached
                    } else {
                        ready = await self.ensureMeshDaemonReady()
                        cachedMeshDaemonReady = ready
                    }
                    let resolvedNetdURL = self.netdURLProvider() ?? SSHAppSupport.netdURL()
                    let resolvedControlSocket = self.meshControlSocketProvider()
                    guard ready,
                          let netdURL = resolvedNetdURL, FileManager.default.isExecutableFile(atPath: netdURL.path),
                          let controlSocket = resolvedControlSocket, !controlSocket.isEmpty else {
                        throw SSHError.localPreparationFailed("内建原生 SSH 引擎守护进程（sshmon-netd）尚未就绪。")
                    }
                    let directBypassTUN = self.server.peerNodeID == nil
                        && self.server.tunBypassPolicy.resolvesToBypass(globalEnabled: RuntimeOptions.preferredSSHBypassTUNEnabled())
                    let allowSaved = self.useSavedCredentials()
                    var configuration = self.server.sshConfiguration(
                        useSavedCredentials: allowSaved,
                        allowsAuthenticationInteraction: allowsAuthenticationInteraction,
                        jumpHost: self.jumpHost,
                        netdURL: netdURL,
                        meshControlSocket: controlSocket,
                        bypassTUN: directBypassTUN
                    )
                    configuration.jumpUsesSavedCredentials = allowSaved
                    syncViewportBeforeStart()
                    let initialCols = max(20, terminal.getTerminal().cols)
                    let initialRows = max(5, terminal.getTerminal().rows)
                    let presenter = self.presenter
                    let scope = self.authenticationScope
                    let launch = try await NativeSSHTerminalLauncher.prepare(
                        configuration: configuration,
                        netdURL: netdURL,
                        controlSocket: controlSocket,
                        cols: initialCols,
                        rows: initialRows,
                        credentialStore: CredentialsStore(allowInteraction: allowsAuthenticationInteraction)
                    ) { request in
                        guard allowsAuthenticationInteraction else { return .requireUserInteraction }
                        return await presenter.respond(to: request, hostID: scope)
                    }
                    guard !Task.isCancelled, self.generation == current else {
                        launch.handle.cancel()
                        return
                    }
                    self.nativeHandle = launch.handle
                    syncViewportBeforeStart()
                    let envArray = launch.environment
                        .sorted { $0.key < $1.key }
                        .map { "\($0.key)=\($0.value)" }
                    terminal.startProcess(
                        executable: launch.executablePath,
                        args: launch.arguments,
                        environment: envArray
                    )
                    guard terminal.process.running else {
                        launch.handle.cancel()
                        self.nativeHandle = nil
                        throw SSHError.connectionFailed
                    }
                    onConnected(false)
                    if focusOnConnect { terminal.requestFocusWhenAttached() }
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
                if focusOnConnect { terminal.requestFocusWhenAttached() }
                #endif
            } catch {
                guard !Task.isCancelled, self.generation == current else { return }
                self.stopLatencyMonitoring()
                self.disconnectActiveConnection()
                terminal.inProcessCallbacks = nil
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
            var lastKnownLinkType: MeshLinkType? = self?.authoritativeStreamLinkType
            var lastActiveProbeAt: ContinuousClock.Instant?
            while let self, !Task.isCancelled, self.generation == expectedGen, isConnected() {
                let waitDuration: Duration
                if firstSample {
                    waitDuration = Self.initialLatencyProbeDelay
                } else if self.server.peerNodeID != nil {
                    // While on relay without an authoritative in-process stream event, poll passive
                    // `/v1/status` every 5s (zero QUIC streams) so Direct upgrades surface promptly;
                    // once direct (or stream-driven), relax to 12s matching MagicSock Disco keepalives.
                    let awaitingExternalUpgrade = self.authoritativeStreamLinkType == nil && lastKnownLinkType != .direct
                    waitDuration = awaitingExternalUpgrade ? Self.meshRelayStatusInterval : Self.meshDirectLatencyInterval
                } else {
                    waitDuration = Self.directSSHLatencyInterval
                }
                firstSample = false
                do {
                    try await Task.sleep(for: waitDuration)
                } catch {
                    return
                }
                guard !Task.isCancelled, self.generation == expectedGen, isConnected() else { return }
                guard isPresented() else { continue }

                var measured: Int?
                var measuredLinkType: MeshLinkType? = self.authoritativeStreamLinkType
                if let peerNodeID = self.server.peerNodeID {
                    let now = ContinuousClock.now
                    let allowActiveProbe = lastActiveProbeAt.map { (now - $0) >= Self.meshDirectLatencyInterval } ?? true
                    if let sample = await self.sampleMeshPeerLatency(peerNodeID: peerNodeID, allowActiveProbe: allowActiveProbe) {
                        if allowActiveProbe { lastActiveProbeAt = now }
                        if measuredLinkType == nil, let sampledLink = sample.linkType {
                            measuredLinkType = sampledLink
                        }
                        if let rtt = sample.rttMillis, rtt > 0 {
                            measured = rtt
                        }
                    }
                }
                if measured == nil, let activeInProcess = self.inProcessSession {
                    measured = await activeInProcess.measureRTT()
                } else if measured == nil, let activeHandle = self.nativeHandle {
                    measured = await activeHandle.measureRTT()
                } else if measured == nil, let activeConn = self.connection {
                    measured = await activeConn.measureRoundTripLatencyMilliseconds()
                }
                guard !Task.isCancelled, self.generation == expectedGen, isConnected() else { return }
                if let measuredLinkType { lastKnownLinkType = measuredLinkType }
                onMeasured(measured, measuredLinkType)
            }
        }
    }

    private func sampleMeshPeerLatency(peerNodeID: String, allowActiveProbe: Bool) async -> MeshPeerLatencySample? {
        if let client = try? InProcessSSHClient.current() {
            return await MeshPeerLatencyBroker.shared.sample(
                peerNodeID: peerNodeID,
                endpointKey: "inproc",
                allowActiveProbe: allowActiveProbe,
                fetchStatus: { try? await client.meshStatus() },
                pingPeer: { preferCached, maxAgeMs in
                    try? await client.pingPeer(nodeID: peerNodeID, preferCached: preferCached, maxAgeMs: maxAgeMs)
                }
            )
        }
        guard let sock = meshControlSocketProvider(), !sock.isEmpty else { return nil }
        let client = MeshIPCClient(socketPath: sock)
        return await MeshPeerLatencyBroker.shared.sample(
            peerNodeID: peerNodeID,
            endpointKey: sock,
            allowActiveProbe: allowActiveProbe,
            fetchStatus: { try? await client.status(timeout: 2) },
            pingPeer: { preferCached, maxAgeMs in
                try? await client.pingPeer(nodeID: peerNodeID, preferCached: preferCached, maxAgeMs: maxAgeMs, timeout: 3)
            }
        )
    }
}
