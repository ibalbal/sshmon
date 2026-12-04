#if os(macOS)
import Foundation
import SSHMonCore

public struct InProcessSSHClient: Sendable {
    public let backend: any SSHInProcessCoreBackend

    public init(backend: any SSHInProcessCoreBackend) {
        self.backend = backend
    }

    public static func current() throws -> InProcessSSHClient {
        guard let backend = SSHInProcessCoreRegistry.shared.effectiveSSHBackend else {
            throw InProcessSSHError.backendUnavailable
        }
        return InProcessSSHClient(backend: backend)
    }

    public static func currentClientSSH() throws -> InProcessSSHClient {
        try current()
    }

    public func rawMeshCall(requestJSON: String) async -> String {
        let core = backend
        return await Task.detached(priority: .userInitiated) { core.meshCall(requestJSON: requestJSON) }.value
    }

    public func meshCall<Req: Encodable, Resp: Decodable>(
        _ request: Req,
        as responseType: Resp.Type = Resp.self
    ) async throws -> Resp {
        let raw = await rawMeshCall(requestJSON: try InProcessWireHelper.encodeJSON(request))
        let data = Data(raw.utf8)
        if let env = try? JSONDecoder().decode(InProcessBaseEnvelope.self, from: data), env.ok == false {
            throw InProcessSSHError.bridgeError(env.error ?? "内建 SSH 引擎操作失败")
        }
        do {
            return try MeshJSON.makeDecoder().decode(Resp.self, from: data)
        } catch {
            throw InProcessSSHError.decodingFailed(error.localizedDescription)
        }
    }

    public func meshControl(
        method: String,
        path: String,
        body: String? = nil
    ) async throws -> InProcessMeshControlResponse {
        struct Req: Encodable { var action = "meshControl"; var method: String; var path: String; var body: String? }
        let raw = await rawMeshCall(requestJSON: try InProcessWireHelper.encodeJSON(Req(method: method, path: path, body: body)))
        do {
            return try MeshJSON.makeDecoder().decode(InProcessMeshControlResponse.self, from: Data(raw.utf8))
        } catch {
            throw InProcessSSHError.decodingFailed(error.localizedDescription)
        }
    }

    public func meshStatus() async throws -> MeshDaemonStatus {
        let response = try await meshControl(method: "GET", path: "/v1/status")
        guard (200..<300).contains(response.statusCode) else {
            throw InProcessSSHError.bridgeError(response.error.isEmpty ? "HTTP \(response.statusCode)" : response.error)
        }
        return try MeshJSON.makeDecoder().decode(MeshDaemonStatus.self, from: Data(response.body.utf8))
    }

    public func pingPeer(
        nodeID: String,
        preferCached: Bool = false,
        maxAgeMs: Int64? = nil
    ) async throws -> MeshPeerRuntimeStatus {
        let req = MeshPingPeerRequest(
            nodeId: nodeID,
            preferCached: preferCached ? true : nil,
            maxAgeMs: preferCached ? maxAgeMs : nil
        )
        let body = try InProcessWireHelper.encodeJSON(req)
        let response = try await meshControl(method: "POST", path: "/v1/peers/ping", body: body)
        guard (200..<300).contains(response.statusCode) else {
            throw InProcessSSHError.bridgeError(response.error.isEmpty ? "HTTP \(response.statusCode)" : response.error)
        }
        return try MeshJSON.makeDecoder().decode(MeshPeerRuntimeStatus.self, from: Data(response.body.utf8))
    }

    public func testConnection(
        configuration: SSHConnectionConfiguration,
        credentialStore: (any CredentialsStoring)? = nil,
        interaction: SSHInteraction? = nil,
        timeout: TimeInterval = 35
    ) async throws -> SSHConnectionProbeReport {
        try SSHConfigurationValidator.validateJumpRoute(configuration)
        prepareKnownHosts(for: configuration)
        let bridge = startBridgeIfNeeded(configuration: configuration, credentialStore: credentialStore, interaction: interaction, persistImmediately: false)
        defer { bridge?.stop() }

        struct Req: Encodable {
            var action = "testSSH"
            var connection: NativeSSHConnectionPayload
            var promptSessionId: String?
            var timeoutSeconds: Int
        }
        let payload = NativeSSHConnectionPayload.from(configuration: configuration, credentialStore: credentialStore)
        let req = Req(connection: payload, promptSessionId: bridge?.sessionID, timeoutSeconds: max(5, min(300, Int(timeout.rounded(.up)))))
        let raw = await rawMeshCall(requestJSON: try InProcessWireHelper.encodeJSON(req))
        let report: SSHConnectionProbeReport
        do {
            report = try JSONDecoder().decode(SSHConnectionProbeReport.self, from: Data(raw.utf8))
        } catch {
            throw InProcessSSHError.decodingFailed(error.localizedDescription)
        }
        if report.ok || report.authenticated { _ = bridge?.persistSavedCredentials() }
        return report
    }

    public func generateEd25519Key(comment: String, savePath: String = "", overwrite: Bool = false) async throws -> GeneratedSSHKeyInfo {
        struct Req: Encodable { var action = "generateSSHKey"; var comment: String; var savePath: String; var overwrite: Bool }
        return try await meshCall(Req(comment: comment, savePath: savePath, overwrite: overwrite), as: GeneratedSSHKeyInfo.self)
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
        let bridge = startBridgeIfNeeded(configuration: configuration, credentialStore: credentialStore, interaction: interaction, persistImmediately: false)
        defer { bridge?.stop() }

        struct Req: Encodable {
            var action = "deploySSHKey"
            var connection: NativeSSHConnectionPayload
            var publicKey: String
            var promptSessionId: String?
            var timeoutSeconds: Int
        }
        let payload = NativeSSHConnectionPayload.from(configuration: configuration, credentialStore: credentialStore)
        let req = Req(connection: payload, publicKey: publicKey, promptSessionId: bridge?.sessionID, timeoutSeconds: max(5, min(300, Int(timeout.rounded(.up)))))
        let raw = await rawMeshCall(requestJSON: try InProcessWireHelper.encodeJSON(req))
        let data = Data(raw.utf8)
        if let env = try? JSONDecoder().decode(InProcessBaseEnvelope.self, from: data), env.ok == false, let err = env.error, !err.isEmpty {
            throw InProcessSSHError.bridgeError(err)
        }
        let result: SSHPublicKeyDeployResult
        do {
            result = try JSONDecoder().decode(SSHPublicKeyDeployResult.self, from: data)
        } catch {
            throw InProcessSSHError.decodingFailed(error.localizedDescription)
        }
        if result.ok { _ = bridge?.persistSavedCredentials() }
        return result
    }

    public func measureRTT(serverID: String, timeoutMs: Int = 3_000) async throws -> NativeSSHRTTResponse {
        struct Req: Encodable { var action = "measureSSHRTT"; var serverId: String; var timeoutMs: Int }
        let raw = await rawMeshCall(requestJSON: try InProcessWireHelper.encodeJSON(Req(serverId: serverID, timeoutMs: max(500, min(30_000, timeoutMs)))))
        do {
            return try JSONDecoder().decode(NativeSSHRTTResponse.self, from: Data(raw.utf8))
        } catch {
            throw InProcessSSHError.decodingFailed(error.localizedDescription)
        }
    }

    private static let outOfBandCWDProbeScript = """
    uid=$(id -u 2>/dev/null)
    if [ -d /proc ]; then
      for p in $(ps -u "${uid:-$(whoami)}" -o pid=,tty=,comm= 2>/dev/null | awk '$2 != "?" && $2 != "??" && ($3 ~ /^(bash|zsh|fish|sh|dash|ash|ksh|nu|-bash|-zsh|-fish|-sh)$/) { a[NR]=$1 } END { for (i=NR; i>=1; i--) print a[i] }'); do
        if [ -r "/proc/$p/cwd" ]; then
          d=$(readlink "/proc/$p/cwd" 2>/dev/null)
          if [ -n "$d" ] && [ -d "$d" ]; then printf '%s\\n' "$d"; exit 0; fi
        fi
      done
    fi
    if command -v lsof >/dev/null 2>&1; then
      p=$(ps -u "${uid:-$(whoami)}" -o pid=,tty=,comm= 2>/dev/null | awk '$2 != "??" && $2 != "?" && ($3 ~ /^-?(zsh|bash|fish|sh)$/) { last=$1 } END { print last }')
      if [ -n "$p" ]; then
        d=$(lsof -a -p "$p" -d cwd -Fn 2>/dev/null | sed -n 's/^n//p' | head -n 1)
        if [ -n "$d" ] && [ -d "$d" ]; then printf '%s\\n' "$d"; exit 0; fi
      fi
    fi
    pwd
    """

    /// Probes the remote shell's active working directory out-of-band over the pooled SSH connection
    /// without injecting any escape sequences into interactive PTY streams.
    public func probeWorkingDirectory(
        configuration: SSHConnectionConfiguration,
        credentialStore: (any CredentialsStoring)? = nil,
        timeout: TimeInterval = 5
    ) async -> String? {
        var silentConfig = configuration
        silentConfig.allowsAuthenticationInteraction = false
        guard let res = try? await execScript(
            configuration: silentConfig,
            script: Self.outOfBandCWDProbeScript,
            timeout: max(3, timeout),
            credentialStore: credentialStore,
            interaction: nil
        ), res.exitCode == 0 else {
            return nil
        }
        let firstLine = res.standardOutput
            .split(whereSeparator: \.isNewline)
            .first
            .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
        return (firstLine?.isEmpty == false) ? firstLine : nil
    }

    public static func discoverLocalAgentSockets() -> [DiscoveredSSHAgentSocket] {
        var results: [DiscoveredSSHAgentSocket] = []
        var seen: Set<String> = []
        let fm = FileManager.default
        func appendIfSocket(kind: String, rawPath: String) {
            let expanded = NSString(string: rawPath).expandingTildeInPath
            guard !expanded.isEmpty, seen.insert(expanded).inserted else { return }
            var st = stat()
            guard lstat(expanded, &st) == 0, (st.st_mode & S_IFMT) == S_IFSOCK else { return }
            if fm.fileExists(atPath: expanded) {
                results.append(DiscoveredSSHAgentSocket(kind: kind, path: expanded))
            }
        }
        if let envSock = ProcessInfo.processInfo.environment["SSH_AUTH_SOCK"], !envSock.isEmpty {
            appendIfSocket(kind: "system", rawPath: envSock)
        }
        appendIfSocket(kind: "1password", rawPath: SSHConfigImporter.onePasswordAgentSocketPath)
        appendIfSocket(kind: "secretive", rawPath: SSHConfigImporter.secretiveAgentSocketPath)
        return results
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
            bridge = startBridgeIfNeeded(configuration: configuration, credentialStore: credentialStore, interaction: interaction, persistImmediately: false)
            payload = NativeSSHConnectionPayload.from(configuration: configuration, credentialStore: credentialStore)
        }
        defer { bridge?.stop() }

        struct Req: Encodable {
            var action = "syncPortForwards"
            var serverId: String
            var connection: NativeSSHConnectionPayload?
            var rules: [SSHPortForwardRule]
            var promptSessionId: String?
            var timeoutSeconds: Int?
        }
        let req = Req(serverId: serverID, connection: payload, rules: rules, promptSessionId: bridge?.sessionID, timeoutSeconds: max(5, min(300, Int(timeout.rounded(.up)))))
        let response: NativeSSHForwardsSyncResponse = try await meshCall(req)
        if response.ok { _ = bridge?.persistSavedCredentials() }
        return response.statuses
    }

    public func listPortForwards(serverID: String) async throws -> [SSHPortForwardStatus] {
        struct Req: Encodable { var action = "listPortForwards"; var serverId: String }
        let response: NativeSSHForwardsSyncResponse = try await meshCall(Req(serverId: serverID))
        return response.statuses
    }

    public func disconnect(serverID: String) async throws {
        struct Req: Encodable { var action = "disconnectSSH"; var serverId: String }
        let _: MeshOKResponse = try await meshCall(Req(serverId: serverID))
    }

    public func resetKnownHost(host: String, port: Int = 22, knownHostsPath: String? = nil) async throws {
        struct Req: Encodable { var action = "resetKnownHost"; var host: String; var port: Int; var knownHostsPath: String? }
        let _: MeshOKResponse = try await meshCall(Req(host: host, port: port, knownHostsPath: knownHostsPath))
    }

    public func resetKnownHostSync(host: String, port: Int = 22, knownHostsPath: String? = nil) throws {
        struct Req: Encodable { var action = "resetKnownHost"; var host: String; var port: Int; var knownHostsPath: String? }
        let raw = backend.meshCall(requestJSON: try InProcessWireHelper.encodeJSON(Req(host: host, port: port, knownHostsPath: knownHostsPath)))
        let env = try JSONDecoder().decode(InProcessBaseEnvelope.self, from: Data(raw.utf8))
        guard env.ok == true else {
            throw InProcessSSHError.bridgeError(env.error ?? "重置主机指纹失败")
        }
    }

    public func pollPrompts(sessionID: String, timeoutMs: Int = 5_000) async throws -> [NativeSSHPromptItem] {
        struct Req: Encodable { var action = "pollSSHPrompts"; var sessionId: String; var timeoutMs: Int }
        let response: NativeSSHPromptPollResponse = try await meshCall(Req(sessionId: sessionID, timeoutMs: max(200, min(30_000, timeoutMs))))
        return response.prompts
    }

    public func respondPrompt(promptID: String, accepted: Bool, secret: String? = nil, remember: Bool = false) async throws {
        struct Req: Encodable { var action = "respondSSHPrompt"; var promptId: String; var accepted: Bool; var secret: String?; var remember: Bool }
        _ = await rawMeshCall(requestJSON: try InProcessWireHelper.encodeJSON(Req(promptId: promptID, accepted: accepted, secret: secret, remember: remember)))
    }

    @discardableResult
    public func respondHostKeyPrompt(promptID: String, approved: Bool) -> Bool {
        backend.respondPrompt(promptID: promptID, approved: approved)
    }

    public func execScript(
        configuration: SSHConnectionConfiguration,
        script: String,
        timeout: TimeInterval = 120,
        credentialStore: (any CredentialsStoring)? = nil,
        interaction: SSHInteraction? = nil
    ) async throws -> SSHCommandResult {
        try SSHArguments.validate(configuration)
        prepareKnownHosts(for: configuration)
        let bridge = startBridgeIfNeeded(configuration: configuration, credentialStore: credentialStore, interaction: interaction, persistImmediately: false)
        defer { bridge?.stop() }

        let req = InProcessExecScriptRequest(
            connection: NativeSSHConnectionPayload.from(configuration: configuration, credentialStore: credentialStore),
            script: script,
            promptSessionId: bridge?.sessionID,
            timeoutSeconds: max(5, min(600, Int(timeout.rounded(.up))))
        )
        let reqJSON = try InProcessWireHelper.encodeJSON(req)
        let core = backend
        let raw = await Task.detached(priority: .userInitiated) { core.execScript(requestJSON: reqJSON) }.value
        if let bridgeReason = bridge?.cancellationReason { throw bridgeReason }

        let response: InProcessExecScriptResponse
        do {
            response = try JSONDecoder().decode(InProcessExecScriptResponse.self, from: Data(raw.utf8))
        } catch {
            throw InProcessSSHError.decodingFailed(error.localizedDescription)
        }
        let cleanStdout = bridge?.redact(response.stdout) ?? SSHOutputSanitizer.clean(response.stdout)
        var cleanStderr = bridge?.redact(response.stderr) ?? SSHOutputSanitizer.clean(response.stderr)
        if !response.ok {
            if response.exitCode == 124 { throw SSHError.timedOut }
            let detail = response.error.isEmpty ? cleanStderr : response.error
            if detail.lowercased().contains("output limit") || detail.lowercased().contains("exceeded") {
                throw SSHError.outputLimitExceeded
            }
            throw NativeSSHErrorClassifier.classify(stderr: detail, bridgeReason: bridge?.cancellationReason)
        }
        if response.exitCode == 0, let bridge, !bridge.persistSavedCredentials() {
            cleanStderr += "\n凭据未能保存到钥匙串，本次连接不受影响。"
        }
        return SSHCommandResult(standardOutput: cleanStdout, standardError: cleanStderr, exitCode: response.exitCode)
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
        let bridge = PromptBridge(client: self, configuration: configuration, credentialStore: credentialStore, interaction: interaction, persistImmediately: persistImmediately)
        bridge.start()
        return bridge
    }
}
#endif
