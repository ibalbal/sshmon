import Foundation

public enum LinuxAvailability: String, Codable, Sendable {
    case available, warmingUp, unavailable, permissionDenied, notInstalled, stale, error
}

public struct LinuxModuleStatus: Sendable {
    public var availability: LinuxAvailability
    public var message: String?
    public var sampledAt: Date?
    public init(_ availability: LinuxAvailability, message: String? = nil, sampledAt: Date? = nil) {
        self.availability = availability; self.message = message; self.sampledAt = sampledAt
    }
}

public struct LinuxHostInfo: Sendable {
    public var hostname: String
    public var operatingSystem: String
    public var kernel: String
    public var coreCount: Int
}

public struct LinuxCPUUsage: Sendable {
    public var overallPercent: Double?
    public var perCore: [String: Double]
    public var loadAverages: [Double]
    public var gpuPercent: Double? = nil
    public var gpuMemoryBytes: UInt64? = nil

    public init(
        overallPercent: Double? = nil,
        perCore: [String: Double],
        loadAverages: [Double],
        gpuPercent: Double? = nil,
        gpuMemoryBytes: UInt64? = nil
    ) {
        self.overallPercent = overallPercent
        self.perCore = perCore
        self.loadAverages = loadAverages
        self.gpuPercent = gpuPercent
        self.gpuMemoryBytes = gpuMemoryBytes
    }
}

public struct LinuxMemoryUsage: Sendable {
    public var totalBytes: UInt64
    public var availableBytes: UInt64
    public var usedBytes: UInt64
    public var swapTotalBytes: UInt64
    public var swapUsedBytes: UInt64
    public var cachedBytes: UInt64
    public var pressureLevel: Int? = nil
    public var usedPercent: Double { totalBytes > 0 ? Double(usedBytes) / Double(totalBytes) * 100 : 0 }

    public init(
        totalBytes: UInt64,
        availableBytes: UInt64,
        usedBytes: UInt64,
        swapTotalBytes: UInt64,
        swapUsedBytes: UInt64,
        cachedBytes: UInt64,
        pressureLevel: Int? = nil
    ) {
        self.totalBytes = totalBytes
        self.availableBytes = availableBytes
        self.usedBytes = usedBytes
        self.swapTotalBytes = swapTotalBytes
        self.swapUsedBytes = swapUsedBytes
        self.cachedBytes = cachedBytes
        self.pressureLevel = pressureLevel
    }
}

public struct LinuxNetworkInterface: Identifiable, Sendable {
    public var id: String { name }
    public var name: String
    public var receivedBytes: UInt64
    public var transmittedBytes: UInt64
    public var receiveBytesPerSecond: Double?
    public var transmitBytesPerSecond: Double?
    public var receiveErrors: UInt64
    public var transmitErrors: UInt64
    public var receiveDrops: UInt64
    public var transmitDrops: UInt64
    public var addresses: [String]
    public var isVirtual: Bool
}

public struct LinuxDiskUsage: Identifiable, Sendable {
    public var id: String { "\(major):\(minor):\(name)" }
    public var name: String
    public var major: Int
    public var minor: Int
    public var isPartition: Bool
    public var readBytesPerSecond: Double?
    public var writeBytesPerSecond: Double?
    public var readIOPS: Double?
    public var writeIOPS: Double?
    public var averageReadLatencyMilliseconds: Double?
    public var averageWriteLatencyMilliseconds: Double?
}

public struct LinuxVolumeUsage: Identifiable, Sendable {
    public var id: String { filesystem + "\0" + mountPoint }
    public var filesystem: String
    public var mountPoint: String
    public var totalBytes: UInt64
    public var usedBytes: UInt64
    public var availableBytes: UInt64
    public var capacityPercent: Double
}

public struct LinuxTemperature: Identifiable, Sendable {
    public var id: String
    public var device: String
    public var label: String
    public var celsius: Double
    public var isCPUCandidate: Bool
}

public struct LinuxProcessUsage: Identifiable, Sendable {
    public var id: String { "\(pid):\(startTimeTicks)" }
    public var pid: Int
    public var startTimeTicks: UInt64
    public var name: String
    /// Percentage of the whole host's CPU capacity, consistently 0...100.
    public var cpuPercent: Double?
    public var residentBytes: UInt64
    public var state: String
}

public struct LinuxContainerUsage: Identifiable, Sendable {
    public var id: String
    public var name: String
    public var state: String
    public var status: String
    public var cpuPercent: Double?
    public var memoryBytes: UInt64?
    public var memoryLimitBytes: UInt64?
    public var memoryPercent: Double?
}

public struct LinuxMetricsSnapshot: Sendable {
    public var receivedAt: Date
    public var serverUptime: Double
    public var sequence: Int64
    public var host: LinuxHostInfo?
    public var cpu: LinuxCPUUsage?
    public var memory: LinuxMemoryUsage?
    public var networks: [LinuxNetworkInterface]
    public var disks: [LinuxDiskUsage]
    public var volumes: [LinuxVolumeUsage]
    public var temperatures: [LinuxTemperature]
    public var processes: [LinuxProcessUsage]
    public var containers: [LinuxContainerUsage]
    /// Keys: cpu, memory, network, disks, volumes, temperatures, processes, containers.
    public var modules: [String: LinuxModuleStatus]
    public var diagnostics: [String] = []
}

struct LinuxRawTemperature: Codable, Sendable {
    var id: String; var device: String; var label: String; var value: String
}

struct LinuxDirectProcess: Codable, Equatable, Sendable {
    var pid: Int
    var name: String
    var state: String
    var cpuPercent: Double
    var rssKilobytes: UInt64
}

/// One SM2 NDJSON frame; raw strings preserve Linux ABI field boundaries.
struct LinuxRawFrame: Codable, Sendable {
    var kind: String
    var sequence: Int64
    var uptime: Double
    var bootID: String
    var hostname: String?
    var operatingSystem: String?
    var kernel: String?
    var coreCount: Int?
    var clockTicks: Int?
    var pageSize: Int?
    var cpu: [String]?
    var cpuPercent: Double?
    var gpuPercent: Double?
    var gpuMemoryBytes: UInt64?
    var memoryPressure: Int?
    var load: String?
    var memory: [String]?
    var network: [String]?
    var diskstats: [String]?
    var partitionNames: [String]?
    var interfaceLines: [String]?
    var temperatures: [LinuxRawTemperature]?
    var volumeLines: [String]?
    var processes: [String]?
    var directProcesses: [LinuxDirectProcess]?
    var containerList: [String]?
    var containerStats: [String]?
    var state: String?
    var message: String?
    var truncated: Bool?
}
