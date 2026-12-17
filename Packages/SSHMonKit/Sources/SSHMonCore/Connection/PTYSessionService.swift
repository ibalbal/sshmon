import Foundation

public protocol PTYSessionService: Sendable {
    func list(peerNodeID: String?) async throws -> [AirTTYPTYSessionInfo]
    func rename(ptySessionID: String, name: String, peerNodeID: String?) async throws -> AirTTYPTYSessionInfo
    func terminate(ptySessionID: String, peerNodeID: String?) async throws
}

public extension PTYSessionService {
    func list() async throws -> [AirTTYPTYSessionInfo] {
        try await list(peerNodeID: nil)
    }

    func rename(ptySessionID: String, name: String) async throws -> AirTTYPTYSessionInfo {
        try await rename(ptySessionID: ptySessionID, name: name, peerNodeID: nil)
    }

    func terminate(ptySessionID: String) async throws {
        try await terminate(ptySessionID: ptySessionID, peerNodeID: nil)
    }
}

public struct AirTTYPTYSessionInfo: Codable, Hashable, Sendable {
    public struct Opener: Codable, Hashable, Sendable {
        public enum Kind: String, Codable, Sendable {
            case thisDevice, ownDevice, share
        }

        public let kind: Kind
        public let deviceName: String
        public let shareID: String?
        public let shareLabel: String?
        public let shareExpiresAt: Date?

        private enum CodingKeys: String, CodingKey {
            case kind, deviceName, shareLabel, shareExpiresAt
            case shareID = "shareId"
        }
    }

    public struct AttachedDevice: Codable, Hashable, Sendable {
        public let deviceName: String
        public let isController: Bool
    }

    public let ptySessionID: String
    public internal(set) var shellGeneration: UInt64
    public var name: String
    public var nameIsDefault: Bool
    public let opener: Opener
    public let route: AirTTYRoute
    public let serverID: String?
    public let labels: [String: String]?
    public let attachments: [AttachedDevice]
    public let cols: UInt16
    public let rows: UInt16
    public let baseOffset: UInt64
    public let currentOffset: UInt64
    public let exited: Bool
    public let exitCode: Int32?
    public let createdAt: Date
    public let lastActivityAt: Date
    public let detachedAt: Date?

    private enum CodingKeys: String, CodingKey {
        case ptySessionID = "ptySessionId"
        case serverID = "serverId"
        case shellGeneration, name, nameIsDefault, opener, route, labels, attachments, cols, rows
        case baseOffset, currentOffset, exited, exitCode, createdAt, lastActivityAt, detachedAt
    }
}

struct AirTTYPTYSessionList: Codable, Sendable {
    let sessions: [AirTTYPTYSessionInfo]
}

struct AirTTYPTYSessionRename: Codable, Sendable {
    let name: String
}

struct AirTTYPTYSessionRemoved: Codable, Equatable, Sendable {
    let ptySessionID: String

    private enum CodingKeys: String, CodingKey {
        case ptySessionID = "ptySessionId"
    }
}

struct AirTTYClientPTYSessions: PTYSessionService {
    let http: AirTTYConnectionHTTP
    let events: ConnectionEventStore

    private func path(_ id: String? = nil, peer: String?) -> String {
        let suffix = id.map { "/" + AirTTYConnectionHTTP.segment($0) } ?? ""
        let query = peer.map { [URLQueryItem(name: "peerNodeId", value: $0)] } ?? []
        return AirTTYConnectionHTTP.path("/pty-sessions" + suffix, query: query)
    }

    func list(peerNodeID: String?) async throws -> [AirTTYPTYSessionInfo] {
        let response: AirTTYPTYSessionList = try await http.json("GET", path(peer: peerNodeID))
        return response.sessions
    }

    func rename(ptySessionID: String, name: String, peerNodeID: String?) async throws -> AirTTYPTYSessionInfo {
        try await http.json(
            "PATCH", path(ptySessionID, peer: peerNodeID),
            body: AirTTYConnectionJSON.makeEncoder().encode(AirTTYPTYSessionRename(name: name))
        )
    }

    func terminate(ptySessionID: String, peerNodeID: String?) async throws {
        try await http.empty("DELETE", path(ptySessionID, peer: peerNodeID))
        if peerNodeID == nil { await events.bindProvider(.pty(ptySessionID), to: nil) }
    }
}
