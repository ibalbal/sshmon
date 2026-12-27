import Foundation
import os
import XCTest
@testable import SSHMonApp
@testable import SSHMonCore
@testable import SSHMonSSHMac

final class InProcessMeshReadinessTests: XCTestCase {
    func testReadinessReturnsStatusWithStableProcessInstanceID() async throws {
        let firstStatus = MeshDaemonStatus(
            running: true,
            version: "0.7.9",
            pid: 0,
            activePTYCount: 1,
            loggedIn: true,
            selfNodeId: "node-inproc-01"
        )
        let secondStatus = MeshDaemonStatus(
            running: true,
            version: "0.7.9",
            pid: 0,
            activePTYCount: 2,
            loggedIn: true,
            selfNodeId: "node-inproc-01"
        )
        let backend = MockInProcessMeshBackend(responses: [
            MockResponse(statusCode: 200, body: try Self.encodeStatus(firstStatus)),
            MockResponse(statusCode: 200, body: try Self.encodeStatus(secondStatus)),
            MockResponse(statusCode: 503, body: #"{"error":"mesh paused"}"#),
        ])

        let client: any MeshIPCClientProtocol = InProcessMeshIPCClient { try backend.meshCall($0) }
        let first = try await client.readiness(timeout: 5)
        let second = try await client.readiness(timeout: 5)

        XCTAssertEqual(first.status, firstStatus)
        XCTAssertEqual(second.status, secondStatus)
        XCTAssertFalse(first.instanceID.isEmpty)
        XCTAssertEqual(first.instanceID, second.instanceID)

        let secondBackend = MockInProcessMeshBackend(responses: [
            MockResponse(statusCode: 200, body: try Self.encodeStatus(firstStatus)),
        ])
        let secondClient: any MeshIPCClientProtocol = InProcessMeshIPCClient { try secondBackend.meshCall($0) }
        let fromAnotherClient = try await secondClient.readiness(timeout: 5)

        XCTAssertEqual(fromAnotherClient.status, firstStatus)
        XCTAssertEqual(fromAnotherClient.instanceID, first.instanceID)

        let expectedStatusCall = RecordedControlCall(action: "meshControl", method: "GET", path: "/v1/status")
        XCTAssertEqual(backend.recordedCalls, [expectedStatusCall, expectedStatusCall])
        XCTAssertEqual(secondBackend.recordedCalls, [expectedStatusCall])

        do {
            _ = try await client.readiness(timeout: 5)
            XCTFail("Expected readiness(timeout:) to propagate HTTP 503 from status(timeout:)")
        } catch let MeshIPCError.apiError(statusCode, message) {
            XCTAssertEqual(statusCode, 503)
            XCTAssertEqual(message, "mesh paused")
        }
    }

    func testRestartVerifyingPeerRejectsWith405WithoutInvokingVerifierOrBackend() async throws {
        let backendCalls = OSAllocatedUnfairLock(initialState: 0)
        let verifierCalls = OSAllocatedUnfairLock(initialState: 0)
        let client: any MeshIPCClientProtocol = InProcessMeshIPCClient { _ in
            backendCalls.withLock { $0 += 1 }
            return "{}"
        }

        let baselineError: MeshIPCError
        do {
            try await client.restart(confirmedSessions: [], timeout: 2)
            XCTFail("Expected in-process restart(confirmedSessions:timeout:) to throw HTTP 405")
            return
        } catch let error as MeshIPCError {
            baselineError = error
        }

        let sessionSets: [[String]] = [[], ["session-1"]]
        for confirmedSessions in sessionSets {
            do {
                try await client.restart(
                    confirmedSessions: confirmedSessions,
                    verifyingPeer: { _ in
                        verifierCalls.withLock { $0 += 1 }
                        return true
                    },
                    timeout: 5
                )
                XCTFail("Expected in-process restart(confirmedSessions:verifyingPeer:timeout:) to throw HTTP 405")
            } catch let error as MeshIPCError {
                guard case .apiError(let statusCode, let message) = error else {
                    XCTFail("Expected MeshIPCError.apiError(statusCode: 405, ...), got \(error)")
                    return
                }
                XCTAssertEqual(statusCode, 405)
                XCTAssertFalse(message.isEmpty)
                XCTAssertEqual(error, baselineError)
            }
        }

        XCTAssertEqual(verifierCalls.withLock { $0 }, 0)
        XCTAssertEqual(backendCalls.withLock { $0 }, 0)
    }

    private static func encodeStatus(_ status: MeshDaemonStatus) throws -> String {
        let data = try MeshJSON.makeEncoder().encode(status)
        return String(decoding: data, as: UTF8.self)
    }
}

private struct RecordedControlCall: Equatable, Sendable {
    let action: String
    let method: String
    let path: String
}

private struct MockResponse: Sendable {
    let statusCode: Int
    let body: String
}

private final class MockInProcessMeshBackend: Sendable {
    private struct State: Sendable {
        var responses: [MockResponse]
        var calls: [RecordedControlCall] = []
    }

    private let state: OSAllocatedUnfairLock<State>

    init(responses: [MockResponse]) {
        self.state = OSAllocatedUnfairLock(initialState: State(responses: responses))
    }

    var recordedCalls: [RecordedControlCall] {
        state.withLock { $0.calls }
    }

    func meshCall(_ requestJSON: String) throws -> String {
        let object = try JSONSerialization.jsonObject(with: Data(requestJSON.utf8)) as? [String: Any]
        let call = RecordedControlCall(
            action: object?["action"] as? String ?? "",
            method: object?["method"] as? String ?? "",
            path: object?["path"] as? String ?? ""
        )
        let response: MockResponse = state.withLock { state in
            state.calls.append(call)
            if state.responses.count > 1 {
                return state.responses.removeFirst()
            }
            return state.responses.first ?? MockResponse(statusCode: 500, body: #"{"error":"no stub response"}"#)
        }
        let envelope = InProcessMeshControlResponse(
            ok: (200..<300).contains(response.statusCode),
            statusCode: response.statusCode,
            body: response.body,
            error: ""
        )
        let data = try MeshJSON.makeEncoder().encode(envelope)
        return String(decoding: data, as: UTF8.self)
    }
}
