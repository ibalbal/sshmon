import Foundation
import XCTest
@testable import SSHMonCore

final class ConnectionInvariantTests: XCTestCase {
    private static let sampleDate = Date(timeIntervalSince1970: 1_796_688_000)

    private struct SingleValueBox<T: Decodable>: Decodable {
        let value: T
    }

    // MARK: - Helpers

    private func decodeFixture<T: Codable>(_ type: T.Type, named filename: String) throws -> T {
        let data = try ConnectionContractHarness.loadContractFixture(named: filename)
        return try ConnectionContractHarness.strictDecode(type, from: data)
    }

    private func decodeBoxed<T: Decodable>(_ type: T.Type, literal: String) throws -> T {
        try AirTTYConnectionJSON.makeDecoder()
            .decode(SingleValueBox<T>.self, from: Data("{\"value\":\(literal)}".utf8))
            .value
    }

    private func assertRejectsLiterals<T: Decodable>(
        _ type: T.Type, _ literals: [String], file: StaticString = #filePath, line: UInt = #line
    ) {
        for literal in literals {
            XCTAssertThrowsError(try decodeBoxed(type, literal: literal), "Expected \(type) to reject \(literal)", file: file, line: line) {
                XCTAssertTrue($0 is DecodingError, "Expected DecodingError for \(type) literal \(literal), got \($0)", file: file, line: line)
            }
        }
    }

    private func assertDecodingError<T: Decodable>(
        _ type: T.Type, json: String, file: StaticString = #filePath, line: UInt = #line
    ) {
        XCTAssertThrowsError(try AirTTYConnectionJSON.makeDecoder().decode(type, from: Data(json.utf8)), file: file, line: line) {
            XCTAssertTrue($0 is DecodingError, "Expected DecodingError for \(type), got \($0)", file: file, line: line)
        }
    }

    private func assertValidationError(
        _ expected: AirTTYRouteValidationError, file: StaticString = #filePath, line: UInt = #line,
        _ operation: () throws -> Void
    ) {
        XCTAssertThrowsError(try operation(), file: file, line: line) {
            XCTAssertEqual($0 as? AirTTYRouteValidationError, expected, file: file, line: line)
        }
    }

    private func assertRouteAndStepFail(
        kind: AirTTYRouteKind, engine: AirTTYEngine? = nil, via: [String]? = nil,
        bypassTUN: Bool = false, peerService: AirTTYPeerService? = nil,
        expected: AirTTYRouteValidationError, file: StaticString = #filePath, line: UInt = #line
    ) {
        assertValidationError(expected, file: file, line: line) {
            try AirTTYRoute(kind: kind, engine: engine, via: via, bypassTUN: bypassTUN, peerService: peerService, observedAt: Self.sampleDate).validate()
        }
        assertValidationError(expected, file: file, line: line) {
            try AirTTYRouteStep(kind: kind, engine: engine, via: via, bypassTUN: bypassTUN, peerService: peerService).validate()
        }
    }

    // MARK: - §7 & §8 Route Goldens & Validation Matrix

    func testRouteInfoGoldensAndNoLegacyHostSSHFile() throws {
        let legacyURL = ConnectionContractHarness.contractDirectoryURL.appendingPathComponent("route-info.hostSSH.json", isDirectory: false)
        XCTAssertFalse(FileManager.default.fileExists(atPath: legacyURL.path))

        var decodedByKind: [AirTTYRouteKind: AirTTYRoute] = [:]
        for kind in AirTTYRouteKind.allCases {
            let route = try decodeFixture(AirTTYRoute.self, named: "route-info.\(kind.rawValue).json")
            XCTAssertEqual(route.kind, kind)
            XCTAssertNoThrow(try route.validate())
            decodedByKind[kind] = route
        }
        XCTAssertEqual(Set(decodedByKind.keys), Set(AirTTYRouteKind.allCases))
        XCTAssertEqual(decodedByKind.count, 6)

        let local = try XCTUnwrap(decodedByKind[.local])
        XCTAssertNil(local.engine)
        XCTAssertEqual(local.rttMs, -1)
        XCTAssertFalse(local.bypassTUN)
        XCTAssertFalse(local.hasKnownRTT)
        XCTAssertNil(local.peerService)
        XCTAssertNil(local.via)
        XCTAssertNil(local.interface)

        let lan = try XCTUnwrap(decodedByKind[.lan])
        XCTAssertEqual(lan.engine, .sshcore)
        XCTAssertEqual(lan.rttMs, 3)
        XCTAssertTrue(lan.hasKnownRTT)
        XCTAssertTrue(lan.bypassTUN)
        XCTAssertNil(lan.peerService)

        XCTAssertEqual(decodedByKind[.direct]?.engine, .sshcore)
        XCTAssertNil(decodedByKind[.direct]?.peerService)
        XCTAssertEqual(decodedByKind[.meshDirect]?.peerService, .hostSSH)
        XCTAssertEqual(decodedByKind[.meshRelay]?.peerService, .subnet)
        XCTAssertEqual(decodedByKind[.jump]?.via, ["bastion-outer", "bastion-inner"])

        let peerRoute = try decodeFixture(AirTTYRoute.self, named: "route-info.meshDirect.peer.json")
        XCTAssertEqual(peerRoute.kind, .meshDirect)
        XCTAssertEqual(peerRoute.engine, .netd)
        XCTAssertEqual(peerRoute.peerService, .peer)
        XCTAssertEqual(peerRoute.via, ["peer-example"])
        XCTAssertEqual(peerRoute.rttMs, 12)
        XCTAssertTrue(peerRoute.hasKnownRTT)
        XCTAssertFalse(peerRoute.bypassTUN)
        XCTAssertNoThrow(try peerRoute.validate())
    }

    func testRouteCombinationValidationMatrix() {
        let now = Self.sampleDate
        let engines: [AirTTYEngine?] = [nil, .sshcore, .openssh, .netd]
        let services: [AirTTYPeerService?] = [nil, .hostSSH, .subnet, .peer]
        let remoteKinds: [AirTTYRouteKind] = [.direct, .lan, .meshDirect, .meshRelay, .jump]

        // 1. Local route rules & transport field constraints
        XCTAssertNoThrow(try AirTTYRoute(kind: .local, rttMs: -1, observedAt: now).validate())
        XCTAssertNoThrow(try AirTTYRouteStep(kind: .local).validate())
        XCTAssertNoThrow(try AirTTYRoute(kind: .local, via: [], rttMs: -1, interface: "", observedAt: now).validate())
        XCTAssertNoThrow(try AirTTYRouteStep(kind: .local, via: []).validate())

        for engine in AirTTYEngine.allCases {
            assertRouteAndStepFail(kind: .local, engine: engine, expected: .localRouteMustOmitEngine(engine))
        }
        for service in AirTTYPeerService.allCases {
            assertRouteAndStepFail(kind: .local, peerService: service, expected: .localRouteMustOmitPeerService(service))
        }
        assertRouteAndStepFail(kind: .local, bypassTUN: true, expected: .localRouteMustOmitTransportFields)
        assertRouteAndStepFail(kind: .local, via: ["bastion"], expected: .localRouteMustOmitTransportFields)
        assertValidationError(.localRouteMustOmitTransportFields) {
            try AirTTYRoute(kind: .local, interface: "en0", observedAt: now).validate()
        }

        // 2. netd <-> peer mutual pairing on all remote kinds
        for kind in remoteKinds {
            for service in [AirTTYPeerService?.none, .hostSSH, .subnet] {
                assertRouteAndStepFail(kind: kind, engine: .netd, peerService: service, expected: .netdAndPeerServiceMustBePaired(engine: .netd, peerService: service))
            }
            for engine in [AirTTYEngine?.none, .sshcore, .openssh] {
                assertRouteAndStepFail(kind: kind, engine: engine, peerService: .peer, expected: .netdAndPeerServiceMustBePaired(engine: engine, peerService: .peer))
            }
        }

        // 3. (netd, peer) valid ONLY on lan, meshDirect, meshRelay
        for kind in [AirTTYRouteKind.lan, .meshDirect, .meshRelay] {
            XCTAssertNoThrow(try AirTTYRoute(kind: kind, engine: .netd, peerService: .peer, observedAt: now).validate())
            XCTAssertNoThrow(try AirTTYRouteStep(kind: kind, engine: .netd, peerService: .peer).validate())
        }
        for kind in [AirTTYRouteKind.direct, .jump] {
            assertRouteAndStepFail(kind: kind, engine: .netd, peerService: .peer, expected: .netdRequiresMeshOrLANRoute(kind))
        }
        assertRouteAndStepFail(kind: .local, engine: .netd, peerService: .peer, expected: .localRouteMustOmitEngine(.netd))

        // 4. Remote non-peer routes require sshcore or openssh; direct forbids hostSSH/subnet
        for kind in remoteKinds {
            for service in [AirTTYPeerService?.none, .hostSSH, .subnet] {
                assertRouteAndStepFail(kind: kind, engine: nil, peerService: service, expected: .remoteRouteRequiresSSHEngine(kind))
            }
        }
        for engine in [AirTTYEngine.sshcore, .openssh] {
            for service in [AirTTYPeerService.hostSSH, .subnet] {
                assertRouteAndStepFail(kind: .direct, engine: engine, peerService: service, expected: .directRouteMustOmitPeerService(service))
            }
        }

        // 5. Exhaustive 6x4x4 = 96-cell parity check (30 valid, 66 invalid)
        var validCount = 0
        for kind in AirTTYRouteKind.allCases {
            for engine in engines {
                for service in services {
                    let routeOK = (try? AirTTYRoute(kind: kind, engine: engine, peerService: service, observedAt: now).validate()) != nil
                    let stepOK = (try? AirTTYRouteStep(kind: kind, engine: engine, peerService: service).validate()) != nil
                    XCTAssertEqual(routeOK, stepOK, "Parity mismatch for (\(kind), \(String(describing: engine)), \(String(describing: service)))")
                    if routeOK { validCount += 1 }
                }
            }
        }
        XCTAssertEqual(validCount, 30)

        // 6. RTT boundary invariants
        let unknownRTT = AirTTYRoute(kind: .direct, engine: .sshcore, rttMs: -1, observedAt: now)
        XCTAssertNoThrow(try unknownRTT.validate())
        XCTAssertFalse(unknownRTT.hasKnownRTT)

        let zeroRTT = AirTTYRoute(kind: .direct, engine: .sshcore, rttMs: 0, observedAt: now)
        XCTAssertNoThrow(try zeroRTT.validate())
        XCTAssertTrue(zeroRTT.hasKnownRTT)

        assertValidationError(.invalidRTT(-2)) {
            try AirTTYRoute(kind: .direct, engine: .sshcore, rttMs: -2, observedAt: now).validate()
        }
    }

    // MARK: - §8 Target, Ticket, Prompt, State, Error & Operations Invariants

    func testSection8LocalTargetAndTicketInvariants() throws {
        let localTarget = try decodeFixture(AirTTYConnectionTarget.self, named: "plan.local.request.json")
        XCTAssertTrue(localTarget.local)
        XCTAssertEqual(localTarget.host, "")
        XCTAssertEqual(localTarget.port, 0)
        XCTAssertEqual(localTarget.username, "")
        XCTAssertEqual(localTarget.authMethod, "")
        XCTAssertEqual(localTarget.timeoutSeconds, 0)
        XCTAssertEqual(localTarget.bypassOverride, .inherit)

        let remoteTarget = try decodeFixture(AirTTYConnectionTarget.self, named: "plan.request.json")
        XCTAssertFalse(remoteTarget.local)
        XCTAssertEqual(remoteTarget.sshConfigAlias, "prod-app")

        let ptyReq = try decodeFixture(AirTTYTicketRequest.self, named: "ticket.pty.request.json")
        XCTAssertEqual(ptyReq.kind, .pty)
        let resume = try XCTUnwrap(ptyReq.pty?.resume)
        XCTAssertEqual(resume.ptySessionID, "pty-example")
        XCTAssertEqual(resume.resumeOffset, 4096)
        XCTAssertEqual(resume.attachIntent, .auto)
        XCTAssertEqual(resume.controlLease, "lease-example-01")
        XCTAssertNil(ptyReq.interactive)

        let execReq = try decodeFixture(AirTTYTicketRequest.self, named: "ticket.exec.request.json")
        XCTAssertEqual(execReq.kind, .exec)
        XCTAssertEqual(execReq.target.host, "")
        XCTAssertEqual(execReq.target.peerService, .hostSSH)
        XCTAssertEqual(execReq.interactive, false)
        XCTAssertEqual(execReq.exec?.timeoutSeconds, 30)

        let monitorReq = try decodeFixture(AirTTYTicketRequest.self, named: "ticket.monitor.request.json")
        XCTAssertEqual(monitorReq.kind, .monitor)
        XCTAssertEqual(monitorReq.monitor?.detailInitiallyActive, true)
        XCTAssertNil(monitorReq.interactive)

        let sftpReq = try decodeFixture(AirTTYTicketRequest.self, named: "ticket.sftp.request.json")
        XCTAssertEqual(sftpReq.kind, .sftp)
        XCTAssertEqual(sftpReq.target.peerService, .subnet)
        XCTAssertNil(sftpReq.pty)
        XCTAssertNil(sftpReq.exec)
        XCTAssertNil(sftpReq.monitor)

        let ticketResp = try decodeFixture(AirTTYTicketResponse.self, named: "ticket.response.json")
        XCTAssertFalse(ticketResp.ticket.isEmpty)
        XCTAssertFalse(ticketResp.sessionID.isEmpty)

        assertDecodingError(
            AirTTYConnectionTarget.self,
            json: #"{"serverId":"airtty-example","local":null,"host":"192.0.2.10","port":22,"username":"example","authMethod":"automatic","timeoutSeconds":15,"bypassOverride":"inherit"}"#
        )
        assertDecodingError(
            AirTTYTrustEntry.self,
            json: #"{"id":"0123456789abcdef","host":"192.0.2.10","port":22,"algorithm":"ssh-ed25519","fingerprintSHA256":"SHA256:example","publicKey":"ssh-ed25519 AAAA","source":"app","addedAt":"2026-12-08T00:00:00Z","hashed":null}"#
        )
    }

    func testSection8PromptAnswerAndPromptClosedInvariants() throws {
        let prompt = try decodeFixture(AirTTYPrompt.self, named: "events.prompt.json")
        XCTAssertEqual(prompt.kind, .externalSign)
        XCTAssertFalse(prompt.sessionID.isEmpty)
        XCTAssertEqual(prompt.promptText, "")
        let signRequest = try XCTUnwrap(prompt.signRequest)
        XCTAssertTrue(signRequest.isValid)
        XCTAssertNotNil(signRequest.decodedSessionIdentifier)
        XCTAssertEqual(signRequest.keyRef, prompt.keyRef)
        XCTAssertEqual(signRequest.algorithm, prompt.algorithm)
        XCTAssertEqual(signRequest.fingerprint, prompt.fingerprint)
        XCTAssertNil(prompt.serverID)
        XCTAssertNil(prompt.jumpHop)
        XCTAssertNil(prompt.publicKey)
        XCTAssertNil(prompt.previousAlgorithm)
        XCTAssertNil(prompt.previousFingerprint)
        XCTAssertNil(prompt.questions)

        let certPrompt = try decodeFixture(AirTTYPrompt.self, named: "p2-09/prompt.externalSign.cert.json")
        XCTAssertEqual(certPrompt.kind, .externalSign)
        XCTAssertEqual(certPrompt.promptText, "")
        let certSignReq = try XCTUnwrap(certPrompt.signRequest)
        XCTAssertTrue(certSignReq.isValid)
        XCTAssertTrue(certSignReq.algorithm.hasSuffix("-cert-v01@openssh.com"))
        XCTAssertEqual(certSignReq.fingerprint, certPrompt.fingerprint)

        let hostKeyPrompt = try decodeFixture(AirTTYPrompt.self, named: "events.prompt.hostKeyChanged.json")
        XCTAssertEqual(hostKeyPrompt.kind, .hostKeyChanged)
        XCTAssertEqual(hostKeyPrompt.serverID, "airtty-example")
        XCTAssertEqual(hostKeyPrompt.jumpHop, 0)
        XCTAssertFalse(try XCTUnwrap(hostKeyPrompt.publicKey).isEmpty)
        XCTAssertEqual(hostKeyPrompt.previousAlgorithm, "ecdsa-sha2-nistp256")
        XCTAssertFalse(try XCTUnwrap(hostKeyPrompt.previousFingerprint).isEmpty)

        let challengePrompt = try decodeFixture(AirTTYPrompt.self, named: "events.prompt.challenge.json")
        XCTAssertEqual(challengePrompt.kind, .challenge)
        XCTAssertEqual(challengePrompt.serverID, "airtty-example")
        let questions = try XCTUnwrap(challengePrompt.questions)
        XCTAssertEqual(questions.count, 2)
        XCTAssertFalse(questions[0].echo)
        XCTAssertTrue(questions[1].echo)

        let closedEvent = try decodeFixture(AirTTYPromptClosedEvent.self, named: "events.promptClosed.json")
        XCTAssertEqual(closedEvent.promptID, "prompt-example")
        XCTAssertEqual(closedEvent.sessionID, "session-example")
        XCTAssertEqual(closedEvent.reason, .answered)

        let answerData = try ConnectionContractHarness.loadContractFixture(named: "prompts.request.json")
        let answerWithID = try ConnectionContractHarness.strictDecode(AirTTYPromptAnswer.self, from: answerData)
        XCTAssertEqual(answerWithID.promptID, "prompt-example")
        XCTAssertTrue(answerWithID.accepted)

        var rawAnswer = try XCTUnwrap(try JSONSerialization.jsonObject(with: answerData) as? [String: Any])
        rawAnswer.removeValue(forKey: "promptId")
        let strippedData = try JSONSerialization.data(withJSONObject: rawAnswer)
        let answerWithoutID = try ConnectionContractHarness.strictDecode(AirTTYPromptAnswer.self, from: strippedData)
        XCTAssertNil(answerWithoutID.promptID)
        XCTAssertEqual(answerWithoutID.accepted, answerWithID.accepted)
        XCTAssertEqual(answerWithoutID.secret, answerWithID.secret)
        XCTAssertEqual(answerWithoutID.remember, answerWithID.remember)

        let challengeAnswer = try decodeFixture(AirTTYPromptAnswer.self, named: "prompts.challenge.request.json")
        XCTAssertTrue(challengeAnswer.accepted)
        XCTAssertEqual(challengeAnswer.answers, ["123456", "laptop"])
        XCTAssertNil(challengeAnswer.reason)

        let cancelAnswer = try decodeFixture(AirTTYPromptAnswer.self, named: "prompts.cancel.request.json")
        XCTAssertFalse(cancelAnswer.accepted)
        XCTAssertEqual(cancelAnswer.reason, .cancelled)

        XCTAssertEqual(
            AirTTYPromptKind.allCases,
            [.hostKeyUnknown, .hostKeyChanged, .password, .passphrase, .oneTimeCode, .challenge, .externalSign]
        )
        XCTAssertEqual(
            AirTTYSSEEventType.allCases,
            [.prompt, .route, .state, .promptClosed, .authResult, .snapshot, .snapshotEnd, .daemonStatus, .ptySession, .ptySessionRemoved]
        )
        XCTAssertEqual(AirTTYPromptClosedReason.allCases, [.answered, .timedOut, .cancelled])
    }

    func testSection8StateEventAndReconnectPolicyInvariants() throws {
        let failed = try decodeFixture(AirTTYStateEvent.self, named: "events.state.json")
        XCTAssertEqual(failed.state, .failed)
        XCTAssertEqual(failed.error?.code, .authFailed)
        XCTAssertEqual(failed.error?.retryable, false)
        XCTAssertEqual(failed.error?.stage, .auth)
        XCTAssertNil(failed.attempt)
        XCTAssertNil(failed.retryInSeconds)
        XCTAssertNil(failed.exitCode)
        XCTAssertEqual(failed.sessionState, .failed(error: failed.error))

        let reconnecting = try decodeFixture(AirTTYStateEvent.self, named: "events.state.reconnecting.json")
        XCTAssertEqual(reconnecting.state, .reconnecting)
        XCTAssertEqual(reconnecting.attempt, 3)
        XCTAssertEqual(reconnecting.retryInSeconds, 4)
        XCTAssertEqual(reconnecting.error?.code, .unreachable)
        XCTAssertEqual(reconnecting.error?.retryable, true)
        XCTAssertEqual(reconnecting.error?.stage, .tcp)
        XCTAssertEqual(reconnecting.sessionState, .reconnecting(attempt: 3, retryInSeconds: 4, error: reconnecting.error))

        let closed = try decodeFixture(AirTTYStateEvent.self, named: "events.state.closed.json")
        XCTAssertEqual(closed.state, .closed)
        XCTAssertEqual(closed.exitCode, 0)
        XCTAssertNil(closed.error)
        XCTAssertEqual(closed.sessionState, .closed(exitCode: 0))

        let policy = try decodeFixture(AirTTYReconnectPolicy.self, named: "reconnect-policy.json")
        XCTAssertEqual(policy, .default)
        XCTAssertEqual(policy.backoffSeconds, [1, 2, 4, 8, 16])
        XCTAssertEqual(policy.stableResetSeconds, 30)
    }

    func testSection8ErrorCodesStagesAndRetryableClassification() throws {
        let expectedCodes = [
            "authRequired", "authFailed", "hostKeyUnknown", "hostKeyChanged", "hostKeyRevoked",
            "cancelled", "timedOut", "unreachable", "routeUnavailable", "upgradeRequired", "policyDenied",
            "maxSessions", "opensshRequired", "opensshUnsupported", "outputLimitExceeded",
            "scriptTooLarge", "sessionNotFound", "sessionTerminated", "trustReadOnly", "invalidRequest", "helloRequired", "internal",
            "daemonUnavailable", "daemonRejected",
        ]
        XCTAssertEqual(AirTTYConnectionErrorCode.allCases.count, 24)
        XCTAssertEqual(AirTTYConnectionErrorCode.allCases.map(\.rawValue), expectedCodes)
        XCTAssertEqual(AirTTYConnectionErrorStage.allCases.map(\.rawValue), ["route", "tcp", "handshake", "hostIdentity", "auth", "channel", "peer"])

        let nonRetryable: Set<AirTTYConnectionErrorCode> = [
            .authRequired, .authFailed, .hostKeyUnknown, .hostKeyChanged, .hostKeyRevoked,
            .invalidRequest, .opensshRequired, .opensshUnsupported, .scriptTooLarge,
            .outputLimitExceeded, .cancelled, .sessionNotFound, .sessionTerminated, .trustReadOnly, .policyDenied,
            .upgradeRequired, .daemonRejected,
        ]
        let retryable: Set<AirTTYConnectionErrorCode> = [
            .timedOut, .unreachable, .routeUnavailable, .maxSessions, .helloRequired, .internal, .daemonUnavailable,
        ]
        XCTAssertEqual(nonRetryable.count, 17)
        XCTAssertEqual(retryable.count, 7)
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
        assertRejectsLiterals(AirTTYConnectionErrorCode.self, [#""invalid_request""#, #""auth_failed""#, #""host_key_changed""#, #""trust_readonly""#])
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

    func testSection8TrustPreferencesCWDAndEvictInvariants() throws {
        let trustEntries = try decodeFixture([AirTTYTrustEntry].self, named: "trust.get.response.json")
        XCTAssertEqual(trustEntries.count, 4)
        XCTAssertEqual(Set(trustEntries.map(\.id)).count, 4)
        XCTAssertTrue(trustEntries.allSatisfy { $0.id.count == 16 && $0.id.allSatisfy(\.isHexDigit) })
        XCTAssertEqual(Set(trustEntries.map(\.source)), [.app, .user])
        XCTAssertTrue(trustEntries.contains { $0.scope == "jump: bastion.example.com:22" })
        let hashedEntries = trustEntries.filter { $0.host == "(hashed)" }
        XCTAssertEqual(hashedEntries.count, 1)
        XCTAssertTrue(hashedEntries.allSatisfy(\.hashed))
        let plainEntries = trustEntries.filter { $0.host != "(hashed)" }
        XCTAssertEqual(plainEntries.count, 3)
        XCTAssertTrue(plainEntries.allSatisfy { !$0.hashed })

        let macPrefs = try decodeFixture(AirTTYConnectionPreferences.self, named: "preferences.get.response.json")
        XCTAssertTrue(macPrefs.bypassTUNSupported)
        XCTAssertEqual(Set(macPrefs.perHost.values), [.inherit, .on, .off])

        let iosPrefs = try decodeFixture(AirTTYConnectionPreferences.self, named: "preferences.get.ios.response.json")
        XCTAssertFalse(iosPrefs.bypassTUN)
        XCTAssertTrue(iosPrefs.perHost.isEmpty)
        XCTAssertFalse(iosPrefs.bypassTUNSupported)

        XCTAssertFalse(try decodeFixture(AirTTYConnectionPreferences.self, named: "preferences.put.request.json").bypassTUNSupported)
        XCTAssertTrue(try decodeFixture(AirTTYConnectionPreferences.self, named: "preferences.put.response.json").bypassTUNSupported)

        XCTAssertEqual(try decodeFixture(AirTTYCWDRequest.self, named: "cwd.request.json").sessionID, "session-example")
        let cwdResp = try decodeFixture(AirTTYCWDResponse.self, named: "cwd.response.json")
        XCTAssertTrue(cwdResp.ok)
        XCTAssertEqual(cwdResp.sessionID, "session-example")
        XCTAssertEqual(cwdResp.cwd, "/srv/airtty")

        let evictResp = try decodeFixture(AirTTYEvictResponse.self, named: "servers.evict.response.json")
        XCTAssertTrue(evictResp.ok)
        XCTAssertEqual(evictResp.serverID, "airtty-example")
        XCTAssertEqual(evictResp.evicted, 2)
    }

    func testStrictEnumDecodingAndBypassOverrideNormalization() throws {
        XCTAssertEqual(try decodeBoxed(AirTTYBypassOverride.self, literal: "\"\""), .inherit)
        XCTAssertEqual(try decodeBoxed(AirTTYBypassOverride.self, literal: #""inherit""#), .inherit)
        XCTAssertEqual(try decodeBoxed(AirTTYBypassOverride.self, literal: #""on""#), .on)
        XCTAssertEqual(try decodeBoxed(AirTTYBypassOverride.self, literal: #""off""#), .off)
        assertRejectsLiterals(AirTTYBypassOverride.self, [#""always""#, #""yes""#, #""ON""#, "123", "true", "null", "{}"])

        assertRejectsLiterals(AirTTYRouteKind.self, [#""hostSSH""#, "123", "null"])

        XCTAssertEqual(try decodeBoxed(AirTTYEngine.self, literal: #""sshcore""#), .sshcore)
        XCTAssertEqual(try decodeBoxed(AirTTYEngine.self, literal: #""openssh""#), .openssh)
        XCTAssertEqual(try decodeBoxed(AirTTYEngine.self, literal: #""netd""#), .netd)
        assertRejectsLiterals(AirTTYEngine.self, [#""libssh2""#, #""OPENSSH""#, "\"\"", "123"])

        XCTAssertEqual(try decodeBoxed(AirTTYPeerService.self, literal: #""hostSSH""#), .hostSSH)
        XCTAssertEqual(try decodeBoxed(AirTTYPeerService.self, literal: #""subnet""#), .subnet)
        XCTAssertEqual(try decodeBoxed(AirTTYPeerService.self, literal: #""peer""#), .peer)
        assertRejectsLiterals(AirTTYPeerService.self, [#""HOST_SSH""#, #""SUBNET_TCP""#, #""unknown""#, "123"])

        assertRejectsLiterals(AirTTYStreamKind.self, [#""forward""#, "\"\"", "123"])

        let invalid = [#""unknown""#, "\"\"", "123", "true", "null"]
        assertRejectsLiterals(AirTTYSessionPhase.self, invalid)
        assertRejectsLiterals(AirTTYSSEEventType.self, invalid)
        assertRejectsLiterals(AirTTYEnvironmentEvent.self, invalid)
        XCTAssertEqual(try decodeBoxed(AirTTYTrustResult.self, literal: #""unknown""#), .unknown)
        assertRejectsLiterals(AirTTYTrustResult.self, [#""trusted""#, #""KNOWN""#, "\"\"", "123", "true", "null"])
        assertRejectsLiterals(AirTTYTrustSource.self, invalid)
        assertRejectsLiterals(AirTTYPromptKind.self, invalid)
        assertRejectsLiterals(AirTTYPromptClosedReason.self, invalid)
        assertRejectsLiterals(AirTTYPromptAnswerReason.self, invalid)
        assertRejectsLiterals(AirTTYConnectionErrorStage.self, invalid)
    }
}
