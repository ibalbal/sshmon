import CryptoKit
import Foundation
import XCTest
@testable import SSHMonCore

final class RemoteAccessContractTests: XCTestCase {
    private let decoder = AirTTYConnectionJSON.makeDecoder()
    private let encoder = AirTTYConnectionJSON.makeEncoder(sortedKeys: true)

    // MARK: - End-to-End Cross-Account Authorization Chain Across `acc/*.json` Goldens (§3.4, §6.2 #26)

    func testCrossAccountAuthorizationChainGoldensAreEndToEndConsistent() throws {
        let membership = try decodeACC(MembershipStoreSnapshot.self, "membership-store-snapshot.json")
        let authSnap = try decodeACC(AuthSnapshot.self, "auth-snapshot.json")
        let accessReq = try decodeACC(AccessRequest.self, "access-request.request.json")
        let accessWait = try decodeACC(AccessRequest.self, "access-request.wait.json")
        let accessCancel = try decodeACC(AccessRequest.self, "access-request.cancel.json")
        let accessPending = try decodeACC(AccessResponse.self, "access-response.pending.json")
        let accessAllowed = try decodeACC(AccessResponse.self, "access-response.allowed.json")
        let accessDenied = try decodeACC(AccessResponse.self, "access-response.denied.json")
        let openObserveData = try ConnectionContractHarness.loadContractFixture(named: "acc/stream-open.peer-pty.observe.request.json")
        let openCreateData = try ConnectionContractHarness.loadContractFixture(named: "acc/stream-open.peer-pty.create.request.json")
        let openObserve = try ACCStreamOpenRequest.decodeStrict(from: openObserveData)
        let openCreate = try ACCStreamOpenRequest.decodeStrict(from: openCreateData)
        let openObserveResp = try decodeACC(ACCStreamOpenResponse.self, "stream-open.peer-pty.observe.response.json")

        XCTAssertEqual(membership.identities.count, 1)
        XCTAssertEqual(authSnap.peers.count, 2)
        XCTAssertEqual(authSnap.grants.count, 1)
        XCTAssertFalse(accessPending.status.isTerminal)
        XCTAssertTrue(accessAllowed.status.isTerminal)
        XCTAssertTrue(accessDenied.status.isTerminal)
        XCTAssertEqual(openCreate.attachMode, .create)
        XCTAssertNil(openCreate.sessionID)

        let hostIdentity = membership.identities[0]
        let guestPeer = authSnap.peers[0]
        let ownPeer = authSnap.peers[1]
        let grant = authSnap.grants[0]

        let hostViewer = AuthSnapshotViewer(principal: hostIdentity.principal, privacyMode: .standard)
        XCTAssertNoThrow(try authSnap.validate(for: hostViewer))

        XCTAssertTrue(guestPeer.approved && guestPeer.online && guestPeer.principal != hostIdentity.principal)
        XCTAssertTrue(ownPeer.approved && ownPeer.online && ownPeer.principal == hostIdentity.principal)
        XCTAssertEqual(ownPeer.routeEndpoints.count, 1)
        XCTAssertEqual(guestPeer.principal, grant.granteePrincipal)
        XCTAssertTrue(guestPeer.routeEndpoints.isEmpty)
        XCTAssertTrue(grant.crossAccountRelayOnly)
        XCTAssertEqual(grant.resource.hostLocalHostID, membership.localHostID)
        XCTAssertEqual(grant.resource.hostNodeID, hostIdentity.nodeID)

        let expectedCaps: [RemoteCapability] = [.terminalObserve]
        XCTAssertEqual(grant.capabilities, expectedCaps)
        XCTAssertEqual(accessReq.capabilities, expectedCaps)
        XCTAssertEqual(accessAllowed.grantedCapabilities, expectedCaps)

        XCTAssertEqual(accessReq.peerOnlineSessionID, guestPeer.onlineSessionID)
        XCTAssertEqual(accessReq.subject?.kind, .shareGrant)
        XCTAssertEqual(accessReq.subject?.grantID, grant.grantID)
        XCTAssertEqual(accessReq.resource?.kind, .terminalSession)
        XCTAssertEqual(accessReq.resource?.sessionID, grant.resource.hostSessionID)
        XCTAssertEqual(accessReq.resource?.expectedShellGeneration, grant.resource.shellGeneration)

        XCTAssertEqual(accessPending.requestID, accessReq.requestID)
        XCTAssertEqual(accessAllowed.requestID, accessReq.requestID)
        XCTAssertEqual(accessWait.requestID, accessReq.requestID)
        XCTAssertEqual(accessCancel.requestID, accessReq.requestID)

        XCTAssertEqual(accessAllowed.hostOnlineSessionID, authSnap.onlineSessionID)
        XCTAssertEqual(accessAllowed.leaseExpiresAt, authSnap.leaseExpiresAt)
        XCTAssertEqual(accessAllowed.grantExpiresAt, grant.grantExpiresAt)
        XCTAssertEqual(accessAllowed.visibleFromOffset, 18_432)

        XCTAssertEqual(openObserve.attachMode, .observe)
        XCTAssertEqual(openObserve.accessID, accessAllowed.accessID)
        XCTAssertEqual(openObserve.hostOnlineSessionID, accessAllowed.hostOnlineSessionID)
        XCTAssertEqual(openObserve.sessionID, grant.resource.hostSessionID)
        XCTAssertEqual(openObserve.expectedShellGeneration, grant.resource.shellGeneration)
        XCTAssertEqual(openObserve.resumeOffset, accessAllowed.visibleFromOffset)

        XCTAssertTrue(openObserveResp.ok)
        XCTAssertEqual(openObserveResp.role, "observer")
        XCTAssertEqual(openObserveResp.hostOnlineSessionID, authSnap.onlineSessionID)
        XCTAssertEqual(openObserveResp.visibleFromOffset, accessAllowed.visibleFromOffset)
        XCTAssertEqual(openObserveResp.shellGeneration, grant.resource.shellGeneration)
        XCTAssertEqual(openObserveResp.routeKind, .meshRelay)
        XCTAssertEqual(openObserveResp.accessScope, .guest)

        // Negative chain-break checks: forged crossAccountRelayOnly=false + leaked endpoint or viewer relayOnly must fail.
        var broken = authSnap
        broken.grants[0].crossAccountRelayOnly = false
        broken.peers[0].routeEndpoints = ["198.51.100.10:41820"]
        XCTAssertThrowsError(try broken.validate(for: hostViewer))

        let relayOnlyViewer = AuthSnapshotViewer(principal: hostIdentity.principal, privacyMode: .relayOnly)
        XCTAssertThrowsError(try authSnap.validate(for: relayOnlyViewer))
    }

    // MARK: - Go Cross-Language Cryptographic & Domain Goldens Parity

    func testProofsRemovalAndDomainGoldensMatchGoByteForByte() throws {
        let seed = Data((1...32).map(UInt8.init))
        let privateKey = try Curve25519.Signing.PrivateKey(rawRepresentation: seed)
        let publicKey = privateKey.publicKey

        let proof = try decodeACC(RecoveryDeviceProof.self, "recovery-device-proof.json")
        let signedAt = Date(timeIntervalSince1970: TimeInterval(proof.signedAtUnix))
        XCTAssertNoThrow(try proof.verify(
            publicKey: publicKey,
            expectedServerFingerprint: proof.serverFingerprint,
            rawUsername: "  ALICE@Example.COM ",
            now: signedAt
        ))
        XCTAssertThrowsError(try proof.verify(
            publicKey: publicKey,
            expectedServerFingerprint: proof.serverFingerprint,
            rawUsername: "other@example.com",
            now: signedAt
        ))
        XCTAssertThrowsError(try proof.verify(
            publicKey: publicKey,
            expectedServerFingerprint: proof.serverFingerprint,
            rawUsername: "alice@example.com",
            now: signedAt.addingTimeInterval(121)
        ))

        let plan = try decodeACC(RemovalPlan.self, "removal-plan.json")
        let confirm = try decodeACC(RemovalConfirmRequest.self, "removal-confirm.request.json")
        let recomputed = try RemovalPlanVersionInput(
            deviceState: .registered,
            invalidatedShareIDs: plan.invalidatedShares,
            activeRecipientIDs: ["usr-01j9guest00000000000000000000"],
            knownActiveAccessIDs: [try AccessID(validating: "ax-3e8a00112233445566778899aabbccdd")],
            affectedActiveSessionIDs: plan.affectedActiveSessions,
            unknownRealtimeFlag: plan.unknownRealtimeFlag
        ).computePlanVersion()
        XCTAssertEqual(recomputed.rawValue, plan.planVersion)
        XCTAssertNoThrow(try confirm.validate(against: plan))

        let termOpts = try decodeACC(RemoteTerminalOptions.self, "remote-terminal-options.json")
        XCTAssertNoThrow(try termOpts.validate())

        let egress = try decodeACC(DialEgressDecision.self, "egress-decision.json")
        XCTAssertNoThrow(try egress.validate(for: .directSSH))
        XCTAssertFalse(egress.allowPublicDNSFallback)
        XCTAssertFalse(egress.allowPublicSTUN)
        XCTAssertTrue(egress.allowCoordinatorSTUN)

        let localScope = try decodeACC(ConnScopeKey.self, "conn-scope-key.local.json")
        let meshScope = try decodeACC(ConnScopeKey.self, "conn-scope-key.mesh.json")
        XCTAssertNotEqual(localScope, meshScope)

        let delivery = try decodeACC(ApprovalDelivery.self, "approval-delivery.json")
        XCTAssertTrue(delivery.allowsDecisionScope(.once))
        XCTAssertFalse(delivery.allowsDecisionScope(.workspace))

        let hello = try decodeACC(CoordinatorHello.self, "coordinator-hello.response.json")
        XCTAssertEqual(hello.coordinatorProtocolVersion, "2.0")
        XCTAssertEqual(hello.minClientProtocolVersion, "2.0")
    }

    // MARK: - 19 ACC Error Codes, Channel Validation & Structured `totpRequired` Routing

    func testACCErrorMatrixRetryableChannelsAndUpgradeTargets() throws {
        let matrix = try decodeACC([ACCErrorSpec].self, "error-codes.matrix.json")
        XCTAssertEqual(matrix.count, 19)
        XCTAssertEqual(ACCErrorSpec.allSpecs.count, 19)
        XCTAssertEqual(matrix, ACCErrorSpec.allSpecs)

        let retryableACC = matrix.filter(\.retryable)
        XCTAssertEqual(retryableACC.map(\.code), [.authorizationUnavailable])

        for spec in matrix {
            XCTAssertEqual(spec.code.isRetryableByDefault, spec.retryable)
            XCTAssertEqual(ACCErrorSpec.spec(for: spec.code), spec)
            XCTAssertEqual(
                StreamOpenErrorCode(rawValue: spec.code.rawValue) != nil,
                spec.channels.contains(.peer),
                "StreamOpenErrorCode alignment failed for \(spec.code.rawValue)"
            )
            XCTAssertEqual(
                CoordinatorErrorCode(rawValue: spec.code.rawValue) != nil,
                spec.channels.contains(.coord),
                "CoordinatorErrorCode alignment failed for \(spec.code.rawValue)"
            )
        }

        // Upgrade targets (all 4 frozen targets + localization keys + rejection of unknown targets).
        XCTAssertEqual(AirTTYUpgrade.Target.allCases, [.app, .localNetd, .peerNetd, .server])
        XCTAssertEqual(AirTTYUpgrade.Target.server.localizationKey, "connection.upgrade.server")
        XCTAssertThrowsError(try decoder.decode(AirTTYUpgrade.Target.self, from: Data("\"relay\"".utf8)))

        // Local APIError ACC goldens.
        let authUnavailable = try decodeACC(AirTTYConnError.self, "error.authorizationUnavailable.json")
        XCTAssertEqual(authUnavailable.code, .authorizationUnavailable)
        XCTAssertTrue(authUnavailable.retryable)
        XCTAssertFalse(authUnavailable.isTOTPRequired)
        XCTAssertEqual(authUnavailable.accAuthDisposition, .authorizationUnavailable)

        let totpErr = try decodeACC(AirTTYConnError.self, "error.totpRequired.json")
        XCTAssertEqual(totpErr.code, .totpRequired)
        XCTAssertFalse(totpErr.retryable)
        XCTAssertTrue(totpErr.isTOTPRequired)
        XCTAssertEqual(totpErr.accAuthDisposition, .requireTOTPChallenge)

        let pendingErr = try decodeACC(AirTTYConnError.self, "error.devicePendingApproval.json")
        XCTAssertEqual(pendingErr.code, .devicePendingApproval)
        XCTAssertFalse(pendingErr.retryable)
        XCTAssertFalse(pendingErr.isTOTPRequired)
        XCTAssertEqual(pendingErr.accAuthDisposition, .devicePendingApproval)

        // Peer & Coordinator error goldens.
        let peerLimit = try decodeACC(ACCStreamOpenResponse.self, "stream-open.access-limit-reached.response.json")
        XCTAssertFalse(peerLimit.ok)
        XCTAssertEqual(peerLimit.errorCode, .accessLimitReached)

        let coordUpgrade = try decodeACC(CoordinatorErrorResponse.self, "coordinator-error.upgrade-required.json")
        XCTAssertEqual(coordUpgrade.code, .upgradeRequired)
        XCTAssertEqual(coordUpgrade.upgrade?.target, .app)
        XCTAssertFalse(coordUpgrade.isTOTPRequired)

        let coord2FA = try decodeACC(CoordinatorErrorResponse.self, "coordinator-error.two-factor-required.json")
        XCTAssertEqual(coord2FA.code, .twoFactorRequired)
        XCTAssertNil(coord2FA.upgrade)
        XCTAssertFalse(coord2FA.isTOTPRequired)
        XCTAssertEqual(coord2FA.accAuthDisposition, .requireTwoFactorSetup)
    }

    func testStructuredTOTPRoutingNeverFallsBackToMessageSubstrings() throws {
        // Misleading TOTP text in message MUST NOT trigger TOTP modal unless wire code == .totpRequired (§3.5, §5.3).
        let misleadingMessage = "2FA TOTP verification code required immediately"
        for nonTOTPCode: AirTTYConnectionErrorCode in [
            .devicePendingApproval, .twoFactorRequired, .authFailed, .authRequired,
            .deviceRemoved, .authorizationUnavailable, .invalidRequest, .accessDenied,
        ] {
            let err = AirTTYConnError(code: nonTOTPCode, message: misleadingMessage, stage: .auth)
            XCTAssertFalse(err.isTOTPRequired, "Non-TOTP code \(nonTOTPCode) must not open TOTP prompt")
            XCTAssertFalse(err.accAuthDisposition.opensTOTPChallenge)
        }

        let totpConnErr = AirTTYConnError(code: .totpRequired, message: "code needed", stage: .auth)
        XCTAssertTrue(totpConnErr.isTOTPRequired)
        XCTAssertTrue(totpConnErr.accAuthDisposition.opensTOTPChallenge)

        for nonTOTPCoord: CoordinatorErrorCode in [
            .devicePendingApproval, .twoFactorRequired, .authFailed, .authRequired,
            .deviceRemoved, .authorizationUnavailable, .invalidRequest, .impactChanged,
        ] {
            let resp = CoordinatorErrorResponse(code: nonTOTPCoord, message: misleadingMessage)
            XCTAssertFalse(resp.isTOTPRequired)
            XCTAssertFalse(resp.accAuthDisposition.opensTOTPChallenge)
        }
        let totpCoord = CoordinatorErrorResponse(code: .totpRequired, message: "otp")
        XCTAssertTrue(totpCoord.isTOTPRequired)
        XCTAssertTrue(totpCoord.accAuthDisposition.opensTOTPChallenge)
    }

    func testChannelDirectedUpgradeTargetAndCoordinatorErrorRejection() throws {
        // Coordinator upgradeRequired requires target == "app"; server/localNetd/peerNetd/unknown MUST fail.
        for badRaw in [
            #"{"code":"accessLimitReached","message":"peer-only"}"#,
            #"{"code":"resumeUnavailable","message":"peer-only"}"#,
            #"{"code":"offline","message":"not-coord"}"#,
            #"{"code":"resourceScopeMismatch","message":"peer-only"}"#,
            #"{"code":"unknownCode","message":"bogus"}"#,
            #"{"code":"upgradeRequired","message":"missing upgrade"}"#,
            #"{"code":"upgradeRequired","message":"wrong target","upgrade":{"target":"server","requiredVersion":"2.0"}}"#,
            #"{"code":"upgradeRequired","message":"wrong target","upgrade":{"target":"peerNetd","requiredVersion":"2.0"}}"#,
            #"{"code":"upgradeRequired","message":"wrong target","upgrade":{"target":"localNetd","requiredVersion":"2.0"}}"#,
            #"{"code":"twoFactorRequired","message":"2fa","upgrade":{"target":"app","requiredVersion":"2.0"}}"#,
            #"{"code":"twoFactorRequired","message":"2fa","upgrade":null}"#,
            #"{"code":"upgradeRequired","message":"whitespace ver","upgrade":{"target":"app","requiredVersion":"   "}}"#,
            #"{"code":"totpRequired","message":"   "}"#,
        ] {
            XCTAssertThrowsError(
                try decoder.decode(CoordinatorErrorResponse.self, from: Data(badRaw.utf8)),
                "Expected CoordinatorErrorResponse failure for \(badRaw)"
            )
        }

        // Strict AirTTYConnectionErrorCode rejects client-only, unknown, and non-string codes.
        for badCode in [
            #""daemonUnavailable""#, #""daemonRejected""#, #""pending""#,
            #""unknownCode""#, #""ACCESS_DENIED""#, #""access_denied""#,
            "null", "123", "true", "{}",
        ] {
            XCTAssertThrowsError(
                try decoder.decode(AirTTYConnectionErrorCode.self, from: Data(badCode.utf8)),
                "Expected AirTTYConnectionErrorCode failure for \(badCode)"
            )
        }
    }

    func testAll19ACCWireErrorCodesEnforceFrozenRetryableMatrix() throws {
        XCTAssertEqual(ACCErrorSpec.allSpecs.count, 19)
        for spec in ACCErrorSpec.allSpecs {
            let extraUpgrade = spec.code == .upgradeRequired
                ? #","upgrade":{"target":"peerNetd","requiredVersion":"2.0"}"#
                : ""
            let validJSON = #"{"code":"\#(spec.code.rawValue)","message":"contract test","retryable":\#(spec.retryable),"stage":"peer"\#(extraUpgrade)}"#
            let decoded = try decoder.decode(AirTTYConnError.self, from: Data(validJSON.utf8))
            XCTAssertEqual(decoded.code, spec.code)
            XCTAssertEqual(decoded.retryable, spec.retryable)

            let flippedJSON = #"{"code":"\#(spec.code.rawValue)","message":"contract test","retryable":\#(!spec.retryable),"stage":"peer"\#(extraUpgrade)}"#
            XCTAssertThrowsError(
                try decoder.decode(AirTTYConnError.self, from: Data(flippedJSON.utf8)),
                "AirTTYConnError must reject flipped retryable=\(!spec.retryable) for ACC code \(spec.code.rawValue)"
            ) { error in
                XCTAssertTrue(error is DecodingError, "Expected DecodingError for \(spec.code.rawValue), got \(error)")
            }

            // Unknown key on any ACC error MUST fail production decode.
            let unknownKeyJSON = #"{"code":"\#(spec.code.rawValue)","message":"contract test","retryable":\#(spec.retryable),"stage":"peer"\#(extraUpgrade),"unexpected":true}"#
            XCTAssertThrowsError(
                try decoder.decode(AirTTYConnError.self, from: Data(unknownKeyJSON.utf8)),
                "AirTTYConnError must reject unknown key for ACC code \(spec.code.rawValue)"
            )

            // Construction, mutation, and encoding MUST preserve the frozen ACC retryable invariant for all 19 codes.
            let upgradePayload = spec.code == .upgradeRequired
                ? AirTTYUpgrade(target: .peerNetd, requiredVersion: "2.0")
                : nil
            var constructed = AirTTYConnError(
                code: spec.code,
                message: "constructed",
                retryable: !spec.retryable,
                stage: .peer,
                upgrade: upgradePayload
            )
            XCTAssertEqual(constructed.retryable, spec.retryable, "init must enforce ACC retryable for \(spec.code.rawValue)")
            constructed.retryable = !spec.retryable
            XCTAssertEqual(constructed.retryable, spec.retryable, "setter must enforce ACC retryable for \(spec.code.rawValue)")
            let encodedData = try encoder.encode(constructed)
            let roundTripped = try decoder.decode(AirTTYConnError.self, from: encodedData)
            XCTAssertEqual(roundTripped.retryable, spec.retryable)
        }

        // Switching `.code` across ACC codes updates `.retryable` to match the frozen spec, while non-ACC overrides remain allowed.
        var mutating = AirTTYConnError(code: .accessDenied, message: "denied", stage: .peer)
        XCTAssertFalse(mutating.retryable)
        mutating.code = .authorizationUnavailable
        XCTAssertTrue(mutating.retryable)
        mutating.code = .deviceRemoved
        XCTAssertFalse(mutating.retryable)

        let nonACCOverride = AirTTYConnError(code: .internal, message: "protocol error", retryable: false, stage: .channel)
        XCTAssertFalse(nonACCOverride.retryable)
        let decodedNonACC = try decoder.decode(AirTTYConnError.self, from: try encoder.encode(nonACCOverride))
        XCTAssertFalse(decodedNonACC.retryable)
    }

    func testACCWireTypesContainNoForbiddenSecretFields() throws {
        let forbidden: Set<String> = [
            "password", "privatekeypem", "passphrase", "certificatepem",
            "secret", "credentials", "accesstoken", "refreshtoken",
        ]
        // Derive ALL 27 ACC golden fixtures directly from the registry so no file can be omitted.
        let accFixtures = ConnectionContractHarness.goldenFixtureRegistry
            .filter { $0.filename.hasPrefix("acc/") }
            .map(\.filename)
        XCTAssertEqual(accFixtures.count, ConnectionContractHarness.expectedACCGoldenCount)
        XCTAssertEqual(accFixtures.count, 27)
        for fixture in accFixtures {
            let data = try ConnectionContractHarness.loadContractFixture(named: fixture)
            let root = try ContractJSONValue.parse(data)
            assertNoForbiddenKeys(in: root, forbidden: forbidden, context: fixture)
        }

        // Also encode and scan all non-golden ACC wire types.
        let serverFP = try SHA256Fingerprint(validating: "sha256:0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef")
        let pubFP = try SHA256Fingerprint(validating: "sha256:fedcba9876543210fedcba9876543210fedcba9876543210fedcba9876543210")
        let nodeID = try NodeID(validating: "nd-8f91a2b3c4d5e6f708192a3b4c5d6e7f")
        let onlineID = try OnlineSessionID(validating: "os-3e8a00112233445566778899aabbccdd")
        let opID = try OperationID(validating: "op-99999999-aaaa-4bbb-8ccc-dddddddddddd")
        let shareID = try ShareID(validating: "sh-550e8400-e29b-41d4-a716-446655440077")
        let userID = try ImmutableUserID(validating: "usr-1")
        let now = try ACCTimestamp(validatingWholeSeconds: 1_798_279_200)

        let encodedSamples: [(String, Data)] = [
            ("DeviceProof", try encoder.encode(DeviceProof(
                serverFingerprint: serverFP, userID: userID, nodeID: nodeID,
                candidateOnlineSessionID: onlineID, operationID: opID,
                signedAtUnix: 1_798_279_200, signature: "sig"
            ))),
            ("RemovalResult", try encoder.encode(RemovalResult(
                nodeID: nodeID, publicKeyFingerprint: pubFP, state: .removed,
                invalidatedShares: [shareID], removedAt: now
            ))),
            ("PrivacyModeUpdateRequest", try encoder.encode(PrivacyModeUpdateRequest(
                privacyMode: .relayOnly, privacyRevision: 2
            ))),
            ("RelayWakeSignal", try encoder.encode(RelayWakeSignal(
                targetNodeID: nodeID, onlineSessionID: onlineID
            ))),
            ("PeerHello", try encoder.encode(PeerHello(protocol: .local, instanceID: "epoch-1"))),
            ("PingDiag", try encoder.encode(PingDiag(clientTime: 1_000, serverTime: 1_005))),
            ("ServerIdentity", try encoder.encode(ServerIdentity(
                pinnedTrustRoot: serverFP, serverURL: "https://mesh.example.com"
            ))),
            ("AccessScopeKey", try encoder.encode(AccessScopeKey(
                capability: .terminalObserve, resourceHash: "host"
            ))),
        ]
        for (label, data) in encodedSamples {
            let parsed = try ContractJSONValue.parse(data)
            assertNoForbiddenKeys(in: parsed, forbidden: forbidden, context: label)
        }
    }

    // MARK: - Helpers

    private func decodeACC<T: Decodable>(_ type: T.Type, _ name: String) throws -> T {
        let data = try ConnectionContractHarness.loadContractFixture(named: "acc/\(name)")
        return try decoder.decode(type, from: data)
    }

    private func assertNoForbiddenKeys(
        in value: ContractJSONValue,
        forbidden: Set<String>,
        context: String
    ) {
        switch value {
        case let .object(dict):
            for (key, child) in dict {
                XCTAssertFalse(
                    forbidden.contains(key.lowercased()),
                    "Forbidden secret key \"\(key)\" found in \(context)"
                )
                assertNoForbiddenKeys(in: child, forbidden: forbidden, context: context)
            }
        case let .array(items):
            for item in items {
                assertNoForbiddenKeys(in: item, forbidden: forbidden, context: context)
            }
        default:
            break
        }
    }
}
