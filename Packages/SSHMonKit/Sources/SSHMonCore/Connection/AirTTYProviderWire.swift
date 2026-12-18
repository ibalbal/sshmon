import Foundation

/// A directed, silent request. It never enters the interactive prompt queue.
public struct AirTTYCredentialPrompt: Codable, Equatable, Sendable {
    public enum Kind: String, Codable, Sendable { case credential }
    public enum Need: String, Codable, Sendable {
        case password, privateKey, passphrase, certificatePEM, externalKeyCertificates
    }

    public struct Endpoint: Codable, Equatable, Sendable {
        public let index: Int
        public let role: String
        public let recordID: String
        public let host: String
        public let port: Int
        public let username: String

        enum CodingKeys: String, CodingKey {
            case index, role, recordID = "recordId", host, port, username
        }
    }

    public let kind: Kind
    public let promptID: String
    public let flightID: String
    public let attemptID: String
    public let requestIDs: [String]
    public let serverID: String
    public let endpoint: Endpoint
    public let credentialRevision: String
    public let need: [Need]

    enum CodingKeys: String, CodingKey {
        case kind, promptID = "promptId", flightID = "flightId", attemptID = "attemptId"
        case requestIDs = "requestIds", serverID = "serverId", endpoint, credentialRevision, need
    }
}

public struct AirTTYCredentialAnswer: Encodable, Sendable {
    public enum Material: Sendable {
        case password(String)
        case privateKey(String)
        case passphrase(String)
        case certificatePEM(String)
        case externalKeyCertificates([String: String])
    }

    public enum Result: Sendable {
        case available([Material])
        case missing, stale, cancelled, unavailable
    }

    public let promptID: String
    public let result: Result

    public init(promptID: String, result: Result) {
        self.promptID = promptID
        self.result = result
    }

    private enum CodingKeys: String, CodingKey {
        case promptID = "promptId", result, accepted
        case password, privateKey, passphrase, certificatePEM, externalKeyCertificates
    }

    public func encode(to encoder: Encoder) throws {
        var fields = encoder.container(keyedBy: CodingKeys.self)
        try fields.encode(promptID, forKey: .promptID)
        let status: String
        switch result {
        case .missing: status = "missing"
        case .stale: status = "stale"
        case .cancelled: status = "cancelled"
        case .unavailable: status = "unavailable"
        case .available(let materials):
            status = "available"
            var sent = Set<CodingKeys>()
            func put(_ value: some Encodable, _ key: CodingKeys) throws {
                guard sent.insert(key).inserted else {
                    throw EncodingError.invalidValue(key, .init(codingPath: encoder.codingPath,
                                                                debugDescription: "Duplicate credential field"))
                }
                try fields.encode(value, forKey: key)
            }
            guard !materials.isEmpty else {
                throw EncodingError.invalidValue(status, .init(codingPath: encoder.codingPath,
                                                               debugDescription: "Missing credential fields"))
            }
            for material in materials {
                switch material {
                case .password(let value): try put(value, .password)
                case .privateKey(let value): try put(value, .privateKey)
                case .passphrase(let value): try put(value, .passphrase)
                case .certificatePEM(let value): try put(value, .certificatePEM)
                case .externalKeyCertificates(let value): try put(value, .externalKeyCertificates)
                }
            }
        }
        try fields.encode(status, forKey: .result)
        try fields.encode(status == "available", forKey: .accepted)
    }
}

public struct AirTTYAuthResult: Codable, Equatable, Sendable {
    public struct Endpoint: Codable, Equatable, Sendable {
        public let index: Int
        public let promptID: String
        public let passwordAccepted: Bool

        enum CodingKeys: String, CodingKey {
            case index, promptID = "promptId", passwordAccepted
        }
    }

    public let flightID: String
    public let attemptID: String
    public let endpoints: [Endpoint]

    enum CodingKeys: String, CodingKey {
        case flightID = "flightId", attemptID = "attemptId", endpoints
    }
}
