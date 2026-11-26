import Foundation
import XCTest
@testable import SSHMonCore

final class DarwinCollectorCombinedSysctlTests: XCTestCase {
    private struct DecodedBasicSM2Payload: Decodable {
        let kind: String
        let sequence: Int
        let uptime: Double
        let bootID: String
        let hostname: String
        let operatingSystem: String
        let kernel: String
        let coreCount: Int
        let cpuPercent: Double
        let load: String
        let memory: [String]
        let network: [String]
        let diskstats: [String]?
        let gpuPercent: Double?
        let gpuMemoryBytes: UInt64?
        let memoryPressure: Int?
    }

    func testBasicScriptUsesSingleCombinedSysctlAndCachesIOAcceleratorAcrossTicks() throws {
        let script = DarwinCollectorScript.basic
        XCTAssertTrue(
            script.contains("sysctl vm.loadavg vm.swapusage kern.memorystatus_vm_pressure_level"),
            "Expected combined self-describing sysctl invocation in DarwinCollectorScript.basic"
        )
        XCTAssertTrue(script.contains("gpu_cache"), "Expected gpu_cache throttling state in DarwinCollectorScript.basic")
        XCTAssertTrue(script.contains("@SYSCTL"), "Expected @SYSCTL section marker in DarwinCollectorScript.basic")

        let loopParts = script.components(separatedBy: "while :; do")
        XCTAssertEqual(loopParts.count, 2)
        let loopBody = loopParts[1]
        XCTAssertFalse(
            loopBody.contains("sysctl -n"),
            "Per-tick sampling loop must not spawn separate sysctl -n subprocesses"
        )

        // Execute 6 loop ticks (seq 0..5) and verify:
        // - Combined sysctl runs exactly once per tick (6 times across 6 ticks)
        // - IOAccelerator ioreg runs only on seq 0, 1, and 3 (3 times across 6 ticks)
        // - Cached GPU utilization & GPU memory stay populated on intermediate ticks (seq 2, 4, 5)
        let sixTicksScript = script.replacingOccurrences(of: "while :; do", with: "for sample in 0 1 2 3 4 5; do")
        let scratchDir = FileManager.default.temporaryDirectory.appendingPathComponent("sshmon-combined-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: scratchDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: scratchDir) }

        let sysctlCountFile = scratchDir.appendingPathComponent("sysctl.count")
        let gpuCountFile = scratchDir.appendingPathComponent("gpu.count")

        let sysctlStub = """
        if [ "$1" = "-n" ]; then
          case "$2" in
            kern.boottime) echo '{ sec = 100, usec = 0 }'; exit 0 ;;
            hw.ncpu) echo 10; exit 0 ;;
            hw.memsize) echo 34359738368; exit 0 ;;
            hw.pagesize) echo 16384; exit 0 ;;
            *) exit 99 ;;
          esac
        fi
        c=0
        if [ -f "\(sysctlCountFile.path)" ]; then c=$(cat "\(sysctlCountFile.path)"); fi
        c=$((c + 1))
        printf '%d' "$c" > "\(sysctlCountFile.path)"
        for oid in "$@"; do
          case "$oid" in
            vm.loadavg) echo 'vm.loadavg: { 1.25 0.95 0.70 }' ;;
            vm.swapusage) echo 'vm.swapusage: total = 2048.00M  used = 512.00M  free = 1536.00M  (encrypted)' ;;
            kern.memorystatus_vm_pressure_level) echo 'kern.memorystatus_vm_pressure_level: 2' ;;
          esac
        done
        """

        let ioregStub = """
        case "$*" in
          *IOAccelerator*)
            g=0
            if [ -f "\(gpuCountFile.path)" ]; then g=$(cat "\(gpuCountFile.path)"); fi
            g=$((g + 1))
            printf '%d' "$g" > "\(gpuCountFile.path)"
            cat <<'EOF'
        +-o AGXAcceleratorG15G  <class AGXAcceleratorG15G, id 0x100000440>
          | {
          |   "PerformanceStatistics" = {"In use system memory"=805306368,"Alloc system memory"=1073741824,"Device Utilization %"=42}
          | }
        EOF
            ;;
          *IOBlockStorageDriver*)
            cat <<'EOF'
        +-o IOBlockStorageDriver  <class IOBlockStorageDriver, id 0x100000af7>
          | {
          |   "Statistics" = {"Operations (Write)"=20,"Bytes (Read)"=524288,"Total Time (Read)"=10000000,"Total Time (Write)"=20000000,"Bytes (Write)"=1048576,"Operations (Read)"=10}
          | }
          +-o APPLE SSD Media  <class IOMedia, id 0x100000af8>
            | {
            |   "BSD Name" = "disk0"
            | }
        EOF
            ;;
        esac
        """

        let rawOutput = try runShellScript(sixTicksScript, overrides: [
            "sysctl": sysctlStub,
            "ioreg": ioregStub,
            "top": "echo 'CPU usage: 14.00% user, 6.00% sys, 80.00% idle'"
        ])

        let sysctlCalls = Int((try? String(contentsOf: sysctlCountFile, encoding: .utf8)) ?? "0") ?? 0
        let gpuIoregCalls = Int((try? String(contentsOf: gpuCountFile, encoding: .utf8)) ?? "0") ?? 0
        XCTAssertEqual(sysctlCalls, 6, "Expected exactly 1 combined sysctl call per tick across 6 ticks")
        XCTAssertEqual(gpuIoregCalls, 3, "Expected IOAccelerator ioreg to run only on seq 0, 1, and 3 across 6 ticks")

        let basicPayloads = try decodeSM2BasicPayloads(from: rawOutput)
        XCTAssertEqual(basicPayloads.count, 6)
        for (idx, payload) in basicPayloads.enumerated() {
            XCTAssertEqual(payload.sequence, idx)
            XCTAssertEqual(payload.load, "1.25 0.95 0.70")
            XCTAssertTrue(payload.memory.contains("SwapTotal: 2097152 kB"), "Unexpected memory lines at tick \(idx): \(payload.memory)")
            XCTAssertTrue(payload.memory.contains("SwapFree: 1572864 kB"), "Unexpected memory lines at tick \(idx): \(payload.memory)")
            XCTAssertEqual(payload.memoryPressure, 2)
            XCTAssertEqual(payload.gpuPercent ?? -1, 42.0, accuracy: 0.01, "GPU percent must stay populated on tick \(idx)")
            XCTAssertEqual(payload.gpuMemoryBytes, 805_306_368, "GPU memory bytes must stay populated on tick \(idx)")
        }
    }

    func testEmbeddedAwkParsesCombinedSysctlWithAndWithoutMemoryPressureAndLegacySections() throws {
        let awkProgram = try extractEmbeddedBasicAwkProgram()

        // 1. Combined @SYSCTL with kern.memorystatus_vm_pressure_level present
        let inputWithPressure = """
        @TOP
        CPU usage: 18.50% user, 11.50% sys, 70.00% idle
        @SYSCTL
        vm.loadavg: { 3.14 2.72 1.62 }
        vm.swapusage: total = 4096.00M  used = 1024.00M  free = 3072.00M  (encrypted)
        kern.memorystatus_vm_pressure_level: 4
        @VMSTAT
        Pages free: 120000.
        Pages inactive: 180000.
        Pages speculative: 4000.
        File-backed pages: 210000.
        @NETSTAT
        Name Mtu Network Address Ipkts Ierrs Ibytes Opkts Oerrs Obytes Coll
        en0 1500 <Link#1> aa:bb:cc:dd:ee:ff 100 0 65536 200 0 131072 0
        @GPU
        +-o AGXAcceleratorG15S  <class AGXAcceleratorG15S, id 0x100000450>
          | {
          |   "PerformanceStatistics" = {"Device Utilization %"=64,"In use system memory"=1073741824}
          | }
        @IOREG
        """

        let lineWithPressure = try runEmbeddedAwk(awkProgram, stdinText: inputWithPressure)
        let payloadsWithPressure = try decodeSM2BasicPayloads(from: Data(lineWithPressure.utf8))
        let payloadWithPressure = try XCTUnwrap(payloadsWithPressure.first)
        XCTAssertEqual(payloadWithPressure.load, "3.14 2.72 1.62")
        XCTAssertTrue(payloadWithPressure.memory.contains("SwapTotal: 4194304 kB"))
        XCTAssertTrue(payloadWithPressure.memory.contains("SwapFree: 3145728 kB"))
        XCTAssertEqual(payloadWithPressure.memoryPressure, 4)
        XCTAssertEqual(payloadWithPressure.gpuPercent ?? -1, 64.0, accuracy: 0.01)
        XCTAssertEqual(payloadWithPressure.gpuMemoryBytes, 1_073_741_824)

        var decoder = LinuxFrameDecoder()
        let decodedFrames = try decoder.append(Data(lineWithPressure.utf8))
        let decodedFrame = try XCTUnwrap(decodedFrames.first)
        var processor = LinuxMetricsProcessor()
        let snapshot = try XCTUnwrap(processor.process(decodedFrame))
        let loadAvgs = try XCTUnwrap(snapshot.cpu?.loadAverages)
        XCTAssertEqual(loadAvgs.count, 3)
        XCTAssertEqual(loadAvgs[0], 3.14, accuracy: 0.001)
        XCTAssertEqual(loadAvgs[1], 2.72, accuracy: 0.001)
        XCTAssertEqual(loadAvgs[2], 1.62, accuracy: 0.001)
        XCTAssertEqual(snapshot.memory?.swapUsedBytes, 1024 * 1_048_576)
        XCTAssertEqual(snapshot.memory?.pressureLevel, 4)
        XCTAssertEqual(snapshot.cpu?.gpuPercent ?? -1, 64.0, accuracy: 0.01)
        XCTAssertEqual(snapshot.cpu?.gpuMemoryBytes, 1_073_741_824)

        // 2. Combined @SYSCTL when kern.memorystatus_vm_pressure_level is omitted/unsupported
        let inputWithoutPressure = """
        @TOP
        CPU usage: 10.00% user, 5.00% sys, 85.00% idle
        @SYSCTL
        vm.swapusage: total = 512.00M  used = 64.00M  free = 448.00M
        vm.loadavg: { 0.50 0.40 0.30 }
        @VMSTAT
        Pages free: 100000.
        Pages inactive: 100000.
        Pages speculative: 2000.
        File-backed pages: 90000.
        @NETSTAT
        Name Mtu Network Address Ipkts Ierrs Ibytes Opkts Oerrs Obytes Coll
        en0 1500 <Link#1> aa:bb:cc:dd:ee:ff 10 0 4096 20 0 8192 0
        @GPU
        @IOREG
        """

        let lineWithoutPressure = try runEmbeddedAwk(awkProgram, stdinText: inputWithoutPressure)
        let payloadsWithoutPressure = try decodeSM2BasicPayloads(from: Data(lineWithoutPressure.utf8))
        let payloadWithoutPressure = try XCTUnwrap(payloadsWithoutPressure.first)
        XCTAssertEqual(payloadWithoutPressure.load, "0.50 0.40 0.30")
        XCTAssertTrue(payloadWithoutPressure.memory.contains("SwapTotal: 524288 kB"))
        XCTAssertTrue(payloadWithoutPressure.memory.contains("SwapFree: 458752 kB"))
        XCTAssertNil(payloadWithoutPressure.memoryPressure)
        XCTAssertNil(payloadWithoutPressure.gpuPercent)
        XCTAssertNil(payloadWithoutPressure.gpuMemoryBytes)

        // 3. Backwards compatibility with synthetic @LOAD / @SWAP / @PRESS fixtures
        let legacyInput = """
        @TOP
        CPU usage: 8.00% user, 2.00% sys, 90.00% idle
        @LOAD
        { 0.88 0.77 0.66 }
        @VMSTAT
        Pages free: 80000.
        Pages inactive: 120000.
        Pages speculative: 1000.
        File-backed pages: 50000.
        @SWAP
        total = 1024.00M  used = 256.00M  free = 768.00M  (encrypted)
        @PRESS
        1
        @NETSTAT
        Name Mtu Network Address Ipkts Ierrs Ibytes Opkts Oerrs Obytes Coll
        en0 1500 <Link#1> aa:bb:cc:dd:ee:ff 5 0 2048 6 0 4096 0
        @GPU
        @IOREG
        """

        let legacyLine = try runEmbeddedAwk(awkProgram, stdinText: legacyInput)
        let legacyPayloads = try decodeSM2BasicPayloads(from: Data(legacyLine.utf8))
        let legacyPayload = try XCTUnwrap(legacyPayloads.first)
        XCTAssertEqual(legacyPayload.load, "0.88 0.77 0.66")
        XCTAssertTrue(legacyPayload.memory.contains("SwapTotal: 1048576 kB"))
        XCTAssertTrue(legacyPayload.memory.contains("SwapFree: 786432 kB"))
        XCTAssertEqual(legacyPayload.memoryPressure, 1)
    }

    private func extractEmbeddedBasicAwkProgram() throws -> String {
        let script = DarwinCollectorScript.basic
        let startMarker = "-v sample_disk=\"$sample_disk\" '"
        let endMarker = "' || exit $?"
        let startRange = try XCTUnwrap(script.range(of: startMarker))
        let tail = script[startRange.upperBound...]
        let endRange = try XCTUnwrap(tail.range(of: endMarker))
        return String(tail[..<endRange.lowerBound])
    }

    private func runEmbeddedAwk(_ program: String, stdinText: String) throws -> String {
        let process = Process()
        let outPipe = Pipe()
        let inPipe = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/awk")
        process.arguments = [
            "-v", "seq=3",
            "-v", "up=42.125",
            "-v", "boot=999",
            "-v", "host=mac-studio",
            "-v", "os=macOS 15.7",
            "-v", "kernel=24.6.0",
            "-v", "cores=12",
            "-v", "total=34359738368",
            "-v", "page=16384",
            "-v", "sample_disk=0",
            program
        ]
        var env = ProcessInfo.processInfo.environment
        env["LC_ALL"] = "C"
        process.environment = env
        process.standardInput = inPipe
        process.standardOutput = outPipe
        process.standardError = FileHandle.nullDevice
        try process.run()
        try inPipe.fileHandleForWriting.write(contentsOf: Data((stdinText + "\n").utf8))
        try inPipe.fileHandleForWriting.close()
        let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)
        return try XCTUnwrap(String(data: outData, encoding: .utf8))
    }

    private func decodeSM2BasicPayloads(from data: Data) throws -> [DecodedBasicSM2Payload] {
        let text = try XCTUnwrap(String(data: data, encoding: .utf8))
        let jsonDecoder = JSONDecoder()
        var results: [DecodedBasicSM2Payload] = []
        for line in text.split(separator: "\n") {
            guard line.hasPrefix("SM2\t") else { continue }
            let jsonText = line.dropFirst(4)
            guard jsonText.contains("\"kind\":\"basic\"") else { continue }
            let payload = try jsonDecoder.decode(DecodedBasicSM2Payload.self, from: Data(jsonText.utf8))
            results.append(payload)
        }
        return results
    }

    private func runShellScript(_ script: String, overrides: [String: String]) throws -> Data {
        let process = Process()
        let output = Pipe()
        let input = Pipe()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")

        let binDir = FileManager.default.temporaryDirectory.appendingPathComponent("sshmon-bin-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: binDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: binDir) }

        var commands: [String: String] = [
            "vm_stat": "echo 'Pages free: 100000.\nPages inactive: 200000.\nPages speculative: 1000.\nFile-backed pages: 230000.'",
            "netstat": "echo 'Name Mtu Network Address Ipkts Ierrs Ibytes Opkts Oerrs Obytes Coll\nen0 1500 <Link#1> abc 10 0 10240 20 0 20480 0'",
            "df": "printf 'Filesystem 1024-blocks Used Available Capacity Mounted on\\n/dev/disk3s1s1 488245288 122061322 366183966 25%% /\\n'",
            "sw_vers": "echo '15.7.1'"
        ]
        for (k, v) in overrides {
            commands[k] = v
        }
        for (name, body) in commands {
            let file = binDir.appendingPathComponent(name)
            try Data(("#!/bin/sh\n" + body + "\n").utf8).write(to: file)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: file.path)
        }

        var environment = ProcessInfo.processInfo.environment
        environment["PATH"] = binDir.path + ":/usr/bin:/bin:/usr/sbin:/sbin"
        process.environment = environment
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice

        try process.run()
        try input.fileHandleForWriting.write(contentsOf: Data(script.utf8))
        try input.fileHandleForWriting.close()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)
        return data
    }
}
