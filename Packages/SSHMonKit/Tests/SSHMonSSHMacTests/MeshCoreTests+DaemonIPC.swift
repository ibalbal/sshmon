import Foundation
import Darwin
import XCTest
@testable import SSHMonCore
@testable import SSHMonSSHMac

extension MeshCoreTests {
    func testMeshIPCClientOverUnixSocketSupportsJSONChunkedAndErrors() async throws {
        let mockServer = MockUnixSocketPairServer { method, path, body in
            if method == "GET" && path == "/v1/status" {
                let status = MeshDaemonStatus(
                    running: true,
                    loggedIn: true,
                    serverUrl: "https://mesh.sshmon.app",
                    signalConnected: true,
                    selfNodeId: "node-local",
                    selfNatType: .publicOrIPv6,
                    peers: [
                        MeshPeerRuntimeStatus(
                            node: MeshNodeInfo(id: "node-remote", name: "Chunked Peer", online: true),
                            linkType: .direct,
                            rttMillis: 8
                        )
                    ]
                )
                let data = try! MeshJSON.makeEncoder().encode(status)
                return .chunked(statusCode: 200, body: data)
            }
            if method == "POST" && path == "/v1/peers/ping" {
                let req = try! JSONDecoder().decode(MeshPingPeerRequest.self, from: body)
                let peer = MeshPeerRuntimeStatus(
                    node: MeshNodeInfo(id: req.nodeId, name: "Pinged Node", online: true),
                    linkType: .relay,
                    rttMillis: 24
                )
                return .json(statusCode: 200, body: try! MeshJSON.makeEncoder().encode(peer))
            }
            if method == "POST" && path == "/v1/shares/redeem" {
                return .json(statusCode: 400, body: Data(#"{"error":"共享码已超过最大使用次数"}"#.utf8))
            }
            return .json(statusCode: 404, body: Data(#"{"error":"not found"}"#.utf8))
        }

        let client = MeshIPCClient(connectionProvider: { _ in try mockServer.connectClientFD() })
        let status = try await client.status()
        XCTAssertTrue(status.loggedIn)
        XCTAssertEqual(status.selfNatType, .publicOrIPv6)
        XCTAssertEqual(status.peers.first?.node.name, "Chunked Peer")
        XCTAssertEqual(status.peers.first?.rttMillis, 8)

        let pinged = try await client.pingPeer(nodeID: "node-remote")
        XCTAssertEqual(pinged.linkType, .relay)
        XCTAssertEqual(pinged.rttMillis, 24)

        do {
            _ = try await client.redeemShare(serverURL: "https://mesh.sshmon.app", code: "AT-8K2P-9X4A")
            XCTFail("Expected 400 error")
        } catch let error as MeshIPCError {
            XCTAssertEqual(error, .apiError(statusCode: 400, message: "共享码已超过最大使用次数"))
        }
    }

    func testMeshPeerMonitorRunnerDecodesSM2StreamAndHandlesCancellation() async throws {
        let tempDir = URL(fileURLWithPath: "/tmp/sm-mon-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let mockNetd = tempDir.appendingPathComponent("sshmon-netd")
        let tab = "\t"
        let script = """
        #!/bin/sh
        if [ "$1" != "stream-metrics" ] || [ "$2" != "--control-socket" ] || [ "$4" != "--peer" ]; then
          echo "bad args: $@" >&2
          exit 2
        fi
        cat <<'EOF'
        SM2\(tab){"kind":"basic","bootID":"boot-mesh-1","uptime":100.0,"sequence":1,"hostname":"peer-mac","operatingSystem":"macOS 15.2","kernel":"Darwin 24","coreCount":8,"cpuPercent":21.5,"load":"1.10 0.90 0.80","memory":["MemTotal: 16777216 kB","MemAvailable: 8388608 kB"],"network":["en0: 1000 10 0 0 0 0 0 0 2000 20 0 0 0 0 0 0"]}
        SM2\(tab){"kind":"volumes","bootID":"boot-mesh-1","uptime":100.5,"sequence":2,"state":"available","volumeLines":["/dev/disk3s1s1 104857600 52428800 52428800 50% /"]}
        SM2\(tab){"kind":"basic","bootID":"boot-mesh-1","uptime":101.0,"sequence":3,"hostname":"peer-mac","operatingSystem":"macOS 15.2","kernel":"Darwin 24","coreCount":8,"cpuPercent":34.0,"load":"1.20 0.95 0.82","memory":["MemTotal: 16777216 kB","MemAvailable: 8388608 kB"],"network":["en0: 5000 30 0 0 0 0 0 0 6000 40 0 0 0 0 0 0"]}
        EOF
        """
        try Data(script.utf8).write(to: mockNetd)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: mockNetd.path)

        let collector = SnapshotCollectorBox()
        let coordinator = SSHCoordinator(helperURL: URL(fileURLWithPath: "/usr/bin/true"))
        let result = try await coordinator.monitorPeerSelf(
            netdURL: mockNetd,
            controlSocket: tempDir.appendingPathComponent("control.sock").path,
            peerNodeID: "peer-mac-01",
            timeoutSeconds: 10,
            onFirstFrame: { collector.markFirstFrame() },
            onSnapshot: { collector.append($0) }
        )

        XCTAssertEqual(result.exitCode, 0)
        XCTAssertEqual(collector.firstFrameFires, 1)
        XCTAssertGreaterThanOrEqual(collector.snapshots.count, 3)
        let latest = try XCTUnwrap(collector.snapshots.last)
        XCTAssertEqual(latest.host?.hostname, "peer-mac")
        XCTAssertEqual(latest.cpu?.overallPercent, 34.0)
        XCTAssertEqual(latest.volumes.first?.mountPoint, "/")
        XCTAssertEqual(latest.networks.first?.receiveBytesPerSecond, 4000.0)

        // Verify policy/grant revocation stderr classifies as .authenticationFailed (non-retrying)
        let deniedNetd = tempDir.appendingPathComponent("sshmon-netd-denied")
        try Data("#!/bin/sh\necho 'grant revoked by owner' >&2\nexit 1\n".utf8).write(to: deniedNetd)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: deniedNetd.path)
        do {
            _ = try await coordinator.monitorPeerSelf(
                netdURL: deniedNetd,
                controlSocket: tempDir.appendingPathComponent("control.sock").path,
                peerNodeID: "peer-mac-01",
                timeoutSeconds: 5,
                onSnapshot: { _ in }
            )
            XCTFail("Expected SSHConnectionFailure")
        } catch let failure as SSHConnectionFailure {
            XCTAssertEqual(failure.reason, .authenticationFailed)
            XCTAssertTrue(failure.diagnostic.contains("grant revoked"))
        }
    }

    func testSnapshotReportWireContractEncodingAndMetricSanitization() throws {
        let hostID1 = "11111111-2222-3333-4444-555555555555"
        let hostID2 = "66666666-7777-8888-9999-000000000000"
        let request = MeshSnapshotReportRequest(
            sourceNodeId: "node-mac-studio-01",
            hosts: [
                MeshScalarHostSnapshot(
                    hostID: hostID1,
                    name: "prod-api-01\u{0007}\n",
                    status: "connected",
                    sampledAt: 1_731_945_598_000,
                    cpuPercent: 23.4,
                    memoryPercent: 61.2,
                    temperatureCelsius: 52.0,
                    receiveBytesPerSecond: 2_400_000,
                    sendBytesPerSecond: 186_000,
                    diskPercent: 48.2
                ),
                MeshScalarHostSnapshot(
                    hostID: hostID2,
                    name: "staging-never-sampled",
                    status: "UNKNOWN_BAD_STATUS",
                    sampledAt: nil,
                    cpuPercent: 140.0,            // invalid > 100 -> nil
                    memoryPercent: -5.0,          // invalid < 0 -> nil
                    temperatureCelsius: 999.0,    // invalid > 250 -> nil
                    receiveBytesPerSecond: -1.0,  // invalid < 0 -> nil
                    sendBytesPerSecond: .nan,     // invalid NaN -> nil
                    diskPercent: .infinity        // invalid Inf -> nil
                )
            ]
        )

        // Encode via MeshJSON.makeEncoder() (same encoder used by MeshIPCClient)
        let encodedData = try MeshJSON.makeEncoder().encode(request)
        let rootObject = try XCTUnwrap(JSONSerialization.jsonObject(with: encodedData) as? [String: Any])
        XCTAssertEqual(rootObject["sourceNodeId"] as? String, "node-mac-studio-01")
        XCTAssertEqual(Set(rootObject.keys), ["sourceNodeId", "hosts"])

        let hostsArray = try XCTUnwrap(rootObject["hosts"] as? [[String: Any]])
        XCTAssertEqual(hostsArray.count, 2)

        // Host 1: exact capital "hostID", integer millisecond "sampledAt", scalar metrics only
        let h1 = hostsArray[0]
        XCTAssertEqual(h1["hostID"] as? String, hostID1)
        XCTAssertNil(h1["hostId"], "Wire contract requires capital ID in hostID")
        XCTAssertEqual(h1["name"] as? String, "prod-api-01")
        XCTAssertEqual(h1["status"] as? String, "connected")
        let sampledAtNumber = try XCTUnwrap(h1["sampledAt"] as? NSNumber)
        XCTAssertFalse(h1["sampledAt"] is String, "sampledAt must be numeric milliseconds, not RFC3339 string")
        XCTAssertEqual(sampledAtNumber.int64Value, 1_731_945_598_000)
        XCTAssertEqual(try XCTUnwrap(h1["cpuPercent"] as? Double), 23.4, accuracy: 0.001)
        XCTAssertEqual(try XCTUnwrap(h1["memoryPercent"] as? Double), 61.2, accuracy: 0.001)
        XCTAssertEqual(try XCTUnwrap(h1["temperatureCelsius"] as? Double), 52.0, accuracy: 0.001)
        XCTAssertEqual(try XCTUnwrap(h1["receiveBytesPerSecond"] as? Double), 2_400_000, accuracy: 0.1)
        XCTAssertEqual(try XCTUnwrap(h1["sendBytesPerSecond"] as? Double), 186_000, accuracy: 0.1)
        XCTAssertEqual(try XCTUnwrap(h1["diskPercent"] as? Double), 48.2, accuracy: 0.001)

        // Verify zero SSH/container/process/history keys exist
        let forbiddenKeys = ["host", "port", "username", "password", "privateKey", "privateKeyPath", "containers", "processes", "cpuHistory", "memoryHistory"]
        for forbidden in forbiddenKeys {
            XCTAssertNil(h1[forbidden], "Forbidden field \(forbidden) must never appear in MeshScalarHostSnapshot")
        }

        // Host 2: null sampledAt when never sampled, normalized status, sanitized out-of-range metrics
        let h2 = hostsArray[1]
        XCTAssertEqual(h2["hostID"] as? String, hostID2)
        XCTAssertEqual(h2["status"] as? String, "disconnected")
        XCTAssertTrue(h2["sampledAt"] is NSNull, "sampledAt must encode as JSON null when never sampled")
        XCTAssertNil(h2["cpuPercent"])
        XCTAssertNil(h2["memoryPercent"])
        XCTAssertNil(h2["temperatureCelsius"])
        XCTAssertNil(h2["receiveBytesPerSecond"])
        XCTAssertNil(h2["sendBytesPerSecond"])
        XCTAssertNil(h2["diskPercent"])

        // Round-trip decode & interval clamping
        let decoded = try MeshJSON.makeDecoder().decode(MeshSnapshotReportRequest.self, from: encodedData)
        XCTAssertEqual(decoded, request)
        XCTAssertEqual(MeshSnapshotReportResponse(ok: true, nextIntervalSeconds: 15).clampedNextIntervalSeconds, 15)
        XCTAssertEqual(MeshSnapshotReportResponse(ok: true, nextIntervalSeconds: 3).clampedNextIntervalSeconds, 3)
        XCTAssertEqual(MeshSnapshotReportResponse(ok: true, nextIntervalSeconds: 1).clampedNextIntervalSeconds, 2)
        XCTAssertEqual(MeshSnapshotReportResponse(ok: true, nextIntervalSeconds: 120).clampedNextIntervalSeconds, 60)
    }

    func testMeshIPCClientReportSnapshotsAndCreateWatchTokenOverUnixSocket() async throws {
        final class RequestInspector: @unchecked Sendable {
            private let lock = NSLock()
            var lastReportBody = Data()
            var watchTokenCalls = 0

            func recordReport(_ data: Data) {
                lock.lock(); lastReportBody = data; lock.unlock()
            }

            func recordWatchToken() {
                lock.lock(); watchTokenCalls += 1; lock.unlock()
            }
        }

        let inspector = RequestInspector()
        let mockServer = MockUnixSocketPairServer { method, path, body in
            if method == "POST" && path == "/v1/snapshots/report" {
                inspector.recordReport(body)
                return .json(statusCode: 200, body: Data(#"{"ok":true,"nextIntervalSeconds":3}"#.utf8))
            }
            if method == "POST" && path == "/v1/watch/token" {
                inspector.recordWatchToken()
                return .json(
                    statusCode: 200,
                    body: Data(#"{"token":"smw_0123456789abcdef0123456789abcdef0123456789abcdef","createdAt":"2026-11-18T15:55:57Z"}"#.utf8)
                )
            }
            return .json(statusCode: 404, body: Data(#"{"error":"not found"}"#.utf8))
        }

        let client = MeshIPCClient(connectionProvider: { _ in try mockServer.connectClientFD() })
        let reportReq = MeshSnapshotReportRequest(
            sourceNodeId: "node-local-mac",
            hosts: [
                MeshScalarHostSnapshot(
                    hostID: "AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE",
                    name: "core-db",
                    status: "connected",
                    sampledDate: Date(timeIntervalSince1970: 1_731_945_598.0),
                    cpuPercent: 18.5,
                    memoryPercent: 54.0,
                    diskPercent: 72.1
                )
            ]
        )
        let reportResp = try await client.reportSnapshots(reportReq)
        XCTAssertTrue(reportResp.ok)
        XCTAssertEqual(reportResp.nextIntervalSeconds, 3)
        XCTAssertEqual(reportResp.clampedNextIntervalSeconds, 3)

        let rawJSON = String(decoding: inspector.lastReportBody, as: UTF8.self)
        XCTAssertTrue(rawJSON.contains(#""hostID":"AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE""#))
        XCTAssertTrue(rawJSON.contains(#""sampledAt":1731945598000"#))

        let tokenResp = try await client.createWatchToken()
        XCTAssertEqual(inspector.watchTokenCalls, 1)
        XCTAssertEqual(tokenResp.token, "smw_0123456789abcdef0123456789abcdef0123456789abcdef")
        XCTAssertEqual(tokenResp.createdAt, "2026-11-18T15:55:57Z")
        XCTAssertNotNil(tokenResp.createdAtDate)
    }
}

private final class SnapshotCollectorBox: @unchecked Sendable {
    private let lock = NSLock()
    private(set) var firstFrameFires = 0
    private(set) var snapshots: [LinuxMetricsSnapshot] = []

    func markFirstFrame() {
        lock.lock(); firstFrameFires += 1; lock.unlock()
    }

    func append(_ value: LinuxMetricsSnapshot) {
        lock.lock(); snapshots.append(value); lock.unlock()
    }
}

final class MockUnixSocketPairServer: @unchecked Sendable {
    enum Reply {
        case json(statusCode: Int, body: Data)
        case chunked(statusCode: Int, body: Data)
    }

    private let handler: @Sendable (String, String, Data) -> Reply

    init(handler: @escaping @Sendable (String, String, Data) -> Reply) {
        self.handler = handler
    }

    func connectClientFD() throws -> Int32 {
        var pair: [Int32] = [-1, -1]
        guard Darwin.socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0 else {
            throw MeshIPCError.daemonUnavailable
        }
        let clientFD = pair[0]
        let serverFD = pair[1]
        var yes: Int32 = 1
        _ = setsockopt(clientFD, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout<Int32>.size))
        _ = setsockopt(serverFD, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout<Int32>.size))
        DispatchQueue.global(qos: .userInitiated).async { [self] in
            self.handleClient(serverFD)
            Darwin.close(serverFD)
        }
        return clientFD
    }

    private func handleClient(_ fd: Int32) {
        var raw = Data()
        var buf = [UInt8](repeating: 0, count: 4096)
        let sep = Data("\r\n\r\n".utf8)
        var expectedTotal: Int?

        while true {
            let n = buf.withUnsafeMutableBytes { Darwin.recv(fd, $0.baseAddress!, $0.count, 0) }
            if n <= 0 { break }
            raw.append(contentsOf: buf[0..<n])
            if expectedTotal == nil, let range = raw.range(of: sep) {
                let headerStr = String(decoding: raw[..<range.lowerBound], as: UTF8.self)
                var cl = 0
                for line in headerStr.components(separatedBy: "\r\n") {
                    if line.lowercased().hasPrefix("content-length:"),
                       let val = Int(line.dropFirst("content-length:".count).trimmingCharacters(in: .whitespaces)) {
                        cl = val
                    }
                }
                expectedTotal = range.upperBound + cl
            }
            if let expectedTotal, raw.count >= expectedTotal { break }
        }

        guard let range = raw.range(of: sep) else { return }
        let headerLines = String(decoding: raw[..<range.lowerBound], as: UTF8.self).components(separatedBy: "\r\n")
        let reqParts = (headerLines.first ?? "").split(separator: " ")
        guard reqParts.count >= 2 else { return }
        let method = String(reqParts[0])
        let path = String(reqParts[1])
        let body = Data(raw[range.upperBound...])

        let reply = handler(method, path, body)
        var wire = Data()
        switch reply {
        case .json(let code, let payload):
            let head = "HTTP/1.1 \(code) OK\r\nContent-Type: application/json\r\nContent-Length: \(payload.count)\r\nConnection: close\r\n\r\n"
            wire.append(Data(head.utf8))
            wire.append(payload)
        case .chunked(let code, let payload):
            let head = "HTTP/1.1 \(code) OK\r\nContent-Type: application/json\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n"
            wire.append(Data(head.utf8))
            let mid = payload.count / 2
            let first = payload.prefix(mid)
            let second = payload.suffix(from: mid)
            for part in [first, second] where !part.isEmpty {
                wire.append(Data("\(String(part.count, radix: 16))\r\n".utf8))
                wire.append(part)
                wire.append(Data("\r\n".utf8))
            }
            wire.append(Data("0\r\n\r\n".utf8))
        }
        _ = wire.withUnsafeBytes { ptr in
            Darwin.send(fd, ptr.baseAddress!, ptr.count, 0)
        }
    }
}
