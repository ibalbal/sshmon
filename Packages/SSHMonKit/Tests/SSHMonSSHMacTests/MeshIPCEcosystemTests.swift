#if os(macOS)
import Darwin
import Foundation
import XCTest
@testable import SSHMonCore
@testable import SSHMonSSHMac

final class MeshIPCEcosystemTests: XCTestCase {
    func testSessionTranscriptPathEncodesReservedBytesAndRejectsTraversal() throws {
        let encoded = try EcosystemControlPath.sessionTranscript(
            sessionId: "sess+1;a=2?x=3#y%2F",
            sinceSeq: -10,
            limit: 9_999
        )
        XCTAssertEqual(
            encoded,
            "/v1/agent/sessions/sess%2B1%3Ba%3D2%3Fx%3D3%23y%252F/transcript?sinceSeq=0&limit=500"
        )

        let minLimit = try EcosystemControlPath.sessionTranscript(
            sessionId: "sess_ok-1.2~3",
            sinceSeq: 7,
            limit: 0
        )
        XCTAssertEqual(minLimit, "/v1/agent/sessions/sess_ok-1.2~3/transcript?sinceSeq=7&limit=1")

        let invalidIDs = [
            "", "   ", " lead", "trail ", ".", "..", "a..b",
            "a/b", "a\\b", "s1\r\nHost: evil", "s1\0bad",
            String(repeating: "x", count: 129),
        ]
        for bad in invalidIDs {
            XCTAssertThrowsError(
                try EcosystemControlPath.sessionTranscript(sessionId: bad),
                "Expected rejection for sessionId: \(bad.debugDescription)"
            ) { err in
                guard case .invalidSessionID? = err as? EcosystemControlPathError else {
                    XCTFail("Expected invalidSessionID for \(bad.debugDescription), got \(err)")
                    return
                }
            }
        }
    }

    func testAllFiveM5EcosystemIPCRoutesAndPreflightValidation() async throws {
        let recorded = M5RecordedRequests()
        let client = makeMockClient(recorded: recorded) { line, _ in
            switch line {
            case "GET /v1/agent/transports HTTP/1.1":
                return (200, #"{"protocolVersion":"1.0","defaultMode":"pty_hook","transports":[{"adapterId":"gemini","transport":"acp","command":["gemini","--acp"],"available":true,"readOnlyTimelineSupported":true,"blockingApprovalSupported":true,"notes":"ok"}]}"#)
            case "GET /v1/agent/sessions/s%2B1/transcript?sinceSeq=5&limit=50 HTTP/1.1":
                return (200, #"{"sessionId":"s+1","transport":"acp","nextSeq":7,"truncated":false,"entries":[{"seq":6,"sessionId":"s+1","nodeId":"n1","adapterId":"gemini","kind":"assistant_text","title":"Done","bodyRedacted":"All clear","status":"ok","occurredAtUnixMs":1234}]}"#)
            case "GET /v1/sandbox/backends HTTP/1.1":
                return (200, #"{"backends":[{"kind":"docker","displayName":"Docker","available":true,"binaryPath":"/usr/local/bin/docker","version":"27.0","reason":""}]}"#)
            case "POST /v1/sandbox/plan HTTP/1.1":
                return (200, #"{"backend":"docker","allowed":true,"image":"alpine:3.20","workspacePath":"/home/dev/repo","workspaceMount":"/home/dev/repo:/workspace","hardenedArgs":["--cap-drop=ALL","--security-opt=no-new-privileges"],"findings":[]}"#)
            case "GET /v1/sandbox/instances HTTP/1.1":
                return (200, #"{"instances":[{"id":"sb-1","backend":"docker","name":"dev","image":"alpine:3.20","workspacePath":"/home/dev/repo","status":"running","createdAtUnixMs":500}]}"#)
            default:
                return (404, #"{"error":"unexpected route: \#(line)"}"#)
            }
        }

        // Pre-flight validation rejects unsafe sandbox plan WITHOUT opening socket.
        do {
            _ = try await client.planSandbox(
                SandboxPlanRequest(backend: .docker, workspacePath: "/etc", image: "alpine:3.20"),
                timeout: 2
            )
            XCTFail("Expected pre-flight SandboxValidationError")
        } catch is SandboxValidationError {
            XCTAssertEqual(recorded.lines.count, 0)
        }

        // Pre-flight validation rejects traversal sessionId WITHOUT opening socket.
        do {
            _ = try await client.fetchSessionTranscript(sessionId: "../secret", timeout: 2)
            XCTFail("Expected EcosystemControlPathError")
        } catch is EcosystemControlPathError {
            XCTAssertEqual(recorded.lines.count, 0)
        }

        let transports = try await client.listAgentTransports(timeout: 2)
        XCTAssertEqual(transports.defaultMode, "pty_hook")
        XCTAssertEqual(transports.transports.count, 1)

        let tx = try await client.fetchSessionTranscript(sessionId: "s+1", sinceSeq: 5, limit: 50, timeout: 2)
        XCTAssertEqual(tx.nextSeq, 7)
        XCTAssertEqual(tx.entries.first?.id, "s+1#6")

        let backends = try await client.listSandboxBackends(timeout: 2)
        XCTAssertEqual(backends.backends.first?.kind, .docker)

        let tempSafe = FileManager.default.temporaryDirectory
            .appendingPathComponent("airtty-ipc-safe-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempSafe, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempSafe) }

        let localPlan = try await client.planSandbox(
            SandboxPlanRequest(backend: .docker, workspacePath: tempSafe.path + "/", image: "alpine:3.20"),
            timeout: 2
        )
        XCTAssertTrue(localPlan.allowed)
        XCTAssertEqual(localPlan.hardenedArgs.first, "--cap-drop=ALL")

        // Remote Linux path skips local filesystem probing when resolveSymlinks: false.
        let remotePlan = try await client.planSandbox(
            SandboxPlanRequest(backend: .docker, workspacePath: "/home/dev/repo/", image: "alpine:3.20"),
            resolveSymlinks: false,
            timeout: 2
        )
        XCTAssertTrue(remotePlan.allowed)

        let instances = try await client.listSandboxInstances(timeout: 2)
        XCTAssertEqual(instances.instances.map(\.id), ["sb-1"])

        XCTAssertEqual(recorded.lines.first, meshHelloRequest)
        XCTAssertEqual(recorded.lines.count, 7)
    }

    private func makeMockClient(
        recorded: M5RecordedRequests,
        handler: @escaping @Sendable (String, Data) -> (Int, String)
    ) -> MeshIPCClient {
        MeshIPCClient(socketPath: "/tmp/airtty-m5-mock.sock") { _ in
            var fds: [Int32] = [-1, -1]
            guard Darwin.socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0 else {
                throw MeshIPCError.daemonUnavailable
            }
            let clientFD = fds[0]
            let serverFD = fds[1]
            DispatchQueue.global(qos: .userInitiated).async {
                defer { Darwin.close(serverFD) }
                var reqData = Data()
                var buf = [UInt8](repeating: 0, count: 8_192)
                let marker = Data("\r\n\r\n".utf8)
                var expectedTotal: Int?
                while true {
                    let n = Darwin.recv(serverFD, &buf, buf.count, 0)
                    if n <= 0 { break }
                    reqData.append(contentsOf: buf[0..<n])
                    if expectedTotal == nil, let range = reqData.range(of: marker) {
                        let header = String(decoding: reqData[..<range.lowerBound], as: UTF8.self)
                        let cl = header.split(separator: "\r\n").first {
                            $0.lowercased().hasPrefix("content-length:")
                        }.flatMap { Int($0.split(separator: ":").last?.trimmingCharacters(in: .whitespaces) ?? "") } ?? 0
                        expectedTotal = range.upperBound + cl
                    }
                    if let expectedTotal, reqData.count >= expectedTotal { break }
                }
                let headerEnd = reqData.range(of: marker)?.lowerBound ?? reqData.endIndex
                let headerText = String(decoding: reqData[..<headerEnd], as: UTF8.self)
                let requestLine = String(headerText.split(separator: "\r\n").first ?? "")
                let bodyStart = reqData.range(of: marker)?.upperBound ?? reqData.endIndex
                let body = reqData[bodyStart...]
                recorded.append(requestLine)
                checkMeshProtocol(headerText)
                let (code, json) = requestLine == meshHelloRequest ? (200, meshHelloBody) : handler(requestLine, Data(body))
                let respBody = Data(json.utf8)
                let resp = "HTTP/1.1 \(code) OK\r\nAirTTY-Instance: mesh-fixture\r\nContent-Type: application/json\r\nContent-Length: \(respBody.count)\r\nConnection: close\r\n\r\n"
                var wire = Data(resp.utf8)
                wire.append(respBody)
                wire.withUnsafeBytes { raw in
                    guard let base = raw.baseAddress else { return }
                    var sent = 0
                    while sent < wire.count {
                        let n = Darwin.send(serverFD, base.advanced(by: sent), wire.count - sent, 0)
                        if n <= 0 { break }
                        sent += n
                    }
                }
            }
            return clientFD
        }
    }
}

private final class M5RecordedRequests: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String] = []
    var lines: [String] { lock.lock(); defer { lock.unlock() }; return storage }
    func append(_ line: String) { lock.lock(); storage.append(line); lock.unlock() }
}
#endif
