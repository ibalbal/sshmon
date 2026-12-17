import Foundation

/// Per-host SSH engine preference (P1-00 §10 Q48).
public enum AirTTYEnginePreference: String, Codable, CaseIterable, Hashable, Sendable {
    case auto
    case sshcore
    case openssh

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let raw = try container.decode(String.self)
        guard let preference = Self(rawValue: raw.isEmpty ? Self.auto.rawValue : raw) else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Invalid SSH engine preference: \(raw)")
        }
        self = preference
    }
}

/// Machine-readable SSH engine selection or availability reason.
public enum AirTTYEngineReason: String, Codable, CaseIterable, Hashable, Sendable {
    case proxyJump
    case fido2
    case gssapi
    case pkcs11
    case proxyCommand
    case platformUnsupported
    case meshPeer
}

/// Local configuration and platform evaluation from `POST /v1/conn/engine-options`.
public struct AirTTYEngineOptions: Codable, Hashable, Sendable {
    public struct Automatic: Codable, Hashable, Sendable {
        public var engine: AirTTYEngine?
        public var reasons: [AirTTYEngineReason]

        public init(engine: AirTTYEngine?, reasons: [AirTTYEngineReason] = []) {
            self.engine = engine
            self.reasons = reasons
        }
    }

    public struct Availability: Codable, Hashable, Sendable {
        public var available: Bool
        public var reasons: [AirTTYEngineReason]

        public init(available: Bool, reasons: [AirTTYEngineReason] = []) {
            self.available = available
            self.reasons = reasons
        }
    }

    public var auto: Automatic
    public var sshcore: Availability
    public var openssh: Availability

    public init(auto: Automatic, sshcore: Availability, openssh: Availability) {
        self.auto = auto
        self.sshcore = sshcore
        self.openssh = openssh
    }
}

struct AirTTYEngineOptionsRequest: Codable, Sendable {
    let target: AirTTYConnectionTarget
}
