#if os(macOS)
import Darwin
import Foundation
import XCTest
@testable import SSHMonCore
@testable import SSHMonSSHMac

final class AgentBrokerIPCClientTests: XCTestCase {
    func testControlPathEncodesQueryParametersSafely() {
        XCTAssertEqual(
            AgentBrokerControlPath.pendingApprovals(sessionID: nil, workspaceID: nil),
            "/v1/agent/approvals/pending"
        )
        let pending = AgentBrokerControlPath.pendingApprovals(sessionID: "s 1&x=2+3", workspaceID: "ws#a")
        XCTAssertTrue(pending.hasPrefix("/v1/agent/approvals/pending?"))
        XCTAssertFalse(pending.contains(" "))
        XCTAssertFalse(pending.contains("#"))
        XCTAssertFalse(pending.contains("+"))
        XCTAssertTrue(pending.contains("%2B"))

        XCTAssertEqual(
            AgentBrokerControlPath.events(sinceSeq: -5, limit: 0, sessionID: nil),
            "/v1/agent/events?sinceSeq=0&limit=1"
        )
        XCTAssertEqual(
            AgentBrokerControlPath.audit(limit: 50, status: .autoApproved),
            "/v1/agent/audit?limit=50&status=auto_approved"
        )
    }

    func testMeshIPCClientAgentBrokerStatusAndResolveOverSocketPair() async throws {
        let serverBox = RecordedRequestBox()
        let client = MeshIPCClient(connectionProvider: { _ in
            var fds: [Int32] = [-1, -1]
            guard Darwin.socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0 else {
                throw MeshIPCError.daemonUnavailable
            }
            let clientFD = fds[0]
            let serverFD = fds[1]
            DispatchQueue.global(qos: .userInitiated).async {
                defer { Darwin.close(serverFD) }
                var yes: Int32 = 1
                _ = setsockopt(serverFD, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout<Int32>.size))
                var buf = [UInt8](repeating: 0, count: 8192)
                let n = Darwin.read(serverFD, &buf, buf.count)
                let reqText = n > 0 ? String(decoding: buf[0..<n], as: UTF8.self) : ""
                let firstLine = reqText.components(separatedBy: "\r\n").first ?? ""
                serverBox.append(firstLine)
                let body: String
                checkMeshProtocol(reqText)
                if firstLine == meshHelloRequest {
                    body = meshHelloBody
                } else if firstLine.hasPrefix("GET /v1/agent/status ") {
                    body = #"{"enabled":true,"hookEndpoint":"http://127.0.0.1:41900","protocolVersion":"1.0","pendingCount":1,"autoApprovedCount":7}"#
                } else {
                    body = #"{"approvalId":"apr-1","sessionId":"s-1","agentKind":"claude","toolName":"Bash","riskLevel":"medium","policyTier":"tier_b_ask","status":"approved","decisionSource":"user_mac","createdAtUnixMs":1765076400000,"expiresAtUnixMs":1765076700000}"#
                }
                let bodyData = Data(body.utf8)
                let resp = "HTTP/1.1 200 OK\r\nAirTTY-Instance: mesh-fixture\r\nContent-Type: application/json\r\nContent-Length: \(bodyData.count)\r\nConnection: close\r\n\r\n" + body
                let wire = Array(resp.utf8)
                wire.withUnsafeBytes { raw in
                    guard let base = raw.baseAddress else { return }
                    _ = Darwin.write(serverFD, base, raw.count)
                }
            }
            return clientFD
        })

        let st = try await client.agentBrokerStatus(timeout: 2)
        XCTAssertTrue(st.enabled)
        XCTAssertEqual(st.autoApprovedCount, 7)
        XCTAssertEqual(st.pendingCount, 1)

        let resolved = try await client.resolveAgentApproval(
            AgentApprovalResolveRequest(approvalId: "apr-1", allow: true, scope: .once, source: .userMac, decidedAtUnixMs: 1765076401000),
            timeout: 2
        )
        XCTAssertEqual(resolved.status, .approved)
        XCTAssertEqual(serverBox.lines, [
            meshHelloRequest,
            "GET /v1/agent/status HTTP/1.1",
            "POST /v1/agent/approvals/resolve HTTP/1.1"
        ])
    }
}

private final class RecordedRequestBox: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String] = []
    var lines: [String] { lock.withLock { storage } }
    func append(_ line: String) { lock.withLock { storage.append(line) } }
}
#endif
