import Foundation
import XCTest
@testable import SSHMonCore

final class ConnectionErrorCodeInvariantTests: XCTestCase {
    private struct SingleValueBox<T: Decodable>: Decodable {
        let value: T
    }

    private func decodeFixture<T: Codable>(_ type: T.Type, named filename: String) throws -> T {
        let data = try ConnectionContractHarness.loadContractFixture(named: filename)
        return try ConnectionContractHarness.strictDecode(type, from: data)
    }

    private func assertRejectsLiterals<T: Decodable>(
        _ type: T.Type, _ literals: [String], file: StaticString = #filePath, line: UInt = #line
    ) {
        for literal in literals {
            XCTAssertThrowsError(
                try AirTTYConnectionJSON.makeDecoder()
                    .decode(SingleValueBox<T>.self, from: Data("{\"value\":\(literal)}".utf8))
                    .value,
                "Expected \(type) to reject \(literal)",
                file: file,
                line: line
            ) {
                XCTAssertTrue($0 is DecodingError, "Expected DecodingError for \(type) literal \(literal), got \($0)", file: file, line: line)
            }
        }
    }

    func testSection8ErrorCodesStagesAndRetryableClassification() throws {
        let expectedCodes = [
            "authRequired", "authFailed", "hostKeyUnknown", "hostKeyChanged", "hostKeyRevoked", "cancelled",
            "timedOut", "unreachable", "routeUnavailable", "upgradeRequired", "policyDenied",
            "maxSessions", "opensshRequired", "opensshUnsupported", "outputLimitExceeded", "scriptTooLarge",
            "sessionNotFound", "sessionTerminated", "trustReadOnly", "invalidRequest", "helloRequired", "internal",
            "offline", "onlineSessionClosed", "authorizationUnavailable", "authorizationStale",
            "devicePendingApproval", "deviceRemoved", "accessDenied", "accessRevoked", "grantExpired",
            "resourceScopeMismatch", "confirmationExpired", "interactionUnavailable", "accessLimitReached",
            "resumeUnavailable", "impactChanged", "privacyModeConflict", "totpRequired", "twoFactorRequired",
            "daemonUnavailable", "daemonRejected",
        ]
        XCTAssertEqual(AirTTYConnectionErrorCode.allCases.count, 42)
        XCTAssertEqual(AirTTYConnectionErrorCode.allCases.map(\.rawValue), expectedCodes)
        XCTAssertEqual(
            AirTTYConnectionErrorStage.allCases.map(\.rawValue),
            ["route", "tcp", "handshake", "hostIdentity", "auth", "channel", "peer"]
        )

        let nonRetryable: Set<AirTTYConnectionErrorCode> = [
            .authRequired, .authFailed, .hostKeyUnknown, .hostKeyChanged, .hostKeyRevoked,
            .invalidRequest, .opensshRequired, .opensshUnsupported, .scriptTooLarge,
            .outputLimitExceeded, .cancelled, .sessionNotFound, .sessionTerminated, .trustReadOnly,
            .policyDenied, .upgradeRequired, .offline, .onlineSessionClosed,
            .authorizationStale, .devicePendingApproval, .deviceRemoved, .accessDenied, .accessRevoked,
            .grantExpired, .resourceScopeMismatch, .confirmationExpired, .interactionUnavailable,
            .accessLimitReached, .resumeUnavailable, .impactChanged, .privacyModeConflict,
            .totpRequired, .twoFactorRequired, .daemonRejected,
        ]
        let retryable: Set<AirTTYConnectionErrorCode> = [
            .timedOut, .unreachable, .routeUnavailable, .maxSessions,
            .helloRequired, .internal, .authorizationUnavailable, .daemonUnavailable,
        ]
        XCTAssertEqual(nonRetryable.count, 34)
        XCTAssertEqual(retryable.count, 8)
        XCTAssertTrue(nonRetryable.isDisjoint(with: retryable))
        XCTAssertEqual(nonRetryable.union(retryable), Set(AirTTYConnectionErrorCode.allCases))
        for code in nonRetryable { XCTAssertFalse(code.isRetryableByDefault, "\(code) should not be retryable") }
        for code in retryable { XCTAssertTrue(code.isRetryableByDefault, "\(code) should be retryable") }

        let apiError = try decodeFixture(AirTTYConnError.self, named: "error.response.json")
        XCTAssertEqual(apiError.code, .invalidRequest)
        XCTAssertFalse(apiError.retryable)
        XCTAssertNil(apiError.stage)

        XCTAssertFalse(AirTTYConnError(code: .authFailed, message: "x").retryable)
        XCTAssertFalse(AirTTYConnError(code: .sessionNotFound, message: "x").retryable)
        XCTAssertTrue(AirTTYConnError(code: .timedOut, message: "x").retryable)
        assertRejectsLiterals(
            AirTTYConnectionErrorCode.self,
            [#""invalid_request""#, #""auth_failed""#, #""host_key_changed""#, #""trust_readonly""#]
        )
    }

    func testProviderAuthRequiredReasonsMatchGo() throws {
        XCTAssertEqual(AirTTYAuthRequiredReason.allCases, [.credentialsRequired, .configChanged, .transportUnavailable])
        for reason in AirTTYAuthRequiredReason.allCases {
            let error = try decodeFixture(AirTTYConnError.self, named: "p2-09/error.authRequired.\(reason.rawValue).json")
            XCTAssertEqual(error.authRequiredReason, reason)
            XCTAssertEqual(error, .authRequired(reason, message: error.message))
            XCTAssertNil(error.reason)
        }
    }

    func testQ45DaemonChannelErrorsAreClientOnly() throws {
        for code in [AirTTYConnectionErrorCode.daemonUnavailable, .daemonRejected] {
            let error = AirTTYConnError(code: code, message: "Socket error", stage: .channel)
            let json = try AirTTYConnectionJSON.makeEncoder().encode(error)
            XCTAssertThrowsError(try JSONDecoder().decode(AirTTYConnError.self, from: json))
            XCTAssertThrowsError(try AirTTYConnectionJSON.makeDecoder().decode(AirTTYConnError.self, from: json)) {
                let protocolError = AirTTYConnectionHTTP.connectionError($0) as? AirTTYConnError
                XCTAssertEqual(protocolError?.code, .internal)
                XCTAssertEqual(protocolError?.stage, .channel)
                XCTAssertEqual(protocolError?.retryable, false)
            }
        }
    }
}
