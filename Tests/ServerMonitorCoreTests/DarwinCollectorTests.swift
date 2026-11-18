import XCTest
@testable import ServerMonitorCore

final class DarwinCollectorTests: XCTestCase {
    func testCapturedMacCommandFormatsUseTheSharedDecoder() throws {
        let script = DarwinCollectorScript.basic.replacingOccurrences(of: "while :; do", with: "for sample in one; do")
        let frames = try collect(script)
        let frame = try XCTUnwrap(frames.first)
        var processor = LinuxMetricsProcessor()
        let snapshot = try XCTUnwrap(processor.process(frame))
        XCTAssertTrue(snapshot.host?.operatingSystem.hasPrefix("macOS ") == true)
        XCTAssertGreaterThan(snapshot.host?.coreCount ?? 0, 0)
        XCTAssertEqual(snapshot.memory?.totalBytes, 17_179_869_184)
        XCTAssertEqual(snapshot.memory?.swapUsedBytes, 128 * 1_048_576)
        XCTAssertEqual(snapshot.networks.first?.receivedBytes, 10_240)
        XCTAssertEqual(snapshot.networks.first?.transmittedBytes, 20_480)
        let cpu = try XCTUnwrap(snapshot.cpu?.overallPercent)
        XCTAssertTrue((0...100).contains(cpu))
        XCTAssertEqual(snapshot.cpu?.loadAverages.count, 3)
        XCTAssertLessThanOrEqual(snapshot.memory!.availableBytes, snapshot.memory!.totalBytes)
    }

    func testDirectCPURejectsInvalidPercentages() throws {
        for value in [-1.0, 101] {
            let data = Data("SM2\t{\"kind\":\"basic\",\"sequence\":0,\"uptime\":1,\"bootID\":\"darwin\",\"cpuPercent\":\(value)}\n".utf8)
            var decoder = LinuxFrameDecoder(), processor = LinuxMetricsProcessor()
            XCTAssertNil(processor.process(try XCTUnwrap(decoder.append(data).first)))
        }
    }

    private func collect(_ script: String) throws -> [LinuxRawFrame] {
        let process = Process(), output = Pipe(), input = Pipe()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let commands = [
            "sysctl": #"case "$2" in kern.boottime) echo '{ sec = 100, usec = 0 }';; hw.ncpu) echo 8;; hw.memsize) echo 17179869184;; hw.pagesize) echo 16384;; vm.loadavg) echo '{ 0.84 0.72 0.65 }';; vm.swapusage) echo 'total = 1024.00M  used = 128.00M  free = 896.00M (encrypted)';; esac"#,
            "top": "echo 'CPU usage: 6.37% user, 10.52% sys, 83.11% idle'",
            "vm_stat": "echo 'Pages free: 100000.\nPages inactive: 200000.\nPages speculative: 1000.\nFile-backed pages: 230000.'",
            "netstat": "echo 'Name Mtu Network Address Ipkts Ierrs Ibytes Opkts Oerrs Obytes Coll\nen0 1500 <Link#1> abc 10 0 10240 20 0 20480 0'",
            "sw_vers": "echo '15.7.1'"
        ]
        for (name, body) in commands {
            let file = directory.appendingPathComponent(name)
            try Data(("#!/bin/sh\n" + body + "\n").utf8).write(to: file)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: file.path)
        }
        var environment = ProcessInfo.processInfo.environment
        environment["PATH"] = directory.path + ":/usr/bin:/bin:/usr/sbin:/sbin"
        process.environment = environment
        process.standardInput = input; process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        try process.run()
        try input.fileHandleForWriting.write(contentsOf: Data(script.utf8))
        try input.fileHandleForWriting.close()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)
        var decoder = LinuxFrameDecoder()
        return try decoder.append(data)
    }
}
