import Foundation
import Darwin
import XCTest
@testable import SSHMonCore
@testable import SSHMonSSHMac

extension MeshCoreTests {
    func testMeshIPCHelloPreservesSocketAndTokenErrors() async throws {
        let missing = MeshIPCClient(connectionProvider: { _ in throw AirTTYSocketError.unavailable })
        do {
            let result = try await missing.status()
            XCTFail("Unexpected status \(result)")
        } catch let error as MeshIPCError {
            XCTAssertEqual(error, .daemonUnavailable)
        }
        let denied = AirTTYConnError(code: .policyDenied, message: "invalid control token")
        let server = MockUnixSocketPairServer(
            hello: .json(statusCode: 401, body: try JSONEncoder().encode(denied))
        ) { _, _, _ in
            XCTFail("Status must never be sent")
            return .json(statusCode: 500, body: Data())
        }
        let client = MeshIPCClient(connectionProvider: { _ in try server.connectClientFD() })
        do {
            let result = try await client.status()
            XCTFail("Unexpected status \(result)")
        } catch let error as AirTTYConnError {
            XCTAssertEqual(error.code, .policyDenied)
            XCTAssertEqual(error.stage, .channel)
            XCTAssertEqual(error.message, denied.message)
        }

        let badHelloServer = MockUnixSocketPairServer(
            hello: .json(statusCode: 200, body: Data("{not-valid-hello-json".utf8))
        ) { _, _, _ in
            XCTFail("Status must never be sent after malformed /hello")
            return .json(statusCode: 500, body: Data())
        }
        let badHelloClient = MeshIPCClient(connectionProvider: { _ in try badHelloServer.connectClientFD() })
        do {
            let result = try await badHelloClient.status()
            XCTFail("Unexpected status \(result)")
        } catch let error as MeshIPCError {
            guard case .decodingFailed = error else {
                return XCTFail("Expected decodingFailed for malformed /hello, got \(error)")
            }
        }
    }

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
                            route: AirTTYRoute(kind: .meshDirect, engine: .netd, rttMs: 8, peerService: .peer, observedAt: .now)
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
                    route: AirTTYRoute(kind: .meshRelay, engine: .netd, rttMs: 24, peerService: .peer, observedAt: .now)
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
        XCTAssertEqual(status.peers.first?.route?.rttMs, 8)

        let pinged = try await client.pingPeer(nodeID: "node-remote")
        XCTAssertEqual(pinged.route?.kind, .meshRelay)
        XCTAssertEqual(pinged.route?.rttMs, 24)

        do {
            _ = try await client.redeemShare(serverURL: "https://mesh.sshmon.app", code: "AT-8K2P-9X4A")
            XCTFail("Expected 400 error")
        } catch let error as MeshIPCError {
            XCTAssertEqual(error, .apiError(statusCode: 400, message: "共享码已超过最大使用次数"))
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

    func testMeshIPCClientRenegotiateAfterLocalNetdUpgradeAndRejectsAppTarget() async throws {
        final class Counter: @unchecked Sendable {
            private let lock = NSLock()
            var hellos = 0
            var statuses = 0
            func nextHello() -> Int { lock.withLock { hellos += 1; return hellos } }
            func recordStatus() { lock.withLock { statuses += 1 } }
            func snapshot() -> (Int, Int) { lock.withLock { (hellos, statuses) } }
        }

        let counter = Counter()
        let upgradedServer = MockUnixSocketPairServer(
            helloProvider: {
                if counter.nextHello() == 1 {
                    return .json(statusCode: 404, body: Data())
                }
                return .json(statusCode: 200, body: Data(meshHelloBody.utf8))
            },
            handler: { method, path, _ in
                if method == "GET" && path == "/v1/status" {
                    counter.recordStatus()
                    let st = MeshDaemonStatus(running: true, loggedIn: true, serverUrl: "https://mesh.sshmon.app", selfNodeId: "node-upgraded")
                    return .json(statusCode: 200, body: try! MeshJSON.makeEncoder().encode(st))
                }
                return .json(statusCode: 404, body: Data())
            }
        )
        let client = MeshIPCClient(connectionProvider: { _ in try upgradedServer.connectClientFD() })

        // Legacy 404 enters upgradeRequired(localNetd).
        do {
            _ = try await client.status()
            XCTFail("Expected localNetd upgradeRequired")
        } catch let error as AirTTYConnError {
            XCTAssertEqual(error.code, .upgradeRequired)
            XCTAssertEqual(error.upgrade?.target, .localNetd)
        }
        // Without renegotiate(), subsequent calls fail immediately with zero socket requests.
        do {
            _ = try await client.status()
            XCTFail("Expected cached localNetd upgradeRequired")
        } catch let error as AirTTYConnError {
            XCTAssertEqual(error.upgrade?.target, .localNetd)
        }
        XCTAssertEqual(counter.snapshot().0, 1)
        XCTAssertEqual(counter.snapshot().1, 0)

        // One renegotiate() recovers and allows status() to proceed without another hello.
        let hello = try await client.renegotiate()
        XCTAssertEqual(hello.instanceId, "mesh-fixture")
        let status = try await client.status()
        XCTAssertEqual(status.selfNodeId, "node-upgraded")
        XCTAssertEqual(counter.snapshot().0, 2)
        XCTAssertEqual(counter.snapshot().1, 1)

        // target: app throws original error and sends zero requests on renegotiate().
        let appCounter = Counter()
        let appUpgrade = AirTTYConnError(
            code: .upgradeRequired, message: "control protocol upgrade required", stage: .channel,
            upgrade: AirTTYUpgrade(target: .app, requiredVersion: "2.0")
        )
        let appUpgradeBody = try AirTTYConnectionJSON.makeEncoder().encode(appUpgrade)
        let appServer = MockUnixSocketPairServer(
            helloProvider: {
                _ = appCounter.nextHello()
                return .json(statusCode: 412, body: appUpgradeBody)
            },
            handler: { _, _, _ in .json(statusCode: 500, body: Data()) }
        )
        let appClient = MeshIPCClient(connectionProvider: { _ in try appServer.connectClientFD() })
        do {
            _ = try await appClient.status()
            XCTFail("Expected app upgradeRequired")
        } catch let error as AirTTYConnError {
            XCTAssertEqual(error, appUpgrade)
        }
        do {
            _ = try await appClient.renegotiate()
            XCTFail("Expected renegotiate to preserve app upgradeRequired")
        } catch let error as AirTTYConnError {
            XCTAssertEqual(error, appUpgrade)
        }
        XCTAssertEqual(appCounter.snapshot().0, 1)
    }
}

let meshHelloRequest = "GET /v1/conn/hello HTTP/1.1"
let meshHelloBody = #"{"protocol":{"protocolVersion":"2.0","minProtocolVersion":"2.0","clientKind":"netd","clientVersion":"test","capabilities":["pty.hosted","pty.sessions","pty.shellGeneration","pty.inputDropped","pty.replayFrom","events.ptySession","pty.replayUntil","pty.outputGeneration","pty.outputSize","pty.resumeIntent","pty.closeRequest","conn.credentialSplit","conn.credentialProvider"]},"instanceId":"mesh-fixture"}"#

func checkMeshProtocol(_ header: String) {
    let lines = header.components(separatedBy: "\r\n")
    let version = lines.first { $0.lowercased().hasPrefix("airtty-protocol:") }
    XCTAssertEqual(version, "airtty-protocol: 2.0")
    print("MeshIPC \(lines.first ?? "") \(version ?? "missing")")
}

final class MockUnixSocketPairServer: @unchecked Sendable {
    enum Reply: Sendable {
        case json(statusCode: Int, body: Data)
        case chunked(statusCode: Int, body: Data)
    }

    private let handler: @Sendable (String, String, Data) -> Reply

    private let helloProvider: @Sendable () -> Reply

    init(
        hello: Reply = .json(statusCode: 200, body: Data(meshHelloBody.utf8)),
        handler: @escaping @Sendable (String, String, Data) -> Reply
    ) {
        self.helloProvider = { hello }
        self.handler = handler
    }

    init(
        helloProvider: @escaping @Sendable () -> Reply,
        handler: @escaping @Sendable (String, String, Data) -> Reply
    ) {
        self.helloProvider = helloProvider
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

        checkMeshProtocol(headerLines.joined(separator: "\r\n"))
        let reply = headerLines.first == meshHelloRequest ? helloProvider() : handler(method, path, body)
        var wire = Data()
        switch reply {
        case .json(let code, let payload):
            let head = "HTTP/1.1 \(code) OK\r\nAirTTY-Instance: mesh-fixture\r\nContent-Type: application/json\r\nContent-Length: \(payload.count)\r\nConnection: close\r\n\r\n"
            wire.append(Data(head.utf8))
            wire.append(payload)
        case .chunked(let code, let payload):
            let head = "HTTP/1.1 \(code) OK\r\nAirTTY-Instance: mesh-fixture\r\nContent-Type: application/json\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n"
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
