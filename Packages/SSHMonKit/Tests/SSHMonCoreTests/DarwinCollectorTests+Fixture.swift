@testable import SSHMonCore
import XCTest

extension DarwinCollectorTests {
    func collect(
        _ script: String,
        overrides: [String: String] = [:],
        extraEnv: [String: String] = [:],
        excludeHostBinPaths: Bool = false
    ) throws -> [LinuxRawFrame] {
        let process = Process(), output = Pipe(), input = Pipe()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        var commands: [String: String] = [
            "sysctl": #"case "$2" in kern.boottime) echo '{ sec = 100, usec = 0 }';; hw.ncpu) echo 8;; hw.memsize) echo 17179869184;; hw.pagesize) echo 16384;; vm.loadavg) echo '{ 0.84 0.72 0.65 }';; vm.swapusage) echo 'total = 1024.00M  used = 128.00M  free = 896.00M (encrypted)';; kern.memorystatus_vm_pressure_level) echo 1;; esac"#,
            "top": "echo 'CPU usage: 6.37% user, 10.52% sys, 83.11% idle'",
            "vm_stat": "echo 'Pages free: 100000.\nPages inactive: 200000.\nPages speculative: 1000.\nFile-backed pages: 230000.'",
            "netstat": "echo 'Name Mtu Network Address Ipkts Ierrs Ibytes Opkts Oerrs Obytes Coll\nen0 1500 <Link#1> abc 10 0 10240 20 0 20480 0'",
            "ioreg": #"""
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
            """#,
            "df": "printf 'Filesystem 1024-blocks Used Available Capacity Mounted on\\n/dev/disk3s1s1 488245288 122061322 366183966 25%% /\\n'",
            "sw_vers": "echo '15.7.1'"
        ]
        for (k, v) in overrides { commands[k] = v }
        for (name, body) in commands {
            let file = directory.appendingPathComponent(name)
            try Data(("#!/bin/sh\n" + body + "\n").utf8).write(to: file)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: file.path)
        }
        var environment = ProcessInfo.processInfo.environment
        environment["PATH"] = excludeHostBinPaths
            ? directory.path + ":/usr/bin:/bin:/usr/sbin:/sbin"
            : directory.path + ":/usr/bin:/bin:/usr/sbin:/sbin"
        for (k, v) in extraEnv { environment[k] = v }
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
