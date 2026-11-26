import Foundation

// MARK: - Cloud Scalar Snapshot Sync & Watch Token Envelopes

/// Desensitized scalar host telemetry reported to sshmon-server via sshmon-netd.
/// Never carries SSH addresses, ports, usernames, credentials, containers, or processes.
public struct MeshScalarHostSnapshot: Identifiable, Codable, Equatable, Sendable {
    private static let allowedStatuses: Set<String> = ["connected", "connecting", "disconnected", "error"]

    public var id: String { hostID }
    public var hostID: String
    public var name: String
    public var status: String
    /// Milliseconds since 1970, or nil (`null` in JSON) if never sampled.
    public var sampledAt: Int64?
    public var cpuPercent: Double?
    public var memoryPercent: Double?
    public var temperatureCelsius: Double?
    public var receiveBytesPerSecond: Double?
    public var sendBytesPerSecond: Double?
    public var diskPercent: Double?

    public init(hostID: String,
                name: String,
                status: String,
                sampledAt: Int64? = nil,
                cpuPercent: Double? = nil,
                memoryPercent: Double? = nil,
                temperatureCelsius: Double? = nil,
                receiveBytesPerSecond: Double? = nil,
                sendBytesPerSecond: Double? = nil,
                diskPercent: Double? = nil) {
        self.hostID = hostID.trimmingCharacters(in: .whitespacesAndNewlines)
        self.name = Self.sanitizeName(name)
        self.status = Self.normalizeStatus(status)
        self.sampledAt = sampledAt
        self.cpuPercent = Self.sanitizePercent(cpuPercent)
        self.memoryPercent = Self.sanitizePercent(memoryPercent)
        self.temperatureCelsius = Self.sanitizeTemperature(temperatureCelsius)
        self.receiveBytesPerSecond = Self.sanitizeRate(receiveBytesPerSecond)
        self.sendBytesPerSecond = Self.sanitizeRate(sendBytesPerSecond)
        self.diskPercent = Self.sanitizePercent(diskPercent)
    }

    public init(hostID: String,
                name: String,
                status: String,
                sampledDate: Date?,
                cpuPercent: Double? = nil,
                memoryPercent: Double? = nil,
                temperatureCelsius: Double? = nil,
                receiveBytesPerSecond: Double? = nil,
                sendBytesPerSecond: Double? = nil,
                diskPercent: Double? = nil) {
        self.init(
            hostID: hostID,
            name: name,
            status: status,
            sampledAt: Self.milliseconds(from: sampledDate),
            cpuPercent: cpuPercent,
            memoryPercent: memoryPercent,
            temperatureCelsius: temperatureCelsius,
            receiveBytesPerSecond: receiveBytesPerSecond,
            sendBytesPerSecond: sendBytesPerSecond,
            diskPercent: diskPercent
        )
    }

    public var sampledDate: Date? {
        sampledAt.map { Date(timeIntervalSince1970: Double($0) / 1_000.0) }
    }

    public static func milliseconds(from date: Date?) -> Int64? {
        guard let date else { return nil }
        let ms = date.timeIntervalSince1970 * 1_000.0
        guard ms.isFinite else { return nil }
        return Int64(ms.rounded())
    }

    enum CodingKeys: String, CodingKey {
        case hostID
        case name
        case status
        case sampledAt
        case cpuPercent
        case memoryPercent
        case temperatureCelsius
        case receiveBytesPerSecond
        case sendBytesPerSecond
        case diskPercent
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let rawHostID = try c.decode(String.self, forKey: .hostID)
        let rawName = try c.decodeIfPresent(String.self, forKey: .name) ?? ""
        let rawStatus = try c.decodeIfPresent(String.self, forKey: .status) ?? "disconnected"

        let parsedSampledAt: Int64?
        if (try? c.decodeNil(forKey: .sampledAt)) == true {
            parsedSampledAt = nil
        } else if let ms = try? c.decode(Int64.self, forKey: .sampledAt) {
            parsedSampledAt = ms
        } else if let msDouble = try? c.decode(Double.self, forKey: .sampledAt), msDouble.isFinite {
            parsedSampledAt = Int64(msDouble.rounded())
        } else {
            parsedSampledAt = nil
        }

        self.init(
            hostID: rawHostID,
            name: rawName,
            status: rawStatus,
            sampledAt: parsedSampledAt,
            cpuPercent: try c.decodeIfPresent(Double.self, forKey: .cpuPercent),
            memoryPercent: try c.decodeIfPresent(Double.self, forKey: .memoryPercent),
            temperatureCelsius: try c.decodeIfPresent(Double.self, forKey: .temperatureCelsius),
            receiveBytesPerSecond: try c.decodeIfPresent(Double.self, forKey: .receiveBytesPerSecond),
            sendBytesPerSecond: try c.decodeIfPresent(Double.self, forKey: .sendBytesPerSecond),
            diskPercent: try c.decodeIfPresent(Double.self, forKey: .diskPercent)
        )
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(hostID, forKey: .hostID)
        try c.encode(name, forKey: .name)
        try c.encode(status, forKey: .status)
        if let sampledAt {
            try c.encode(sampledAt, forKey: .sampledAt)
        } else {
            try c.encodeNil(forKey: .sampledAt)
        }
        try c.encodeIfPresent(cpuPercent, forKey: .cpuPercent)
        try c.encodeIfPresent(memoryPercent, forKey: .memoryPercent)
        try c.encodeIfPresent(temperatureCelsius, forKey: .temperatureCelsius)
        try c.encodeIfPresent(receiveBytesPerSecond, forKey: .receiveBytesPerSecond)
        try c.encodeIfPresent(sendBytesPerSecond, forKey: .sendBytesPerSecond)
        try c.encodeIfPresent(diskPercent, forKey: .diskPercent)
    }

    private static func sanitizeName(_ raw: String) -> String {
        let filtered = raw.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) }
        return String(String.UnicodeScalarView(filtered).prefix(128))
    }

    private static func normalizeStatus(_ raw: String) -> String {
        let lower = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return allowedStatuses.contains(lower) ? lower : "disconnected"
    }

    private static func sanitizePercent(_ value: Double?) -> Double? {
        value.flatMap { $0.isFinite && (0...100).contains($0) ? $0 : nil }
    }

    private static func sanitizeTemperature(_ value: Double?) -> Double? {
        value.flatMap { $0.isFinite && (-100...250).contains($0) ? $0 : nil }
    }

    private static func sanitizeRate(_ value: Double?) -> Double? {
        value.flatMap { $0.isFinite && $0 >= 0 ? $0 : nil }
    }
}

public struct MeshSnapshotReportRequest: Codable, Equatable, Sendable {
    public var sourceNodeId: String
    public var hosts: [MeshScalarHostSnapshot]

    public init(sourceNodeId: String, hosts: [MeshScalarHostSnapshot]) {
        self.sourceNodeId = sourceNodeId
        self.hosts = hosts
    }

    enum CodingKeys: String, CodingKey {
        case sourceNodeId
        case hosts
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        sourceNodeId = try c.decodeIfPresent(String.self, forKey: .sourceNodeId) ?? ""
        hosts = try c.decodeIfPresent([MeshScalarHostSnapshot].self, forKey: .hosts) ?? []
    }
}

public struct MeshSnapshotReportResponse: Codable, Equatable, Sendable {
    public static let minimumIntervalSeconds = 2
    public static let maximumIntervalSeconds = 60
    public static let defaultIntervalSeconds = 15

    public var ok: Bool
    public var nextIntervalSeconds: Int

    public init(ok: Bool = true, nextIntervalSeconds: Int = MeshSnapshotReportResponse.defaultIntervalSeconds) {
        self.ok = ok
        self.nextIntervalSeconds = nextIntervalSeconds
    }

    public var clampedNextIntervalSeconds: Int {
        Self.clampIntervalSeconds(nextIntervalSeconds)
    }

    public static func clampIntervalSeconds(_ raw: Int) -> Int {
        min(maximumIntervalSeconds, max(minimumIntervalSeconds, raw))
    }

    enum CodingKeys: String, CodingKey {
        case ok
        case nextIntervalSeconds
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        ok = try c.decodeIfPresent(Bool.self, forKey: .ok) ?? false
        if let intVal = try? c.decodeIfPresent(Int.self, forKey: .nextIntervalSeconds) {
            nextIntervalSeconds = intVal
        } else if let doubleVal = try? c.decodeIfPresent(Double.self, forKey: .nextIntervalSeconds), doubleVal.isFinite {
            nextIntervalSeconds = Int(doubleVal.rounded())
        } else {
            nextIntervalSeconds = Self.defaultIntervalSeconds
        }
    }
}

public struct MeshWatchTokenResponse: Codable, Equatable, Sendable {
    public var token: String
    public var createdAt: String

    public init(token: String, createdAt: String) {
        self.token = token
        self.createdAt = createdAt
    }

    public var createdAtDate: Date? {
        MeshJSON.parseRFC3339(createdAt)
    }

    enum CodingKeys: String, CodingKey {
        case token
        case createdAt
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        token = try c.decodeIfPresent(String.self, forKey: .token) ?? ""
        if let str = try? c.decodeIfPresent(String.self, forKey: .createdAt) {
            createdAt = str
        } else if let seconds = try? c.decodeIfPresent(Double.self, forKey: .createdAt), seconds.isFinite {
            createdAt = MeshJSON.formatRFC3339(Date(timeIntervalSince1970: seconds))
        } else {
            createdAt = ""
        }
    }
}
