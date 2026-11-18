import Foundation

public enum SnapshotConnectionStatus: String, Codable, Sendable {
    case connecting, connected, disconnected, error
}

public struct SnapshotPoint: Codable, Equatable, Sendable {
    public var sampledAt: Date
    public var value: Double?
    public init(sampledAt: Date, value: Double?) {
        self.sampledAt = sampledAt
        self.value = value.flatMap { $0.isFinite ? $0 : nil }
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

    public init(hostID: UUID, name: String, status: SnapshotConnectionStatus, sampledAt: Date?,
                cpuPercent: Double? = nil, memoryPercent: Double? = nil,
                temperatureCelsius: Double? = nil, receiveBytesPerSecond: Double? = nil,
                sendBytesPerSecond: Double? = nil, diskPercent: Double? = nil,
                cpuHistory: [SnapshotPoint] = [], memoryHistory: [SnapshotPoint] = []) {
        self.hostID = hostID
        self.name = String(name.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) }.prefix(128))
        self.status = status; self.sampledAt = sampledAt
        self.cpuPercent = validPercent(cpuPercent); self.memoryPercent = validPercent(memoryPercent)
        self.temperatureCelsius = temperatureCelsius.flatMap { $0.isFinite && (-100...250).contains($0) ? $0 : nil }
        self.receiveBytesPerSecond = validRate(receiveBytesPerSecond); self.sendBytesPerSecond = validRate(sendBytesPerSecond)
        self.diskPercent = validPercent(diskPercent)
        self.cpuHistory = Array(cpuHistory.suffix(Self.maximumCurvePoints))
        self.memoryHistory = Array(memoryHistory.suffix(Self.maximumCurvePoints))
    }

    public func isStale(at date: Date = Date(), maximumAge: TimeInterval = 30) -> Bool {
        guard status == .connected, let sampledAt, sampledAt.timeIntervalSince1970.isFinite,
              maximumAge.isFinite, maximumAge > 0 else { return true }
        let age = date.timeIntervalSince(sampledAt)
        return age > maximumAge || age < -5
    }

    public var isValid: Bool {
        schemaVersion == 1 && name.utf8.count <= 1_024 && !name.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) &&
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
