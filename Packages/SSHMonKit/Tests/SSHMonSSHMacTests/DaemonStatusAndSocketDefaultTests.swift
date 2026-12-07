import Foundation
import XCTest
@testable import SSHMonCore
@testable import SSHMonSSHMac

final class DaemonStatusAndSocketDefaultTests: XCTestCase {
    func testMeshDaemonStatusDecodesActivePTYCountWithZeroDefault() throws {
        let withCount = Data(#"{"running":true,"version":"0.7.9","pid":42,"activePTYCount":3}"#.utf8)
        let decoded = try MeshJSON.makeDecoder().decode(MeshDaemonStatus.self, from: withCount)
        XCTAssertTrue(decoded.running)
        XCTAssertEqual(decoded.version, "0.7.9")
        XCTAssertEqual(decoded.pid, 42)
        XCTAssertEqual(decoded.activePTYCount, 3)

        let legacyPayload = Data(#"{"running":true,"version":"0.7.8","pid":41}"#.utf8)
        let legacyDecoded = try MeshJSON.makeDecoder().decode(MeshDaemonStatus.self, from: legacyPayload)
        XCTAssertEqual(legacyDecoded.activePTYCount, 0)
    }

    #if os(macOS)
    func testIPCClientsAgreeOnDefaultShortSocketPath() {
        let meshDefault = MeshIPCClient().socketPath
        let nativeDefault = NativeSSHClient().socketPath
        XCTAssertEqual(meshDefault, nativeDefault)
        XCTAssertEqual(meshDefault, MeshIPCClient.defaultSocketPath())
        XCTAssertTrue(meshDefault.hasSuffix("/c.sock"))
        XCTAssertLessThan(meshDefault.utf8.count, 100)
    }
    #endif
}
