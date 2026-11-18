import XCTest
import Foundation
import Darwin
@testable import ServerMonitorCore

final class LinuxMetricsTests: XCTestCase {
    func testCPUUsesDeltasWithoutDoubleCountingGuestAndMemoryUsesAvailable() throws {
        var processor = LinuxMetricsProcessor()
        let first = try XCTUnwrap(processor.process(base(uptime: 10, cpu: "cpu 100 0 0 100 10 0 0 0 80 0")))
        XCTAssertNil(first.cpu?.overallPercent)
        XCTAssertEqual(first.memory?.usedBytes, 600 * 1_024)
        let second = try XCTUnwrap(processor.process(base(uptime: 12, cpu: "cpu 200 0 0 200 5 0 0 0 180 0")))
        XCTAssertEqual(try XCTUnwrap(second.cpu?.overallPercent), 50, accuracy: 0.001)
        XCTAssertEqual(second.networks.first?.receiveBytesPerSecond, 50)
        XCTAssertEqual(second.disks.first?.readBytesPerSecond, 512)
    }

    func testResetAndRebootDoNotInventZeroOrHugeRates() throws {
        var processor = LinuxMetricsProcessor()
        _ = processor.process(base(uptime: 100))
        var reset = base(uptime: 101)
        reset.network = ["eth0: 1 0 0 0 0 0 0 0 1 0 0 0 0 0 0 0"]
        reset.diskstats = ["259 0 nvme0n1 1 0 1 1 1 0 1 1 0 1 1"]
        let snapshot = try XCTUnwrap(processor.process(reset))
        XCTAssertNil(snapshot.networks.first?.receiveBytesPerSecond)
        XCTAssertNil(snapshot.disks.first?.readBytesPerSecond)
        var reboot = base(uptime: 1); reboot.bootID = "another-boot"
        let after = try XCTUnwrap(processor.process(reboot))
        XCTAssertNil(after.cpu?.overallPercent)
        XCTAssertNil(after.networks.first?.receiveBytesPerSecond)
        XCTAssertTrue(after.processes.isEmpty)
    }

    func testMemoryFallbackIsExplicitAndInvalidBasicNeverStartsSession() throws {
        var processor = LinuxMetricsProcessor()
        var invalid = base(uptime: 10); invalid.memory = ["MemTotal: invalid"]
        invalid.cpu = []; invalid.network = []; invalid.diskstats = []
        XCTAssertNil(processor.process(invalid))
        var degraded = base(uptime: 10); degraded.memory = nil
        XCTAssertNotNil(processor.process(degraded)?.cpu)
        var frame = base(uptime: 10)
        frame.memory = ["MemTotal: 1000 kB", "MemFree: 100 kB", "Buffers: 50 kB", "Cached: 200 kB"]
        let value = try XCTUnwrap(processor.process(frame))
        XCTAssertEqual(value.memory?.availableBytes, 350 * 1_024)
        XCTAssertNotNil(value.modules["memory"]?.message)
    }

    func testProcessNamesParenthesesNewlinesAndPIDReuse() throws {
        var processor = LinuxMetricsProcessor()
        _ = processor.process(base(uptime: 10))
        let weird = "worker (a) b)\nSM2\tbad"
        let line = processLine(pid: 12, name: weird, ticks: 100, start: 1)
        let parsed = try XCTUnwrap(LinuxProcessStat.parse(line))
        XCTAssertEqual(parsed.name, weird)
        XCTAssertEqual(parsed.startTime, 1)
        _ = processor.process(.init(kind: "processes", sequence: 0, uptime: 10, bootID: "boot", processes: [line]))
        let next = try XCTUnwrap(processor.process(.init(kind: "processes", sequence: 1, uptime: 12, bootID: "boot",
            processes: [processLine(pid: 12, name: weird, ticks: 200, start: 1)], truncated: true)))
        XCTAssertEqual(try XCTUnwrap(next.processes.first?.cpuPercent), 6.25, accuracy: 0.001)
        XCTAssertEqual(next.processes.first?.residentBytes, 10 * 4_096)
        XCTAssertFalse(next.processes.first?.name.contains("\n") ?? true)
        XCTAssertNotNil(next.modules["processes"]?.message)
        let reused = try XCTUnwrap(processor.process(.init(kind: "processes", sequence: 2, uptime: 14, bootID: "boot",
            processes: [processLine(pid: 12, name: "new", ticks: 250, start: 999)])))
        XCTAssertNil(reused.processes.first?.cpuPercent)
    }

    func testContainerUnitParsingAndHostCPUConvention() throws {
        XCTAssertEqual(LinuxUnitParser.bytes("2.5 MiB"), 2_621_440)
        XCTAssertEqual(LinuxUnitParser.bytes("1.2GB"), 1_200_000_000)
        XCTAssertEqual(LinuxUnitParser.bytes("0B"), 0)
        XCTAssertNil(LinuxUnitParser.bytes("NaN MiB"))
        var processor = LinuxMetricsProcessor(); _ = processor.process(base(uptime: 10))
        let frame = LinuxRawFrame(kind: "containers", sequence: 0, uptime: 11, bootID: "boot",
            containerList: [#"{"ID":"abc123","Names":"api","State":"running","Status":"Up"}"#,
                            #"{"ID":"stopped","Names":"old","State":"exited","Status":"Exited"}"#],
            containerStats: [#"{"ID":"abc123","CPUPerc":"200.00%","MemUsage":"2.5MiB / 1GiB","MemPerc":"0.24%"}"#])
        let value = try XCTUnwrap(processor.process(frame))
        XCTAssertEqual(value.containers.first?.cpuPercent, 25)
        XCTAssertEqual(value.containers.first?.memoryBytes, 2_621_440)
        XCTAssertNil(value.containers.last?.cpuPercent)
    }

    func testVolumeSpacesAddressesAndModuleUnavailable() throws {
        var processor = LinuxMetricsProcessor(); _ = processor.process(base(uptime: 10))
        let value = try XCTUnwrap(processor.process(.init(kind: "volumes", sequence: 0, uptime: 11, bootID: "boot",
            interfaceLines: ["2: eth0 inet 10.0.0.2/24 brd 10.0.0.255 scope global eth0"],
            volumeLines: ["Filesystem 1024-blocks Used Available Capacity Mounted on", "/dev/mapper/data 1000 600 400 60% /mnt/data volume"])))
        XCTAssertEqual(value.volumes.first?.mountPoint, "/mnt/data volume")
        XCTAssertEqual(value.volumes.first?.totalBytes, 1_024_000)
        XCTAssertEqual(value.networks.first?.addresses, ["10.0.0.2/24"])
        let missing = try XCTUnwrap(processor.process(.init(kind: "containers", sequence: 0, uptime: 12, bootID: "boot",
            state: "permissionDenied", message: "no access")))
        XCTAssertEqual(missing.modules["containers"]?.availability, .permissionDenied)
        XCTAssertTrue(missing.containers.isEmpty)
    }

    func testMissingTemperatureAndStaleSlowDataStayDistinct() throws {
        var processor = LinuxMetricsProcessor(); _ = processor.process(base(uptime: 10))
        let noSensors = try XCTUnwrap(processor.process(.init(kind: "temperatures", sequence: 0, uptime: 11, bootID: "boot", temperatures: [])))
        XCTAssertEqual(noSensors.modules["temperatures"]?.availability, .unavailable)
        _ = processor.process(.init(kind: "temperatures", sequence: 1, uptime: 12, bootID: "boot",
            temperatures: [.init(id: "cpu", device: "coretemp", label: "Package id 0", value: "56000")]))
        let stale = try XCTUnwrap(processor.process(base(uptime: 40)))
        XCTAssertEqual(stale.temperatures.first?.celsius, 56)
        XCTAssertEqual(stale.modules["temperatures"]?.availability, .stale)
    }

    func testNDJSONFramingHandlesChunksNewlineNamesAndThousandsOfProcesses() throws {
        let processes = (1...1_000).map { processLine(pid: $0, name: "worker ) \"\nSM2\tbad", ticks: 10, start: UInt64($0)) }
        let frame = LinuxRawFrame(kind: "processes", sequence: 1, uptime: 10, bootID: "boot", processes: processes)
        let line = Data("SM2\t".utf8) + (try JSONEncoder().encode(frame)) + Data([10])
        XCTAssertLessThan(line.count, LinuxFrameDecoder.maximumFrameBytes)
        var decoder = LinuxFrameDecoder(); var frames: [LinuxRawFrame] = []
        for start in stride(from: 0, to: line.count, by: 137) {
            frames += try decoder.append(line.subdata(in: start..<min(start + 137, line.count)))
        }
        try decoder.finish()
        XCTAssertEqual(frames.count, 1)
        XCTAssertEqual(frames.first?.processes?.count, 1_000)
        XCTAssertEqual(LinuxProcessStat.parse(try XCTUnwrap(frames.first?.processes?.first))?.name, "worker ) \"\nSM2\tbad")
    }

    func testFrameLimitsAndTruncatedJSONFailClosed() throws {
        var decoder = LinuxFrameDecoder()
        XCTAssertThrowsError(try decoder.append(Data(repeating: 65, count: LinuxFrameDecoder.maximumFrameBytes + 1)))
        decoder = LinuxFrameDecoder()
        XCTAssertThrowsError(try decoder.append(Data("SM2\t{garbage}\n".utf8)))
        decoder = LinuxFrameDecoder(); _ = try decoder.append(Data("SM2\t{\"kind\":".utf8))
        XCTAssertThrowsError(try decoder.finish())
    }

    func testScriptsHaveValidPOSIXShellSyntaxAndJSONEscapingRunsThroughRealAWK() throws {
        for script in [LinuxCollectorScript.basic, LinuxCollectorScript.slow] {
            let result = try run(executable: "/bin/sh", arguments: ["-n"], input: script)
            XCTAssertEqual(result.0, 0, result.1)
        }
        let source = LinuxCollectorScript.awkFunctions + #"BEGIN {print q("a\"b\\c\n\t");}"#
        let escaped = try run(executable: "/usr/bin/awk", arguments: [source], input: "")
        XCTAssertEqual(escaped.0, 0, escaped.1)
        XCTAssertEqual(try JSONDecoder().decode(String.self, from: Data(escaped.1.utf8)), "a\"b\\c\n\t")
    }

    func testOwnedPipeCanFailWithoutSIGPIPE() throws {
        var descriptors: [Int32] = [0, 0]
        XCTAssertEqual(Darwin.pipe(&descriptors), 0)
        defer { Darwin.close(descriptors[1]) }
        Darwin.close(descriptors[0])
        guard fcntl(descriptors[1], F_SETNOSIGPIPE, 1) == 0 else { throw XCTSkip("No per-pipe SIGPIPE suppression") }
        var byte: UInt8 = 1
        XCTAssertEqual(Darwin.write(descriptors[1], &byte, 1), -1)
        XCTAssertEqual(errno, EPIPE)
    }

    func testSliceFrameDecoderAndSanitizerFastPathsHandleSplitAndInvalidUTF8() throws {
        var decoder = LinuxFrameDecoder()
        let encoded = try JSONEncoder().encode(base(uptime: 10))
        var line = Data("banner before frame\nSM2\t".utf8)
        line.append(encoded)
        line.append(10)
        // Feed in 3 arbitrary slices across newline boundaries.
        let part1 = line.prefix(12)
        let part2 = line.dropFirst(12).prefix(35)
        let part3 = line.dropFirst(47)
        XCTAssertTrue(try decoder.append(Data(part1)).isEmpty)
        XCTAssertTrue(try decoder.append(Data(part2)).isEmpty)
        let frames = try decoder.append(Data(part3))
        XCTAssertEqual(frames.count, 1)
        XCTAssertEqual(frames.first?.hostname, "fixture")

        // Verify non-UTF8 byte fallback inside JSON string still repairs cleanly.
        var nonUTF8 = Data("SM2\t{\"kind\":\"basic\",\"sequence\":2,\"uptime\":12,\"bootID\":\"boot\",\"hostname\":\"host".utf8)
        nonUTF8.append(contentsOf: [0xFF, 0xFE])
        nonUTF8.append(Data("\"}\n".utf8))
        let repaired = try decoder.append(nonUTF8)
        XCTAssertEqual(repaired.count, 1)
        XCTAssertTrue(repaired[0].hostname?.hasPrefix("host") == true)
        try decoder.finish()

        XCTAssertEqual(SSHOutputSanitizer.clean("plain-process-name_01"), "plain-process-name_01")
        XCTAssertEqual(SSHOutputSanitizer.clean("\u{001B}[31malert\u{001B}[0m\u{0007}\nok"), "alert\nok")
    }

    private func base(uptime: Double, cpu: String = "cpu 100 0 0 100 0 0 0 0 0 0") -> LinuxRawFrame {
        .init(kind: "basic", sequence: Int64(uptime), uptime: uptime, bootID: "boot", hostname: "fixture", coreCount: 8,
              clockTicks: 100, pageSize: 4_096, cpu: [cpu, "cpu0 1 0 0 1 0 0 0 0"], load: "0.1 0.2 0.3 1/20 1",
              memory: ["MemTotal: 1000 kB", "MemAvailable: 400 kB", "SwapTotal: 100 kB", "SwapFree: 90 kB"],
              network: ["eth0: \(Int(uptime) * 50) 0 0 0 0 0 0 0 \(Int(uptime) * 100) 0 0 0 0 0 0 0"],
              diskstats: ["259 0 nvme0n1 10 0 \(Int(uptime) * 1) 20 10 0 \(Int(uptime) * 2) 40 0 10 20"])
    }

    private func processLine(pid: Int, name: String, ticks: UInt64, start: UInt64) -> String {
        var fields = [String](repeating: "0", count: 22)
        fields[0] = "S"; fields[11] = String(ticks); fields[12] = "0"; fields[19] = String(start); fields[21] = "10"
        return "\(pid) (\(name)) " + fields.joined(separator: " ")
    }

    private func run(executable: String, arguments: [String], input: String) throws -> (Int32, String) {
        let process = Process(); let stdin = Pipe(); let output = Pipe()
        process.executableURL = URL(fileURLWithPath: executable); process.arguments = arguments
        process.standardInput = stdin; process.standardOutput = output; process.standardError = output
        try process.run()
        try stdin.fileHandleForWriting.write(contentsOf: Data(input.utf8)); try stdin.fileHandleForWriting.close()
        let bytes = output.fileHandleForReading.readDataToEndOfFile(); process.waitUntilExit()
        return (process.terminationStatus, String(decoding: bytes, as: UTF8.self))
    }
}
