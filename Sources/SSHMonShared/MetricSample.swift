import Foundation

/// Deliberately small history payload. No SSH configuration or credential fields.
public struct BasicHistorySample: Codable, Equatable, Sendable {
    public var hostID: UUID
    public var sampledAt: Date
    public var sessionID: UUID?
    public var cpuPercent: Double?
    public var memoryPercent: Double?
    public var networkSourceID: String?
    public var receiveBytesPerSecond: Double?
    public var sendBytesPerSecond: Double?
    public var diskSourceID: String?
    public var readBytesPerSecond: Double?
    public var writeBytesPerSecond: Double?
    public var temperatureCelsius: Double?
    public var volumePercent: Double?

    public init(hostID: UUID, sampledAt: Date, sessionID: UUID? = nil,
                cpuPercent: Double? = nil, memoryPercent: Double? = nil,
                networkSourceID: String? = nil, receiveBytesPerSecond: Double? = nil,
                sendBytesPerSecond: Double? = nil, diskSourceID: String? = nil,
                readBytesPerSecond: Double? = nil, writeBytesPerSecond: Double? = nil,
                temperatureCelsius: Double? = nil, volumePercent: Double? = nil) {
        self.hostID = hostID; self.sampledAt = sampledAt; self.sessionID = sessionID
        self.cpuPercent = validPercent(cpuPercent); self.memoryPercent = validPercent(memoryPercent)
        self.networkSourceID = networkSourceID; self.diskSourceID = diskSourceID
        self.receiveBytesPerSecond = validRate(receiveBytesPerSecond)
        self.sendBytesPerSecond = validRate(sendBytesPerSecond)
        self.readBytesPerSecond = validRate(readBytesPerSecond)
        self.writeBytesPerSecond = validRate(writeBytesPerSecond)
        self.temperatureCelsius = temperatureCelsius.flatMap { $0.isFinite && (-100...250).contains($0) ? $0 : nil }
        self.volumePercent = validPercent(volumePercent)
    }

    public var isValid: Bool {
        sampledAt.timeIntervalSince1970.isFinite &&
        [networkSourceID, diskSourceID].allSatisfy { $0.map { $0.utf8.count <= 512 } ?? true } &&
        numericValues.allSatisfy { $0?.isFinite ?? true } &&
        [cpuPercent, memoryPercent, volumePercent].allSatisfy { $0.map { (0...100).contains($0) } ?? true } &&
        [receiveBytesPerSecond, sendBytesPerSecond, readBytesPerSecond, writeBytesPerSecond].allSatisfy { $0.map { $0 >= 0 } ?? true } &&
        (temperatureCelsius.map { (-100...250).contains($0) } ?? true)
    }

    /// Stable order used by persistence, with SQL NULL representing missing data.
    public var numericValues: [Double?] {
        [cpuPercent, memoryPercent, receiveBytesPerSecond, sendBytesPerSecond,
         readBytesPerSecond, writeBytesPerSecond, temperatureCelsius, volumePercent]
    }
}

func validPercent(_ value: Double?) -> Double? { value.flatMap { $0.isFinite && (0...100).contains($0) ? $0 : nil } }
func validRate(_ value: Double?) -> Double? { value.flatMap { $0.isFinite && $0 >= 0 ? $0 : nil } }
