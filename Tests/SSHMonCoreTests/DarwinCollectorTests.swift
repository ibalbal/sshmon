import XCTest
@testable import SSHMonCore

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
        let en0 = try XCTUnwrap(snapshot.networks.first(where: { $0.name == "en0" }))
        XCTAssertEqual(en0.receivedBytes, 10_240)
        XCTAssertEqual(en0.transmittedBytes, 20_480)
        XCTAssertFalse(en0.isVirtual)
        let cpu = try XCTUnwrap(snapshot.cpu?.overallPercent)
        XCTAssertTrue((0...100).contains(cpu))
        XCTAssertEqual(snapshot.cpu?.loadAverages.count, 3)
        XCTAssertLessThanOrEqual(snapshot.memory!.availableBytes, snapshot.memory!.totalBytes)
        XCTAssertEqual(snapshot.disks.map(\.name), ["disk0"])
        XCTAssertEqual(snapshot.modules["disks"]?.availability, .available)
        XCTAssertNil(snapshot.modules["disks"]?.message)
    }

    func testAppleSiliconVirtualInterfacesNetstatOffsetsAndIOKitDiskstatsRates() throws {
        let script = DarwinCollectorScript.basic.replacingOccurrences(of: "while :; do", with: "for sample in one; do")
        let netstatOut = """
        Name       Mtu   Network       Address            Ipkts Ierrs     Ibytes    Opkts Oerrs     Obytes  Coll
        lo0        16384 <Link#1>                           100     0      16384      100     0      16384     0
        gif0*      1280  <Link#2>                             0     0          0        0     0          0     0
        anpi0      1500  <Link#4>    6a:65:63:f1:c4:be        0     0          0        0     0          0     0
        XHC20      0     <Link#5>                             0     0          0        0     0          0     0
        utun0      1500  <Link#18>                            5     1       1024        8     2       2048     0
        en0        1500  <Link#14>   52:b9:10:2e:7d:74     1000     0     512000     2000     0    1024000     0
        """
        let ioregSample1 = #"""
        +-o IOBlockStorageDriver  <class IOBlockStorageDriver, id 0x100000b96, registered, matched, active, busy 0 (0 ms), retain 6>
            {
              "Statistics" = {"Bytes (Read)"=0,"Bytes (Write)"=0,"Operations (Read)"=0,"Operations (Write)"=0,"Total Time (Read)"=0,"Total Time (Write)"=0}
            }

        +-o IOBlockStorageDriver  <class IOBlockStorageDriver, id 0x100000af7, registered, matched, active, busy 0 (33 ms), retain 8>
          | {
          |   "Statistics" = {"Operations (Write)"=100,"Bytes (Read)"=1048576,"Total Time (Read)"=20000000,"Total Time (Write)"=40000000,"Bytes (Write)"=2097152,"Operations (Read)"=50}
          | }
          +-o APPLE SSD AP1024Z Media  <class IOMedia, id 0x100000af8, registered, matched, active, busy 0 (33 ms), retain 17>
            | {
            |   "Whole" = Yes
            |   "BSD Name" = "disk0"
            | }
            +-o IOGUIDPartitionScheme  <class IOGUIDPartitionScheme, id 0x100000afd>
              +-o Container@2  <class IOMedia, id 0x100000b02>
                | {
                |   "BSD Name" = "disk0s2"
                | }
                +-o AppleAPFSMedia  <class AppleAPFSMedia, id 0x100000b0b>
                  | {
                  |   "BSD Name" = "disk3"
                  | }
        """#
        let ioregSample2 = #"""
        +-o IOBlockStorageDriver  <class IOBlockStorageDriver, id 0x100000af7, registered, matched, active, busy 0 (33 ms), retain 8>
          | {
          |   "Statistics" = {"Operations (Write)"=120,"Bytes (Read)"=2097152,"Total Time (Read)"=40000000,"Total Time (Write)"=100000000,"Bytes (Write)"=4194304,"Operations (Read)"=60}
          | }
          +-o APPLE SSD AP1024Z Media  <class IOMedia, id 0x100000af8, registered, matched, active, busy 0 (33 ms), retain 17>
            | {
            |   "BSD Name" = "disk0"
            | }
        """#

        var frame1 = try XCTUnwrap(collect(script, overrides: [
            "netstat": "cat <<'EOF'\n\(netstatOut)\nEOF",
            "ioreg": "cat <<'EOF'\n\(ioregSample1)\nEOF"
        ]).first)
        frame1.uptime = 100.0

        var frame2 = try XCTUnwrap(collect(script, overrides: [
            "netstat": "cat <<'EOF'\n\(netstatOut)\nEOF",
            "ioreg": "cat <<'EOF'\n\(ioregSample2)\nEOF"
        ]).first)
        frame2.sequence = 1
        frame2.uptime = 102.0

        var processor = LinuxMetricsProcessor()
        _ = try XCTUnwrap(processor.process(frame1))
        let snap2 = try XCTUnwrap(processor.process(frame2))

        let byName = Dictionary(uniqueKeysWithValues: snap2.networks.map { ($0.name, $0) })
        XCTAssertEqual(byName["anpi0"]?.isVirtual, true)
        XCTAssertEqual(byName["gif0"]?.isVirtual, true)
        XCTAssertEqual(byName["XHC20"]?.isVirtual, true)
        XCTAssertEqual(byName["utun0"]?.isVirtual, true)
        XCTAssertEqual(byName["lo0"]?.isVirtual, true)
        XCTAssertEqual(byName["en0"]?.isVirtual, false)

        // Verify <Link#> rows without a MAC address (utun0) read right-aligned counters accurately
        XCTAssertEqual(byName["utun0"]?.receivedBytes, 1_024)
        XCTAssertEqual(byName["utun0"]?.transmittedBytes, 2_048)
        XCTAssertEqual(byName["utun0"]?.receiveErrors, 1)
        XCTAssertEqual(byName["utun0"]?.transmitErrors, 2)

        // Verify disk0 skips 0-byte stub driver, keeps direct whole-disk BSD Name, and computes rates over 2.0s
        XCTAssertEqual(snap2.disks.count, 1)
        let disk = try XCTUnwrap(snap2.disks.first)
        XCTAssertEqual(disk.name, "disk0")
        XCTAssertEqual(snap2.modules["disks"]?.availability, .available)
        XCTAssertNil(snap2.modules["disks"]?.message)
        XCTAssertEqual(disk.readBytesPerSecond ?? -1, 524_288, accuracy: 0.1)
        XCTAssertEqual(disk.writeBytesPerSecond ?? -1, 1_048_576, accuracy: 0.1)
        XCTAssertEqual(disk.readIOPS ?? -1, 5.0, accuracy: 0.01)
        XCTAssertEqual(disk.writeIOPS ?? -1, 10.0, accuracy: 0.01)
        XCTAssertEqual(disk.averageReadLatencyMilliseconds ?? -1, 2.0, accuracy: 0.01)
        XCTAssertEqual(disk.averageWriteLatencyMilliseconds ?? -1, 3.0, accuracy: 0.01)
    }

    func testDarwinSlowScriptDirectProcessesContainersAndTemperatures() throws {
        let slowOnce = DarwinCollectorScript.slow
            .replacingOccurrences(of: "while :; do", with: "for sample in one; do")
            .replacingOccurrences(of: "sleep 5 || exit", with: ":")

        let basicFrame = try XCTUnwrap(collect(
            DarwinCollectorScript.basic.replacingOccurrences(of: "while :; do", with: "for sample in one; do")
        ).first)

        let psOutput = """
          101 Ss     0.5   16384 /sbin/launchd
          202 R    160.0  524288 /Applications/Google Chrome.app/Contents/MacOS/Google Chrome Helper (Renderer)
          303 S     40.0  262144 /usr/sbin/sshd
          404 S     40.0  524288 /Applications/Xcode.app/Contents/MacOS/Xcode
        """
        let dockerScript = #"""
        if [ "$1" = "ps" ]; then
          printf '%s\n' '{"ID":"abcdef123456","Names":"orbstack-postgres","State":"running","Status":"Up 3 hours"}'
        elif [ "$1" = "stats" ]; then
          printf '%s\n' '{"ID":"abcdef123456","Name":"orbstack-postgres","CPUPerc":"80.0%","MemUsage":"256MiB / 2GiB","MemPerc":"12.5%"}'
        fi
        """#

        let slowFrames = try collect(slowOnce, overrides: [
            "ps": "cat <<'EOF'\n\(psOutput)\nEOF",
            "docker": dockerScript
        ])

        var processor = LinuxMetricsProcessor()
        _ = try XCTUnwrap(processor.process(basicFrame))
        var latest: LinuxMetricsSnapshot?
        for var f in slowFrames {
            f.bootID = basicFrame.bootID
            f.uptime = basicFrame.uptime + 1
            latest = processor.process(f) ?? latest
        }
        let snap = try XCTUnwrap(latest)

        // Temperatures: explicit unprivileged message
        XCTAssertEqual(snap.modules["temperatures"]?.availability, .unavailable)
        XCTAssertEqual(snap.modules["temperatures"]?.message, "macOS 未开放免权限温度传感器")

        // Direct processes: available on first sample, sorted by %cpu desc then rss desc, normalized by 8 cores
        XCTAssertEqual(snap.modules["processes"]?.availability, .available)
        XCTAssertEqual(snap.processes.map(\.pid), [202, 404, 303, 101])
        XCTAssertEqual(snap.processes[0].name, "Google Chrome Helper (Renderer)")
        XCTAssertEqual(snap.processes[0].cpuPercent ?? -1, 20.0, accuracy: 0.01)
        XCTAssertEqual(snap.processes[0].residentBytes, 524_288 * 1_024)
        XCTAssertEqual(snap.processes[1].name, "Xcode")
        XCTAssertEqual(snap.processes[1].cpuPercent ?? -1, 5.0, accuracy: 0.01)

        // Containers: available with CPU normalized by 8 cores (80% / 8 = 10%)
        XCTAssertEqual(snap.modules["containers"]?.availability, .available)
        XCTAssertEqual(snap.containers.count, 1)
        XCTAssertEqual(snap.containers.first?.name, "orbstack-postgres")
        XCTAssertEqual(snap.containers.first?.cpuPercent ?? -1, 10.0, accuracy: 0.01)
        XCTAssertEqual(snap.containers.first?.memoryBytes, 256 * 1_048_576)

        // Container CLI not installed
        let noDockerFrames = try collect(slowOnce, overrides: [
            "ps": "cat <<'EOF'\n\(psOutput)\nEOF"
        ], extraEnv: ["SSHMON_NO_FALLBACK_PATHS": "1"], excludeHostBinPaths: true)
        for var f in noDockerFrames where f.kind == "containers" {
            f.bootID = basicFrame.bootID
            f.uptime = basicFrame.uptime + 2
            latest = processor.process(f) ?? latest
        }
        XCTAssertEqual(latest?.modules["containers"]?.availability, .notInstalled)
        XCTAssertEqual(latest?.modules["containers"]?.message, "未安装 Docker / OrbStack")

        // Container engine stopped (exit 1)
        let stoppedDockerFrames = try collect(slowOnce, overrides: [
            "ps": "cat <<'EOF'\n\(psOutput)\nEOF",
            "docker": "exit 1"
        ])
        for var f in stoppedDockerFrames where f.kind == "containers" {
            f.bootID = basicFrame.bootID
            f.uptime = basicFrame.uptime + 3
            latest = processor.process(f) ?? latest
        }
        XCTAssertEqual(latest?.modules["containers"]?.availability, .unavailable)
        XCTAssertEqual(latest?.modules["containers"]?.message, "容器引擎未运行")
    }

    func testDirectCPURejectsInvalidPercentages() throws {
        for value in [-1.0, 101] {
            let data = Data("SM2\t{\"kind\":\"basic\",\"sequence\":0,\"uptime\":1,\"bootID\":\"darwin\",\"cpuPercent\":\(value)}\n".utf8)
            var decoder = LinuxFrameDecoder(), processor = LinuxMetricsProcessor()
            XCTAssertNil(processor.process(try XCTUnwrap(decoder.append(data).first)))
        }
    }

    func testTopColumnShiftSocketFallbackAndNestedANS3IOKitTree() throws {
        let basicOnce = DarwinCollectorScript.basic.replacingOccurrences(of: "while :; do", with: "for sample in one; do")
        let nestedIOreg = #"""
        +-o AppleANS3NVMeController  <class AppleANS3NVMeController, id 0x100000250>
          +-o NS_01@1  <class IOBlockStorageDevice, id 0x100000ae0>
            +-o IOBlockStorageDriver  <class IOBlockStorageDriver, id 0x100000af7, registered, matched, active>
              | {
              |   "Statistics" = {"Operations (Write)"=40,"Bytes (Read)"=1048576,"Total Time (Read)"=10000000,"Total Time (Write)"=20000000,"Bytes (Write)"=2097152,"Operations (Read)"=20}
              | }
              +-o SliceBeforeWhole  <class IOMedia, id 0x100000af6>
                | {
                |   "BSD Name" = "disk0s1"
                | }
              +-o APPLE SSD AP1024Z Media  <class IOMedia, id 0x100000af8>
                | {
                |   "Whole" = Yes
                |   "BSD Name" = "disk0"
                | }
                +-o AppleAPFSContainerScheme  <class AppleAPFSContainerScheme, id 0x100000b09>
                  +-o AppleAPFSMedia  <class AppleAPFSMedia, id 0x100000b0b>
                    | {
                    |   "BSD Name" = "disk3"
                    | }
          +-o AppleDiskImageDriver  <class AppleDiskImageDriver, id 0x100000d10>
            | {
            |   "Statistics" = {"Bytes (Read)"=0,"Bytes (Write)"=0,"Operations (Read)"=0,"Operations (Write)"=0,"Total Time (Read)"=0,"Total Time (Write)"=0}
            | }
            +-o Apple sparseimage Media  <class IOMedia, id 0x100000d18>
              | {
              |   "BSD Name" = "disk4"
              | }
        """#

        // Shifted `top` line (5 fields instead of 7) + nested AppleANS3NVMeController ioreg tree
        let basicFrame = try XCTUnwrap(collect(basicOnce, overrides: [
            "top": "echo 'CPU usage: 25.00% active, 75.00% idle'",
            "ioreg": "cat <<'EOF'\n\(nestedIOreg)\nEOF"
        ]).first)

        var processor = LinuxMetricsProcessor()
        let basicSnap = try XCTUnwrap(processor.process(basicFrame))
        XCTAssertEqual(basicSnap.cpu?.overallPercent ?? -1, 25.0, accuracy: 0.05)
        XCTAssertEqual(basicSnap.disks.map(\.name), ["disk0"])

        // DOCKER_HOST socket fallback (~/.orbstack/run/docker.sock) reused across ps & stats
        let fakeHome = FileManager.default.temporaryDirectory.appendingPathComponent("sshmon-home-\(UUID().uuidString)")
        let orbSockDir = fakeHome.appendingPathComponent(".orbstack/run", isDirectory: true)
        try FileManager.default.createDirectory(at: orbSockDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: fakeHome) }
        let orbSock = orbSockDir.appendingPathComponent("docker.sock")
        try Data().write(to: orbSock)

        let slowOnce = DarwinCollectorScript.slow
            .replacingOccurrences(of: "while :; do", with: "for sample in one; do")
            .replacingOccurrences(of: "sleep 5 || exit", with: ":")
        let socketAwareDocker = """
        if [ "$DOCKER_HOST" != "unix://\(orbSock.path)" ]; then
          exit 1
        fi
        if [ "$1" = "ps" ]; then
          printf '%s\\n' '{"ID":"orb1","Names":"orb-redis","State":"running","Status":"Up 5m"}'
        elif [ "$1" = "stats" ]; then
          printf '%s\\n' '{"ID":"orb1","Name":"orb-redis","CPUPerc":"16.0%","MemUsage":"64MiB / 1GiB","MemPerc":"6.25%"}'
        fi
        """
        let slowFrames = try collect(slowOnce, overrides: [
            "ps": "echo '  101 Ss 0.5 16384 /sbin/launchd'",
            "docker": socketAwareDocker
        ], extraEnv: ["HOME": fakeHome.path, "DOCKER_HOST": ""])

        var finalSnap: LinuxMetricsSnapshot?
        for var f in slowFrames {
            f.bootID = basicFrame.bootID
            f.uptime = basicFrame.uptime + 1
            finalSnap = processor.process(f) ?? finalSnap
        }
        let snap = try XCTUnwrap(finalSnap)
        XCTAssertEqual(snap.modules["containers"]?.availability, .available)
        XCTAssertEqual(snap.containers.first?.name, "orb-redis")
        XCTAssertEqual(snap.containers.first?.cpuPercent ?? -1, 2.0, accuracy: 0.01)
    }

    func testDarwinBasicSubsecondUptimeAvoidsSameSecondRateHoles() throws {
        let twoIterations = DarwinCollectorScript.basic
            .replacingOccurrences(of: "while :; do", with: "for sample in one two; do")
        let netstatSeq = #"""
        count_file="${TMPDIR:-/tmp}/sshmon-netstat-seq.$$"
        if [ -f "$count_file" ]; then
          bytes=1058576
        else
          : > "$count_file"
          bytes=10240
        fi
        printf 'Name Mtu Network Address Ipkts Ierrs Ibytes Opkts Oerrs Obytes Coll\nen0 1500 <Link#1> abc 10 0 %d 20 0 20480 0\n' "$bytes"
        """#
        let frames = try collect(twoIterations, overrides: [
            "top": "sleep 0.12; echo 'CPU usage: 12.00% user, 4.00% sys, 84.00% idle'",
            "netstat": netstatSeq
        ]).filter { $0.kind == "basic" }
        XCTAssertEqual(frames.count, 2)
        let f0 = frames[0], f1 = frames[1]
        XCTAssertGreaterThan(f1.uptime, f0.uptime, "Sub-second samples must have strictly increasing uptime instead of integer-second quantization")
        let dt = f1.uptime - f0.uptime
        XCTAssertGreaterThan(dt, 0.05)
        XCTAssertLessThan(dt, 0.95, "Expected sub-second uptime resolution, got integer jump dt=\(dt)")

        var processor = LinuxMetricsProcessor()
        _ = try XCTUnwrap(processor.process(f0))
        let snap1 = try XCTUnwrap(processor.process(f1))
        let en0 = try XCTUnwrap(snap1.networks.first(where: { $0.name == "en0" }))
        XCTAssertNotNil(en0.receiveBytesPerSecond, "Sub-second Darwin sample must not drop rate to nil")
    }

    func testDarwinDiskstats5sThrottlingPreservesSnapshotAndPrefersRemoteNetdWhenAvailable() throws {
        // 1. Verify 6 iterations only invoke ioreg on seq 0, 1, and 5 (3 times instead of 6),
        // while LinuxMetricsProcessor keeps disk rates continuous across seq 2, 3, 4.
        let sixIterations = DarwinCollectorScript.basic
            .replacingOccurrences(of: "while :; do", with: "for sample in 0 1 2 3 4 5; do")
        let counterDir = FileManager.default.temporaryDirectory.appendingPathComponent("sshmon-ioreg-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: counterDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: counterDir) }
        let counterFile = counterDir.appendingPathComponent("count")
        let ioregScript = """
        case "$*" in
          *IOBlockStorageDriver*)
            c=0
            if [ -f "\(counterFile.path)" ]; then c=$(cat "\(counterFile.path)"); fi
            c=$((c + 1))
            printf '%d' "$c" > "\(counterFile.path)"
            bytes=$((c * 1048576))
            cat <<EOF
        +-o IOBlockStorageDriver  <class IOBlockStorageDriver, id 0x100000af7>
          | {
          |   "Statistics" = {"Operations (Write)"=20,"Bytes (Read)"=$bytes,"Total Time (Read)"=10000000,"Total Time (Write)"=20000000,"Bytes (Write)"=$bytes,"Operations (Read)"=10}
          | }
          +-o APPLE SSD Media  <class IOMedia, id 0x100000af8>
            | {
            |   "BSD Name" = "disk0"
            | }
        EOF
            ;;
        esac
        """
        let frames = try collect(sixIterations, overrides: [
            "top": "echo 'CPU usage: 10.00% user, 5.00% sys, 85.00% idle'",
            "ioreg": ioregScript
        ]).filter { $0.kind == "basic" }
        XCTAssertEqual(frames.count, 6)
        let invokedCount = Int((try? String(contentsOf: counterFile, encoding: .utf8)) ?? "0") ?? 0
        XCTAssertEqual(invokedCount, 3, "ioreg must only run on seq 0, 1, and 5 across 6 ticks")
        XCTAssertNotNil(frames[0].diskstats)
        XCTAssertNotNil(frames[1].diskstats)
        XCTAssertNil(frames[2].diskstats)
        XCTAssertNil(frames[3].diskstats)
        XCTAssertNil(frames[4].diskstats)
        XCTAssertNotNil(frames[5].diskstats)

        var processor = LinuxMetricsProcessor()
        var lastSnap: LinuxMetricsSnapshot?
        for (idx, var f) in frames.enumerated() {
            f.uptime = 100.0 + Double(idx)
            lastSnap = try XCTUnwrap(processor.process(f))
            if idx >= 1 {
                let disk = try XCTUnwrap(lastSnap?.disks.first)
                XCTAssertGreaterThan(disk.readBytesPerSecond ?? 0, 0, "Disk rate must stay populated on tick \(idx)")
            }
        }

        // 2. Verify RemoteCollectorScript prefers sshmon-netd --local when available and falls back when older/absent
        let netdSuccessFrames = try collect(
            DarwinCollectorScript.remoteBasic(preferNetd: true)
                .replacingOccurrences(of: "while :; do", with: "for sample in one; do"),
            overrides: [
                "sshmon-netd": #"printf 'SM2\t{"kind":"basic","sequence":0,"uptime":42.5,"bootID":"netd-boot","hostname":"mac-netd","operatingSystem":"macOS 15.7","coreCount":10,"cpuPercent":8.5,"memory":["MemTotal: 16777216 kB","MemAvailable: 8388608 kB"]}\n'; exit 0"#
            ]
        )
        XCTAssertEqual(netdSuccessFrames.first?.bootID, "netd-boot")

        let netdLegacyFallbackFrames = try collect(
            DarwinCollectorScript.remoteBasic(preferNetd: true)
                .replacingOccurrences(of: "while :; do", with: "for sample in one; do"),
            overrides: [
                "sshmon-netd": "exit 2"
            ]
        )
        XCTAssertEqual(netdLegacyFallbackFrames.first?.bootID, "100", "Legacy netd without --local must fall back to Darwin shell script")

        // 3. Verify Darwin slow container stats timeout tolerates 3.1s multi-container collection (#8)
        let slowOnce = DarwinCollectorScript.slow
            .replacingOccurrences(of: "while :; do", with: "for sample in one; do")
            .replacingOccurrences(of: "sleep 5 || exit", with: ":")
        let slowDocker = #"""
        if [ "$1" = "ps" ]; then
          printf '%s\n' '{"ID":"c1","Names":"busy-stack","State":"running","Status":"Up 2h"}'
        elif [ "$1" = "stats" ]; then
          sleep 2.8
          printf '%s\n' '{"ID":"c1","Name":"busy-stack","CPUPerc":"40.0%","MemUsage":"128MiB / 1GiB","MemPerc":"12.5%"}'
        fi
        """#
        let slowFrames = try collect(slowOnce, overrides: [
            "ps": "echo '  101 Ss 0.5 16384 /sbin/launchd'",
            "docker": slowDocker
        ])
        let contFrame = try XCTUnwrap(slowFrames.first(where: { $0.kind == "containers" }))
        XCTAssertEqual(contFrame.containerStats?.count, 1, "4.5s container stats timeout must keep 2.8s stats output intact")
    }

    func testDarwinGPUUtilizationMemoryPressureAndAppleSiliconThermalDrivers() throws {
        let basicOnce = DarwinCollectorScript.basic.replacingOccurrences(of: "while :; do", with: "for sample in one; do")
        let ioregMux = #"""
        case "$*" in
          *IOAccelerator*)
            cat <<'EOF'
            +-o AGXAcceleratorG14X  <class AGXAcceleratorG14X, id 0x10000043e>
              | {
              |   "PerformanceStatistics" = {"In use system memory"=536870912,"Alloc system memory"=1073741824,"Device Utilization %"=37,"Renderer Utilization %"=29}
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
        """#
        let sysctlMux = #"case "$2" in kern.boottime) echo '{ sec = 100, usec = 0 }';; hw.ncpu) echo 8;; hw.memsize) echo 17179869184;; hw.pagesize) echo 16384;; vm.loadavg) echo '{ 0.84 0.72 0.65 }';; vm.swapusage) echo 'total = 1024.00M  used = 128.00M  free = 896.00M (encrypted)';; kern.memorystatus_vm_pressure_level) echo 2;; esac"#

        let frame = try XCTUnwrap(collect(basicOnce, overrides: [
            "ioreg": ioregMux,
            "sysctl": sysctlMux
        ]).first)
        XCTAssertEqual(frame.gpuPercent ?? -1, 37.0, accuracy: 0.01)
        XCTAssertEqual(frame.gpuMemoryBytes, 536_870_912)
        XCTAssertEqual(frame.memoryPressure, 2)

        var processor = LinuxMetricsProcessor()
        let snap1 = try XCTUnwrap(processor.process(frame))
        XCTAssertEqual(snap1.cpu?.gpuPercent ?? -1, 37.0, accuracy: 0.01)
        XCTAssertEqual(snap1.cpu?.gpuMemoryBytes, 536_870_912)
        XCTAssertEqual(snap1.memory?.pressureLevel, 2)

        // Verify GPU clamping (0...100) and Apple Silicon temperature millidegree + CPU candidate decoding
        var clampedBasic = frame
        clampedBasic.sequence = 1
        clampedBasic.uptime = frame.uptime + 1
        clampedBasic.gpuPercent = 142.0
        let snapClamped = try XCTUnwrap(processor.process(clampedBasic))
        XCTAssertEqual(snapClamped.cpu?.gpuPercent, 100.0)

        let tempPayload = """
        SM2\t{"kind":"temperatures","sequence":2,"uptime":\(frame.uptime + 2),"bootID":"\(frame.bootID)","state":"available","temperatures":[{"id":"soc_avg","device":"apple_silicon","label":"SoC 平均","value":"48500"},{"id":"soc_die","device":"darwin_soc","label":"SoC Die","value":"51250"},{"id":"gpu_core","device":"darwin_gpu","label":"GPU 核心","value":"46000"}]}
        """ + "\n"
        var decoder = LinuxFrameDecoder()
        let tempFrame = try XCTUnwrap(try decoder.append(Data(tempPayload.utf8)).first)
        let snapWithTemps = try XCTUnwrap(processor.process(tempFrame))
        XCTAssertEqual(snapWithTemps.modules["temperatures"]?.availability, .available)
        XCTAssertEqual(snapWithTemps.temperatures.count, 3)
        XCTAssertEqual(snapWithTemps.temperatures[0].celsius, 48.5, accuracy: 0.01)
        XCTAssertTrue(snapWithTemps.temperatures[0].isCPUCandidate)
        XCTAssertEqual(snapWithTemps.temperatures[1].celsius, 51.25, accuracy: 0.01)
        XCTAssertTrue(snapWithTemps.temperatures[1].isCPUCandidate)
        XCTAssertEqual(snapWithTemps.temperatures[2].celsius, 46.0, accuracy: 0.01)
        XCTAssertFalse(snapWithTemps.temperatures[2].isCPUCandidate)
    }

    private func collect(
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
