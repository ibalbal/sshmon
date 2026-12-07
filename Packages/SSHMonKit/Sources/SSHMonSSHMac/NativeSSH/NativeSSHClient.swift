#if os(macOS)
import Foundation
import SSHMonCore
import SSHMonShared

public struct NativeSSHClient: Sendable {
    private let ipc: MeshIPCClient

    public var socketPath: String { ipc.socketPath }

    public static func defaultSocketPath() -> String {
        DaemonSocketPathResolver.resolvePath()
    }

    public init(socketPath: String = NativeSSHClient.defaultSocketPath()) {
        self.ipc = MeshIPCClient(socketPath: socketPath)
    }

    public init(
        socketPath: String = "/tmp/sm-mesh-test/control.sock",
        connectionProvider: @escaping @Sendable (TimeInterval) throws -> Int32
    ) {
        self.ipc = MeshIPCClient(socketPath: socketPath, connectionProvider: connectionProvider)
    }

    public func testConnection(
        configuration: SSHConnectionConfiguration,
        credentialStore: (any CredentialsStoring)? = nil,
        interaction: SSHInteraction? = nil,
        timeout: TimeInterval = 35
    ) async throws -> SSHConnectionProbeReport {
        try SSHConfigurationValidator.validateJumpRoute(configuration)
        prepareKnownHosts(for: configuration)
        let bridge = startBridgeIfNeeded(
            configuration: configuration,
            credentialStore: credentialStore,
            interaction: interaction,
            persistImmediately: false
        )
        defer { bridge?.stop() }

        let payload = NativeSSHConnectionPayload.from(configuration: configuration, credentialStore: credentialStore)
        let effectiveSeconds = max(5, min(300, Int(timeout.rounded(.up))))
        let req = NativeSSHTestRequest(
            connection: payload,
            promptSessionId: bridge?.sessionID,
            timeoutSeconds: effectiveSeconds
        )
        let report: SSHConnectionProbeReport = try await ipc.request(
            method: "POST",
            path: "/v1/ssh/test",
            body: req,
            timeout: max(timeout + 5, 10)
        )
        if report.ok || report.authenticated {
            _ = bridge?.persistSavedCredentials()
        }
        return report
    }

    public func generateEd25519Key(
        comment: String,
        savePath: String? = nil,
        overwrite: Bool = false,
        timeout: TimeInterval = 15
    ) async throws -> GeneratedSSHKeyInfo {
        let req = NativeSSHKeygenRequest(comment: comment, savePath: savePath, overwrite: overwrite)
        return try await ipc.request(method: "POST", path: "/v1/ssh/keygen", body: req, timeout: timeout)
    }

    public func deployPublicKey(
        configuration: SSHConnectionConfiguration,
        publicKey: String,
        credentialStore: (any CredentialsStoring)? = nil,
        interaction: SSHInteraction? = nil,
        timeout: TimeInterval = 35
    ) async throws -> SSHPublicKeyDeployResult {
        try SSHConfigurationValidator.validateJumpRoute(configuration)
        prepareKnownHosts(for: configuration)
        let bridge = startBridgeIfNeeded(
            configuration: configuration,
            credentialStore: credentialStore,
            interaction: interaction,
            persistImmediately: false
        )
        defer { bridge?.stop() }

        let payload = NativeSSHConnectionPayload.from(configuration: configuration, credentialStore: credentialStore)
        let req = NativeSSHDeployKeyRequest(
            connection: payload,
            publicKey: publicKey,
            promptSessionId: bridge?.sessionID
        )
        let result: SSHPublicKeyDeployResult = try await ipc.request(
            method: "POST",
            path: "/v1/ssh/deploy-key",
            body: req,
            timeout: max(timeout + 5, 10)
        )
        if result.ok {
            _ = bridge?.persistSavedCredentials()
        }
        return result
    }

    public func measureRTT(serverID: String, timeoutMs: Int = 3_000) async throws -> NativeSSHRTTResponse {
        let clamped = max(500, min(30_000, timeoutMs))
        let req = NativeSSHRTTRequest(serverId: serverID, timeoutMs: clamped)
        return try await ipc.request(
            method: "POST",
            path: "/v1/ssh/rtt",
            body: req,
            timeout: max(3, TimeInterval(clamped) / 1000.0 + 2)
        )
    }

    public func probeWorkingDirectory(serverID: String, timeout: TimeInterval = 5) async throws -> String? {
        let resp: NativeSSHCWDResponse = try await ipc.request(
            method: "POST",
            path: "/v1/ssh/cwd",
            body: NativeSSHCWDRequest(serverId: serverID),
            timeout: max(2, timeout)
        )
        let trimmed = resp.cwd.trimmingCharacters(in: .whitespacesAndNewlines)
        return (resp.ok && !trimmed.isEmpty) ? trimmed : nil
    }

    public func discoverAgentSockets(timeout: TimeInterval = 3) async -> [DiscoveredSSHAgentSocket] {
        let resp: NativeSSHAgentsResponse? = try? await ipc.request(
            method: "GET",
            path: "/v1/ssh/agents",
            body: Optional<MeshIPCClient.EmptyBody>.none,
            timeout: max(1, timeout)
        )
        return resp?.agents ?? []
    }

    public func syncPortForwards(
        serverID: String,
        configuration: SSHConnectionConfiguration? = nil,
        rules: [SSHPortForwardRule],
        credentialStore: (any CredentialsStoring)? = nil,
        interaction: SSHInteraction? = nil,
        timeout: TimeInterval = 35
    ) async throws -> [SSHPortForwardStatus] {
        var payload: NativeSSHConnectionPayload?
        var bridge: PromptBridge?
        if let configuration {
            try SSHConfigurationValidator.validateJumpRoute(configuration)
            prepareKnownHosts(for: configuration)
            bridge = startBridgeIfNeeded(
                configuration: configuration,
                credentialStore: credentialStore,
                interaction: interaction,
                persistImmediately: false
            )
            payload = NativeSSHConnectionPayload.from(configuration: configuration, credentialStore: credentialStore)
        }
        defer { bridge?.stop() }

        let req = NativeSSHForwardsSyncRequest(
            serverId: serverID,
            connection: payload,
            rules: rules,
            promptSessionId: bridge?.sessionID
        )
        let response: NativeSSHForwardsSyncResponse = try await ipc.request(
            method: "POST",
            path: "/v1/ssh/forwards/sync",
            body: req,
            timeout: max(timeout + 5, 10)
        )
        if response.ok {
            _ = bridge?.persistSavedCredentials()
        }
        return response.statuses
    }

    public func listPortForwards(serverID: String, timeout: TimeInterval = 10) async throws -> [SSHPortForwardStatus] {
        let encodedID = Self.queryEncode(serverID)
        let response: NativeSSHForwardsSyncResponse = try await ipc.request(
            method: "GET",
            path: "/v1/ssh/forwards/status?serverId=\(encodedID)",
            body: Optional<MeshIPCClient.EmptyBody>.none,
            timeout: timeout
        )
        return response.statuses
    }

    public func disconnect(serverID: String, timeout: TimeInterval = 10) async throws {
        let _: MeshOKResponse = try await ipc.request(
            method: "POST",
            path: "/v1/ssh/disconnect",
            body: NativeSSHDisconnectRequest(serverId: serverID),
            timeout: timeout
        )
    }

    public func createSessionTicket(
        kind: String,
        configuration: SSHConnectionConfiguration,
        script: String? = nil,
        basicScript: String? = nil,
        slowScript: String? = nil,
        detailInitiallyActive: Bool? = nil,
        cols: Int? = nil,
        rows: Int? = nil,
        term: String? = nil,
        promptSessionID: String? = nil,
        credentialStore: (any CredentialsStoring)? = nil,
        timeoutSeconds: Int? = nil,
        timeout: TimeInterval = 15
    ) async throws -> NativeSSHTicketResponse {
        try SSHConfigurationValidator.validateJumpRoute(configuration)
        prepareKnownHosts(for: configuration)
        let payload = NativeSSHConnectionPayload.from(configuration: configuration, credentialStore: credentialStore)
        let req = NativeSSHTicketRequest(
            kind: kind,
            connection: payload,
            script: script,
            basicScript: basicScript,
            slowScript: slowScript,
            detailInitiallyActive: detailInitiallyActive,
            cols: cols,
            rows: rows,
            term: term,
            promptSessionId: promptSessionID,
            timeoutSeconds: timeoutSeconds
        )
        return try await ipc.request(method: "POST", path: "/v1/ssh/ticket", body: req, timeout: timeout)
    }

    public func pollPrompts(sessionID: String, timeoutMs: Int = 5_000) async throws -> [NativeSSHPromptItem] {
        let clamped = max(200, min(30_000, timeoutMs))
        let encoded = Self.queryEncode(sessionID)
        let response: NativeSSHPromptPollResponse = try await ipc.request(
            method: "GET",
            path: "/v1/ssh/prompts/poll?sessionId=\(encoded)&timeoutMs=\(clamped)",
            body: Optional<MeshIPCClient.EmptyBody>.none,
            timeout: max(3, TimeInterval(clamped) / 1000.0 + 3)
        )
        return response.prompts
    }

    public func respondPrompt(
        promptID: String,
        accepted: Bool,
        secret: String? = nil,
        remember: Bool = false,
        timeout: TimeInterval = 10
    ) async throws {
        let req = NativeSSHPromptRespondRequest(
            promptId: promptID,
            accepted: accepted,
            secret: secret,
            remember: remember
        )
        let _: MeshOKResponse = try await ipc.request(
            method: "POST",
            path: "/v1/ssh/prompts/respond",
            body: req,
            timeout: timeout
        )
    }

    private func prepareKnownHosts(for configuration: SSHConnectionConfiguration) {
        let url = configuration.knownHostsPath.map { URL(fileURLWithPath: $0) } ?? SSHKnownHostsStore.defaultKnownHostsURL
        SSHKnownHostsStore.ensurePrepared(at: url)
    }

    private func startBridgeIfNeeded(
        configuration: SSHConnectionConfiguration,
        credentialStore: (any CredentialsStoring)?,
        interaction: SSHInteraction?,
        persistImmediately: Bool
    ) -> PromptBridge? {
        guard let interaction else { return nil }
        let bridge = PromptBridge(
            client: self,
            configuration: configuration,
            credentialStore: credentialStore,
            interaction: interaction,
            persistImmediately: persistImmediately
        )
        bridge.start()
        return bridge
    }

    private static func queryEncode(_ raw: String) -> String {
        var allowed = CharacterSet.urlQueryAllowed
        allowed.remove(charactersIn: "&=?+#/%")
        return raw.addingPercentEncoding(withAllowedCharacters: allowed) ?? raw
    }
}
#endif
