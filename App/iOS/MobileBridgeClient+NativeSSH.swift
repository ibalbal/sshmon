import Foundation
import SSHMonCore
import SSHMonMobileCore

// MARK: - Native SSH Bridge Wire Models (matching mesh/sshcore & mesh/mobile)

public struct MobileSSHPromptItem: Identifiable, Codable, Equatable, Sendable {
    public var id: String { promptId }
    public var promptId: String
    public var sessionId: String
    public var kind: String
    public var host: String
    public var port: Int
    public var username: String
    public var algorithm: String
    public var fingerprint: String
    public var title: String
    public var instruction: String
    public var promptText: String
    public var echo: Bool

    public init(
        promptId: String = "",
        sessionId: String = "",
        kind: String = "oneTimeCode",
        host: String = "",
        port: Int = 22,
        username: String = "",
        algorithm: String = "",
        fingerprint: String = "",
        title: String = "",
        instruction: String = "",
        promptText: String = "",
        echo: Bool = false
    ) {
        self.promptId = promptId
        self.sessionId = sessionId
        self.kind = kind
        self.host = host
        self.port = port
        self.username = username
        self.algorithm = algorithm
        self.fingerprint = fingerprint
        self.title = title
        self.instruction = instruction
        self.promptText = promptText
        self.echo = echo
    }

    enum CodingKeys: String, CodingKey {
        case promptId, sessionId, kind, host, port, username
        case algorithm, fingerprint, title, instruction, promptText, echo
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        promptId = try c.decodeIfPresent(String.self, forKey: .promptId) ?? ""
        sessionId = try c.decodeIfPresent(String.self, forKey: .sessionId) ?? ""
        kind = try c.decodeIfPresent(String.self, forKey: .kind) ?? "oneTimeCode"
        host = try c.decodeIfPresent(String.self, forKey: .host) ?? ""
        port = try c.decodeIfPresent(Int.self, forKey: .port) ?? 22
        username = try c.decodeIfPresent(String.self, forKey: .username) ?? ""
        algorithm = try c.decodeIfPresent(String.self, forKey: .algorithm) ?? ""
        fingerprint = try c.decodeIfPresent(String.self, forKey: .fingerprint) ?? ""
        title = try c.decodeIfPresent(String.self, forKey: .title) ?? ""
        instruction = try c.decodeIfPresent(String.self, forKey: .instruction) ?? ""
        promptText = try c.decodeIfPresent(String.self, forKey: .promptText) ?? ""
        echo = try c.decodeIfPresent(Bool.self, forKey: .echo) ?? false
    }

    public var isHostKeyPrompt: Bool {
        kind == "hostKeyUnknown" || kind == "hostKeyChanged"
    }

    public var isHostKeyChanged: Bool {
        kind == "hostKeyChanged"
    }

    public var isOneTimeCode: Bool {
        kind == "oneTimeCode"
    }

    public var targetDisplay: String {
        port == 22 || port <= 0 ? host : "\(host):\(port)"
    }

    public var asMobilePromptEvent: MobilePromptEvent {
        MobilePromptEvent(
            id: promptId,
            check: MobileHostKeyCheck(
                scopeKey: "ssh:\(host):\(port)",
                target: targetDisplay,
                keyType: algorithm.isEmpty ? "ssh" : algorithm,
                fingerprint: fingerprint,
                isJumpHost: false,
                changed: isHostKeyChanged,
                previousKeyType: nil,
                previousFingerprint: nil
            )
        )
    }
}

public struct MobileNativeSSHJumpPayload: Codable, Sendable {
    public var id: String?
    public var host: String
    public var port: Int
    public var username: String
    public var authMethod: String
    public var password: String?
    public var privateKeyPEM: String?
    public var passphrase: String?

    public init(
        id: String? = nil,
        host: String,
        port: Int,
        username: String,
        authMethod: String,
        password: String? = nil,
        privateKeyPEM: String? = nil,
        passphrase: String? = nil
    ) {
        self.id = id
        self.host = host
        self.port = port
        self.username = username
        self.authMethod = authMethod
        self.password = (password?.isEmpty == false) ? password : nil
        self.privateKeyPEM = (privateKeyPEM?.isEmpty == false) ? privateKeyPEM : nil
        self.passphrase = (passphrase?.isEmpty == false) ? passphrase : nil
    }
}

extension MobileNativeSSHJumpPayload {
    init(endpoint: MobileBridgeJumpEndpoint) {
        self.init(
            id: endpoint.id,
            host: endpoint.host,
            port: endpoint.port,
            username: endpoint.auth.username,
            authMethod: endpoint.auth.method,
            password: endpoint.auth.password,
            privateKeyPEM: endpoint.auth.privateKeyPem,
            passphrase: endpoint.auth.passphrase
        )
    }
}

public struct MobileNativeSSHConnectionPayload: Codable, Sendable {
    public var serverId: String
    public var host: String
    public var port: Int
    public var username: String
    public var authMethod: String
    public var password: String?
    public var privateKeyPEM: String?
    public var passphrase: String?
    public var timeoutSeconds: Int
    public var bypassTUN: Bool
    public var peerNodeId: String?
    /// `"HOST_SSH"` routes via the peer's own loopback `sshd` (host/port ignored by Go); `nil` = `SUBNET_TCP`.
    public var peerRoute: String?
    public var jump: MobileNativeSSHJumpPayload?

    public init(
        serverId: String,
        host: String,
        port: Int,
        username: String,
        authMethod: String,
        password: String? = nil,
        privateKeyPEM: String? = nil,
        passphrase: String? = nil,
        timeoutSeconds: Int = 15,
        bypassTUN: Bool = false,
        peerNodeId: String? = nil,
        peerRoute: String? = nil,
        jump: MobileNativeSSHJumpPayload? = nil
    ) {
        self.serverId = serverId
        self.host = host
        self.port = port
        self.username = username
        self.authMethod = authMethod
        self.password = (password?.isEmpty == false) ? password : nil
        self.privateKeyPEM = (privateKeyPEM?.isEmpty == false) ? privateKeyPEM : nil
        self.passphrase = (passphrase?.isEmpty == false) ? passphrase : nil
        self.timeoutSeconds = timeoutSeconds
        self.bypassTUN = bypassTUN
        self.peerNodeId = (peerNodeId?.isEmpty == false) ? peerNodeId : nil
        self.peerRoute = (self.peerNodeId != nil && peerRoute?.isEmpty == false) ? peerRoute : nil
        self.jump = jump
    }
}

// MARK: - Native SSH Bridge Actions

extension MobileBridgeClient {
    private struct NativeBridgeEnvelopeError: Decodable {
        var ok: Bool?
        var error: String?
    }

    public func testSSHConnection(
        _ connection: MobileNativeSSHConnectionPayload,
        promptSessionID: String? = nil,
        timeoutSeconds: Int = 15
    ) async throws -> SSHConnectionProbeReport {
        struct Req: Encodable {
            var action = "testSSH"
            var connection: MobileNativeSSHConnectionPayload
            var promptSessionId: String?
            var timeoutSeconds: Int
        }
        let req = Req(
            connection: connection,
            promptSessionId: (promptSessionID?.isEmpty == false) ? promptSessionID : nil,
            timeoutSeconds: timeoutSeconds
        )
        let data = try await invokeEncodedMeshCallRaw(req)
        return try JSONDecoder().decode(SSHConnectionProbeReport.self, from: data)
    }

    public func generateEd25519Key(comment: String = "sshmon-ios") async throws -> GeneratedSSHKeyInfo {
        struct Req: Encodable {
            var action = "generateSSHKey"
            var comment: String
            var savePath: String = ""
            var overwrite: Bool = false
        }
        let data = try await invokeEncodedMeshCallRaw(Req(comment: comment))
        if let env = try? JSONDecoder().decode(NativeBridgeEnvelopeError.self, from: data),
           env.ok == false {
            throw MobileBridgeError.message(env.error ?? "生成 Ed25519 密钥失败")
        }
        return try JSONDecoder().decode(GeneratedSSHKeyInfo.self, from: data)
    }

    public func deploySSHPublicKey(
        _ connection: MobileNativeSSHConnectionPayload,
        publicKey: String,
        promptSessionID: String? = nil
    ) async throws -> SSHPublicKeyDeployResult {
        struct Req: Encodable {
            var action = "deploySSHKey"
            var connection: MobileNativeSSHConnectionPayload
            var publicKey: String
            var promptSessionId: String?
        }
        let req = Req(
            connection: connection,
            publicKey: publicKey,
            promptSessionId: (promptSessionID?.isEmpty == false) ? promptSessionID : nil
        )
        let data = try await invokeEncodedMeshCallRaw(req)
        if let env = try? JSONDecoder().decode(NativeBridgeEnvelopeError.self, from: data),
           env.ok == false,
           let err = env.error, !err.isEmpty {
            throw MobileBridgeError.message(err)
        }
        return try JSONDecoder().decode(SSHPublicKeyDeployResult.self, from: data)
    }

    public func pollSSHPrompts(sessionID: String, timeoutMs: Int = 2000) async throws -> [MobileSSHPromptItem] {
        struct Req: Encodable {
            var action = "pollSSHPrompts"
            var sessionId: String
            var timeoutMs: Int
        }
        struct Resp: Decodable {
            var ok: Bool?
            var error: String?
            var prompts: [MobileSSHPromptItem]?
        }
        let data = try await invokeEncodedMeshCallRaw(Req(sessionId: sessionID, timeoutMs: timeoutMs))
        let resp = try JSONDecoder().decode(Resp.self, from: data)
        if resp.ok == false, let err = resp.error, !err.isEmpty {
            throw MobileBridgeError.message(err)
        }
        return resp.prompts ?? []
    }

    public func respondSSHPrompt(
        promptID: String,
        accepted: Bool,
        secret: String = "",
        remember: Bool = false
    ) async throws {
        struct Req: Encodable {
            var action = "respondSSHPrompt"
            var promptId: String
            var accepted: Bool
            var secret: String
            var remember: Bool
        }
        let req = Req(promptId: promptID, accepted: accepted, secret: secret, remember: remember)
        let data = try await invokeEncodedMeshCallRaw(req)
        if let env = try? JSONDecoder().decode(NativeBridgeEnvelopeError.self, from: data),
           env.ok == false,
           let err = env.error, !err.isEmpty {
            throw MobileBridgeError.message(err)
        }
    }

    public func makeSSHPromptPollingTask(
        sessionID: String,
        timeoutMs: Int = 1200,
        lastDismissedAt: @MainActor @escaping () -> Date?,
        onPrompt: @MainActor @escaping (MobileSSHPromptItem) -> Void
    ) -> Task<Void, Never> {
        Task {
            while !Task.isCancelled {
                guard let items = try? await pollSSHPrompts(sessionID: sessionID, timeoutMs: timeoutMs) else {
                    try? await Task.sleep(for: .milliseconds(250))
                    continue
                }
                for item in items where !Task.isCancelled {
                    if let dismissed = await MainActor.run(body: lastDismissedAt) {
                        let elapsed = Date().timeIntervalSince(dismissed)
                        if elapsed < 0.4 {
                            try? await Task.sleep(for: .milliseconds(Int((0.4 - elapsed) * 1000)))
                        }
                    }
                    guard !Task.isCancelled else { return }
                    await MainActor.run { onPrompt(item) }
                }
            }
        }
    }
}
