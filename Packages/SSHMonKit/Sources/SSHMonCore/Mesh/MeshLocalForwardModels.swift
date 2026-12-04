import Foundation

// MARK: - Multi-Region Relay & Zero-SSHD Localhost Port Forwarding Models

public struct MeshRelayRegion: Identifiable, Codable, Equatable, Sendable {
    public var id: String
    public var name: String
    public var host: String
    public var udpRelayPort: Int
    public var wssUrl: String

    public init(
        id: String,
        name: String = "",
        host: String = "",
        udpRelayPort: Int = 0,
        wssUrl: String = ""
    ) {
        self.id = id
        self.name = name
        self.host = host
        self.udpRelayPort = udpRelayPort
        self.wssUrl = wssUrl
    }

    enum CodingKeys: String, CodingKey {
        case id, name, host, udpRelayPort, wssUrl
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(String.self, forKey: .id) ?? ""
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? ""
        host = try c.decodeIfPresent(String.self, forKey: .host) ?? ""
        udpRelayPort = try c.decodeIfPresent(Int.self, forKey: .udpRelayPort) ?? 0
        wssUrl = try c.decodeIfPresent(String.self, forKey: .wssUrl) ?? ""
    }
}

public enum MeshLocalForwardPorts {
    public static let maxAllowedPorts = 32

    public static func parse(_ raw: String) -> [Int] {
        let parts = raw.components(separatedBy: CharacterSet(charactersIn: ",;\r\n\t "))
        var seen = Set<Int>()
        var result: [Int] = []
        for token in parts {
            let trimmed = token.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, let port = Int(trimmed), (1...65_535).contains(port) else {
                continue
            }
            if seen.insert(port).inserted {
                result.append(port)
                if result.count >= maxAllowedPorts {
                    break
                }
            }
        }
        return result.sorted()
    }

    public static func sanitize(_ ports: [Int]) -> [Int] {
        var seen = Set<Int>()
        var out: [Int] = []
        for p in ports where (1...65_535).contains(p) {
            if seen.insert(p).inserted {
                out.append(p)
                if out.count >= maxAllowedPorts {
                    break
                }
            }
        }
        return out.sorted()
    }

    public static func format(_ ports: [Int]) -> String {
        sanitize(ports).map(String.init).joined(separator: ", ")
    }
}

public struct MeshLocalForwardStatus: Identifiable, Codable, Equatable, Sendable {
    public var id: String
    public var peerNodeId: String
    public var localPort: Int
    public var remotePort: Int
    public var bindAddr: String
    public var localUrl: String
    public var activeConnections: Int
    public var bytesTx: Int64
    public var bytesRx: Int64
    public var linkType: MeshLinkType
    public var lastError: String
    public var createdAt: Date

    public init(
        id: String,
        peerNodeId: String,
        localPort: Int,
        remotePort: Int,
        bindAddr: String = "",
        localUrl: String = "",
        activeConnections: Int = 0,
        bytesTx: Int64 = 0,
        bytesRx: Int64 = 0,
        linkType: MeshLinkType = .disconnected,
        lastError: String = "",
        createdAt: Date = Date()
    ) {
        self.id = id
        self.peerNodeId = peerNodeId
        self.localPort = localPort
        self.remotePort = remotePort
        self.bindAddr = bindAddr.isEmpty ? "127.0.0.1:\(localPort)" : bindAddr
        self.localUrl = localUrl.isEmpty ? "http://127.0.0.1:\(localPort)" : localUrl
        self.activeConnections = activeConnections
        self.bytesTx = bytesTx
        self.bytesRx = bytesRx
        self.linkType = linkType
        self.lastError = lastError
        self.createdAt = createdAt
    }

    enum CodingKeys: String, CodingKey {
        case id, peerNodeId, localPort, remotePort, bindAddr, localUrl
        case activeConnections, bytesTx, bytesRx, linkType, lastError, createdAt
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        peerNodeId = try c.decodeIfPresent(String.self, forKey: .peerNodeId) ?? ""
        localPort = try c.decodeIfPresent(Int.self, forKey: .localPort) ?? 0
        remotePort = try c.decodeIfPresent(Int.self, forKey: .remotePort) ?? 0
        let decodedBind = try c.decodeIfPresent(String.self, forKey: .bindAddr) ?? ""
        bindAddr = decodedBind.isEmpty && localPort > 0 ? "127.0.0.1:\(localPort)" : decodedBind
        let decodedURL = try c.decodeIfPresent(String.self, forKey: .localUrl) ?? ""
        localUrl = decodedURL.isEmpty && localPort > 0 ? "http://127.0.0.1:\(localPort)" : decodedURL
        activeConnections = try c.decodeIfPresent(Int.self, forKey: .activeConnections) ?? 0
        bytesTx = try c.decodeIfPresent(Int64.self, forKey: .bytesTx) ?? 0
        bytesRx = try c.decodeIfPresent(Int64.self, forKey: .bytesRx) ?? 0
        linkType = try c.decodeIfPresent(MeshLinkType.self, forKey: .linkType) ?? .disconnected
        lastError = try c.decodeIfPresent(String.self, forKey: .lastError) ?? ""
        createdAt = try c.decodeIfPresent(Date.self, forKey: .createdAt) ?? Date(timeIntervalSince1970: 0)
    }
}

public struct MeshStartLocalForwardRequest: Codable, Equatable, Sendable {
    public var peerNodeId: String
    public var remotePort: Int
    public var localPort: Int

    public init(peerNodeId: String, remotePort: Int, localPort: Int = 0) {
        self.peerNodeId = peerNodeId
        self.remotePort = remotePort
        self.localPort = localPort
    }
}

public struct MeshStopLocalForwardRequest: Codable, Equatable, Sendable {
    public var id: String
    public var localPort: Int

    public init(id: String = "", localPort: Int = 0) {
        self.id = id
        self.localPort = localPort
    }
}

public struct MeshLocalForwardsResponse: Codable, Equatable, Sendable {
    public var ok: Bool
    public var forward: MeshLocalForwardStatus?
    public var forwards: [MeshLocalForwardStatus]

    public init(ok: Bool = true, forward: MeshLocalForwardStatus? = nil, forwards: [MeshLocalForwardStatus] = []) {
        self.ok = ok
        self.forward = forward
        self.forwards = forwards
    }

    enum CodingKeys: String, CodingKey {
        case ok, forward, forwards
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        ok = try c.decodeIfPresent(Bool.self, forKey: .ok) ?? true
        forward = try c.decodeIfPresent(MeshLocalForwardStatus.self, forKey: .forward)
        forwards = try c.decodeIfPresent([MeshLocalForwardStatus].self, forKey: .forwards) ?? []
    }
}

public struct MeshHibernateStateResponse: Codable, Equatable, Sendable {
    public var ok: Bool
    public var hibernated: Bool
    public var status: MeshDaemonStatus

    public init(ok: Bool = true, hibernated: Bool = false, status: MeshDaemonStatus = MeshDaemonStatus()) {
        self.ok = ok
        self.hibernated = hibernated
        self.status = status
    }
}
