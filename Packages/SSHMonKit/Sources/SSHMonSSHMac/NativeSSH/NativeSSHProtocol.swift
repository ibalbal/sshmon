#if os(macOS)
import Foundation
import SSHMonCore

public struct NativeSSHTestRequest: Codable, Equatable, Sendable {
    public var connection: NativeSSHConnectionPayload
    public var promptSessionId: String?
    public var timeoutSeconds: Int?

    public init(connection: NativeSSHConnectionPayload, promptSessionId: String? = nil, timeoutSeconds: Int? = nil) {
        self.connection = connection
        self.promptSessionId = promptSessionId
        self.timeoutSeconds = timeoutSeconds
    }
}

public struct NativeSSHKeygenRequest: Codable, Equatable, Sendable {
    public var comment: String
    public var savePath: String?
    public var overwrite: Bool

    public init(comment: String, savePath: String? = nil, overwrite: Bool = false) {
        self.comment = comment
        self.savePath = savePath
        self.overwrite = overwrite
    }
}

public struct NativeSSHDeployKeyRequest: Codable, Equatable, Sendable {
    public var connection: NativeSSHConnectionPayload
    public var publicKey: String
    public var promptSessionId: String?

    public init(connection: NativeSSHConnectionPayload, publicKey: String, promptSessionId: String? = nil) {
        self.connection = connection
        self.publicKey = publicKey
        self.promptSessionId = promptSessionId
    }
}

public struct NativeSSHRTTRequest: Codable, Equatable, Sendable {
    public var serverId: String
    public var timeoutMs: Int?

    public init(serverId: String, timeoutMs: Int? = nil) {
        self.serverId = serverId
        self.timeoutMs = timeoutMs
    }
}

public struct NativeSSHRTTResponse: Codable, Equatable, Sendable {
    public var ok: Bool
    public var serverId: String
    public var rttMs: Int
    public var error: String

    public init(ok: Bool, serverId: String = "", rttMs: Int = 0, error: String = "") {
        self.ok = ok
        self.serverId = serverId
        self.rttMs = rttMs
        self.error = error
    }

    enum CodingKeys: String, CodingKey { case ok, serverId, rttMs, error }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        ok = try c.decodeIfPresent(Bool.self, forKey: .ok) ?? false
        serverId = try c.decodeIfPresent(String.self, forKey: .serverId) ?? ""
        rttMs = try c.decodeIfPresent(Int.self, forKey: .rttMs) ?? 0
        error = try c.decodeIfPresent(String.self, forKey: .error) ?? ""
    }
}

public struct NativeSSHForwardsSyncRequest: Codable, Equatable, Sendable {
    public var serverId: String
    public var connection: NativeSSHConnectionPayload?
    public var rules: [SSHPortForwardRule]
    public var promptSessionId: String?

    public init(
        serverId: String,
        connection: NativeSSHConnectionPayload? = nil,
        rules: [SSHPortForwardRule],
        promptSessionId: String? = nil
    ) {
        self.serverId = serverId
        self.connection = connection
        self.rules = rules
        self.promptSessionId = promptSessionId
    }
}

public struct NativeSSHForwardsSyncResponse: Codable, Equatable, Sendable {
    public var ok: Bool
    public var serverId: String
    public var statuses: [SSHPortForwardStatus]

    public init(ok: Bool = true, serverId: String = "", statuses: [SSHPortForwardStatus] = []) {
        self.ok = ok
        self.serverId = serverId
        self.statuses = statuses
    }

    enum CodingKeys: String, CodingKey { case ok, serverId, statuses }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        ok = try c.decodeIfPresent(Bool.self, forKey: .ok) ?? true
        serverId = try c.decodeIfPresent(String.self, forKey: .serverId) ?? ""
        statuses = try c.decodeIfPresent([SSHPortForwardStatus].self, forKey: .statuses) ?? []
    }
}

public struct NativeSSHDisconnectRequest: Codable, Equatable, Sendable {
    public var serverId: String

    public init(serverId: String) {
        self.serverId = serverId
    }
}

public struct NativeSSHTicketRequest: Codable, Equatable, Sendable {
    public var kind: String
    public var connection: NativeSSHConnectionPayload
    public var script: String?
    public var basicScript: String?
    public var slowScript: String?
    public var detailInitiallyActive: Bool?
    public var cols: Int?
    public var rows: Int?
    public var term: String?
    public var promptSessionId: String?
    public var timeoutSeconds: Int?

    public init(
        kind: String,
        connection: NativeSSHConnectionPayload,
        script: String? = nil,
        basicScript: String? = nil,
        slowScript: String? = nil,
        detailInitiallyActive: Bool? = nil,
        cols: Int? = nil,
        rows: Int? = nil,
        term: String? = nil,
        promptSessionId: String? = nil,
        timeoutSeconds: Int? = nil
    ) {
        self.kind = kind
        self.connection = connection
        self.script = script
        self.basicScript = basicScript
        self.slowScript = slowScript
        self.detailInitiallyActive = detailInitiallyActive
        self.cols = cols
        self.rows = rows
        self.term = term
        self.promptSessionId = promptSessionId
        self.timeoutSeconds = timeoutSeconds
    }
}

public struct NativeSSHTicketResponse: Codable, Equatable, Sendable {
    public var ticket: String
    public var expiresAt: String?

    public init(ticket: String, expiresAt: String? = nil) {
        self.ticket = ticket
        self.expiresAt = expiresAt
    }
}

public struct NativeSSHCWDRequest: Codable, Equatable, Sendable {
    public var serverId: String

    public init(serverId: String) {
        self.serverId = serverId
    }
}

public struct NativeSSHCWDResponse: Codable, Equatable, Sendable {
    public var ok: Bool
    public var serverId: String
    public var cwd: String
    public var error: String

    public init(ok: Bool, serverId: String = "", cwd: String = "", error: String = "") {
        self.ok = ok
        self.serverId = serverId
        self.cwd = cwd
        self.error = error
    }

    enum CodingKeys: String, CodingKey { case ok, serverId, cwd, error }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        ok = try c.decodeIfPresent(Bool.self, forKey: .ok) ?? false
        serverId = try c.decodeIfPresent(String.self, forKey: .serverId) ?? ""
        cwd = try c.decodeIfPresent(String.self, forKey: .cwd) ?? ""
        error = try c.decodeIfPresent(String.self, forKey: .error) ?? ""
    }
}

public struct DiscoveredSSHAgentSocket: Codable, Equatable, Hashable, Sendable, Identifiable {
    public var id: String { path }
    public var kind: String
    public var path: String

    public init(kind: String, path: String) {
        self.kind = kind
        self.path = path
    }
}

public struct NativeSSHAgentsResponse: Codable, Equatable, Sendable {
    public var ok: Bool
    public var agents: [DiscoveredSSHAgentSocket]

    public init(ok: Bool = true, agents: [DiscoveredSSHAgentSocket] = []) {
        self.ok = ok
        self.agents = agents
    }

    enum CodingKeys: String, CodingKey { case ok, agents }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        ok = try c.decodeIfPresent(Bool.self, forKey: .ok) ?? true
        agents = try c.decodeIfPresent([DiscoveredSSHAgentSocket].self, forKey: .agents) ?? []
    }
}

public struct NativeSSHPromptItem: Identifiable, Codable, Equatable, Sendable {
    public var id: String { promptId }
    public var promptId: String
    public var sessionId: String
    public var kind: String
    public var host: String
    public var port: Int
    public var username: String
    public var keyRef: String
    public var algorithm: String
    public var fingerprint: String
    public var title: String
    public var instruction: String
    public var promptText: String
    public var echo: Bool

    public init(
        promptId: String,
        sessionId: String = "",
        kind: String,
        host: String = "",
        port: Int = 22,
        username: String = "",
        keyRef: String = "",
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
        self.keyRef = keyRef
        self.algorithm = algorithm
        self.fingerprint = fingerprint
        self.title = title
        self.instruction = instruction
        self.promptText = promptText
        self.echo = echo
    }

    enum CodingKeys: String, CodingKey {
        case promptId, sessionId, kind, host, port, username, keyRef, algorithm, fingerprint, title, instruction, promptText, echo
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        promptId = try c.decodeIfPresent(String.self, forKey: .promptId) ?? ""
        sessionId = try c.decodeIfPresent(String.self, forKey: .sessionId) ?? ""
        kind = try c.decodeIfPresent(String.self, forKey: .kind) ?? ""
        host = try c.decodeIfPresent(String.self, forKey: .host) ?? ""
        port = try c.decodeIfPresent(Int.self, forKey: .port) ?? 22
        username = try c.decodeIfPresent(String.self, forKey: .username) ?? ""
        keyRef = try c.decodeIfPresent(String.self, forKey: .keyRef) ?? ""
        algorithm = try c.decodeIfPresent(String.self, forKey: .algorithm) ?? ""
        fingerprint = try c.decodeIfPresent(String.self, forKey: .fingerprint) ?? ""
        title = try c.decodeIfPresent(String.self, forKey: .title) ?? ""
        instruction = try c.decodeIfPresent(String.self, forKey: .instruction) ?? ""
        promptText = try c.decodeIfPresent(String.self, forKey: .promptText) ?? ""
        echo = try c.decodeIfPresent(Bool.self, forKey: .echo) ?? false
    }
}

public struct NativeSSHPromptPollResponse: Codable, Equatable, Sendable {
    public var prompts: [NativeSSHPromptItem]

    public init(prompts: [NativeSSHPromptItem] = []) {
        self.prompts = prompts
    }

    enum CodingKeys: String, CodingKey { case prompts }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        prompts = try c.decodeIfPresent([NativeSSHPromptItem].self, forKey: .prompts) ?? []
    }
}

public struct NativeSSHPromptRespondRequest: Codable, Equatable, Sendable {
    public var promptId: String
    public var accepted: Bool
    public var secret: String?
    public var remember: Bool

    public init(promptId: String, accepted: Bool, secret: String? = nil, remember: Bool = false) {
        self.promptId = promptId
        self.accepted = accepted
        self.secret = secret
        self.remember = remember
    }
}
#endif
