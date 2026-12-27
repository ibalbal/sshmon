import Foundation
import XCTest
@testable import SSHMonCore

final class ConnectionGoldenRoundTripTests: XCTestCase {
    func testAirTTYControlMatrix() throws {
        let data = try ConnectionContractHarness.loadContractFixture(named: "p2-11/compat-matrix.json")
        let rows = try JSONDecoder().decode([AirTTYCompatRow].self, from: data)
        XCTAssertEqual(rows.count, 10)
        for row in rows {
            let result = row.local.evaluate(row.remote)
            print("Swift \(row.name) \(result.rawValue)")
            XCTAssertEqual(result, row.result, row.name)
        }
        let invalid = #"{"code":"policyDenied","message":"denied","retryable":false,"upgrade":{"target":"app","requiredVersion":"1.0"}}"#
        XCTAssertThrowsError(try JSONDecoder().decode(AirTTYConnError.self, from: Data(invalid.utf8)))
        for target in ["app", "localNetd", "peerNetd"] {
            let data = try ConnectionContractHarness.loadContractFixture(named: "p2-11/error.upgradeRequired.\(target).json")
            let error = try JSONDecoder().decode(AirTTYConnError.self, from: data)
            XCTAssertEqual(error.upgrade?.target.localizationKey, "connection.upgrade.\(target)")
            XCTAssertFalse(error.retryable)
        }
    }

    // MARK: - Harness Self-Checks

    func testContractDirectoryURLResolvesRepoRootWithoutPackagesSegment() {
        let path = ConnectionContractHarness.contractDirectoryURL.standardizedFileURL.path
        XCTAssertTrue(path.hasSuffix("/mesh/conn/testdata/contract"), "Unexpected path: \(path)")
        XCTAssertFalse(path.contains("/Packages/"), "Path did not ascend to repo root: \(path)")

        var isDirectory: ObjCBool = false
        XCTAssertTrue(
            FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory) && isDirectory.boolValue,
            "Contract fixture directory does not exist at \(path)"
        )
    }

    func testContractJSONValueDistinguishesBoolIntAndDouble() throws {
        XCTAssertEqual(try ContractJSONValue.parse(Data("true".utf8)), .bool(true))
        XCTAssertEqual(try ContractJSONValue.parse(Data("false".utf8)), .bool(false))
        XCTAssertEqual(try ContractJSONValue.parse(Data("1".utf8)), .int(1))
        XCTAssertEqual(try ContractJSONValue.parse(Data("0".utf8)), .int(0))
        XCTAssertEqual(try ContractJSONValue.parse(Data("-1".utf8)), .int(-1))
        XCTAssertEqual(try ContractJSONValue.parse(Data("1.5".utf8)), .double(1.5))
        XCTAssertEqual(try ContractJSONValue.parse(Data("1.0".utf8)), .double(1.0))
        XCTAssertEqual(try ContractJSONValue.parse(Data("null".utf8)), .null)

        XCTAssertNotEqual(try ContractJSONValue.parse(Data("1".utf8)), .bool(true))
        XCTAssertNotEqual(try ContractJSONValue.parse(Data("0".utf8)), .bool(false))
        XCTAssertNotEqual(try ContractJSONValue.parse(Data("1".utf8)), .double(1.0))

        XCTAssertNotNil(ConnectionContractHarness.firstSemanticMismatch(actual: .int(1), expected: .bool(true)))
        XCTAssertNotNil(ConnectionContractHarness.firstSemanticMismatch(actual: .int(0), expected: .bool(false)))
        XCTAssertNotNil(ConnectionContractHarness.firstSemanticMismatch(actual: .int(1), expected: .double(1.0)))
    }

    // MARK: - Exhaustive Golden Contract Fixtures

    func testAllGoldenContractFilesAreRegisteredAndRoundTrip() throws {
        let diskFiles = try ConnectionContractHarness.diskGoldenFilenames()
        let registry = ConnectionContractHarness.goldenFixtureRegistry
        let registeredFiles = registry.map(\.filename)

        var seen = Set<String>()
        let duplicates = registeredFiles.filter { !seen.insert($0).inserted }
        XCTAssertTrue(duplicates.isEmpty, "Duplicate entries in goldenFixtureRegistry: \(duplicates)")

        let diskSet = Set(diskFiles)
        let registeredSet = Set(registeredFiles)
        let unmapped = diskSet.subtracting(registeredSet).sorted()
        let stale = registeredSet.subtracting(diskSet).sorted()
        XCTAssertEqual(
            diskSet,
            registeredSet,
            "Golden contract fixture mismatch — unmapped on disk: \(unmapped), stale in registry: \(stale)"
        )

        XCTAssertEqual(ConnectionContractHarness.expectedGoldenCount, 177)
        XCTAssertEqual(ConnectionContractHarness.expectedRootGoldenCount, 78)
        XCTAssertEqual(ConnectionContractHarness.expectedP2GoldenCount, 20)
        XCTAssertEqual(ConnectionContractHarness.expectedP209GoldenCount, 25)
        XCTAssertEqual(ConnectionContractHarness.expectedACCGoldenCount, 27)
        XCTAssertEqual(diskFiles.count, ConnectionContractHarness.expectedGoldenCount)
        XCTAssertEqual(diskFiles.filter { !$0.contains("/") }.count, ConnectionContractHarness.expectedRootGoldenCount)
        let nullCount = registry.filter(\.isNullPlaceholder).count
        XCTAssertEqual(ConnectionContractHarness.expectedNullPlaceholderCount, 15)
        XCTAssertEqual(nullCount, ConnectionContractHarness.expectedNullPlaceholderCount)
        XCTAssertEqual(registry.filter { !$0.filename.contains("/") && !$0.isNullPlaceholder }.count, 63)
        XCTAssertEqual(registry.count - nullCount, 162)
        XCTAssertEqual(diskFiles.filter { $0.hasPrefix("p2/") }.count, ConnectionContractHarness.expectedP2GoldenCount)
        XCTAssertEqual(diskFiles.filter { $0.hasPrefix("p2-11/") }.count, 10)
        XCTAssertEqual(diskFiles.filter { $0.hasPrefix("p2-09/") }.count, ConnectionContractHarness.expectedP209GoldenCount)
        XCTAssertEqual(diskFiles.filter { $0.hasPrefix("acc/") }.count, ConnectionContractHarness.expectedACCGoldenCount)
        for entry in registry {
            let data = try ConnectionContractHarness.loadContractFixture(named: entry.filename)
            try entry.verifyRoundTrip(data, #filePath, #line)
        }
    }

    func testSection8NewGoldenFixturesAreAllPresentAndRoundTrip() throws {
        let section8Files = [
            "plan.local.request.json",
            "route-info.meshDirect.peer.json",
            "events.prompt.hostKeyChanged.json",
            "events.prompt.challenge.json",
            "events.promptClosed.json",
            "events.state.reconnecting.json",
            "events.state.closed.json",
            "prompts.challenge.request.json",
            "prompts.cancel.request.json",
            "preferences.get.ios.response.json",
            "sessions.reconnect.request.json",
            "sessions.reconnect.response.json",
            "servers.evict.request.json",
            "servers.evict.response.json",
        ]
        let expectedNullPlaceholders: Set<String> = [
            "sessions.reconnect.request.json",
            "sessions.reconnect.response.json",
            "servers.evict.request.json",
        ]
        XCTAssertEqual(section8Files.count, 14)

        let diskSet = Set(try ConnectionContractHarness.diskGoldenFilenames())
        let registryByName = Dictionary(
            uniqueKeysWithValues: ConnectionContractHarness.goldenFixtureRegistry.map { ($0.filename, $0) }
        )

        for filename in section8Files {
            XCTAssertTrue(diskSet.contains(filename), "Missing §8 golden file on disk: \(filename)")
            let entry = try XCTUnwrap(
                registryByName[filename],
                "Missing §8 golden file in goldenFixtureRegistry: \(filename)"
            )
            XCTAssertEqual(
                entry.isNullPlaceholder,
                expectedNullPlaceholders.contains(filename),
                "Unexpected null placeholder flag for \(filename)"
            )
            let data = try ConnectionContractHarness.loadContractFixture(named: filename)
            try entry.verifyRoundTrip(data, #filePath, #line)
        }
    }

    func testPTYControlsUseTypeDiscriminator() throws {
        let decoder = AirTTYConnectionJSON.makeDecoder()
        let cases: [(String, AirTTYPTYControlType)] = [
            ("pty-session-control.json", .session),
            ("p2/pty.control.session.replay.json", .session),
            ("p2/pty.control.session.lease.json", .session),
            ("p2/pty.control.shellReplaced.json", .shellReplaced),
            ("p2/pty.control.inputDropped.json", .inputDropped),
            ("p2/pty.control.outputGeneration.json", .outputGeneration),
            ("p2/pty.control.outputSize.json", .outputSize),
            ("p2/pty.control.ackShellGeneration.json", .ackShellGeneration),
            ("p2/pty.control.replayBoundary.json", .replayBoundary),
            ("p2/pty.control.closeDenied.json", .closeDenied),
            ("stream.pty.route.json", .route),
            ("p1-03g/pty-overflow-reset.json", .overflowReset),
            ("q41/pty.error.json", .error),
        ]
        for (fixture, type) in cases {
            let data = try ConnectionContractHarness.loadContractFixture(named: fixture)
            switch (type, try decoder.decode(AirTTYPTYControlMessage.self, from: data)) {
            case (.session, .session(let session)):
                XCTAssertEqual(session.ptySessionId, "pty-session-example")
                XCTAssertTrue(session.resumed)
                XCTAssertEqual(session.shellGeneration, 1)
                XCTAssertGreaterThanOrEqual(session.replayUntil, session.replayFrom)
                XCTAssertEqual(session.control.role, .controller)
                XCTAssertEqual(session.control.writeMode, "exclusive")
            case (.shellReplaced, .managed(let control)):
                XCTAssertEqual(control.type, .shellReplaced)
                XCTAssertEqual(control.shellGeneration, 2)
            case (.inputDropped, .managed(let control)):
                XCTAssertEqual(control.type, .inputDropped)
                XCTAssertEqual(control.bytes, 7)
            case (.outputGeneration, .outputGeneration(let generation)):
                XCTAssertEqual(generation.type, .outputGeneration)
                XCTAssertEqual(generation.shellGeneration, 2)
                XCTAssertEqual(generation.atOffset, 0)
            case (.outputSize, .outputSize(let size)):
                XCTAssertEqual(size.type, .outputSize)
                XCTAssertEqual(size.cols, 94)
                XCTAssertEqual(size.rows, 37)
                XCTAssertEqual(size.atOffset, 0)
            case (.ackShellGeneration, .ackShellGeneration(let ack)):
                XCTAssertEqual(ack.type, .ackShellGeneration)
                XCTAssertEqual(ack.shellGeneration, 2)
            case (.replayBoundary, .replayBoundary(let boundary)):
                XCTAssertEqual(boundary.type, .replayBoundary)
                XCTAssertEqual(boundary.currentOffset, 0)
                XCTAssertEqual(boundary.shellGeneration, 1)
                XCTAssertEqual(boundary.control, .init(role: .observer, writeMode: "shared", controllerDeviceName: "Y's MacBook"))
            case (.closeDenied, .closeDenied(let denied)):
                XCTAssertEqual(denied.type, .closeDenied)
                XCTAssertEqual(denied.requestID, "close-req-example-01")
                XCTAssertFalse(denied.reason.isEmpty)
            case (.route, .route(let route)):
                XCTAssertEqual(route.type, "route")
            case (.overflowReset, .managed(let control)):
                XCTAssertEqual(control.type, .overflowReset)
                XCTAssertEqual(control.baseOffset, 4096)
                XCTAssertEqual(control.recoveryBytes, 5)
            case (.error, .error(let failure)):
                XCTAssertEqual(failure.error.code, .policyDenied)
                XCTAssertEqual(failure.error.reason, .revoked)
                XCTAssertEqual(failure.error.detail?.revokedAt, ISO8601DateFormatter().date(from: "2026-12-09T14:30:00Z"))
                XCTAssertFalse(failure.error.retryable)
            default:
                XCTFail("Incorrect PTY control case for \(fixture)")
            }
        }
        for json in [#"{"resumed":false}"#, #"{"type":"unknown"}"#, #"{"type":"overflow_reset","recoveryBytes":"5"}"#] {
            XCTAssertThrowsError(try decoder.decode(AirTTYPTYControlMessage.self, from: Data(json.utf8)))
        }
        let present = #"{"type":"presence_update","attachments":[{"id":1,"clientInstanceId":"instance-1","role":"controller"}]}"#
        guard case let .managed(control) = try decoder.decode(AirTTYPTYControlMessage.self, from: Data(present.utf8)) else {
            return XCTFail("Expected managed PTY presence update")
        }
        XCTAssertEqual(control.attachments?.first?.clientInstanceID, "instance-1")
        for invalid in [present.replacingOccurrences(of: #""clientInstanceId":"instance-1","#, with: ""),
                        present.replacingOccurrences(of: "instance-1", with: "")] {
            XCTAssertThrowsError(try decoder.decode(AirTTYPTYControlMessage.self, from: Data(invalid.utf8)))
        }
        for retired in [#"{"type":"denied","denyReason":"deviceRemoved"}"#, #"{"type":"error"}"#] {
            XCTAssertThrowsError(try decoder.decode(AirTTYPTYControlMessage.self, from: Data(retired.utf8)))
        }
    }

    func testQ41ExecExitFieldCombinations() throws {
        let decoder = AirTTYConnectionJSON.makeDecoder()
        let cases: [(String, Int?, AirTTYConnectionErrorCode?)] = [
            ("exec.exit", 0, nil), ("exec.timeout", 124, .timedOut),
            ("exec.output-limit", 1, .outputLimitExceeded), ("exec.error", nil, .authFailed),
        ]
        for (fixture, code, error) in cases {
            let data = try wireFixture("q41/\(fixture).json")
            let exit = try decoder.decode(AirTTYExecExitPayload.self, from: data)
            XCTAssertEqual(exit.exitCode, code)
            XCTAssertEqual(exit.error?.code, error)
        }
        for malformed in ["{}", #"{"exitCode":1,"error":"command failed"}"#] {
            XCTAssertThrowsError(try decoder.decode(AirTTYExecExitPayload.self, from: Data(malformed.utf8)))
        }
    }

    func testQ36DenialReasonAndDetail() throws {
        let decoder = AirTTYConnectionJSON.makeDecoder()
        let data = try ConnectionContractHarness.loadContractFixture(named: "q36/error.response.json")
        let expired = try decoder.decode(AirTTYConnError.self, from: data)
        XCTAssertEqual(expired.code, .policyDenied)
        XCTAssertFalse(expired.retryable)
        XCTAssertEqual(expired.reason, .expired)
        XCTAssertEqual(expired.detail?.expiresAt, ISO8601DateFormatter().date(from: "2026-12-09T14:30:00Z"))
        XCTAssertNil(expired.detail?.revokedAt)

        let stateData = try ConnectionContractHarness.loadContractFixture(named: "q36/events.state.failed.json")
        let revoked = try decoder.decode(AirTTYStateEvent.self, from: stateData)
        XCTAssertEqual(revoked.error?.reason, .revoked)
        XCTAssertEqual(revoked.state, .failed)
        XCTAssertEqual(revoked.error?.detail?.revokedAt, expired.detail?.expiresAt)
        XCTAssertNil(revoked.error?.detail?.expiresAt)

        let unknown = Data(String(decoding: data, as: UTF8.self).replacingOccurrences(of: #""expired""#, with: #""futureReason""#).utf8)
        XCTAssertEqual(try decoder.decode(AirTTYConnError.self, from: unknown).reason, .notPermitted)
        XCTAssertThrowsError(try decoder.decode(AirTTYDenyReason.self, from: Data("123".utf8)))
        XCTAssertEqual(AirTTYDenyReason.allCases, [.notPermitted, .revoked, .expired, .deviceRemoved, .unidentified])
    }

    func testQ38SnapshotUsesStringCursorWatermark() throws {
        let epoch = "airtty-example-epoch"
        for type in [AirTTYSSEEventType.snapshot, .snapshotEnd] {
            let data = try ConnectionContractHarness.loadContractFixture(named: "q38/events.\(type.rawValue).json")
            let payload = try AirTTYSSEEventPayload(type: type, data: data)
            let cursor = try XCTUnwrap(AirTTYEventCursor("\(epoch):\(type == .snapshot ? 0 : 42)"))
            XCTAssertEqual(cursor.epoch, epoch)
            XCTAssertEqual(cursor.rawValue, "\(epoch):\(cursor.sequence)")
            switch (type, payload) {
            case (.snapshot, .snapshot(let boundary)), (.snapshotEnd, .snapshotEnd(let boundary)):
                XCTAssertEqual(boundary.epoch, cursor.epoch)
            default: XCTFail("Unexpected SSE boundary \(payload)")
            }
        }
        for invalid in ["42", "epoch:", ":42", "epoch:-1", "epoch:+1", "epoch:18446744073709551616", "epoch\n:1"] {
            XCTAssertNil(AirTTYEventCursor(invalid))
        }
    }

    func testQ51DaemonStatusRevisionUsesUInt64() throws {
        let fixture = try ConnectionContractHarness.loadContractFixture(named: "q51/daemon-status-event.json")
        XCTAssertEqual(
            try AirTTYSSEEventPayload(type: .daemonStatus, data: fixture),
            .daemonStatus(.init(revision: 42))
        )
        let largest = Data(#"{"revision":18446744073709551615}"#.utf8)
        XCTAssertEqual(
            try AirTTYSSEEventPayload(type: .daemonStatus, data: largest),
            .daemonStatus(.init(revision: UInt64.max))
        )
        for invalid in ["-1", "18446744073709551616", #""42""#] {
            let data = Data(#"{"revision":\#(invalid)}"#.utf8)
            XCTAssertThrowsError(try AirTTYSSEEventPayload(type: .daemonStatus, data: data))
        }
    }

    // MARK: - RFC3339, Policy, Errors & Omit-Empty Booleans

    func testRFC3339DateParsingFractionalAndWholeSeconds() throws {
        let whole = try XCTUnwrap(AirTTYConnectionJSON.parseRFC3339("2026-12-08T06:00:00Z"))
        let fractional = try XCTUnwrap(AirTTYConnectionJSON.parseRFC3339("2026-12-08T06:00:00.123456Z"))
        let zeroFractional = try XCTUnwrap(AirTTYConnectionJSON.parseRFC3339("2026-12-08T06:00:00.000000Z"))
        let offsetWhole = try XCTUnwrap(AirTTYConnectionJSON.parseRFC3339("2026-12-08T14:00:00+08:00"))
        let offsetFractional = try XCTUnwrap(AirTTYConnectionJSON.parseRFC3339("2026-12-08T14:00:00.123456+08:00"))

        XCTAssertEqual(whole.timeIntervalSince1970, offsetWhole.timeIntervalSince1970, accuracy: 0.001)
        XCTAssertEqual(whole.timeIntervalSince1970, zeroFractional.timeIntervalSince1970, accuracy: 0.001)
        XCTAssertEqual(fractional.timeIntervalSince(whole), 0.123456, accuracy: 0.001)
        XCTAssertEqual(fractional.timeIntervalSince1970, offsetFractional.timeIntervalSince1970, accuracy: 0.001)
        XCTAssertNil(AirTTYConnectionJSON.parseRFC3339("not-a-date"))
        XCTAssertNil(AirTTYConnectionJSON.parseRFC3339(""))

        // Semantic equality tolerates equivalent RFC3339 representations within 1 ms.
        ConnectionContractHarness.assertSemanticallyEqual(
            .string("2026-12-08T06:00:00.000Z"),
            .string("2026-12-08T14:00:00+08:00")
        )
        ConnectionContractHarness.assertSemanticallyEqual(
            .string("2026-12-08T06:00:00.123Z"),
            .string("2026-12-08T06:00:00.123456Z")
        )
        XCTAssertNotNil(
            ConnectionContractHarness.firstSemanticMismatch(
                actual: .string("2026-12-08T06:00:00.000Z"),
                expected: .string("2026-12-08T06:00:00.005Z")
            )
        )

        let routeJSON = Data(
            #"{"kind":"lan","engine":"sshcore","rttMs":3,"bypassTUN":true,"observedAt":"2026-12-08T06:00:00.123456Z"}"#
                .utf8
        )
        let route = try ConnectionContractHarness.assertStrictRoundTrip(AirTTYRoute.self, data: routeJSON)
        XCTAssertEqual(route.observedAt.timeIntervalSince(fractional), 0, accuracy: 0.001)
    }

    func testReconnectPolicyAndConnErrorRoundTrip() throws {
        XCTAssertEqual(AirTTYReconnectPolicy.default.backoffSeconds, [1, 2, 4, 8, 16])
        XCTAssertEqual(AirTTYReconnectPolicy.default.stableResetSeconds, 30)
        XCTAssertEqual(AirTTYReconnectPolicy(), .default)

        let policyJSON = Data(#"{"backoffSeconds":[1,2,4,8,16],"stableResetSeconds":30}"#.utf8)
        let decodedPolicy = try ConnectionContractHarness.assertStrictRoundTrip(
            AirTTYReconnectPolicy.self,
            data: policyJSON
        )
        XCTAssertEqual(decodedPolicy, .default)

        let policyFixture = try ConnectionContractHarness.loadContractFixture(named: "reconnect-policy.json")
        XCTAssertEqual(
            try ConnectionContractHarness.assertStrictRoundTrip(AirTTYReconnectPolicy.self, data: policyFixture),
            .default
        )

        // AirTTYConnError without stage.
        let withoutStageJSON = Data(
            #"{"code":"invalidRequest","message":"bypassOverride must be inherit, on, or off","retryable":false}"#
                .utf8
        )
        let withoutStage = try ConnectionContractHarness.assertStrictRoundTrip(
            AirTTYConnError.self,
            data: withoutStageJSON
        )
        XCTAssertEqual(withoutStage.code, .invalidRequest)
        XCTAssertEqual(withoutStage.message, "bypassOverride must be inherit, on, or off")
        XCTAssertFalse(withoutStage.retryable)
        XCTAssertNil(withoutStage.stage)
        XCTAssertEqual(withoutStage.errorDescription, withoutStage.message)
        XCTAssertEqual(withoutStage.localizedDescription, withoutStage.message)

        let encodedWithoutStage = try AirTTYConnectionJSON.makeEncoder(sortedKeys: true).encode(withoutStage)
        if case let .object(dict) = try ContractJSONValue.parse(encodedWithoutStage) {
            XCTAssertNil(dict["stage"])
        } else {
            XCTFail("Expected JSON object for encoded AirTTYConnError")
        }

        // AirTTYConnError with stage.
        let withStageJSON = Data(
            #"{"code":"hostKeyChanged","message":"Host key verification failed","retryable":false,"stage":"hostIdentity"}"#
                .utf8
        )
        let withStage = try ConnectionContractHarness.assertStrictRoundTrip(
            AirTTYConnError.self,
            data: withStageJSON
        )
        XCTAssertEqual(withStage.code, .hostKeyChanged)
        XCTAssertEqual(withStage.message, "Host key verification failed")
        XCTAssertFalse(withStage.retryable)
        XCTAssertEqual(withStage.stage, .hostIdentity)
        XCTAssertNotEqual(withStage.errorDescription, withStage.message)
        XCTAssertEqual(withStage.localizedDescription, withStage.errorDescription)
    }

    func testOptionalOmitEmptyBooleansRoundTripFaithfully() throws {
        let encoder = AirTTYConnectionJSON.makeEncoder(sortedKeys: true)
        let decoder = AirTTYConnectionJSON.makeDecoder()

        // 1. AirTTYConnectionTarget.local (`omitempty`: false omitted, true encoded, absent decodes false).
        let remoteTarget = AirTTYConnectionTarget(
            serverID: "srv-remote",
            local: false,
            host: "192.0.2.10",
            port: 22,
            username: "ops"
        )
        let remoteData = try encoder.encode(remoteTarget)
        guard case let .object(remoteObj) = try ContractJSONValue.parse(remoteData) else {
            return XCTFail("Expected object for remote AirTTYConnectionTarget")
        }
        XCTAssertNil(remoteObj["local"], "local == false must be omitted when encoded")
        XCTAssertFalse(try decoder.decode(AirTTYConnectionTarget.self, from: remoteData).local)

        let localTarget = AirTTYConnectionTarget(serverID: "srv-local", local: true, host: "", port: 0, username: "")
        let localData = try encoder.encode(localTarget)
        guard case let .object(localObj) = try ContractJSONValue.parse(localData) else {
            return XCTFail("Expected object for local AirTTYConnectionTarget")
        }
        XCTAssertEqual(localObj["local"], .bool(true))
        XCTAssertTrue(try ConnectionContractHarness.assertStrictRoundTrip(AirTTYConnectionTarget.self, data: localData).local)

        // 2. AirTTYTrustEntry.hashed (`omitempty`: false omitted, true encoded, absent decodes false).
        let addedAt = try XCTUnwrap(AirTTYConnectionJSON.parseRFC3339("2026-12-08T00:00:00Z"))
        let plainTrust = AirTTYTrustEntry(
            id: "0a92977afc95270a",
            host: "192.0.2.10",
            port: 22,
            algorithm: "ssh-ed25519",
            fingerprintSHA256: "SHA256:testPlainKey",
            publicKey: "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAITestPlainKey",
            source: .app,
            addedAt: addedAt,
            hashed: false
        )
        let plainTrustData = try encoder.encode(plainTrust)
        guard case let .object(plainTrustObj) = try ContractJSONValue.parse(plainTrustData) else {
            return XCTFail("Expected object for plain AirTTYTrustEntry")
        }
        XCTAssertNil(plainTrustObj["hashed"], "hashed == false must be omitted when encoded")
        XCTAssertFalse(try decoder.decode(AirTTYTrustEntry.self, from: plainTrustData).hashed)

        var hashedTrust = plainTrust
        hashedTrust.host = "(hashed)"
        hashedTrust.source = .user
        hashedTrust.hashed = true
        let hashedTrustData = try encoder.encode(hashedTrust)
        guard case let .object(hashedTrustObj) = try ContractJSONValue.parse(hashedTrustData) else {
            return XCTFail("Expected object for hashed AirTTYTrustEntry")
        }
        XCTAssertEqual(hashedTrustObj["hashed"], .bool(true))
        XCTAssertTrue(
            try ConnectionContractHarness.assertStrictRoundTrip(AirTTYTrustEntry.self, data: hashedTrustData).hashed
        )

        // 3. AirTTYTicketRequest.interactive (`Bool?`: nil omitted, false/true preserved verbatim).
        let omittedReq = AirTTYTicketRequest(target: remoteTarget, kind: .sftp, interactive: nil)
        let omittedReqData = try encoder.encode(omittedReq)
        guard case let .object(omittedObj) = try ContractJSONValue.parse(omittedReqData) else {
            return XCTFail("Expected object for nil-interactive AirTTYTicketRequest")
        }
        XCTAssertNil(omittedObj["interactive"])
        XCTAssertNil(try decoder.decode(AirTTYTicketRequest.self, from: omittedReqData).interactive)

        let nonInteractiveReq = AirTTYTicketRequest(target: remoteTarget, kind: .sftp, interactive: false)
        let nonInteractiveData = try encoder.encode(nonInteractiveReq)
        guard case let .object(falseObj) = try ContractJSONValue.parse(nonInteractiveData) else {
            return XCTFail("Expected object for false-interactive AirTTYTicketRequest")
        }
        XCTAssertEqual(falseObj["interactive"], .bool(false))
        XCTAssertEqual(
            try ConnectionContractHarness.assertStrictRoundTrip(AirTTYTicketRequest.self, data: nonInteractiveData)
                .interactive,
            false
        )

        let interactiveReq = AirTTYTicketRequest(target: remoteTarget, kind: .sftp, interactive: true)
        let interactiveData = try encoder.encode(interactiveReq)
        guard case let .object(trueObj) = try ContractJSONValue.parse(interactiveData) else {
            return XCTFail("Expected object for true-interactive AirTTYTicketRequest")
        }
        XCTAssertEqual(trueObj["interactive"], .bool(true))
        XCTAssertEqual(
            try ConnectionContractHarness.assertStrictRoundTrip(AirTTYTicketRequest.self, data: interactiveData)
                .interactive,
            true
        )
    }
}
