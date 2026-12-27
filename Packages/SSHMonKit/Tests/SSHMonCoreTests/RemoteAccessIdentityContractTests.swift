import CryptoKit
import Foundation
import XCTest
@testable import SSHMonCore

final class RemoteAccessIdentityContractTests: XCTestCase {
    private let decoder = AirTTYConnectionJSON.makeDecoder()
    private let encoder = AirTTYConnectionJSON.makeEncoder(sortedKeys: true)

    private func makeTestLocalHostID() throws -> LocalHostID {
        try LocalHostID(validating: "lh-550e8400-e29b-41d4-a716-446655440000")
    }
    private func makeTestServerFP() throws -> SHA256Fingerprint {
        try SHA256Fingerprint(validating: "sha256:0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef")
    }
    private func makeTestPubKeyFP() throws -> SHA256Fingerprint {
        try SHA256Fingerprint(validating: "sha256:fedcba9876543210fedcba9876543210fedcba9876543210fedcba9876543210")
    }
    private func makeTestHostNodeID() throws -> NodeID {
        try NodeID(validating: "nd-8f91a2b3c4d5e6f708192a3b4c5d6e7f")
    }
    private func makeTestHostOnlineID() throws -> OnlineSessionID {
        try OnlineSessionID(validating: "os-3e8a00112233445566778899aabbccdd")
    }
    private func makeTestAccessID() throws -> AccessID {
        try AccessID(validating: "ax-3e8a00112233445566778899aabbccdd")
    }
    private func makeTestShareID() throws -> ShareID {
        try ShareID(validating: "sh-550e8400-e29b-41d4-a716-446655440077")
    }
    private func makeTestOpID() throws -> OperationID {
        try OperationID(validating: "op-99999999-aaaa-4bbb-8ccc-dddddddddddd")
    }
    private func makeTestCredRef() throws -> CredRef {
        try CredRef(validating: "cred-a1b2c3d4-e5f6-4a7b-8c9d-0e1f2a3b4c5d")
    }
    private func makeTestOldCredRef() throws -> CredRef {
        try CredRef(validating: "cred-00000000-1111-4222-8333-444444444444")
    }
    private func makeTestRefreshFamID() throws -> RefreshFamilyID {
        try RefreshFamilyID(validating: "rf-11111111-2222-4333-8444-555555555555")
    }

    // MARK: - Strong ID Format Matrix

    func testStrongIdentityFormatsStrictDecoding() throws {
        let testServerFP = try makeTestServerFP()
        let testHostNodeID = try makeTestHostNodeID()
        let testHostOnlineID = try makeTestHostOnlineID()
        let testAccessID = try makeTestAccessID()

        // Closed validity invariant: direct construction with invalid strings fails.
        XCTAssertNil(NodeID(rawValue: "bad"))
        XCTAssertNil(SHA256Fingerprint(rawValue: "sha256:short"))
        XCTAssertNil(ImmutableUserID(rawValue: ""))
        XCTAssertNil(ImmutableUserID(rawValue: "bad space"))
        XCTAssertThrowsError(try NodeID(validating: "bad"))
        XCTAssertThrowsError(try ImmutableUserID(validating: "bad\nnewline"))

        XCTAssertNoThrow(try decoder.decode(LocalHostID.self, from: Data(#""lh-550e8400-e29b-41d4-a716-446655440000""#.utf8)))
        for bad in [
            #""""#, "null", "123", #""lh-550e8400e29b41d4a716446655440000""#,
            #""LH-550e8400-e29b-41d4-a716-446655440000""#,
            #""lh-550E8400-e29b-41d4-a716-446655440000""#,
            #""lh-550e8400-e29b-11d4-a716-446655440000""#, // UUIDv1
            #""lh-550e8400-e29b-41d4-0716-446655440000""#, // bad variant
            #""nd-550e8400-e29b-41d4-a716-446655440000""#,
        ] {
            XCTAssertThrowsError(try decoder.decode(LocalHostID.self, from: Data(bad.utf8)), "Should reject \(bad)")
        }

        XCTAssertNoThrow(try decoder.decode(SHA256Fingerprint.self, from: Data("\"\(testServerFP.rawValue)\"".utf8)))
        for bad in [
            #""""#, "null",
            #""SHA256:0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef""#,
            #""sha256:0123456789ABCDEF0123456789abcdef0123456789abcdef0123456789abcdef""#,
            #""sha256:0123456789abcdef""#,
            #""sha256:0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdez""#,
        ] {
            XCTAssertThrowsError(try decoder.decode(SHA256Fingerprint.self, from: Data(bad.utf8)))
        }
        XCTAssertThrowsError(try SHA256Fingerprint.ed25519PublicKeyData(Data(repeating: 0, count: 31)))

        XCTAssertNoThrow(try decoder.decode(NodeID.self, from: Data("\"\(testHostNodeID.rawValue)\"".utf8)))
        XCTAssertNoThrow(try decoder.decode(OnlineSessionID.self, from: Data("\"\(testHostOnlineID.rawValue)\"".utf8)))
        XCTAssertNoThrow(try decoder.decode(AccessID.self, from: Data("\"\(testAccessID.rawValue)\"".utf8)))
        for bad in [
            #""""#, #""nd-8f91a2b3-c4d5-46f7-8819-2a3b4c5d6e7f""#,
            #""nd-8F91a2b3c4d5e6f708192a3b4c5d6e7f""#, #""nd-8f91a2b3c4d5e6f7""#,
            #""os-8f91a2b3c4d5e6f708192a3b4c5d6e7f""#,
        ] {
            XCTAssertThrowsError(try decoder.decode(NodeID.self, from: Data(bad.utf8)))
        }
        XCTAssertThrowsError(try decoder.decode(OnlineSessionID.self, from: Data(#""nd-3e8a00112233445566778899aabbccdd""#.utf8)))
        XCTAssertThrowsError(try decoder.decode(AccessID.self, from: Data(#""os-3e8a00112233445566778899aabbccdd""#.utf8)))

        // Business IDs accept both lowercase RFC 4122 UUIDv4 and 32-char lowercase hex.
        assertPrefixedBusinessID(RequestID.self, prefix: "ar-")
        assertPrefixedBusinessID(BackendID.self, prefix: "bk-")
        assertPrefixedBusinessID(ShareID.self, prefix: "sh-")
        assertPrefixedBusinessID(GrantID.self, prefix: "gr-")
        assertPrefixedBusinessID(OperationID.self, prefix: "op-")
        assertPrefixedBusinessID(CredRef.self, prefix: "cred-")
        assertPrefixedBusinessID(RefreshFamilyID.self, prefix: "rf-")
        assertPrefixedBusinessID(DeliveryID.self, prefix: "dlv-")
    }

    private func assertPrefixedBusinessID<T: ACCValidatedStringID>(_ type: T.Type, prefix: String) {
        let validUUID = "\"\(prefix)550e8400-e29b-41d4-a716-446655440001\""
        let validHex = "\"\(prefix)0123456789abcdef0123456789abcdef\""
        XCTAssertNoThrow(try decoder.decode(type, from: Data(validUUID.utf8)))
        XCTAssertNoThrow(try decoder.decode(type, from: Data(validHex.utf8)))
        for bad in [
            "\"\(prefix)550E8400-e29b-41d4-a716-446655440001\"",
            "\"\(prefix)550e8400-e29b-11d4-a716-446655440001\"",
            "\"\(prefix)short\"",
            "\"wrong-550e8400-e29b-41d4-a716-446655440001\"",
            "null",
        ] {
            XCTAssertThrowsError(try decoder.decode(type, from: Data(bad.utf8)), "Should reject \(bad) for \(type)")
        }
    }

    // MARK: - Server URL Normalization, Trust Root & User Validation

    func testServerURLNormalizationIdempotenceAndTrustRoot() throws {
        let validCases: [(String, String)] = [
            ("https://MESH.Example.COM:443/", "https://mesh.example.com"),
            ("http://Example.com:80", "http://example.com"),
            ("https://mesh.example.com:8443/coord/v1/", "https://mesh.example.com:8443/coord/v1"),
            ("https://[::1]:443/", "https://[::1]"),
            ("https://[::1]:8443/sub/", "https://[::1]:8443/sub"),
            ("https://mesh.example.com/a%3Fb/", "https://mesh.example.com/a%3Fb"),
            ("https://mesh.example.com/a%23b/", "https://mesh.example.com/a%23b"),
            ("https://mesh.example.com/a%20b/", "https://mesh.example.com/a%20b"),
            ("https://mesh.example.com/x/../a%3Fb/", "https://mesh.example.com/a%3Fb"),
            ("https://mesh.example.com/a%2Fb/中文/", "https://mesh.example.com/a%2Fb/%E4%B8%AD%E6%96%87"),
            ("https://mesh.example.com/x/../a%2fb/中文", "https://mesh.example.com/a%2Fb/%E4%B8%AD%E6%96%87"),
            ("https://mesh.example.com/a%252Fb/", "https://mesh.example.com/a%252Fb"),
            ("https://mesh.example.com/a%25b/", "https://mesh.example.com/a%25b"),
            ("https://mesh.example.com/a%252Fb/中文/", "https://mesh.example.com/a%252Fb/%E4%B8%AD%E6%96%87"),
        ]
        for (input, want) in validCases {
            let got = try normalizeServerURL(input)
            XCTAssertEqual(got, want, "normalizeServerURL(\(input))")
            XCTAssertEqual(try normalizeServerURL(got), got, "not idempotent on \(got)")
        }

        for bad in [
            "", "ftp://mesh.example.com", "https://user:pass@mesh.example.com",
            "https://mesh.example.com?a=1", "https://mesh.example.com#frag",
            "https://mesh.example.com:99999", "https://mesh.example.com/a b",
            "https://mesh.example.com:", "https://mesh.example.com/a%00b",
            "https://mesh.example.com/%2e%2e/secret", "https://mesh.example.com/%ZZ",
        ] {
            XCTAssertThrowsError(try normalizeServerURL(bad), "Expected failure for \(bad)")
        }

        let testServerFP = try makeTestServerFP()
        let testPubKeyFP = try makeTestPubKeyFP()
        let s1 = ServerIdentity(pinnedTrustRoot: testServerFP, serverURL: "https://a.example.com")
        let s2 = ServerIdentity(pinnedTrustRoot: testServerFP, serverURL: "https://b.example.com")
        let s3 = ServerIdentity(pinnedTrustRoot: testPubKeyFP, serverURL: "https://a.example.com")
        XCTAssertTrue(s1.sameTrustRoot(as: s2))
        XCTAssertFalse(s1.sameTrustRoot(as: s3))

        XCTAssertTrue(isValidImmutableUserID("usr-01j9k8m7n6p5q4r3s2t1v0w9x8"))
        XCTAssertFalse(isValidImmutableUserID(""))
        XCTAssertFalse(isValidImmutableUserID("usr with space"))
        XCTAssertFalse(isValidImmutableUserID("usr\nline"))
        XCTAssertFalse(isValidImmutableUserID(String(repeating: "a", count: 129)))
        XCTAssertEqual(normalizeUsername("  Alice@Example.COM \n"), "alice@example.com")
    }

    // MARK: - MembershipStoreSnapshot Invariants

    func testMembershipStoreSnapshotValidationAndRevokeRefreshConsistency() throws {
        let testLocalHostID = try makeTestLocalHostID()
        let testServerFP = try makeTestServerFP()
        let testPubKeyFP = try makeTestPubKeyFP()
        let testHostNodeID = try makeTestHostNodeID()
        let testOpID = try makeTestOpID()
        let testCredRef = try makeTestCredRef()
        let testOldCredRef = try makeTestOldCredRef()
        let testRefreshFamID = try makeTestRefreshFamID()

        let now = try ACCTimestamp(validatingWholeSeconds: 1_798_279_200)
        let earlier = try ACCTimestamp(validatingWholeSeconds: 1_798_279_200 - 600)
        let principal = MeshPrincipal(
            serverFingerprint: testServerFP,
            userID: try ImmutableUserID(validating: "usr-01j9k8m7n6p5q4r3s2t1v0w9x8")
        )
        let snap = MembershipStoreSnapshot(
            schemaVersion: accMembershipStoreSchemaVersion,
            localHostID: testLocalHostID,
            desiredOnline: DesiredOnline(principal: principal, serverURL: "https://mesh.example.com", revision: 7),
            identities: [
                DeviceIdentityRecord(
                    principal: principal,
                    serverURL: "https://mesh.example.com",
                    nodeID: testHostNodeID,
                    keyRef: "key-nd-8f91a2b3c4d5e6f708192a3b4c5d6e7f",
                    publicKeyFingerprint: testPubKeyFP,
                    deviceName: "MacBook Pro",
                    deviceGen: 1,
                    state: .registered,
                    credRef: testCredRef,
                    credRevision: 4,
                    refreshFamilyID: testRefreshFamID,
                    createdAt: now
                ),
            ],
            pendingOps: [
                PendingMembershipOp(
                    operationID: testOpID,
                    kind: .revokeRefresh,
                    principal: principal,
                    nodeID: testHostNodeID,
                    refreshFamilyID: try RefreshFamilyID(validating: "rf-00000000-1111-4222-8333-444444444444"),
                    credRef: testOldCredRef,
                    createdAt: earlier
                ),
            ],
            obsoleteCredRefs: [testOldCredRef]
        )
        XCTAssertNoThrow(try snap.validate())

        // Logged-out snapshot serializes `"desiredOnline":null` explicitly and round-trips cleanly.
        var loggedOut = snap
        loggedOut.desiredOnline = nil
        let loggedOutData = try encoder.encode(loggedOut)
        let loggedOutJSON = String(decoding: loggedOutData, as: UTF8.self)
        XCTAssertTrue(loggedOutJSON.contains(#""desiredOnline":null"#), "Expected desiredOnline:null in \(loggedOutJSON)")
        XCTAssertEqual(try decoder.decode(MembershipStoreSnapshot.self, from: loggedOutData), loggedOut)

        // Unexpected JSON null on non-nullable fields (e.g. credRef: null) must fail strict decode.
        let nullCredJSON = loggedOutJSON.replacingOccurrences(
            of: "\"credRef\":\"\(testCredRef.rawValue)\"",
            with: "\"credRef\":null"
        )
        XCTAssertThrowsError(try decoder.decode(MembershipStoreSnapshot.self, from: Data(nullCredJSON.utf8)))

        // Negative cases matching Go acc_identity_test.go 1:1.
        var badObsolete = snap
        badObsolete.obsoleteCredRefs = [testCredRef]
        XCTAssertThrowsError(try badObsolete.validate())

        var badRemoved = snap
        badRemoved.identities[0].state = .removed
        XCTAssertThrowsError(try badRemoved.validate())

        var badOpNoRF = snap
        badOpNoRF.pendingOps[0].refreshFamilyID = nil
        XCTAssertThrowsError(try badOpNoRF.validate())

        var badOpNoCred = snap
        badOpNoCred.pendingOps[0].credRef = nil
        XCTAssertThrowsError(try badOpNoCred.validate())

        var badOpActiveCred = snap
        badOpActiveCred.pendingOps[0].credRef = testCredRef
        XCTAssertThrowsError(try badOpActiveCred.validate())

        var badOpActiveRF = snap
        badOpActiveRF.pendingOps[0].refreshFamilyID = testRefreshFamID
        XCTAssertThrowsError(try badOpActiveRF.validate())

        var badOpMissingObs = snap
        badOpMissingObs.obsoleteCredRefs = []
        XCTAssertThrowsError(try badOpMissingObs.validate())

        var conflictRF = snap
        var op2 = snap.pendingOps[0]
        op2.operationID = try OperationID(validating: "op-88888888-aaaa-4bbb-8ccc-dddddddddddd")
        op2.refreshFamilyID = try RefreshFamilyID(validating: "rf-22222222-1111-4222-8333-444444444444")
        conflictRF.pendingOps = [snap.pendingOps[0], op2]
        XCTAssertThrowsError(try conflictRF.validate())

        var conflictPrincipal = snap
        var op3 = snap.pendingOps[0]
        op3.operationID = try OperationID(validating: "op-77777777-aaaa-4bbb-8ccc-dddddddddddd")
        op3.principal = MeshPrincipal(serverFingerprint: testServerFP, userID: try ImmutableUserID(validating: "usr-other"))
        conflictPrincipal.pendingOps = [snap.pendingOps[0], op3]
        XCTAssertThrowsError(try conflictPrincipal.validate())

        var dupPrincipal = snap
        var secondActive = snap.identities[0]
        secondActive.nodeID = try NodeID(validating: "nd-11223344556677889900aabbccddeeff")
        secondActive.credRef = try CredRef(validating: "cred-b1b2c3d4-e5f6-4a7b-8c9d-0e1f2a3b4c5d")
        secondActive.refreshFamilyID = try RefreshFamilyID(validating: "rf-33333333-2222-4333-8444-555555555555")
        dupPrincipal.identities = [snap.identities[0], secondActive]
        XCTAssertThrowsError(try dupPrincipal.validate())

        var badSchema = snap
        badSchema.schemaVersion = 2
        XCTAssertThrowsError(try badSchema.validate())
    }

    // MARK: - Ed25519 DeviceProof, RecoveryDeviceProof & Versioned RemovalPlan

    func testDeviceProofRecoveryProofAndRemovalPlanVersioning() throws {
        let testServerFP = try makeTestServerFP()
        let testPubKeyFP = try makeTestPubKeyFP()
        let testHostNodeID = try makeTestHostNodeID()
        let testHostOnlineID = try makeTestHostOnlineID()
        let testAccessID = try makeTestAccessID()
        let testShareID = try makeTestShareID()
        let testOpID = try makeTestOpID()
        let userID = try ImmutableUserID(validating: "usr-01j9k8m7n6p5q4r3s2t1v0w9x8")
        let otherUserID = try ImmutableUserID(validating: "usr-other")

        let privateKey = Curve25519.Signing.PrivateKey()
        let publicKey = privateKey.publicKey
        let now = Date(timeIntervalSince1970: 1_798_279_200)

        let dp = try DeviceProof(
            serverFingerprint: testServerFP,
            userID: userID,
            nodeID: testHostNodeID,
            candidateOnlineSessionID: testHostOnlineID,
            operationID: testOpID,
            signedAtUnix: Int64(now.timeIntervalSince1970)
        ).signed(with: privateKey)
        XCTAssertNoThrow(try dp.verify(
            publicKey: publicKey,
            expectedServerFingerprint: testServerFP,
            expectedUserID: userID,
            now: now.addingTimeInterval(120)
        ))
        XCTAssertThrowsError(try dp.verify(
            publicKey: publicKey,
            expectedServerFingerprint: testServerFP,
            expectedUserID: userID,
            now: now.addingTimeInterval(121)
        ))
        XCTAssertThrowsError(try dp.verify(
            publicKey: publicKey,
            expectedServerFingerprint: testServerFP,
            expectedUserID: otherUserID,
            now: now
        ))

        let rp = try RecoveryDeviceProof.sign(
            serverFingerprint: testServerFP,
            rawUsername: "  Alice@Example.COM ",
            nodeID: testHostNodeID,
            candidateOnlineSessionID: testHostOnlineID,
            operationID: testOpID,
            signedAtUnix: Int64(now.timeIntervalSince1970),
            privateKey: privateKey
        )
        XCTAssertEqual(rp.normalizedLowercaseUsername, "alice@example.com")
        XCTAssertNoThrow(try rp.verify(
            publicKey: publicKey,
            expectedServerFingerprint: testServerFP,
            rawUsername: "ALICE@Example.com",
            now: now.addingTimeInterval(-120)
        ))
        let otherKey = Curve25519.Signing.PrivateKey().publicKey
        XCTAssertThrowsError(try rp.verify(publicKey: otherKey, expectedServerFingerprint: testServerFP, rawUsername: "alice@example.com", now: now))

        // Removal plan version determinism, session-addition sensitivity, and offline acknowledgment.
        let baseIn = RemovalPlanVersionInput(
            deviceState: .registered,
            invalidatedShareIDs: [testShareID],
            activeRecipientIDs: ["usr-b", "usr-a"],
            knownActiveAccessIDs: [testAccessID],
            affectedActiveSessionIDs: ["mpty-ep7-b", "mpty-ep7-a"],
            unknownRealtimeFlag: false
        )
        let v1 = try baseIn.computePlanVersion()
        var reordered = baseIn
        reordered.activeRecipientIDs = ["usr-a", "usr-b", "usr-a"]
        reordered.affectedActiveSessionIDs = ["mpty-ep7-a", "mpty-ep7-b"]
        XCTAssertEqual(try reordered.computePlanVersion(), v1)

        var addedSession = baseIn
        addedSession.affectedActiveSessionIDs = ["mpty-ep7-a", "mpty-ep7-b", "mpty-ep7-c"]
        XCTAssertNotEqual(try addedSession.computePlanVersion(), v1)

        var offline = baseIn
        offline.unknownRealtimeFlag = true
        let vOffline = try offline.computePlanVersion()
        XCTAssertNotEqual(vOffline, v1)

        let plan = RemovalPlan(
            planVersion: vOffline.rawValue,
            nodeID: testHostNodeID,
            publicKeyFingerprint: testPubKeyFP,
            invalidatedShares: [testShareID],
            activeRecipientCount: 2,
            activeAccessCount: 1,
            affectedActiveSessions: ["mpty-ep7-a", "mpty-ep7-b"],
            retainedLocalWorkNote: "本机终端与直连 SSH 将保留在 Mac 本机",
            unknownRealtimeFlag: true
        )
        XCTAssertThrowsError(try RemovalConfirmRequest(planVersion: v1.rawValue, acknowledgeUnknownRealtime: true).validate(against: plan)) {
            XCTAssertEqual($0 as? ACCContractError, .removalImpactChanged)
        }
        XCTAssertThrowsError(try RemovalConfirmRequest(planVersion: vOffline.rawValue, acknowledgeUnknownRealtime: false).validate(against: plan)) {
            XCTAssertEqual($0 as? ACCContractError, .unknownRealtimeUnacknowledged)
        }
        XCTAssertNoThrow(try RemovalConfirmRequest(planVersion: vOffline.rawValue, acknowledgeUnknownRealtime: true).validate(against: plan))

        let removalResult = RemovalResult(nodeID: testHostNodeID, publicKeyFingerprint: testPubKeyFP, state: .removed, invalidatedShares: [testShareID], removedAt: try ACCTimestamp(validating: now))
        XCTAssertNoThrow(try removalResult.validate())
        let badResult = RemovalResult(nodeID: testHostNodeID, publicKeyFingerprint: testPubKeyFP, state: .removing, removedAt: try ACCTimestamp(validating: now))
        XCTAssertThrowsError(try badResult.validate())
    }
}
