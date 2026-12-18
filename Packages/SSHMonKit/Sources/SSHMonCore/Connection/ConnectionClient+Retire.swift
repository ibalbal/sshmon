import Foundation
import os

/// The retirement endpoint adds an ordering field to the flat target declaration.
struct AirTTYRetireRequest: Codable, Sendable {
    let target: AirTTYConnectionTarget
    let publishSeq: UInt64

    private enum CodingKeys: String, CodingKey { case publishSeq }

    init(target: AirTTYConnectionTarget, publishSeq: UInt64) {
        self.target = target
        self.publishSeq = publishSeq
    }

    init(from decoder: Decoder) throws {
        target = try AirTTYConnectionTarget(from: decoder)
        let container = try decoder.container(keyedBy: CodingKeys.self)
        publishSeq = try container.decode(UInt64.self, forKey: .publishSeq)
        guard publishSeq > 0 else {
            throw DecodingError.dataCorruptedError(forKey: .publishSeq, in: container, debugDescription: "Invalid publication sequence")
        }
    }

    func encode(to encoder: Encoder) throws {
        try target.encode(to: encoder)
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(publishSeq, forKey: .publishSeq)
    }
}

extension ConnectionClient {
    private func retire(_ target: AirTTYConnectionTarget, publishSeq: UInt64) async throws {
        let request = AirTTYRetireRequest(target: target, publishSeq: publishSeq)
        try await http.empty(
            "POST", AirTTYConnectionHTTP.path("/servers/\(AirTTYConnectionHTTP.segment(target.serverID))/retire"),
            body: AirTTYConnectionJSON.makeEncoder().encode(request)
        )
    }

    func scheduleRetirement(
        _ target: AirTTYConnectionTarget, snapshot: AirTTYAuthSnapshot, registry: AirTTYCredentialBindingRegistry?
    ) {
        guard let registry, snapshot.publishSeq > 0 else { return }
        Task {
            guard registry.isCurrent(snapshot, target: target) else { return }
            do {
                let current = snapshot.revisions.declare(target)
                try await retire(current, publishSeq: snapshot.publishSeq)
                if case .jump(let id) = target.credentialRef {
                    // Jump probes and transit records use different IDs for the same publication.
                    var transit = current
                    transit.serverID = id.uuidString.lowercased()
                    try await retire(transit, publishSeq: snapshot.publishSeq)
                }
            } catch {
                Logger(subsystem: "com.airtty", category: "connection").error("Failed to retire superseded SSH declarations")
            }
        }
    }
}
