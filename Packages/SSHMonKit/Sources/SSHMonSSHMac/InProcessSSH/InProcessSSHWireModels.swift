#if os(macOS)
import Foundation
import SSHMonCore

struct InProcessBaseEnvelope: Decodable {
    var ok: Bool?
    var error: String?
}

struct InProcessCollectorStartRequest: Encodable, Sendable {
    var transport: String?
    var connection: NativeSSHConnectionPayload?
    var peerNodeId: String?
    var isPeerSelfHost: Bool?
    var basicScript: String?
    var slowScript: String?
    var detailInitiallyActive: Bool?
    var timeoutSeconds: Int?
}

struct InProcessTerminalOpenRequest: Encodable, Sendable {
    var transport: String?
    var connection: NativeSSHConnectionPayload?
    var peerNodeId: String?
    var isPeerSelfHost: Bool?
    var cols: Int
    var rows: Int
    var term: String
    var timeoutSeconds: Int?
}

struct InProcessExecScriptRequest: Encodable, Sendable {
    var connection: NativeSSHConnectionPayload
    var script: String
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
}
#endif
