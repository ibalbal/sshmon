import Foundation

public enum SnapshotConnectionStatus: String, Codable, Sendable {
    case connecting, connected, disconnected, error
}

public struct SnapshotPoint: Codable, Equatable, Sendable {
    public var sampledAt: Date
    public var value: Double?
    public init(sampledAt: Date, value: Double?) {
        self.sampledAt = sampledAt
        self.value = validPercent(value)
    }

    private enum CodingKeys: String, CodingKey {
        case sampledAt, value
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.sampledAt = try c.decode(Date.self, forKey: .sampledAt)
        let rawValue = try c.decodeIfPresent(Double.self, forKey: .value)
        self.value = validPercent(rawValue)
    }
}

/// Public, glanceable values only. This module intentionally cannot import SSH.
public struct HostSnapshot: Codable, Equatable, Sendable, Identifiable {
    public static let maximumCurvePoints = 120
    public var id: UUID { hostID }
    public var schemaVersion: Int = 1
    public var hostID: UUID
    public var name: String
    public var status: SnapshotConnectionStatus
    public var sampledAt: Date?
    public var cpuPercent: Double?
    public var memoryPercent: Double?
    public var temperatureCelsius: Double?
    public var receiveBytesPerSecond: Double?
    public var sendBytesPerSecond: Double?
    public var diskPercent: Double?
    public var cpuHistory: [SnapshotPoint]
    public var memoryHistory: [SnapshotPoint]

    /// Strips C0/C1 control characters and invisible bidi/line separators while preserving Emoji ZWJ (`U+200D`) and variation selectors.
    public static func isForbiddenNameScalar(_ scalar: Unicode.Scalar) -> Bool {
        let v = scalar.value
        if v <= 0x1F || (0x7F...0x9F).contains(v) { return true }
        if v == 0x2028 || v == 0x2029 || (0x202A...0x202E).contains(v) || (0x2066...0x2069).contains(v) || v == 0xFEFF {
            return true
        }
        return false
    }

    public static func sanitizeName(_ raw: String) -> String {
        let filtered = String(raw.unicodeScalars.filter { !isForbiddenNameScalar($0) }.prefix(128))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if filtered.utf8.count <= 1_024 {
            return filtered
        }
        var out = ""
        for ch in filtered {
            if out.utf8.count + String(ch).utf8.count > 1_024 { break }
            out.append(ch)
        }
        return out
    }

    public init(hostID: UUID, name: String, status: SnapshotConnectionStatus, sampledAt: Date?,
                cpuPercent: Double? = nil, memoryPercent: Double? = nil,
                temperatureCelsius: Double? = nil, receiveBytesPerSecond: Double? = nil,
                sendBytesPerSecond: Double? = nil, diskPercent: Double? = nil,
                cpuHistory: [SnapshotPoint] = [], memoryHistory: [SnapshotPoint] = []) {
        self.hostID = hostID
        self.name = Self.sanitizeName(name)
        self.status = status
        self.sampledAt = sampledAt.flatMap { $0.timeIntervalSince1970.isFinite ? $0 : nil }
        self.cpuPercent = validPercent(cpuPercent)
        self.memoryPercent = validPercent(memoryPercent)
        self.temperatureCelsius = temperatureCelsius.flatMap { $0.isFinite && (-100...250).contains($0) ? $0 : nil }
        self.receiveBytesPerSecond = validRate(receiveBytesPerSecond)
        self.sendBytesPerSecond = validRate(sendBytesPerSecond)
        self.diskPercent = validPercent(diskPercent)
        self.cpuHistory = Array(cpuHistory.filter { $0.sampledAt.timeIntervalSince1970.isFinite }.suffix(Self.maximumCurvePoints))
        self.memoryHistory = Array(memoryHistory.filter { $0.sampledAt.timeIntervalSince1970.isFinite }.suffix(Self.maximumCurvePoints))
    }

    private enum CodingKeys: String, CodingKey {
        case schemaVersion, hostID, name, status, sampledAt
        case cpuPercent, memoryPercent, temperatureCelsius
        case receiveBytesPerSecond, sendBytesPerSecond, diskPercent
        case cpuHistory, memoryHistory
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let version = try c.decodeIfPresent(Int.self, forKey: .schemaVersion) ?? 1
        let hostID = try c.decode(UUID.self, forKey: .hostID)
        let rawName = try c.decode(String.self, forKey: .name)
        let status = try c.decode(SnapshotConnectionStatus.self, forKey: .status)
        let sampledAt = try c.decodeIfPresent(Date.self, forKey: .sampledAt)
        let cpu = try c.decodeIfPresent(Double.self, forKey: .cpuPercent)
        let mem = try c.decodeIfPresent(Double.self, forKey: .memoryPercent)
        let temp = try c.decodeIfPresent(Double.self, forKey: .temperatureCelsius)
        let rx = try c.decodeIfPresent(Double.self, forKey: .receiveBytesPerSecond)
        let tx = try c.decodeIfPresent(Double.self, forKey: .sendBytesPerSecond)
        let disk = try c.decodeIfPresent(Double.self, forKey: .diskPercent)
        let cpuHist = try c.decodeIfPresent([SnapshotPoint].self, forKey: .cpuHistory) ?? []
        let memHist = try c.decodeIfPresent([SnapshotPoint].self, forKey: .memoryHistory) ?? []

        self.init(
            hostID: hostID,
            name: rawName,
            status: status,
            sampledAt: sampledAt,
            cpuPercent: cpu,
            memoryPercent: mem,
            temperatureCelsius: temp,
            receiveBytesPerSecond: rx,
            sendBytesPerSecond: tx,
            diskPercent: disk,
            cpuHistory: cpuHist,
            memoryHistory: memHist
        )
        self.schemaVersion = version
    }

    public func trimmingHistory(maxPoints: Int) -> HostSnapshot {
        let limit = max(0, min(Self.maximumCurvePoints, maxPoints))
        guard cpuHistory.count > limit || memoryHistory.count > limit else { return self }
        var copy = self
        copy.cpuHistory = limit == 0 ? [] : Array(cpuHistory.suffix(limit))
        copy.memoryHistory = limit == 0 ? [] : Array(memoryHistory.suffix(limit))
        return copy
    }

    public func isStale(at date: Date = Date(), maximumAge: TimeInterval = 30) -> Bool {
        guard status == .connected, let sampledAt, sampledAt.timeIntervalSince1970.isFinite,
              maximumAge.isFinite, maximumAge > 0 else { return true }
        let age = date.timeIntervalSince(sampledAt)
        return age > maximumAge || age < -5
    }

    public var isValid: Bool {
        schemaVersion == 1 && name.utf8.count <= 1_024 && !name.unicodeScalars.contains(where: Self.isForbiddenNameScalar) &&
        (sampledAt?.timeIntervalSince1970.isFinite ?? true) &&
        [cpuHistory, memoryHistory].allSatisfy { curve in
            curve.count <= Self.maximumCurvePoints && curve.allSatisfy {
                $0.sampledAt.timeIntervalSince1970.isFinite && ($0.value.map { $0.isFinite && (0...100).contains($0) } ?? true)
            }
        } && [cpuPercent, memoryPercent, temperatureCelsius, receiveBytesPerSecond, sendBytesPerSecond, diskPercent].allSatisfy { $0?.isFinite ?? true } &&
        [cpuPercent, memoryPercent, diskPercent].allSatisfy { $0.map { (0...100).contains($0) } ?? true } &&
        [receiveBytesPerSecond, sendBytesPerSecond].allSatisfy { $0.map { $0 >= 0 } ?? true } &&
        (temperatureCelsius.map { (-100...250).contains($0) } ?? true)
    }
}
