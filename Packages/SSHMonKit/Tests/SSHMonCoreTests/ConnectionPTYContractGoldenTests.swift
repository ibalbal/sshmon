import Foundation
import XCTest
@testable import SSHMonCore

final class ConnectionPTYContractGoldenTests: XCTestCase {
    func testHelloGoldensAdvertiseAllBaselineCapabilities() throws {
        let decoder = AirTTYConnectionJSON.makeDecoder()
        for fixture in [
            "p2-11/hello.response.json",
            "p2-11/hello.response.degraded.json",
            "p2-11/peer.hello.response.json",
        ] {
            let data = try ConnectionContractHarness.loadContractFixture(named: fixture)
            let hello = try decoder.decode(AirTTYControlHello.self, from: data)
            if fixture == "p2-11/peer.hello.response.json" {
                XCTAssertEqual(hello.protocol.protocolVersion, "1.0")
                XCTAssertEqual(hello.protocol.capabilities, AirTTYProtocolHandshake.baseline.filter {
                    $0 != AirTTYProtocolHandshake.credentialProviderCapability
                })
            } else {
                XCTAssertEqual(hello.protocol.capabilities, AirTTYProtocolHandshake.baseline, fixture)
            }
        }
    }

    func testSessionGoldensCoverEmptyReplayNonEmptyReplayAndAccessScopes() throws {
        let decoder = AirTTYConnectionJSON.makeDecoder()

        let emptyData = try ConnectionContractHarness.loadContractFixture(named: "pty-session-control.json")
        guard case .session(let empty) = try decoder.decode(AirTTYPTYControlMessage.self, from: emptyData) else {
            return XCTFail("Expected session control message")
        }
        XCTAssertEqual(empty.replayFrom, 4096)
        XCTAssertEqual(empty.replayUntil, 4096)
        XCTAssertEqual(empty.accessScope, .owner)

        let replayData = try ConnectionContractHarness.loadContractFixture(named: "p2/pty.control.session.replay.json")
        guard case .session(let replay) = try decoder.decode(AirTTYPTYControlMessage.self, from: replayData) else {
            return XCTFail("Expected session replay control message")
        }
        XCTAssertEqual(replay.replayFrom, 8192)
        XCTAssertEqual(replay.replayUntil, 12288)
        XCTAssertEqual(replay.accessScope, .guest)

        // Omitted accessScope decodes as nil and round-trips without emitting the key.
        let unknownScopeJSON = Data(
            #"{"type":"session","ptySessionId":"pty-1","resumed":false,"replayFrom":0,"replayUntil":0,"shellGeneration":1,"control":{"role":"controller","writeMode":"exclusive"}}"#
                .utf8
        )
        let decoded = try ConnectionContractHarness.assertStrictRoundTrip(
            AirTTYPTYControlMessage.self,
            data: unknownScopeJSON
        )
        guard case .session(let session) = decoded else {
            return XCTFail("Expected session control message")
        }
        XCTAssertNil(session.accessScope)
        XCTAssertEqual(session.replayFrom, 0)
        XCTAssertEqual(session.replayUntil, 0)
        XCTAssertNil(session.control.controllerDeviceName)
    }

    func testExplicitZeroOffsetsEncodeDeterministically() throws {
        let encoder = AirTTYConnectionJSON.makeEncoder(sortedKeys: true)

        let boundary = AirTTYPTYControlMessage.replayBoundary(.init(
            currentOffset: 0,
            shellGeneration: 1,
            control: .init(role: .controller, writeMode: "exclusive")
        ))
        let boundaryJSON = try ContractJSONValue.parse(try encoder.encode(boundary))
        guard case let .object(boundaryObj) = boundaryJSON else {
            return XCTFail("Expected JSON object for replayBoundary")
        }
        XCTAssertEqual(boundaryObj["currentOffset"], .int(0))
        XCTAssertEqual(boundaryObj["shellGeneration"], .int(1))

        let outputGen = AirTTYPTYControlMessage.outputGeneration(.init(shellGeneration: 1, atOffset: 0))
        let outputGenJSON = try ContractJSONValue.parse(try encoder.encode(outputGen))
        guard case let .object(outputGenObj) = outputGenJSON else {
            return XCTFail("Expected JSON object for outputGeneration")
        }
        XCTAssertEqual(outputGenObj["atOffset"], .int(0))
        XCTAssertEqual(outputGenObj["shellGeneration"], .int(1))

        let outputSize = AirTTYPTYControlMessage.outputSize(.init(cols: 94, rows: 37, atOffset: 0))
        let outputSizeJSON = try ContractJSONValue.parse(try encoder.encode(outputSize))
        guard case let .object(outputSizeObj) = outputSizeJSON else {
            return XCTFail("Expected JSON object for outputSize")
        }
        XCTAssertEqual(outputSizeObj["atOffset"], .int(0))
        XCTAssertEqual(outputSizeObj["cols"], .int(94))
        XCTAssertEqual(outputSizeObj["rows"], .int(37))
    }

    func testSingleFieldCorruptionNegativeCases() throws {
        let decoder = AirTTYConnectionJSON.makeDecoder()
        let baseline = Set(AirTTYProtocolHandshake.baseline)

        // Each negative session JSON omits or corrupts ONLY the single target field.
        let invalidSessions: [(String, String)] = [
            ("missing replayFrom", #"{"type":"session","ptySessionId":"p","resumed":true,"replayUntil":10,"shellGeneration":1,"control":{"role":"controller","writeMode":"exclusive"}}"#),
            ("missing replayUntil", #"{"type":"session","ptySessionId":"p","resumed":true,"replayFrom":10,"shellGeneration":1,"control":{"role":"controller","writeMode":"exclusive"}}"#),
            ("missing shellGeneration", #"{"type":"session","ptySessionId":"p","resumed":true,"replayFrom":10,"replayUntil":10,"control":{"role":"controller","writeMode":"exclusive"}}"#),
            ("missing control", #"{"type":"session","ptySessionId":"p","resumed":true,"replayFrom":10,"replayUntil":10,"shellGeneration":1}"#),
            ("invalid control.role", #"{"type":"session","ptySessionId":"p","resumed":true,"replayFrom":10,"replayUntil":10,"shellGeneration":1,"control":{"role":"admin","writeMode":"exclusive"}}"#),
            ("invalid control.writeMode", #"{"type":"session","ptySessionId":"p","resumed":true,"replayFrom":10,"replayUntil":10,"shellGeneration":1,"control":{"role":"controller","writeMode":"readonly"}}"#),
            ("empty accessScope", #"{"type":"session","ptySessionId":"p","resumed":true,"replayFrom":10,"replayUntil":10,"shellGeneration":1,"control":{"role":"controller","writeMode":"exclusive"},"accessScope":""}"#),
            ("unknown accessScope", #"{"type":"session","ptySessionId":"p","resumed":true,"replayFrom":10,"replayUntil":10,"shellGeneration":1,"control":{"role":"controller","writeMode":"exclusive"},"accessScope":"other"}"#),
        ]
        for (label, json) in invalidSessions {
            XCTAssertThrowsError(try decoder.decode(AirTTYPTYControlMessage.self, from: Data(json.utf8)), label)
        }

        // Semantic validation rejects only replayUntil < replayFrom and shellGeneration == 0.
        let reversedRange = try decoder.decode(
            AirTTYPTYControlMessage.self,
            from: Data(#"{"type":"session","ptySessionId":"p","resumed":true,"replayFrom":11,"replayUntil":10,"shellGeneration":1,"control":{"role":"controller","writeMode":"exclusive"}}"#.utf8)
        )
        XCTAssertThrowsError(try reversedRange.validate(capabilities: baseline))

        let zeroGenSession = try decoder.decode(
            AirTTYPTYControlMessage.self,
            from: Data(#"{"type":"session","ptySessionId":"p","resumed":true,"replayFrom":10,"replayUntil":10,"shellGeneration":0,"control":{"role":"controller","writeMode":"exclusive"}}"#.utf8)
        )
        XCTAssertThrowsError(try zeroGenSession.validate(capabilities: baseline))

        // Each negative replayBoundary / outputGeneration / ackShellGeneration corrupts ONLY one field.
        let invalidControls: [(String, String)] = [
            ("replayBoundary missing currentOffset", #"{"type":"replayBoundary","shellGeneration":1,"control":{"role":"observer","writeMode":"shared"}}"#),
            ("replayBoundary missing shellGeneration", #"{"type":"replayBoundary","currentOffset":0,"control":{"role":"observer","writeMode":"shared"}}"#),
            ("replayBoundary missing control", #"{"type":"replayBoundary","currentOffset":0,"shellGeneration":1}"#),
            ("replayBoundary invalid control.writeMode", #"{"type":"replayBoundary","currentOffset":0,"shellGeneration":1,"control":{"role":"observer","writeMode":"invalid"}}"#),
            ("outputGeneration missing atOffset", #"{"type":"outputGeneration","shellGeneration":2}"#),
            ("outputGeneration missing shellGeneration", #"{"type":"outputGeneration","atOffset":0}"#),
            ("outputSize missing atOffset", #"{"type":"outputSize","cols":80,"rows":24}"#),
            ("outputSize missing cols", #"{"type":"outputSize","rows":24,"atOffset":0}"#),
            ("outputSize missing rows", #"{"type":"outputSize","cols":80,"atOffset":0}"#),
            ("outputSize cols=1", #"{"type":"outputSize","cols":1,"rows":24,"atOffset":0}"#),
            ("outputSize rows=0", #"{"type":"outputSize","cols":80,"rows":0,"atOffset":0}"#),
            ("outputSize cols=65536", #"{"type":"outputSize","cols":65536,"rows":24,"atOffset":0}"#),
            ("outputSize rows=65536", #"{"type":"outputSize","cols":80,"rows":65536,"atOffset":0}"#),
            ("outputSize negative atOffset", #"{"type":"outputSize","cols":80,"rows":24,"atOffset":-1}"#),
            ("ackShellGeneration missing shellGeneration", #"{"type":"ackShellGeneration"}"#),
        ]
        for (label, json) in invalidControls {
            XCTAssertThrowsError(try decoder.decode(AirTTYPTYControlMessage.self, from: Data(json.utf8)), label)
        }

        for (label, json) in [
            ("replayBoundary zero gen", #"{"type":"replayBoundary","currentOffset":0,"shellGeneration":0,"control":{"role":"observer","writeMode":"shared"}}"#),
            ("outputGeneration zero gen", #"{"type":"outputGeneration","shellGeneration":0,"atOffset":0}"#),
            ("ackShellGeneration zero gen", #"{"type":"ackShellGeneration","shellGeneration":0}"#),
        ] {
            let msg = try decoder.decode(AirTTYPTYControlMessage.self, from: Data(json.utf8))
            XCTAssertThrowsError(try msg.validate(capabilities: baseline), label)
        }
    }

    func testResumeIntentControlLeaseAndCloseRequestContractValidation() throws {
        let decoder = AirTTYConnectionJSON.makeDecoder()
        let encoder = AirTTYConnectionJSON.makeEncoder(sortedKeys: true)
        let baseline = Set(AirTTYProtocolHandshake.baseline)

        // Default init is fail-closed (.observe) and always emits attachIntent on wire.
        let defaultResume = AirTTYPTYResume(ptySessionID: "pty-1", resumeOffset: 0)
        XCTAssertEqual(defaultResume.attachIntent, .observe)
        XCTAssertNil(defaultResume.controlLease)
        let encodedDefault = try ContractJSONValue.parse(try encoder.encode(defaultResume))
        guard case let .object(defaultObj) = encodedDefault else {
            return XCTFail("Expected object for AirTTYPTYResume")
        }
        XCTAssertEqual(defaultObj["attachIntent"], .string("observe"))
        XCTAssertNil(defaultObj["controlLease"])

        // Invalid AirTTYPTYResume single-field corruption negatives (Clauses 5 & 10).
        for (label, json) in [
            ("missing attachIntent", #"{"ptySessionId":"p","resumeOffset":0}"#),
            ("empty attachIntent", #"{"ptySessionId":"p","resumeOffset":0,"attachIntent":""}"#),
            ("unknown attachIntent", #"{"ptySessionId":"p","resumeOffset":0,"attachIntent":"takeover"}"#),
            ("empty controlLease", #"{"ptySessionId":"p","resumeOffset":0,"attachIntent":"auto","controlLease":""}"#),
            ("observe with controlLease", #"{"ptySessionId":"p","resumeOffset":0,"attachIntent":"observe","controlLease":"lease-1"}"#),
        ] {
            XCTAssertThrowsError(try decoder.decode(AirTTYPTYResume.self, from: Data(json.utf8)), label)
        }

        // Control lease decode & capability validation.
        for (label, json) in [
            ("empty controlLease in control", #"{"role":"controller","writeMode":"exclusive","controlLease":""}"#),
            ("observer with controlLease", #"{"role":"observer","writeMode":"exclusive","controlLease":"lease-1"}"#),
        ] {
            XCTAssertThrowsError(try decoder.decode(AirTTYPTYControlState.self, from: Data(json.utf8)), label)
        }

        let leaseSession = try decoder.decode(
            AirTTYPTYControlMessage.self,
            from: ConnectionContractHarness.loadContractFixture(named: "p2/pty.control.session.lease.json")
        )
        XCTAssertNoThrow(try leaseSession.validate(capabilities: baseline))
        XCTAssertThrowsError(try leaseSession.validate(capabilities: baseline.subtracting(["pty.resumeIntent"])))

        // Managed controlLease allowed ONLY on presence_update for controller; rejected on all other managed types.
        let validPresenceLease = try decoder.decode(
            AirTTYPTYControlMessage.self,
            from: Data(#"{"type":"presence_update","yourRole":"controller","writeMode":"exclusive","controlLease":"lease-2"}"#.utf8)
        )
        XCTAssertNoThrow(try validPresenceLease.validate(capabilities: baseline))
        XCTAssertThrowsError(try validPresenceLease.validate(capabilities: baseline.subtracting(["pty.resumeIntent"])))

        for (label, json) in [
            ("presence observer with lease", #"{"type":"presence_update","yourRole":"observer","writeMode":"exclusive","controlLease":"lease-2"}"#),
            ("presence empty lease", #"{"type":"presence_update","yourRole":"controller","writeMode":"exclusive","controlLease":""}"#),
            ("control_denied with lease", #"{"type":"control_denied","reason":"no","controlLease":"lease-2"}"#),
            ("shellReplaced with lease", #"{"type":"shellReplaced","shellGeneration":2,"controlLease":"lease-2"}"#),
            ("inputDropped with lease", #"{"type":"inputDropped","bytes":3,"controlLease":"lease-2"}"#),
            ("overflow_reset with lease", #"{"type":"overflow_reset","baseOffset":10,"recoveryBytes":0,"controlLease":"lease-2"}"#),
        ] {
            let msg = try decoder.decode(AirTTYPTYControlMessage.self, from: Data(json.utf8))
            XCTAssertThrowsError(try msg.validate(capabilities: baseline), label)
        }

        // Close request & closeDenied validation (Clauses 6 & 10).
        let exact64 = String(repeating: "x", count: 64)
        let tooLong65 = String(repeating: "x", count: 65)
        XCTAssertTrue(AirTTYPTYCloseRequestPayload.isValidRequestID(exact64))
        XCTAssertFalse(AirTTYPTYCloseRequestPayload.isValidRequestID(""))
        XCTAssertFalse(AirTTYPTYCloseRequestPayload.isValidRequestID(tooLong65))
        let decoded64 = try decoder.decode(AirTTYPTYCloseRequestPayload.self, from: Data(#"{"requestID":"\#(exact64)"}"#.utf8))
        XCTAssertEqual(decoded64.requestID, exact64)

        for (label, json) in [
            ("missing requestID", "{}"),
            ("empty requestID", #"{"requestID":""}"#),
            ("65-byte requestID", #"{"requestID":"\#(tooLong65)"}"#),
            ("wrong case requestId", #"{"requestId":"req-1"}"#),
        ] {
            XCTAssertThrowsError(try decoder.decode(AirTTYPTYCloseRequestPayload.self, from: Data(json.utf8)), label)
        }

        let closeDenied = try decoder.decode(
            AirTTYPTYControlMessage.self,
            from: ConnectionContractHarness.loadContractFixture(named: "p2/pty.control.closeDenied.json")
        )
        XCTAssertNoThrow(try closeDenied.validate(capabilities: baseline))
        XCTAssertThrowsError(try closeDenied.validate(capabilities: baseline.subtracting(["pty.closeRequest"])))

        for (label, json) in [
            ("closeDenied missing requestID", #"{"type":"closeDenied","reason":"no"}"#),
            ("closeDenied empty requestID", #"{"type":"closeDenied","requestID":"","reason":"no"}"#),
            ("closeDenied 65B requestID", #"{"type":"closeDenied","requestID":"\#(tooLong65)","reason":"no"}"#),
            ("closeDenied missing reason", #"{"type":"closeDenied","requestID":"req-1"}"#),
        ] {
            XCTAssertThrowsError(try decoder.decode(AirTTYPTYControlMessage.self, from: Data(json.utf8)), label)
        }
    }
}
