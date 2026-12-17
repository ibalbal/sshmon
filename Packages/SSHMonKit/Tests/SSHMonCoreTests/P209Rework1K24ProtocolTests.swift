import XCTest
@testable import SSHMonCore

final class P209Rework1K24ProtocolTests: XCTestCase {
    func testStructuredAuthRequiredErrors() throws {
        for reason in [AirTTYAuthRequiredReason.credentialsRequired, .configChanged, .transportUnavailable] {
            let data = try wireFixture("p2-09/error.authRequired.\(reason.rawValue).json")
            let error = try AirTTYConnectionJSON.makeDecoder().decode(AirTTYConnError.self, from: data)
            XCTAssertEqual(error.code, .authRequired)
            XCTAssertEqual(error.authRequiredReason, reason)
        }
    }
}
