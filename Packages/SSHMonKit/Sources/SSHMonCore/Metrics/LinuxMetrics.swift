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

    public init(hostname: String, operatingSystem: String, kernel: String, coreCount: Int) {
        self.hostname = hostname
        self.operatingSystem = operatingSystem
        self.kernel = kernel
        self.coreCount = coreCount
    }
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

    public init(
        name: String,
        receivedBytes: UInt64,
        transmittedBytes: UInt64,
        receiveBytesPerSecond: Double? = nil,
        transmitBytesPerSecond: Double? = nil,
        receiveErrors: UInt64,
        transmitErrors: UInt64,
        receiveDrops: UInt64,
        transmitDrops: UInt64,
        addresses: [String],
        isVirtual: Bool
    ) {
        self.name = name
        self.receivedBytes = receivedBytes
        self.transmittedBytes = transmittedBytes
        self.receiveBytesPerSecond = receiveBytesPerSecond
        self.transmitBytesPerSecond = transmitBytesPerSecond
        self.receiveErrors = receiveErrors
        self.transmitErrors = transmitErrors
        self.receiveDrops = receiveDrops
        self.transmitDrops = transmitDrops
        self.addresses = addresses
        self.isVirtual = isVirtual
    }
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

    public init(
        name: String,
        major: Int,
        minor: Int,
        isPartition: Bool,
        readBytesPerSecond: Double? = nil,
        writeBytesPerSecond: Double? = nil,
        readIOPS: Double? = nil,
        writeIOPS: Double? = nil,
        averageReadLatencyMilliseconds: Double? = nil,
        averageWriteLatencyMilliseconds: Double? = nil
    ) {
        self.name = name
        self.major = major
        self.minor = minor
        self.isPartition = isPartition
        self.readBytesPerSecond = readBytesPerSecond
        self.writeBytesPerSecond = writeBytesPerSecond
        self.readIOPS = readIOPS
        self.writeIOPS = writeIOPS
        self.averageReadLatencyMilliseconds = averageReadLatencyMilliseconds
        self.averageWriteLatencyMilliseconds = averageWriteLatencyMilliseconds
    }
}

public struct LinuxVolumeUsage: Identifiable, Sendable {
    public var id: String { filesystem + "\0" + mountPoint }
    public var filesystem: String
    public var mountPoint: String
    public var totalBytes: UInt64
    public var usedBytes: UInt64
    public var availableBytes: UInt64
    public var capacityPercent: Double

    public init(
        filesystem: String,
        mountPoint: String,
        totalBytes: UInt64,
        usedBytes: UInt64,
        availableBytes: UInt64,
        capacityPercent: Double
    ) {
        self.filesystem = filesystem
        self.mountPoint = mountPoint
        self.totalBytes = totalBytes
        self.usedBytes = usedBytes
        self.availableBytes = availableBytes
        self.capacityPercent = capacityPercent
    }
}

public struct LinuxTemperature: Identifiable, Sendable {
    public var id: String
    public var device: String
    public var label: String
    public var celsius: Double
    public var isCPUCandidate: Bool

    public init(id: String, device: String, label: String, celsius: Double, isCPUCandidate: Bool) {
        self.id = id
        self.device = device
        self.label = label
        self.celsius = celsius
        self.isCPUCandidate = isCPUCandidate
    }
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

    public init(
        pid: Int,
        startTimeTicks: UInt64,
        name: String,
        cpuPercent: Double? = nil,
        residentBytes: UInt64,
        state: String
    ) {
        self.pid = pid
        self.startTimeTicks = startTimeTicks
        self.name = name
        self.cpuPercent = cpuPercent
        self.residentBytes = residentBytes
        self.state = state
    }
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

    public init(
        id: String,
        name: String,
        state: String,
        status: String,
        cpuPercent: Double? = nil,
        memoryBytes: UInt64? = nil,
        memoryLimitBytes: UInt64? = nil,
        memoryPercent: Double? = nil
    ) {
        self.id = id
        self.name = name
        self.state = state
        self.status = status
        self.cpuPercent = cpuPercent
        self.memoryBytes = memoryBytes
        self.memoryLimitBytes = memoryLimitBytes
        self.memoryPercent = memoryPercent
    }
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

    public init(
        receivedAt: Date,
        serverUptime: Double,
        sequence: Int64,
        host: LinuxHostInfo? = nil,
        cpu: LinuxCPUUsage? = nil,
        memory: LinuxMemoryUsage? = nil,
        networks: [LinuxNetworkInterface],
        disks: [LinuxDiskUsage],
        volumes: [LinuxVolumeUsage],
        temperatures: [LinuxTemperature],
        processes: [LinuxProcessUsage],
        containers: [LinuxContainerUsage],
        modules: [String: LinuxModuleStatus],
        diagnostics: [String] = []
    ) {
        self.receivedAt = receivedAt
        self.serverUptime = serverUptime
        self.sequence = sequence
        self.host = host
        self.cpu = cpu
        self.memory = memory
        self.networks = networks
        self.disks = disks
        self.volumes = volumes
        self.temperatures = temperatures
        self.processes = processes
        self.containers = containers
        self.modules = modules
        self.diagnostics = diagnostics
    }
}

public struct LinuxRawTemperature: Codable, Sendable {
    package var id: String; package var device: String; package var label: String; package var value: String
}

public struct LinuxDirectProcess: Codable, Equatable, Sendable {
    package var pid: Int
    package var name: String
    package var state: String
    package var cpuPercent: Double
    package var rssKilobytes: UInt64
}

/// One SM2 NDJSON frame; raw strings preserve Linux ABI field boundaries.
public struct LinuxRawFrame: Codable, Sendable {
    package var kind: String
    package var sequence: Int64
    package var uptime: Double
    package var bootID: String
    package var hostname: String?
    package var operatingSystem: String?
    package var kernel: String?
    package var coreCount: Int?
    package var clockTicks: Int?
    package var pageSize: Int?
    package var cpu: [String]?
    package var cpuPercent: Double?
    package var gpuPercent: Double?
    package var gpuMemoryBytes: UInt64?
    package var memoryPressure: Int?
    package var load: String?
    package var memory: [String]?
    package var network: [String]?
    package var diskstats: [String]?
    package var partitionNames: [String]?
    package var interfaceLines: [String]?
    package var temperatures: [LinuxRawTemperature]?
    package var volumeLines: [String]?
    package var processes: [String]?
    package var directProcesses: [LinuxDirectProcess]?
    package var containerList: [String]?
    package var containerStats: [String]?
    package var state: String?
    package var message: String?
    package var truncated: Bool?
}
