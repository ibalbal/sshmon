import Foundation

/// SSE 游标。水位位于 `<epoch>:<seq>`，快照边界的 JSON 仅包含 epoch。
public struct AirTTYEventCursor: Hashable, Sendable {
    public let epoch: String
    public let sequence: UInt64

    public init?(_ rawValue: String) {
        let parts = rawValue.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
        guard parts.count == 2, !parts[0].isEmpty,
              parts[0].utf8.allSatisfy({ $0 >= 0x20 && $0 != 0x7F }),
              parts[1].utf8.allSatisfy({ (48...57).contains($0) }),
              let sequence = UInt64(parts[1]) else { return nil }
        epoch = String(parts[0])
        self.sequence = sequence
    }

    public var rawValue: String { "\(epoch):\(sequence)" }
}

public struct AirTTYSnapshotBoundary: Codable, Hashable, Sendable {
    public let epoch: String

    public init(epoch: String) { self.epoch = epoch }
}

struct AirTTYDaemonStatusEvent: Codable, Equatable, Sendable {
    let revision: UInt64
}

/// Preserve only the session identifier when a state (including its K4 outcome) fails strict decoding.
/// A cursor replay must never turn a known protocol error into a successful authorization.
struct AirTTYInvalidStateEvent: Error, Decodable {
    let sessionID: String
    private enum CodingKeys: String, CodingKey { case sessionID = "sessionId" }
}

enum AirTTYSSEEventPayload: Equatable, Sendable {
    case snapshot(AirTTYSnapshotBoundary)
    case snapshotEnd(AirTTYSnapshotBoundary)
    case prompt(AirTTYPrompt)
    case promptClosed(AirTTYPromptClosedEvent)
    case route(AirTTYRouteEvent)
    case state(AirTTYStateEvent)
    case daemonStatus(AirTTYDaemonStatusEvent)
    case ptySession(AirTTYPTYSessionInfo)
    case ptySessionRemoved(AirTTYPTYSessionRemoved)

    init(type: AirTTYSSEEventType, data: Data) throws {
        let decoder = AirTTYConnectionJSON.makeDecoder()
        switch type {
        case .snapshot: self = .snapshot(try decoder.decode(AirTTYSnapshotBoundary.self, from: data))
        case .snapshotEnd: self = .snapshotEnd(try decoder.decode(AirTTYSnapshotBoundary.self, from: data))
        case .prompt, .promptClosed, .authResult:
            throw AirTTYConnectionHTTP.protocolError("Directed event on public cursor")
        case .route: self = .route(try decoder.decode(AirTTYRouteEvent.self, from: data))
        case .state:
            do {
                self = .state(try decoder.decode(AirTTYStateEvent.self, from: data))
            } catch {
                if let invalid = try? decoder.decode(AirTTYInvalidStateEvent.self, from: data) { throw invalid }
                throw error
            }
        case .ptySession: self = .ptySession(try decoder.decode(AirTTYPTYSessionInfo.self, from: data))
        case .ptySessionRemoved: self = .ptySessionRemoved(try decoder.decode(AirTTYPTYSessionRemoved.self, from: data))
        case .daemonStatus: self = .daemonStatus(try decoder.decode(AirTTYDaemonStatusEvent.self, from: data))
        }
    }
}

struct AirTTYSSEEventEnvelope: Equatable, Sendable {
    let cursor: AirTTYEventCursor
    let payload: AirTTYSSEEventPayload
}
