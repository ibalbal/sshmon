import Foundation

struct LinuxProcessStat {
    var pid: Int; var name: String; var state: String
    var userTicks: UInt64; var systemTicks: UInt64; var startTime: UInt64; var rssPages: UInt64

    static func parse(_ line: String) -> Self? {
        guard let opening = line.firstIndex(of: "("), let closing = line.lastIndex(of: ")"), opening < closing,
              let pid = Int(line[..<opening].trimmingCharacters(in: .whitespacesAndNewlines)) else { return nil }
        let fields = line[line.index(after: closing)...].split(whereSeparator: { $0.isWhitespace })
        guard fields.count >= 22, let user = UInt64(fields[11]), let system = UInt64(fields[12]),
              let start = UInt64(fields[19]), let pages = UInt64(fields[21]) else { return nil }
        return .init(pid: pid, name: String(line[line.index(after: opening)..<closing]), state: String(fields[0]),
                     userTicks: user, systemTicks: system, startTime: start, rssPages: pages)
    }
}

enum LinuxUnitParser {
    static func bytes(_ input: String) -> UInt64? {
        let value = input.trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = value.split(maxSplits: 1, whereSeparator: { !("0123456789.eE+-".contains($0)) })
        guard let numberPart = parts.first, let number = Double(numberPart), number.isFinite, number >= 0 else { return nil }
        let suffix = value.dropFirst(numberPart.count).trimmingCharacters(in: .whitespaces).lowercased()
        let powers: [String: Double] = ["": 1, "b": 1, "kb": 1e3, "mb": 1e6, "gb": 1e9, "tb": 1e12,
                                       "kib": 1_024, "mib": 1_048_576, "gib": 1_073_741_824, "tib": 1_099_511_627_776]
        guard let multiplier = powers[suffix], number * multiplier < Double(UInt64.max) else { return nil }
        return UInt64(number * multiplier)
    }
    static func percent(_ input: String) -> Double? {
        let value = Double(input.replacingOccurrences(of: "%", with: "").trimmingCharacters(in: .whitespaces))
        return value.flatMap { $0.isFinite && $0 >= 0 ? $0 : nil }
    }
}

struct LinuxMetricsProcessor {
    private static let volumeRegex = try! NSRegularExpression(pattern: #"^(.+?)\s+(\d+)\s+(\d+)\s+(\d+)\s+(\d+)%\s+(.+)$"#)
    private static let excludedFilesystems: Set<String> = [
        "tmpfs", "devtmpfs", "squashfs", "overlay", "aufs", "ramfs", "efivarfs",
        "devfs", "autofs", "nsfs", "proc", "sysfs", "cgroup", "cgroup2",
        "fuse.portal", "fuse.gvfsd-fuse", "none", "shm"
    ]
    private static let excludedMountPrefixes: [String] = [
        "/snap/", "/run/", "/dev/", "/proc/", "/sys/", "/boot/efi",
        "/var/lib/docker/overlay2/", "/var/lib/docker/containers/",
        "/var/lib/containers/storage/overlay", "/var/lib/kubelet/pods/",
        "/System/Volumes/VM", "/System/Volumes/Preboot", "/System/Volumes/Update",
        "/System/Volumes/xarts", "/System/Volumes/iSCPreboot", "/System/Volumes/Hardware"
    ]
    private static let cpuThermalDrivers: Set<String> = [
        "coretemp", "k10temp", "zenpower", "cpu_thermal", "cpu-thermal", "apple_silicon", "darwin_soc"
    ]
    private static let virtualInterfacePrefixes = [
        "veth", "docker", "br-", "virbr", "tun", "tap", "lo0", "ap", "awdl", "llw", "utun", "bridge",
        "anpi", "gif", "stf", "pktap", "ipsec", "feth", "vlan", "xhc"
    ]
    private var bootID: String?
    private var basicUptime: Double?
    private var diskUptime: Double?
    private var lastBasicReceivedAt: Date?
    private var cpuCounters: [String: [UInt64]] = [:]
    private var networkCounters: [String: [UInt64]] = [:]
    private var diskCounters: [String: [UInt64]] = [:]
    private var processCounters: [String: UInt64] = [:]
    private var processUptime: Double?
    private var moduleUptimes: [String: Double] = [:]
    private var addresses: [String: [String]] = [:]
    private var coreCount = 1
    private var clockTicks = 0
    private var pageSize = 0
    private var snapshot: LinuxMetricsSnapshot?

    mutating func process(_ frame: LinuxRawFrame, receivedAt: Date = Date(), slowHibernated: Bool = false) -> LinuxMetricsSnapshot? {
        if frame.kind == "basic" {
            let cpu = frame.cpu ?? []
            let memory = frame.memory ?? []
            let directCPU = frame.cpuPercent.flatMap { $0.isFinite && (0...100).contains($0) ? $0 : nil }
            let hasCPU = directCPU != nil || cpu.contains(where: { parseCPULine($0)?.0 == "cpu" })
            let hasMemory = parseMemory(memory).0 != nil
            let hasNetwork = (frame.network ?? []).contains { line in
                guard let colon = line.lastIndex(of: ":") else { return false }
                let fields = line[line.index(after: colon)...].split(whereSeparator: { $0.isWhitespace })
                return fields.count >= 16 && fields.allSatisfy { UInt64($0) != nil }
            }
            guard hasCPU || hasMemory || hasNetwork else { return nil }
            if bootID != frame.bootID || (basicUptime.map { frame.uptime < $0 } ?? false) { self = Self() }
            bootID = frame.bootID
            coreCount = max(1, frame.coreCount ?? cpu.filter { $0.hasPrefix("cpu") && !$0.hasPrefix("cpu ") }.count)
            clockTicks = max(0, frame.clockTicks ?? clockTicks)
            pageSize = max(0, frame.pageSize ?? pageSize)
            let host = LinuxHostInfo(hostname: clean(frame.hostname ?? ""), operatingSystem: clean(frame.operatingSystem ?? "Linux"),
                                    kernel: clean(frame.kernel ?? ""), coreCount: coreCount)
            let isDarwinHost = host.operatingSystem.hasPrefix("macOS ")
            let rawElapsed = basicUptime.map { frame.uptime - $0 }
            let receivedElapsed = lastBasicReceivedAt.map { receivedAt.timeIntervalSince($0) }
            let elapsed: Double?
            if let rawElapsed {
                if rawElapsed > 0 {
                    elapsed = rawElapsed
                } else if isDarwinHost, rawElapsed == 0, let receivedElapsed, receivedElapsed >= 0.05 {
                    elapsed = receivedElapsed
                } else {
                    elapsed = rawElapsed
                }
            } else {
                elapsed = nil
            }
            if snapshot == nil {
                let unavailable = LinuxModuleStatus(.warmingUp, message: "等待采样")
                snapshot = LinuxMetricsSnapshot(receivedAt: receivedAt, serverUptime: frame.uptime, sequence: frame.sequence,
                    host: nil, cpu: nil, memory: nil, networks: [], disks: [], volumes: [], temperatures: [], processes: [], containers: [],
                    modules: Dictionary(uniqueKeysWithValues: ["cpu", "memory", "network", "disks", "volumes", "temperatures", "processes", "containers"].map { ($0, unavailable) }))
            }
            snapshot?.host = host
            var cpuUsage = updateCPU(cpu, load: frame.load ?? "")
            if let directCPU { cpuUsage.overallPercent = directCPU }
            if let rawGPU = frame.gpuPercent, rawGPU.isFinite {
                cpuUsage.gpuPercent = min(100, max(0, rawGPU))
            }
            cpuUsage.gpuMemoryBytes = frame.gpuMemoryBytes
            snapshot?.cpu = hasCPU ? cpuUsage : nil
            let memoryResult = parseMemory(memory)
            var memoryUsage = memoryResult.0
            if let pressure = frame.memoryPressure {
                memoryUsage?.pressureLevel = pressure
            }
            snapshot?.memory = memoryUsage
            status("memory", memoryResult.0 == nil ? .unavailable : .available, frame, receivedAt, message: memoryResult.1)
            let networks = updateNetworks(frame.network ?? [], elapsed: elapsed)
            snapshot?.networks = networks
            status("cpu", hasCPU ? (snapshot?.cpu?.overallPercent == nil ? .warmingUp : .available) : .unavailable, frame, receivedAt)
            status("network", networks.isEmpty ? .unavailable : .available, frame, receivedAt)
            if let rawDiskstats = frame.diskstats {
                let rawDiskElapsed = diskUptime.map { frame.uptime - $0 }
                let effectiveDiskElapsed: Double?
                if let rawDiskElapsed {
                    if rawDiskElapsed > 0 {
                        effectiveDiskElapsed = rawDiskElapsed
                    } else if isDarwinHost, rawDiskElapsed == 0, let receivedElapsed, receivedElapsed >= 0.05 {
                        effectiveDiskElapsed = receivedElapsed
                    } else {
                        effectiveDiskElapsed = rawDiskElapsed
                    }
                } else {
                    effectiveDiskElapsed = nil
                }
                let disks = updateDisks(rawDiskstats, partitions: Set(frame.partitionNames ?? []), elapsed: effectiveDiskElapsed)
                snapshot?.disks = disks
                diskUptime = frame.uptime
                status("disks", disks.isEmpty ? .unavailable : .available, frame, receivedAt,
                       message: disks.isEmpty && isDarwinHost ? "未能读取磁盘 I/O 计数器" : nil)
            } else if snapshot?.disks.isEmpty != false && diskUptime == nil {
                status("disks", .unavailable, frame, receivedAt,
                       message: isDarwinHost ? "未能读取磁盘 I/O 计数器" : nil)
            }
            basicUptime = frame.uptime
            lastBasicReceivedAt = receivedAt
            snapshot?.receivedAt = receivedAt; snapshot?.serverUptime = frame.uptime; snapshot?.sequence = frame.sequence
        } else {
            guard snapshot != nil, bootID == frame.bootID else { return nil }
            if frame.uptime + 1 < (moduleUptimes[frame.kind] ?? 0) { return nil }
            let availability = LinuxAvailability(rawValue: frame.state ?? "available") ?? .error
            if availability != .available {
                status(frame.kind, availability, frame, receivedAt, message: frame.message)
            } else {
                switch frame.kind {
                case "temperatures":
                    let temperatures: [LinuxTemperature] = (frame.temperatures ?? []).compactMap { value in
                        guard let raw = Double(value.value), raw.isFinite else { return nil }
                        let celsius = raw / 1_000
                        guard (-100...250).contains(celsius) else { return nil }
                        let driver = value.device.lowercased()
                        let cpu = Self.cpuThermalDrivers.contains(driver)
                        return LinuxTemperature(id: clean(value.id), device: clean(value.device), label: clean(value.label),
                                                celsius: celsius, isCPUCandidate: cpu)
                    }
                    snapshot?.temperatures = temperatures
                    status("temperatures", snapshot?.temperatures.isEmpty == false ? .available : .unavailable,
                           frame, receivedAt, message: snapshot?.temperatures.isEmpty == false ? nil : "没有可读取的温度传感器")
                case "volumes":
                    let volumes = (frame.volumeLines ?? []).compactMap(parseVolume)
                    snapshot?.volumes = volumes
                    addresses = parseAddresses(frame.interfaceLines ?? [])
                    if var networks = snapshot?.networks {
                        for index in networks.indices { networks[index].addresses = addresses[networks[index].name] ?? [] }
                        snapshot?.networks = networks
                    }
                    status("volumes", snapshot?.volumes.isEmpty == false ? .available : .unavailable, frame, receivedAt)
                case "processes":
                    updateProcesses(frame, receivedAt)
                case "containers":
                    let containers = parseContainers(frame)
                    snapshot?.containers = containers
                    status("containers", .available, frame, receivedAt)
                default: return nil
                }
            }
        }
        if let current = basicUptime {
            for (name, limit) in [("temperatures", 20.0), ("processes", 20.0), ("containers", 20.0), ("volumes", 90.0)] {
                if let last = moduleUptimes[name], current - last > limit,
                   snapshot?.modules[name]?.availability == .available {
                    snapshot?.modules[name]?.availability = .stale
                    snapshot?.modules[name]?.message = (slowHibernated && name != "volumes")
                        ? "面板收起时慢指标自动休眠，悬停或展开详情即刻恢复"
                        : "慢模块数据已过期，等待下一次采样"
                }
            }
        }
        return snapshot
    }

    mutating func addDiagnostic(_ message: String) -> LinuxMetricsSnapshot? {
        let safe = clean(message)
        if snapshot?.diagnostics.contains(safe) == false { snapshot?.diagnostics.append(safe) }
        return snapshot
    }

    mutating func slowChannelEnded(_ message: String) -> LinuxMetricsSnapshot? {
        for name in ["temperatures", "processes", "containers", "volumes"] {
            if let state = snapshot?.modules[name]?.availability,
               [.available, .warmingUp, .stale].contains(state) {
                snapshot?.modules[name]?.availability = .error
                snapshot?.modules[name]?.message = message
            }
        }
        return snapshot
    }

    private mutating func status(_ name: String, _ availability: LinuxAvailability, _ frame: LinuxRawFrame,
                                 _ date: Date, message: String? = nil) {
        let status = LinuxModuleStatus(availability, message: message.map(clean), sampledAt: date)
        snapshot?.modules[name] = status
        moduleUptimes[name] = frame.uptime
    }

    private func parseCPULine(_ line: String) -> (String, [UInt64])? {
        let fields = line.split(whereSeparator: { $0.isWhitespace })
        guard fields.count >= 5, fields[0].hasPrefix("cpu") else { return nil }
        let values = fields.dropFirst().compactMap { UInt64($0) }
        guard values.count >= 4 else { return nil }
        return (String(fields[0]), Array(values.prefix(8))) // guest fields already belong to user/nice.
    }

    private mutating func updateCPU(_ lines: [String], load: String) -> LinuxCPUUsage {
        var next: [String: [UInt64]] = [:]; var usage: [String: Double] = [:]
        for line in lines {
            guard let (name, counters) = parseCPULine(line) else { continue }
            next[name] = counters
            guard let previous = cpuCounters[name], previous.count == counters.count else { continue }
            // iowait (field 5) may decrease; do not subtract UInts or invent a spike.
            if zip(counters, previous).enumerated().contains(where: { $0.offset != 4 && $0.element.0 < $0.element.1 }) { continue }
            let deltas = zip(counters, previous).map { $0 >= $1 ? Double($0 - $1) : 0 }
            let total = deltas.reduce(0, +)
            let idle = deltas[3] + (deltas.count > 4 ? deltas[4] : 0)
            if total > 0 { usage[name] = min(100, max(0, (total - idle) / total * 100)) }
        }
        cpuCounters = next
        return LinuxCPUUsage(overallPercent: usage["cpu"], perCore: usage.filter { $0.key != "cpu" },
                             loadAverages: load.split(whereSeparator: { $0.isWhitespace }).prefix(3).compactMap { Double($0) }.filter { $0.isFinite })
    }

    private func parseMemory(_ lines: [String]) -> (LinuxMemoryUsage?, String?) {
        var values: [String: UInt64] = [:]
        for line in lines {
            let fields = line.split(whereSeparator: { $0.isWhitespace })
            if fields.count >= 2, let raw = UInt64(fields[1]), raw <= UInt64.max / 1_024 {
                values[String(fields[0].dropLast())] = raw * 1_024
            }
        }
        guard let total = values["MemTotal"], total > 0 else { return (nil, "缺少有效 MemTotal") }
        let available: UInt64; let note: String?
        if let value = values["MemAvailable"] { available = min(value, total); note = nil }
        else {
            let estimate = Double(values["MemFree"] ?? 0) + Double(values["Buffers"] ?? 0) + Double(values["Cached"] ?? 0)
            available = UInt64(min(Double(total), estimate)); note = "内核未提供 MemAvailable，使用 Free + Buffers + Cached 估算"
        }
        let swap = values["SwapTotal"] ?? 0
        return (.init(totalBytes: total, availableBytes: available, usedBytes: total - available,
                      swapTotalBytes: swap, swapUsedBytes: swap - min(swap, values["SwapFree"] ?? swap),
                      cachedBytes: values["Cached"] ?? 0), note)
    }

    private mutating func updateNetworks(_ lines: [String], elapsed: Double?) -> [LinuxNetworkInterface] {
        var next: [String: [UInt64]] = [:]; var result: [LinuxNetworkInterface] = []
        for line in lines {
            guard let colon = line.lastIndex(of: ":") else { continue }
            let name = line[..<colon].trimmingCharacters(in: .whitespaces)
            let fields = line[line.index(after: colon)...].split(whereSeparator: { $0.isWhitespace }).compactMap { UInt64($0) }
            guard fields.count >= 16 else { continue }
            next[name] = fields
            let previous = networkCounters[name]
            let lowerName = name.lowercased()
            result.append(.init(name: clean(name), receivedBytes: fields[0], transmittedBytes: fields[8],
                receiveBytesPerSecond: rate(fields[0], previous?[0], elapsed), transmitBytesPerSecond: rate(fields[8], previous?[8], elapsed),
                receiveErrors: fields[2], transmitErrors: fields[10], receiveDrops: fields[3], transmitDrops: fields[11],
                addresses: addresses[name] ?? [], isVirtual: lowerName == "lo" || Self.virtualInterfacePrefixes.contains(where: lowerName.hasPrefix)))
        }
        networkCounters = next; return result.sorted { $0.name < $1.name }
    }

    private mutating func updateDisks(_ lines: [String], partitions: Set<String>, elapsed: Double?) -> [LinuxDiskUsage] {
        var next: [String: [UInt64]] = [:]; var result: [LinuxDiskUsage] = []
        for line in lines {
            let fields = line.split(whereSeparator: { $0.isWhitespace })
            guard fields.count >= 14, let major = Int(fields[0]), let minor = Int(fields[1]) else { continue }
            let name = String(fields[2]); let counters = fields.dropFirst(3).compactMap { UInt64($0) }
            guard counters.count >= 11 else { continue }
            let key = "\(major):\(minor):\(name)"; let previous = diskCounters[key]; next[key] = counters
            let reads = rate(counters[0], previous?[0], elapsed); let writes = rate(counters[4], previous?[4], elapsed)
            let readTicks = rate(counters[3], previous?[3], elapsed); let writeTicks = rate(counters[7], previous?[7], elapsed)
            result.append(.init(name: clean(name), major: major, minor: minor, isPartition: partitions.contains(name),
                readBytesPerSecond: rate(counters[2], previous?[2], elapsed).map { $0 * 512 },
                writeBytesPerSecond: rate(counters[6], previous?[6], elapsed).map { $0 * 512 },
                readIOPS: reads, writeIOPS: writes,
                averageReadLatencyMilliseconds: reads.flatMap { $0 > 0 ? (readTicks ?? 0) / $0 : nil },
                averageWriteLatencyMilliseconds: writes.flatMap { $0 > 0 ? (writeTicks ?? 0) / $0 : nil }))
        }
        diskCounters = next; return result.sorted { $0.name < $1.name }
    }

    private mutating func updateProcesses(_ frame: LinuxRawFrame, _ date: Date) {
        if let direct = frame.directProcesses {
            let divisor = Double(max(1, coreCount))
            let result = direct.map { p in
                let cpu = p.cpuPercent.isFinite ? min(100, max(0, p.cpuPercent / divisor)) : 0
                let rssBytes = p.rssKilobytes <= UInt64.max / 1_024 ? p.rssKilobytes * 1_024 : UInt64.max
                return LinuxProcessUsage(
                    pid: p.pid,
                    startTimeTicks: 0,
                    name: clean(p.name),
                    cpuPercent: cpu,
                    residentBytes: rssBytes,
                    state: clean(p.state)
                )
            }.sorted { lhs, rhs in
                let lCPU = lhs.cpuPercent ?? -1
                let rCPU = rhs.cpuPercent ?? -1
                if lCPU != rCPU { return lCPU > rCPU }
                if lhs.residentBytes != rhs.residentBytes { return lhs.residentBytes > rhs.residentBytes }
                return lhs.pid < rhs.pid
            }
            snapshot?.processes = result
            status("processes", .available, frame, date)
            return
        }
        guard clockTicks > 0, pageSize > 0 else {
            status("processes", .unavailable, frame, date, message: "无法确定 CLK_TCK 或 PAGESIZE"); return
        }
        let elapsed = processUptime.map { frame.uptime - $0 }
        var next: [String: UInt64] = [:]; var result: [LinuxProcessUsage] = []
        for line in frame.processes ?? [] {
            guard let process = LinuxProcessStat.parse(line), process.userTicks <= UInt64.max - process.systemTicks,
                  process.rssPages <= UInt64.max / UInt64(pageSize) else { continue }
            let key = "\(process.pid):\(process.startTime)"; let ticks = process.userTicks + process.systemTicks
            next[key] = ticks
            let cpu = rate(ticks, processCounters[key], elapsed).map { min(100, $0 / Double(clockTicks) / Double(coreCount) * 100) }
            result.append(.init(pid: process.pid, startTimeTicks: process.startTime, name: clean(process.name),
                cpuPercent: cpu, residentBytes: process.rssPages * UInt64(pageSize), state: process.state))
        }
        processCounters = next; processUptime = frame.uptime
        snapshot?.processes = result.sorted { ($0.cpuPercent ?? -1) > ($1.cpuPercent ?? -1) }
        status("processes", .available, frame, date, message: frame.truncated == true ? "进程超过 4096 项，仅采集前 4096 项；排行可能不完整" : nil)
    }

    private func parseVolume(_ line: String) -> LinuxVolumeUsage? {
        // POSIX df -P places the percentage immediately before the mount path.
        guard let match = Self.volumeRegex.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)) else { return nil }
        let strings = (1...6).compactMap { Range(match.range(at: $0), in: line).map { String(line[$0]) } }
        guard strings.count == 6, let total = UInt64(strings[1]), let used = UInt64(strings[2]),
              let available = UInt64(strings[3]), let percent = Double(strings[4]),
              total > 0,
              [total, used, available].allSatisfy({ $0 <= UInt64.max / 1_024 }) else { return nil }
        let fs = clean(strings[0])
        let mount = clean(strings[5])
        let fsLower = fs.lowercased()
        if Self.excludedFilesystems.contains(fsLower) { return nil }
        if fsLower.hasPrefix("/dev/loop") && mount != "/" { return nil }
        if mount == "/dev" || mount == "/run" || mount == "/proc" || mount == "/sys" { return nil }
        if Self.excludedMountPrefixes.contains(where: { mount.hasPrefix($0) }) { return nil }
        return .init(filesystem: fs, mountPoint: mount, totalBytes: total * 1_024,
                     usedBytes: used * 1_024, availableBytes: available * 1_024, capacityPercent: percent)
    }

    private func parseAddresses(_ lines: [String]) -> [String: [String]] {
        var result: [String: [String]] = [:]
        for line in lines {
            let parts = line.split(whereSeparator: { $0.isWhitespace })
            if parts.count >= 4, parts[2] == "inet" || parts[2] == "inet6" {
                let name = String(parts[1].split(separator: "@").first ?? parts[1])
                result[name, default: []].append(clean(String(parts[3])))
            }
        }
        return result
    }

    private func parseContainers(_ frame: LinuxRawFrame) -> [LinuxContainerUsage] {
        let decoder = JSONDecoder()
        var stats: [String: [String: String]] = [:]
        for line in frame.containerStats ?? [] {
            if let object = Self.decodeContainerLine(line, decoder: decoder), let id = object["ID"] {
                stats[id] = object
            }
        }
        return (frame.containerList ?? []).compactMap { line in
            guard let value = Self.decodeContainerLine(line, decoder: decoder), let id = value["ID"] else { return nil }
            let current = stats[id] ?? stats.first(where: { id.hasPrefix($0.key) || $0.key.hasPrefix(id) })?.value
            let memory = current?["MemUsage"]?.components(separatedBy: "/")
            let cpu = current?["CPUPerc"].flatMap(LinuxUnitParser.percent).map { min(100, $0 / Double(coreCount)) }
            return LinuxContainerUsage(id: id, name: clean(value["Names"] ?? current?["Name"] ?? id),
                state: clean(value["State"] ?? "unknown"), status: clean(value["Status"] ?? ""), cpuPercent: cpu,
                memoryBytes: memory?.first.flatMap(LinuxUnitParser.bytes), memoryLimitBytes: memory?.last.flatMap(LinuxUnitParser.bytes),
                memoryPercent: current?["MemPerc"].flatMap(LinuxUnitParser.percent))
        }
    }

    private static func decodeContainerLine(_ line: String, decoder: JSONDecoder) -> [String: String]? {
        let data = Data(line.utf8)
        if let strings = try? decoder.decode([String: String].self, from: data) {
            return strings
        }
        guard let raw = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
        var out: [String: String] = [:]
        for (k, v) in raw {
            if let s = v as? String {
                out[k] = s
            } else if let arr = v as? [String], let first = arr.first {
                out[k] = first
            } else if let num = v as? NSNumber {
                out[k] = num.stringValue
            }
        }
        if out["ID"] == nil, let id = out["Id"] ?? out["ContainerID"] { out["ID"] = id }
        if out["CPUPerc"] == nil, let cpu = out["CPU"] { out["CPUPerc"] = cpu }
        return out
    }

    private func rate(_ value: UInt64, _ previous: UInt64?, _ elapsed: Double?) -> Double? {
        guard let previous, let elapsed, elapsed.isFinite, elapsed > 0, value >= previous else { return nil }
        return Double(value - previous) / elapsed
    }
    private func clean(_ text: String) -> String {
        if text.utf8.allSatisfy({ $0 >= 0x20 && $0 != 0x7F }) { return text }
        return SSHOutputSanitizer.clean(text)
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\t", with: " ")
    }
}
