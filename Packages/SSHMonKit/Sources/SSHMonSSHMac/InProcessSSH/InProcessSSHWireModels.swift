#if os(macOS)
import Foundation
import SSHMonCore

public struct InProcessMeshControlResponse: Codable, Equatable, Sendable {
    public var ok: Bool
    public var statusCode: Int
    public var body: String
    public var error: String
    public var totpRequired: Bool

    public init(
        ok: Bool = false,
        statusCode: Int = 0,
        body: String = "",
        error: String = "",
        totpRequired: Bool = false
    ) {
        self.ok = ok
        self.statusCode = statusCode
        self.body = body
        self.error = error
        self.totpRequired = totpRequired
    }

    enum CodingKeys: String, CodingKey {
        case ok, statusCode, body, error, totpRequired
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        ok = try c.decodeIfPresent(Bool.self, forKey: .ok) ?? false
        statusCode = try c.decodeIfPresent(Int.self, forKey: .statusCode) ?? 0
        error = try c.decodeIfPresent(String.self, forKey: .error) ?? ""
        totpRequired = try c.decodeIfPresent(Bool.self, forKey: .totpRequired) ?? false
        if try !c.contains(.body) || c.decodeNil(forKey: .body) {
            body = ""
        } else if let str = try? c.decode(String.self, forKey: .body) {
            body = str
        } else {
            let rawValue = try c.decode(InProcessRawJSONValue.self, forKey: .body)
            let encoded = try JSONEncoder().encode(rawValue)
            body = String(decoding: encoded, as: UTF8.self)
        }
    }
}

private enum InProcessRawJSONValue: Codable {
    case null
    case bool(Bool)
    case int(Int64)
    case uint(UInt64)
    case double(Double)
    case string(String)
    case array([InProcessRawJSONValue])
    case object([String: InProcessRawJSONValue])

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let boolVal = try? container.decode(Bool.self) {
            self = .bool(boolVal)
        } else if let intVal = try? container.decode(Int64.self) {
            self = .int(intVal)
        } else if let uintVal = try? container.decode(UInt64.self) {
            self = .uint(uintVal)
        } else if let doubleVal = try? container.decode(Double.self) {
            self = .double(doubleVal)
        } else if let stringVal = try? container.decode(String.self) {
            self = .string(stringVal)
        } else if let arrayVal = try? container.decode([InProcessRawJSONValue].self) {
            self = .array(arrayVal)
        } else if let objectVal = try? container.decode([String: InProcessRawJSONValue].self) {
            self = .object(objectVal)
        } else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Unsupported JSON value in meshControl body")
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null: try container.encodeNil()
        case .bool(let v): try container.encode(v)
        case .int(let v): try container.encode(v)
        case .uint(let v): try container.encode(v)
        case .double(let v): try container.encode(v)
        case .string(let v): try container.encode(v)
        case .array(let v): try container.encode(v)
        case .object(let v): try container.encode(v)
        }
    }
}

struct InProcessBaseEnvelope: Decodable {
    var ok: Bool?
    var error: String?
}

struct InProcessHostKeyCheck: Decodable, Sendable {
    var scopeKey: String
    var target: String
    var keyType: String
    var fingerprint: String
    var isJumpHost: Bool
    var changed: Bool
    var previousKeyType: String?
    var previousFingerprint: String?

    enum CodingKeys: String, CodingKey {
        case scopeKey, target, keyType, fingerprint, isJumpHost, changed, previousKeyType, previousFingerprint
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        scopeKey = try c.decodeIfPresent(String.self, forKey: .scopeKey) ?? ""
        target = try c.decodeIfPresent(String.self, forKey: .target) ?? ""
        keyType = try c.decodeIfPresent(String.self, forKey: .keyType) ?? ""
        fingerprint = try c.decodeIfPresent(String.self, forKey: .fingerprint) ?? ""
        isJumpHost = try c.decodeIfPresent(Bool.self, forKey: .isJumpHost) ?? false
        changed = try c.decodeIfPresent(Bool.self, forKey: .changed) ?? false
        previousKeyType = try c.decodeIfPresent(String.self, forKey: .previousKeyType)
        previousFingerprint = try c.decodeIfPresent(String.self, forKey: .previousFingerprint)
    }
}

struct InProcessPromptEvent: Decodable, Sendable {
    var id: String
    var check: InProcessHostKeyCheck
}

struct InProcessCollectorStartRequest: Encodable, Sendable {
    var transport: String?
    var connection: NativeSSHConnectionPayload?
    var peerNodeId: String?
    var isPeerSelfHost: Bool?
    var basicScript: String?
    var slowScript: String?
    var detailInitiallyActive: Bool?
    var promptSessionId: String?
    var timeoutSeconds: Int?
}

struct InProcessCollectorPollResponse: Decodable, Sendable {
    var state: String
    var lines: [String]?
    var prompt: InProcessPromptEvent?
    var error: String?

    enum CodingKeys: String, CodingKey {
        case state, lines, prompt, error
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        state = try c.decodeIfPresent(String.self, forKey: .state) ?? ""
        lines = try c.decodeIfPresent([String].self, forKey: .lines)
        prompt = try c.decodeIfPresent(InProcessPromptEvent.self, forKey: .prompt)
        error = try c.decodeIfPresent(String.self, forKey: .error)
    }
}

struct InProcessTerminalOpenRequest: Encodable, Sendable {
    var transport: String?
    var connection: NativeSSHConnectionPayload?
    var peerNodeId: String?
    var isPeerSelfHost: Bool?
    var cols: Int
    var rows: Int
    var term: String
    var promptSessionId: String?
    var timeoutSeconds: Int?
}

struct InProcessTerminalMetaEvent: Decodable, Sendable {
    var state: String
    var prompt: InProcessPromptEvent?
    var exitCode: Int?
    var error: String?
    var linkType: MeshLinkType?

    enum CodingKeys: String, CodingKey {
        case state, prompt, exitCode, error, linkType
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        state = try c.decodeIfPresent(String.self, forKey: .state) ?? ""
        prompt = try c.decodeIfPresent(InProcessPromptEvent.self, forKey: .prompt)
        exitCode = try c.decodeIfPresent(Int.self, forKey: .exitCode)
        error = try c.decodeIfPresent(String.self, forKey: .error)
        linkType = try c.decodeIfPresent(MeshLinkType.self, forKey: .linkType)
    }
}

struct InProcessExecScriptRequest: Encodable, Sendable {
    var connection: NativeSSHConnectionPayload
    var script: String
    var promptSessionId: String?
    var timeoutSeconds: Int?
}

struct InProcessExecScriptResponse: Decodable, Sendable {
    var ok: Bool
    var stdout: String
    var stderr: String
    var exitCode: Int32
    var error: String

    enum CodingKeys: String, CodingKey {
        case ok, stdout, stderr, exitCode, error
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        ok = try c.decodeIfPresent(Bool.self, forKey: .ok) ?? false
        stdout = try c.decodeIfPresent(String.self, forKey: .stdout) ?? ""
        stderr = try c.decodeIfPresent(String.self, forKey: .stderr) ?? ""
        exitCode = try c.decodeIfPresent(Int32.self, forKey: .exitCode) ?? -1
        error = try c.decodeIfPresent(String.self, forKey: .error) ?? ""
    }
}

struct InProcessOpenSFTPRequest: Encodable, Sendable {
    var transport: String?
    var connection: NativeSSHConnectionPayload?
    var peerNodeId: String?
    var isPeerSelfHost: Bool?
    var promptSessionId: String?
    var timeoutSeconds: Int?
}

enum InProcessWireHelper {
    /// Mobile/in-process `TransportMode` for the sandbox-compliant peer `HOST_SSH` tunnel.
    static let hostSSHTransport = "mesh_host_ssh"

    static func transportMode(for configuration: SSHConnectionConfiguration) -> String {
        if let peer = configuration.peerNodeID, !peer.isEmpty, configuration.usesPeerHostSSH {
            return hostSSHTransport
        }
        if !configuration.effectiveJumpChain.isEmpty { return "jump" }
        if let peer = configuration.peerNodeID, !peer.isEmpty {
            return "mesh_subnet"
        }
        return "direct"
    }

    static func encodeJSON<T: Encodable>(_ value: T) throws -> String {
        let data = try MeshJSON.makeEncoder().encode(value)
        return String(decoding: data, as: UTF8.self)
    }

    static func hostKeyRequest(for check: InProcessHostKeyCheck) -> SSHAuthenticationRequest {
        let algo = check.keyType.isEmpty ? nil : check.keyType
        let fp = check.fingerprint.isEmpty ? nil : check.fingerprint
        let targetLabel = (check.isJumpHost ? "跳板 · " : "") + check.target
        let promptText: String
        if check.changed {
            promptText = "警告：服务器 \(check.target) 的主机密钥已发生变化！请核对新的 \(algo ?? "SSH") 指纹后再决定是否信任。"
        } else {
            promptText = "首次连接服务器 \(check.target)，请核对 \(algo ?? "SSH") 主机密钥指纹。"
        }
        return SSHAuthenticationRequest(
            kind: .hostTrust,
            prompt: SSHOutputSanitizer.clean(promptText),
            fingerprint: fp,
            target: targetLabel,
            isJumpHost: check.isJumpHost,
            promptTitle: check.changed ? "服务器主机密钥已变更" : "确认首次连接的服务器",
            promptText: promptText,
            echo: false,
            hostKeyAlgorithm: algo,
            isHostKeyChanged: check.changed
        )
    }
}
#endif
