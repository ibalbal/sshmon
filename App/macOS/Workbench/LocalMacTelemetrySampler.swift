import Darwin
import Foundation
import Observation

/// Immutable snapshot of local `This Mac` telemetry sampled strictly off `@MainActor`.
struct LocalMacTelemetrySnapshot: Equatable, Sendable {
    var cpuPercent: Double?
    var memoryUsedBytes: UInt64?
    var memoryTotalBytes: UInt64
    var diskUsedPercent: Double?
    var diskFreeBytes: UInt64?

    static let empty = LocalMacTelemetrySnapshot(
        cpuPercent: nil,
        memoryUsedBytes: nil,
        memoryTotalBytes: ProcessInfo.processInfo.physicalMemory,
        diskUsedPercent: nil,
        diskFreeBytes: nil
    )

    static let demo = LocalMacTelemetrySnapshot(
        cpuPercent: 18.4,
        memoryUsedBytes: UInt64(9.6 * 1_073_741_824),
        memoryTotalBytes: 24 * 1_073_741_824,
        diskUsedPercent: 54.0,
        diskFreeBytes: 412 * 1_000_000_000
    )
}

/// Previous Mach CPU tick counters kept off the main actor inside the sampler task.
private struct LocalCPUTickPair: Sendable {
    let user: UInt64
    let system: UInt64
    let idle: UInt64
    let nice: UInt64
}

/// Low-frequency asynchronous `This Mac` telemetry sampler (3s interval while active).
/// Guarantees zero synchronous `statfs` or `FileManager.attributesOfFileSystem` inside SwiftUI `body`.
@MainActor
@Observable
final class LocalMacTelemetrySampler {
    private(set) var snapshot: LocalMacTelemetrySnapshot

    @ObservationIgnored private let isDemo: Bool
    @ObservationIgnored private let intervalSeconds: TimeInterval
    @ObservationIgnored private var samplingTask: Task<Void, Never>?

    init(isDemo: Bool = false, intervalSeconds: TimeInterval = 3.0) {
        self.isDemo = isDemo
        self.intervalSeconds = max(1.0, intervalSeconds)
        self.snapshot = isDemo ? .demo : .empty
    }

    deinit {
        samplingTask?.cancel()
    }

    func setActive(_ active: Bool) {
        if active {
            start()
        } else {
            stop()
        }
    }

    func start() {
        if isDemo {
            snapshot = .demo
            return
        }
        guard samplingTask == nil else { return }
        let sleepDuration = Duration.seconds(intervalSeconds)
        samplingTask = Task { [weak self] in
            var previousTicks: LocalCPUTickPair?
            while !Task.isCancelled {
                let capturedTicks = previousTicks
                let (nextSnapshot, nextTicks) = await Task.detached(priority: .utility) { @Sendable in
                    LocalMacTelemetrySampler.collectSnapshot(previousTicks: capturedTicks)
                }.value
                previousTicks = nextTicks
                guard !Task.isCancelled, let self else { break }
                if self.snapshot != nextSnapshot {
                    self.snapshot = nextSnapshot
                }
                try? await Task.sleep(for: sleepDuration)
            }
        }
    }

    func stop() {
        samplingTask?.cancel()
        samplingTask = nil
    }

    // MARK: - Off-MainActor Collection

    private nonisolated static func collectSnapshot(
        previousTicks: LocalCPUTickPair?
    ) -> (LocalMacTelemetrySnapshot, LocalCPUTickPair?) {
        let ticks = readCPUTicks()
        let cpuPercent: Double? = {
            guard let prev = previousTicks, let cur = ticks else { return nil }
            let dUser = cur.user >= prev.user ? cur.user - prev.user : 0
            let dSys = cur.system >= prev.system ? cur.system - prev.system : 0
            let dIdle = cur.idle >= prev.idle ? cur.idle - prev.idle : 0
            let dNice = cur.nice >= prev.nice ? cur.nice - prev.nice : 0
            let total = dUser + dSys + dIdle + dNice
            guard total > 0 else { return nil }
            let active = dUser + dSys + dNice
            return min(100, max(0, (Double(active) / Double(total)) * 100.0))
        }()

        let totalMem = ProcessInfo.processInfo.physicalMemory
        let usedMem = readUsedMemoryBytes(totalBytes: totalMem)
        let (diskPercent, diskFree) = readRootDiskStats()

        return (
            LocalMacTelemetrySnapshot(
                cpuPercent: cpuPercent,
                memoryUsedBytes: usedMem,
                memoryTotalBytes: totalMem,
                diskUsedPercent: diskPercent,
                diskFreeBytes: diskFree
            ),
            ticks
        )
    }

    private nonisolated static func readCPUTicks() -> LocalCPUTickPair? {
        var info = host_cpu_load_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<host_cpu_load_info_data_t>.stride / MemoryLayout<integer_t>.stride)
        let host = mach_host_self()
        defer { mach_port_deallocate(mach_task_self_, host) }
        let kr = withUnsafeMutablePointer(to: &info) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { intPtr in
                host_statistics(host, HOST_CPU_LOAD_INFO, intPtr, &count)
            }
        }
        guard kr == KERN_SUCCESS else { return nil }
        return LocalCPUTickPair(
            user: UInt64(info.cpu_ticks.0),
            system: UInt64(info.cpu_ticks.1),
            idle: UInt64(info.cpu_ticks.2),
            nice: UInt64(info.cpu_ticks.3)
        )
    }

    private nonisolated static func readUsedMemoryBytes(totalBytes: UInt64) -> UInt64? {
        var vm = vm_statistics64_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64_data_t>.stride / MemoryLayout<integer_t>.stride)
        let host = mach_host_self()
        defer { mach_port_deallocate(mach_task_self_, host) }
        let kr = withUnsafeMutablePointer(to: &vm) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { intPtr in
                host_statistics64(host, HOST_VM_INFO64, intPtr, &count)
            }
        }
        guard kr == KERN_SUCCESS else { return nil }
        var pageSize: vm_size_t = 0
        host_page_size(host, &pageSize)
        let unit = UInt64(pageSize > 0 ? pageSize : 4096)
        let usedPages = UInt64(vm.active_count)
            + UInt64(vm.wire_count)
            + UInt64(vm.compressor_page_count)
        let bytes = usedPages.multipliedReportingOverflow(by: unit).partialValue
        return totalBytes > 0 ? min(totalBytes, bytes) : bytes
    }

    private nonisolated static func readRootDiskStats() -> (usedPercent: Double?, freeBytes: UInt64?) {
        var fs = statfs()
        guard statfs("/", &fs) == 0 else { return (nil, nil) }
        let blockSize = UInt64(fs.f_bsize)
        let total = fs.f_blocks * blockSize
        let avail = fs.f_bavail * blockSize
        guard total > 0 else { return (nil, avail) }
        let used = total >= avail ? (total - avail) : 0
        let pct = min(100, max(0, (Double(used) / Double(total)) * 100.0))
        return (pct, avail)
    }
}
