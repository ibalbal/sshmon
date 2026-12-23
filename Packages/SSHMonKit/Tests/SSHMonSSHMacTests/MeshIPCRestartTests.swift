import Foundation
import XCTest
@testable import SSHMonCore
@testable import SSHMonSSHMac

/// `POST /v1/restart` and `pendingRestart.sessions` (P2-11 patch F.3).
final class MeshIPCRestartTests: XCTestCase {
    func testPendingRestartDecodesTheLiveSessionIDs() throws {
        let wire = Data(#"{"running":true,"pendingRestart":{"reason":"binaryReplaced","liveSessions":2,"sessions":["one","two"]}}"#.utf8)
        let status = try MeshJSON.makeDecoder().decode(MeshDaemonStatus.self, from: wire)
        XCTAssertEqual(status.pendingRestart, MeshPendingRestart(sessions: ["one", "two"]))
        XCTAssertEqual(status.pendingRestart?.liveSessions, 2)
    }

    func testRestartSendsTheConfirmedSessionsAndMapsARefusalToSessionsChanged() async throws {
        let live = ["one", "two"]
        let server = MockUnixSocketPairServer { method, path, body in
            guard method == "POST", path == "/v1/restart",
                  let request = try? JSONDecoder().decode(MeshRestartRequest.self, from: body) else {
                return .json(statusCode: 404, body: Data(#"{"error":"not found"}"#.utf8))
            }
            guard request.confirmedSessions == live else {
                return .json(statusCode: 409, body: Data(#"{"error":"本机会话已变化","code":"sessionsChanged"}"#.utf8))
            }
            return .json(statusCode: 200, body: Data(#"{"ok":true}"#.utf8))
        }
        let client = MeshIPCClient(connectionProvider: { _ in try server.connectClientFD() })

        try await client.restart(confirmedSessions: live, timeout: 2)
        do {
            try await client.restart(confirmedSessions: ["one"], timeout: 2)
            XCTFail("a changed session set must be refused")
        } catch let error as MeshIPCError {
            XCTAssertEqual(error, .sessionsChanged)
            XCTAssertEqual(error.localizedDescription, "本机会话已变化，未执行重启。")
        }
    }

    func testAConflictWithoutTheSessionsChangedCodeStaysAnAPIError() async throws {
        let server = MockUnixSocketPairServer { _, _, _ in
            .json(statusCode: 409, body: Data(#"{"error":"busy"}"#.utf8))
        }
        let client = MeshIPCClient(connectionProvider: { _ in try server.connectClientFD() })
        do {
            try await client.restart(confirmedSessions: [], timeout: 2)
            XCTFail("expected an error")
        } catch let error as MeshIPCError {
            XCTAssertEqual(error, .apiError(statusCode: 409, message: "busy"))
        }
    }
}
