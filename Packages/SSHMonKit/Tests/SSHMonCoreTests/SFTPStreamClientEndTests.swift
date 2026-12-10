import Foundation
import XCTest
@testable import SSHMonCore

final class SFTPStreamClientEndTests: XCTestCase {
    func testReadFailureIsPreservedForTheObserverAndRequests() async throws {
        let handle = FakeSFTPHandle(sessionID: "sftp-test", route: AirTTYRoute(kind: .local, observedAt: .distantPast))
        let denial = AirTTYConnError(code: .policyDenied, message: "access revoked", stage: .channel, reason: .revoked)
        handle.scriptReadError(denial)

        let client = SFTPStreamClient(handle: handle)
        defer { client.close() }
        do {
            try await client.waitForEnd()
            XCTFail("Expected the handle's terminal error")
        } catch let error as AirTTYConnError {
            XCTAssertEqual(error, denial)
        }
        do {
            _ = try await client.realPath(".")
            XCTFail("Expected new requests to see the same terminal error")
        } catch let error as AirTTYConnError {
            XCTAssertEqual(error, denial)
        }
        XCTAssertFalse(client.isConnected)
    }

    func testCleanEOFEndsObservationNormallyAndRejectsRequests() async throws {
        let handle = FakeSFTPHandle(sessionID: "sftp-test", route: AirTTYRoute(kind: .local, observedAt: .distantPast))
        let client = SFTPStreamClient(handle: handle)
        defer { client.close() }
        try await client.waitForEnd()

        do {
            try await client.performHandshake()
            XCTFail("Expected the handshake to fail on EOF")
        } catch let error as SFTPError {
            XCTAssertEqual(error, .disconnected)
        }
    }
}
