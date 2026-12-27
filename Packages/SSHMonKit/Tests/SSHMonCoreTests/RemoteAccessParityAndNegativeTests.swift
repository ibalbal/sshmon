import CryptoKit
import Foundation
import XCTest
@testable import SSHMonCore

/// Cross-language Go 1.25 byte-exact parity, Unicode canonical-equivalence spoofing defense,
/// Go zero-time validation, URL normalization, and network-address boundary tests (`ACC-00-G`).
final class RemoteAccessParityAndNegativeTests: XCTestCase {
    private let decoder = AirTTYConnectionJSON.makeDecoder()
    private let encoder = AirTTYConnectionJSON.makeEncoder(sortedKeys: true)

    // MARK: - P0 #1: Unicode Canonical-Equivalence Cross-Account Spoofing Defense

    func testUnicodeCanonicalEquivalenceDoesNotConflateAccountsOrProofs() throws {
        // NFC "é" (U+00E9, UTF-8: C3 A9) vs NFD "e\u{0301}" (UTF-8: 65 CC 81).
        // Swift String equates them (`"\u{00E9}" == "e\u{0301}"`), whereas Go compares raw UTF-8 bytes.
        let nfcUser = try ImmutableUserID(validating: "\u{00E9}")
        let nfdUser = try ImmutableUserID(validating: "e\u{0301}")
        XCTAssertNotEqual(nfcUser, nfdUser)
        XCTAssertEqual(Set([nfcUser, nfdUser]).count, 2)
        XCTAssertTrue(nfdUser < nfcUser) // 0x65 < 0xC3 in UTF-8 byte order

        let serverFP = try SHA256Fingerprint(validating: "sha256:0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef")
        let pubFP = try SHA256Fingerprint(validating: "sha256:fedcba9876543210fedcba9876543210fedcba9876543210fedcba9876543210")
        let localHostID = try LocalHostID(validating: "lh-550e8400-e29b-41d4-a716-446655440000")
        let nodeA = try NodeID(validating: "nd-8f91a2b3c4d5e6f708192a3b4c5d6e7f")
        let nodeB = try NodeID(validating: "nd-11223344556677889900aabbccddeeff")
        let onlineA = try OnlineSessionID(validating: "os-3e8a00112233445566778899aabbccdd")
        let onlineB = try OnlineSessionID(validating: "os-9a2f00112233445566778899aabbccdd")
        let opID = try OperationID(validating: "op-99999999-aaaa-4bbb-8ccc-dddddddddddd")
        let now = Date(timeIntervalSince1970: 1_798_279_200)
        let nowTS = try ACCTimestamp(validating: now)

        let nfcPrincipal = MeshPrincipal(serverFingerprint: serverFP, userID: nfcUser)
        let nfdPrincipal = MeshPrincipal(serverFingerprint: serverFP, userID: nfdUser)
        XCTAssertNotEqual(nfcPrincipal, nfdPrincipal)
        XCTAssertEqual(Set([nfcPrincipal, nfdPrincipal]).count, 2)

        // 1. D17 AuthSnapshot.validate(for: viewer) MUST treat NFD peer as cross-account and reject routeEndpoints!
        let spoofedSnapshot = AuthSnapshot(
            onlineSessionID: onlineA,
            authRevision: 1,
            leaseExpiresAt: try ACCTimestamp(validating: now.addingTimeInterval(120)),
            peers: [
                AuthSnapshotPeer(
                    principal: nfdPrincipal,
                    nodeID: nodeB,
                    publicKeyFingerprint: pubFP,
                    approved: true,
                    online: true,
                    onlineSessionID: onlineB,
                    privacyMode: .standard,
                    privacyRevision: 1,
                    routeEndpoints: ["198.51.100.10:41820"]
                ),
            ],
            grants: []
        )
        let nfcViewer = AuthSnapshotViewer(principal: nfcPrincipal, privacyMode: .standard)
        XCTAssertThrowsError(try spoofedSnapshot.validate(for: nfcViewer))
        // Whereas the exact same-bytes viewer (NFD) succeeds.
        let nfdViewer = AuthSnapshotViewer(principal: nfdPrincipal, privacyMode: .standard)
        XCTAssertNoThrow(try spoofedSnapshot.validate(for: nfdViewer))

        // 2. DeviceProof.verify MUST reject NFD expectedUserID when proof was signed for NFC userId!
        let privKey = Curve25519.Signing.PrivateKey()
        let proof = try DeviceProof(
            serverFingerprint: serverFP,
            userID: nfcUser,
            nodeID: nodeA,
            candidateOnlineSessionID: onlineA,
            operationID: opID,
            signedAtUnix: Int64(now.timeIntervalSince1970)
        ).signed(with: privKey)
        XCTAssertNoThrow(try proof.verify(publicKey: privKey.publicKey, expectedServerFingerprint: serverFP, expectedUserID: nfcUser, now: now))
        XCTAssertThrowsError(try proof.verify(publicKey: privKey.publicKey, expectedServerFingerprint: serverFP, expectedUserID: nfdUser, now: now))

        // 3. ConnScopeKey MUST NOT collide across NFC vs NFD userIDs!
        let scopeNFC = ConnScopeKey.mesh(localHostID: localHostID, principal: nfcPrincipal, onlineSessionID: onlineA)
        let scopeNFD = ConnScopeKey.mesh(localHostID: localHostID, principal: nfdPrincipal, onlineSessionID: onlineA)
        XCTAssertNotEqual(scopeNFC, scopeNFD)
        XCTAssertEqual(Set([scopeNFC, scopeNFD]).count, 2)

        // 4. MembershipStoreSnapshot distinguishes NFC vs NFD principals (distinct active accounts + conflicting revokeRefresh).
        let obsCred = try CredRef(validating: "cred-00000000-1111-4222-8333-444444444444")
        let obsRF = try RefreshFamilyID(validating: "rf-00000000-1111-4222-8333-444444444444")
        let op2 = try OperationID(validating: "op-88888888-aaaa-4bbb-8ccc-dddddddddddd")
        let distinctActiveSnap = MembershipStoreSnapshot(
            localHostID: localHostID,
            desiredOnline: nil,
            identities: [
                DeviceIdentityRecord(
                    principal: nfcPrincipal, serverURL: "https://mesh.example.com", nodeID: nodeA,
                    keyRef: "key-a", publicKeyFingerprint: pubFP, deviceName: "Mac A", deviceGen: 1,
                    state: .registered, credRevision: 1, createdAt: nowTS
                ),
                DeviceIdentityRecord(
                    principal: nfdPrincipal, serverURL: "https://mesh.example.com", nodeID: nodeB,
                    keyRef: "key-b", publicKeyFingerprint: pubFP, deviceName: "Mac B", deviceGen: 1,
                    state: .registered, credRevision: 1, createdAt: nowTS
                ),
            ],
            pendingOps: [],
            obsoleteCredRefs: []
        )
        XCTAssertNoThrow(try distinctActiveSnap.validate())

        var conflictingRevoke = distinctActiveSnap
        conflictingRevoke.obsoleteCredRefs = [obsCred]
        conflictingRevoke.pendingOps = [
            PendingMembershipOp(operationID: opID, kind: .revokeRefresh, principal: nfcPrincipal, nodeID: nodeA, refreshFamilyID: obsRF, credRef: obsCred, createdAt: nowTS),
            PendingMembershipOp(operationID: op2, kind: .revokeRefresh, principal: nfdPrincipal, nodeID: nodeA, refreshFamilyID: obsRF, credRef: obsCred, createdAt: nowTS),
        ]
        XCTAssertThrowsError(try conflictingRevoke.validate())
    }

    // MARK: - P1 #4: Go 1.25 NormalizeServerURL Bidirectional Parity

    func testNormalizeServerURLGoParityAndIdempotence() throws {
        let parityCases: [(String, String, Bool)] = [
            ("https://mesh.example.com/%FF", "https://mesh.example.com/%FF", true),
            ("https://mesh.example.com/%ff/sub/", "https://mesh.example.com/%FF/sub", true),
            ("https://mesh.example.com/a/\u{0301}b", "https://mesh.example.com/a/%CC%81b", true),
            ("https://%FF.example/", "https://\u{FFFD}.example", true),
            ("https://%C0%AF.example/", "https://\u{FFFD}\u{FFFD}.example", true),
            ("https://%80%FF.example/a/\u{0301}b/", "https://\u{FFFD}\u{FFFD}.example/a/%CC%81b", true),
            ("https://mesh.example.com:0443/", "https://mesh.example.com", true),
            ("https://mesh.example.com:08443/api/", "https://mesh.example.com:8443/api", true),
            ("http://mesh.example.com:080/", "http://mesh.example.com", true),
            ("https://[2001:db8::1]:0443/", "https://[2001:db8::1]", true),
            ("https://[fe80::1%25en0]/", "https://[fe80::1%en0]", false),
            ("https://a_b.example/", "https://a_b.example", true),
        ]
        for (input, want, idempotent) in parityCases {
            let got = try normalizeServerURL(input)
            XCTAssertEqual(got, want, "normalizeServerURL(\(input))")
            if idempotent {
                XCTAssertEqual(try normalizeServerURL(got), got, "not idempotent for \(got)")
            }
        }

        for goRejected in [
            #"https://bad\host.example/"#,
            "https://bad^host.example/",
            "https://bad`host.example/",
            "https://bad{host}.example/",
            "https://bad|host.example/",
            "https://a%20b.example/",
            "https://a%2fb.example/",
            "https://a%2Fb.example/",
            "https://mesh.example.com/%2e%2e/a",
            "https://mesh.example.com/%2E/a",
            "https://mesh.example.com/a%00b",
            "https://mesh.example.com/%2",
            "https://mesh.example.com:0/",
            "https://mesh.example.com:65536/",
            "https://[::1/",
        ] {
            XCTAssertThrowsError(try normalizeServerURL(goRejected), "normalizeServerURL must reject \(goRejected)")
        }
    }

    // MARK: - P1 #5: Exact Go Cross-Language Vectors (UTF-8 Bytes, \b/\f JSON Escaping, unicode.ToLower)

    func testGoCrossLanguageCanonicalEncodingAndHashVectors() throws {
        // 1. Go `encoding/json.Marshal` escaping for \b, \f, \n, \r, \t, controls, HTML chars, U+2028/U+2029.
        let encoded = ACCCanonicalEncoding.encodeGoJSONString("\u{0008}\u{000C}\n\r\t\u{0000}\u{001F}<>&\u{2028}\u{2029}")
        XCTAssertEqual(encoded, #""\b\f\n\r\t\u0000\u001f\u003c\u003e\u0026\u2028\u2029""#)

        // 2. RemovalPlanVersionInput with NFC vs NFD recipients + \b/\f control bytes matches exact Go SHA-256 vector.
        let planInput = RemovalPlanVersionInput(
            deviceState: .registered,
            invalidatedShareIDs: [],
            activeRecipientIDs: ["\u{00E9}", "e\u{0301}", "a\u{0008}b\u{000C}c"],
            knownActiveAccessIDs: [],
            affectedActiveSessionIDs: ["s\u{000C}2", "s\u{0008}1"],
            unknownRealtimeFlag: false
        )
        let planHash = try planInput.computePlanVersion()
        XCTAssertEqual(
            planHash.rawValue,
            "sha256:591396f2cb5b5c6f97d018ed722645b518283de07d65855c6cbc862ed4d3b4cf"
        )

        // 2b. RemovalPlanVersionInput byte-exact Equatable/Hashable + U+200B (ZERO WIDTH SPACE) Go whitespace parity.
        let inNFC = RemovalPlanVersionInput(
            deviceState: .registered, invalidatedShareIDs: [],
            activeRecipientIDs: ["\u{00E9}"], knownActiveAccessIDs: [], affectedActiveSessionIDs: [], unknownRealtimeFlag: false
        )
        let inNFD = RemovalPlanVersionInput(
            deviceState: .registered, invalidatedShareIDs: [],
            activeRecipientIDs: ["e\u{0301}"], knownActiveAccessIDs: [], affectedActiveSessionIDs: [], unknownRealtimeFlag: false
        )
        XCTAssertNotEqual(inNFC, inNFD)
        XCTAssertEqual(Set([inNFC, inNFD]).count, 2)
        XCTAssertNotEqual(try inNFC.computePlanVersion(), try inNFD.computePlanVersion())

        // U+200B is NOT Go `unicode.IsSpace` (unlike Darwin `.whitespacesAndNewlines`), so Go retains it and hashes it.
        let zwspInput = RemovalPlanVersionInput(
            deviceState: .registered, invalidatedShareIDs: [],
            activeRecipientIDs: ["\u{200B}"], knownActiveAccessIDs: [], affectedActiveSessionIDs: [], unknownRealtimeFlag: false
        )
        XCTAssertEqual(
            try zwspInput.computePlanVersion().rawValue,
            "sha256:c24306c6cdacf93229ab556c6db278a68b1def8decbd35bb4fd562128b6156f3"
        )
        // True Go whitespace (e.g. U+00A0 NBSP / U+3000 ideographic space / ASCII space) IS rejected.
        for blank in [" ", "\t\n", "\u{00A0}", "\u{3000}"] {
            let blankInput = RemovalPlanVersionInput(
                deviceState: .registered, invalidatedShareIDs: [],
                activeRecipientIDs: [blank], knownActiveAccessIDs: [], affectedActiveSessionIDs: [], unknownRealtimeFlag: false
            )
            XCTAssertThrowsError(try blankInput.computePlanVersion())
        }

        // 2c. ACCStrictJSONScanner stores & looks up UTF-8 byte keys without Unicode canonical-equivalence merging.
        let byteObj = try ACCStrictJSONScanner.parseTopLevelObject(Data("{\"\\u00e9\":1,\"e\\u0301\":2}".utf8))
        XCTAssertEqual(byteObj.count, 2)
        XCTAssertEqual(byteObj["\u{00E9}"], Data("1".utf8))
        XCTAssertEqual(byteObj["e\u{0301}"], Data("2".utf8))
        XCTAssertThrowsError(try ACCStrictJSONScanner.parseTopLevelObject(Data("{\"\\u00e9\":1,\"\\u00e9\":2}".utf8))) {
            XCTAssertEqual($0 as? ACCContractError, .duplicateJSONKey("\u{00E9}"))
        }
        // 3. `normalizeUsername` matches Go `strings.ToLower` on Turkish dotted İ (U+0130 -> U+0069) and Greek Σ (U+03A3 -> U+03C3).
        let normUser = normalizeUsername("  \u{0130}O\u{03A3}@Example.COM ")
        XCTAssertEqual(Array(normUser.utf8), Array("io\u{03C3}@example.com".utf8))

        // 4. RecoveryDeviceProof signed by Go (with Turkish dotted İ + Greek Σ) verifies against Swift canonicalSignBytes().
        let seed = Data((1...32).map(UInt8.init))
        let privKey = try Curve25519.Signing.PrivateKey(rawRepresentation: seed)
        let serverFP = try SHA256Fingerprint(validating: "sha256:0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef")
        let nodeID = try NodeID(validating: "nd-8f91a2b3c4d5e6f708192a3b4c5d6e7f")
        let onlineID = try OnlineSessionID(validating: "os-3e8a00112233445566778899aabbccdd")
        let opID = try OperationID(validating: "op-99999999-aaaa-4bbb-8ccc-dddddddddddd")
        let goSignedProof = RecoveryDeviceProof(
            serverFingerprint: serverFP,
            normalizedLowercaseUsername: normUser,
            nodeID: nodeID,
            publicKeyFingerprint: SHA256Fingerprint.ed25519PublicKey(privKey.publicKey),
            candidateOnlineSessionID: onlineID,
            operationID: opID,
            signedAtUnix: 1_798_279_200,
            signature: "R9yR-08YAEviDGCu9bglbqTaydyzT0KVWPW6sllXnNCWx5kJ8YHcmDot9BKLhisqLPBzO4myezf-BJUDdYMlAw"
        )
        XCTAssertNoThrow(try goSignedProof.verify(
            publicKey: privKey.publicKey,
            expectedServerFingerprint: serverFP,
            rawUsername: "  \u{0130}O\u{03A3}@Example.COM ",
            now: Date(timeIntervalSince1970: 1_798_279_200)
        ))
        // And Swift-signed proof produces identical canonicalSignBytes() and verifies cleanly.
        let swiftSignedProof = try RecoveryDeviceProof.sign(
            serverFingerprint: serverFP,
            rawUsername: "  \u{0130}O\u{03A3}@Example.COM ",
            nodeID: nodeID,
            candidateOnlineSessionID: onlineID,
            operationID: opID,
            signedAtUnix: 1_798_279_200,
            privateKey: privKey
        )
        XCTAssertEqual(try swiftSignedProof.canonicalSignBytes(), try goSignedProof.canonicalSignBytes())
        XCTAssertNoThrow(try swiftSignedProof.verify(
            publicKey: privKey.publicKey,
            expectedServerFingerprint: serverFP,
            rawUsername: "\u{0130}O\u{03A3}@Example.COM",
            now: Date(timeIntervalSince1970: 1_798_279_200)
        ))
        // Canonical-equivalence spoof on RecoveryDeviceProof username MUST fail.
        let nfcProof = try RecoveryDeviceProof.sign(
            serverFingerprint: serverFP, rawUsername: "\u{00E9}", nodeID: nodeID,
            candidateOnlineSessionID: onlineID, operationID: opID, signedAtUnix: 1_798_279_200, privateKey: privKey
        )
        XCTAssertThrowsError(try nfcProof.verify(
            publicKey: privKey.publicKey, expectedServerFingerprint: serverFP,
            rawUsername: "e\u{0301}", now: Date(timeIntervalSince1970: 1_798_279_200)
        ))
    }

    // MARK: - P1 #6: Go Zero-Time (0001-01-01T00:00:00Z) Rejection Across All Timestamp-Bearing Types

    func testGoZeroTimeRejectedOnConstructAndDecode() throws {
        let zeroTime = ACCTimestamp.goZero
        XCTAssertEqual(ACCRFC3339Parser.parseExact("0001-01-01T00:00:00Z"), zeroTime)
        XCTAssertEqual(ACCRFC3339Parser.parseExact("0001-01-01T08:00:00+08:00"), zeroTime)
        XCTAssertEqual(ACCTimestamp(ACCTimestampValidation.goZeroTime), zeroTime)
        XCTAssertTrue(zeroTime.isGoZeroTime)
        XCTAssertTrue(ACCTimestampValidation.isGoZeroTime(zeroTime))

        let localHostID = try LocalHostID(validating: "lh-550e8400-e29b-41d4-a716-446655440000")
        let serverFP = try SHA256Fingerprint(validating: "sha256:0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef")
        let pubFP = try SHA256Fingerprint(validating: "sha256:fedcba9876543210fedcba9876543210fedcba9876543210fedcba9876543210")
        let nodeID = try NodeID(validating: "nd-8f91a2b3c4d5e6f708192a3b4c5d6e7f")
        let onlineID = try OnlineSessionID(validating: "os-3e8a00112233445566778899aabbccdd")
        let accessID = try AccessID(validating: "ax-3e8a00112233445566778899aabbccdd")
        let reqID = try RequestID(validating: "ar-550e8400-e29b-41d4-a716-446655440001")
        let shareID = try ShareID(validating: "sh-550e8400-e29b-41d4-a716-446655440077")
        let grantID = try GrantID(validating: "gr-550e8400-e29b-41d4-a716-446655440099")
        let opID = try OperationID(validating: "op-99999999-aaaa-4bbb-8ccc-dddddddddddd")
        let deliveryID = try DeliveryID(validating: "dlv-550e8400-e29b-41d4-a716-446655440055")
        let principal = MeshPrincipal(serverFingerprint: serverFP, userID: try ImmutableUserID(validating: "usr-1"))
        let nonZero = try ACCTimestamp(validatingWholeSeconds: 1_798_279_200)

        // 1. DeviceIdentityRecord.createdAt
        let badIdentity = DeviceIdentityRecord(
            principal: principal, serverURL: "https://mesh.example.com", nodeID: nodeID,
            keyRef: "key-1", publicKeyFingerprint: pubFP, deviceName: "Mac", deviceGen: 1,
            state: .registered, credRevision: 1, createdAt: zeroTime
        )
        XCTAssertThrowsError(try badIdentity.validate())
        XCTAssertThrowsError(try decoder.decode(DeviceIdentityRecord.self, from: try encoder.encode(badIdentity)))

        // 2. PendingMembershipOp.createdAt
        let badOp = PendingMembershipOp(
            operationID: opID, kind: .register, principal: principal, nodeID: nodeID, createdAt: zeroTime
        )
        XCTAssertThrowsError(try badOp.validate())
        XCTAssertThrowsError(try decoder.decode(PendingMembershipOp.self, from: try encoder.encode(badOp)))

        // 3. AuthSnapshot.leaseExpiresAt & AuthSnapshotGrant.grantExpiresAt
        let badGrant = AuthSnapshotGrant(
            shareID: shareID, grantID: grantID, granteePrincipal: principal,
            resource: GrantResource(kind: .host, hostLocalHostID: localHostID, hostNodeID: nodeID),
            capabilities: [.terminalObserve], maxConcurrentAccess: 1,
            requireConfirmEachTime: false, crossAccountRelayOnly: false, grantExpiresAt: zeroTime
        )
        XCTAssertThrowsError(try badGrant.validate())
        XCTAssertThrowsError(try decoder.decode(AuthSnapshotGrant.self, from: try encoder.encode(badGrant)))

        let badSnap = AuthSnapshot(onlineSessionID: onlineID, authRevision: 1, leaseExpiresAt: zeroTime, peers: [], grants: [])
        XCTAssertThrowsError(try badSnap.validate())
        XCTAssertThrowsError(try decoder.decode(AuthSnapshot.self, from: try encoder.encode(badSnap)))

        // 4. AccessResponse.deadline, .leaseExpiresAt, .grantExpiresAt
        let badPending = AccessResponse(status: .pending, requestID: reqID, deadline: zeroTime)
        XCTAssertThrowsError(try badPending.validate())
        XCTAssertThrowsError(try decoder.decode(AccessResponse.self, from: try encoder.encode(badPending)))

        let badAllowedLease = AccessResponse(
            status: .allowed, requestID: reqID, accessID: accessID, hostOnlineSessionID: onlineID,
            grantedCapabilities: [.terminalObserve], leaseExpiresAt: zeroTime
        )
        XCTAssertThrowsError(try badAllowedLease.validate())
        XCTAssertThrowsError(try decoder.decode(AccessResponse.self, from: try encoder.encode(badAllowedLease)))

        let badAllowedGrantExp = AccessResponse(
            status: .allowed, requestID: reqID, accessID: accessID, hostOnlineSessionID: onlineID,
            grantedCapabilities: [.terminalObserve], grantExpiresAt: zeroTime, leaseExpiresAt: nonZero
        )
        XCTAssertThrowsError(try badAllowedGrantExp.validate())
        XCTAssertThrowsError(try decoder.decode(AccessResponse.self, from: try encoder.encode(badAllowedGrantExp)))

        // 5. ApprovalDelivery.expiresAt
        let badDelivery = ApprovalDelivery(
            deliveryID: deliveryID, brokerHostID: localHostID, brokerOnlineSessionID: onlineID,
            approvalID: "appr-1", attemptID: "att-1", actionDigest: pubFP,
            recipientDeviceID: nodeID, recipientOnlineSessionID: onlineID,
            allowedDecisionScope: .once, expiresAt: zeroTime
        )
        XCTAssertThrowsError(try badDelivery.validate())
        XCTAssertThrowsError(try decoder.decode(ApprovalDelivery.self, from: try encoder.encode(badDelivery)))

        // 6. RemovalResult.removedAt & ACCStreamOpenResponse.expiresAt / .revokedAt
        let badRemoval = RemovalResult(nodeID: nodeID, publicKeyFingerprint: pubFP, state: .removed, removedAt: zeroTime)
        XCTAssertThrowsError(try badRemoval.validate())
        XCTAssertThrowsError(try decoder.decode(RemovalResult.self, from: try encoder.encode(badRemoval)))

        let badStreamResp = ACCStreamOpenResponse(ok: false, errorCode: .grantExpired, expiresAt: zeroTime)
        XCTAssertThrowsError(try badStreamResp.validate())
        XCTAssertThrowsError(try decoder.decode(ACCStreamOpenResponse.self, from: try encoder.encode(badStreamResp)))

        // Verify raw JSON RFC 3339 Go 1.25 boundaries directly (without losing precision via Double):
        // - Lowercase 't'/'z' rejected; trailing dot without digits rejected; >9 fractional digits truncated to ns.
        for badRFC in [
            "2026-12-27t12:00:00z",
            "2026-12-27T12:00:00z",
            "2026-12-27t12:00:00Z",
            "2026-12-27T12:00:00.Z",
        ] {
            XCTAssertNil(AirTTYConnectionJSON.parseRFC3339(badRFC), "parseRFC3339 must reject \(badRFC)")
            let badJSON = #"{"status":"pending","requestId":"\#(reqID.rawValue)","deadline":"\#(badRFC)"}"#
            XCTAssertThrowsError(try decoder.decode(AccessResponse.self, from: Data(badJSON.utf8)))
        }
        // >9 fractional digits truncate cleanly to nanoseconds (matches Go time.RFC3339Nano).
        let truncExact = try XCTUnwrap(ACCRFC3339Parser.parseExact("2026-12-27T12:00:00.1234567899Z"))
        XCTAssertEqual(truncExact.nanoseconds, 123_456_789)
        XCTAssertNotNil(AirTTYConnectionJSON.parseRFC3339("2026-12-27T12:00:00.1234567891Z"))

        // 0001-01-01T00:00:00.000000001Z (1ns after Go zero time) MUST decode, pass public validate(), and round-trip losslessly!
        let oneNsRaw = #"{"status":"pending","requestId":"\#(reqID.rawValue)","deadline":"0001-01-01T00:00:00.000000001Z"}"#
        let decodedOneNs = try decoder.decode(AccessResponse.self, from: Data(oneNsRaw.utf8))
        XCTAssertNoThrow(try decodedOneNs.validate())
        XCTAssertEqual(decodedOneNs.deadline?.wholeSecondsSinceEpoch, ACCTimestamp.goZeroTimeWholeSeconds)
        XCTAssertEqual(decodedOneNs.deadline?.nanoseconds, 1)
        let reencodedOneNs = try encoder.encode(decodedOneNs)
        XCTAssertTrue(String(decoding: reencodedOneNs, as: UTF8.self).contains("0001-01-01T00:00:00.000000001Z"))
        let redecodedOneNs = try decoder.decode(AccessResponse.self, from: reencodedOneNs)
        XCTAssertEqual(redecodedOneNs, decodedOneNs)
        XCTAssertNoThrow(try redecodedOneNs.validate())

        // Same for nested AuthSnapshot (leaseExpiresAt = 0001-01-01T00:00:00.000000001Z) decode + public validate().
        let oneNsSnapRaw = #"{"onlineSessionId":"\#(onlineID.rawValue)","authRevision":1,"leaseExpiresAt":"0001-01-01T00:00:00.000000001Z","peers":[],"grants":[]}"#
        let decodedSnap = try decoder.decode(AuthSnapshot.self, from: Data(oneNsSnapRaw.utf8))
        XCTAssertNoThrow(try decodedSnap.validate())

        // Overflow, non-finite Date, out-of-range Date, and UTC year < 0 or > 9999 MUST fail cleanly without trapping.
        XCTAssertNil(ACCTimestamp(wholeSecondsSinceEpoch: .max, nanoseconds: 1_000_000_000))
        XCTAssertNil(ACCTimestamp(wholeSecondsSinceEpoch: .min, nanoseconds: -1))
        XCTAssertNil(ACCTimestamp(wholeSecondsSinceEpoch: ACCTimestamp.maxSupportedWholeSeconds, nanoseconds: 1_000_000_000))
        XCTAssertNil(ACCTimestamp(wholeSecondsSinceEpoch: ACCTimestamp.minSupportedWholeSeconds, nanoseconds: -1))
        XCTAssertNil(ACCTimestamp(Date(timeIntervalSince1970: 1e20)))
        XCTAssertNil(ACCTimestamp(Date(timeIntervalSince1970: -1e20)))
        XCTAssertNil(ACCTimestamp(Date(timeIntervalSince1970: .nan)))
        XCTAssertNil(ACCTimestamp(Date(timeIntervalSince1970: .infinity)))
        XCTAssertNil(ACCTimestamp(Date(timeIntervalSince1970: -.infinity)))
        XCTAssertThrowsError(try ACCTimestamp(validating: Date(timeIntervalSince1970: .nan)))
        XCTAssertThrowsError(try ACCTimestamp(validatingWholeSeconds: .max, nanoseconds: 1_000_000_000))

        // Exact Date lower/upper bounds (and nextDown neighbors) + integer normalization back onto exact endpoints.
        let minDateBound = try XCTUnwrap(ACCTimestamp(Date(timeIntervalSince1970: Double(ACCTimestamp.minSupportedWholeSeconds))))
        XCTAssertEqual(minDateBound.rfc3339String, "0000-01-01T00:00:00Z")
        XCTAssertNil(ACCTimestamp(Date(timeIntervalSince1970: Double(ACCTimestamp.minSupportedWholeSeconds).nextDown)))
        XCTAssertNil(ACCTimestamp(Date(timeIntervalSince1970: Double(ACCTimestamp.maxSupportedWholeSeconds + 1))))
        let maxDateBound = try XCTUnwrap(ACCTimestamp(Date(timeIntervalSince1970: Double(ACCTimestamp.maxSupportedWholeSeconds + 1).nextDown)))
        XCTAssertEqual(maxDateBound.wholeSecondsSinceEpoch, ACCTimestamp.maxSupportedWholeSeconds)
        XCTAssertEqual(ACCRFC3339Parser.parseExact(maxDateBound.rfc3339String), maxDateBound)
        let normMin = try XCTUnwrap(ACCTimestamp(wholeSecondsSinceEpoch: ACCTimestamp.minSupportedWholeSeconds - 1, nanoseconds: 1_000_000_000))
        XCTAssertEqual(normMin.rfc3339String, "0000-01-01T00:00:00Z")
        let normMax = try XCTUnwrap(ACCTimestamp(wholeSecondsSinceEpoch: ACCTimestamp.maxSupportedWholeSeconds + 1, nanoseconds: -1))
        XCTAssertEqual(normMax.rfc3339String, "9999-12-31T23:59:59.999999999Z")

        // UTC year boundary RFC 3339 parsing: out-of-range offsets rejected; exact min/max bounds round-trip cleanly.
        XCTAssertNil(ACCRFC3339Parser.parseExact("9999-12-31T23:59:59-01:00"))
        XCTAssertNil(ACCRFC3339Parser.parseExact("0000-01-01T00:00:00+01:00"))
        let minBound = try XCTUnwrap(ACCRFC3339Parser.parseExact("0000-01-01T00:00:00Z"))
        XCTAssertEqual(minBound.rfc3339String, "0000-01-01T00:00:00Z")
        XCTAssertEqual(ACCRFC3339Parser.parseExact(minBound.rfc3339String), minBound)
        let maxBound = try XCTUnwrap(ACCRFC3339Parser.parseExact("9999-12-31T23:59:59.999999999Z"))
        XCTAssertEqual(maxBound.rfc3339String, "9999-12-31T23:59:59.999999999Z")
        XCTAssertEqual(ACCRFC3339Parser.parseExact(maxBound.rfc3339String), maxBound)

        // 0001-01-01T00:00:00.0000000009Z (truncates to 0ns) and 0001-01-01T08:00:00+08:00 MUST be REJECTED!
        for rawZero in [
            "0001-01-01T00:00:00Z",
            "0001-01-01T00:00:00.000000000Z",
            "0001-01-01T00:00:00.0000000009Z",
            "0001-01-01T08:00:00+08:00",
        ] {
            let zeroJSON = #"{"status":"pending","requestId":"\#(reqID.rawValue)","deadline":"\#(rawZero)"}"#
            XCTAssertThrowsError(
                try decoder.decode(AccessResponse.self, from: Data(zeroJSON.utf8)),
                "Raw JSON zero timestamp \(rawZero) must be rejected"
            )
        }
    }

    // MARK: - P1 #7: Network Address, IPv6 Boundaries & NUL Truncation Defense

    func testNetworkAddressParityAndNULTruncationRejection() {
        // Embedded NUL MUST never be truncated by C-string bridging.
        XCTAssertFalse(ACCNetworkValidation.isValidIPv4("127.0.0.1\u{0000}junk"))
        XCTAssertFalse(ACCNetworkValidation.isValidIPv6("::1\u{0000}junk"))
        XCTAssertFalse(ACCNetworkValidation.isValidIPv6("::1\u{0000}junk", allowZone: true))
        XCTAssertFalse(ACCNetworkValidation.isValidAddrPort("[::1\u{0000}junk]:80"))
        XCTAssertFalse(ACCNetworkValidation.isValidAddrPort("127.0.0.1\u{0000}junk:80"))
        XCTAssertFalse(ACCNetworkValidation.isValidHostPort("host\u{0000}junk:80"))
        XCTAssertFalse(ACCNetworkValidation.isValidCIDR("::1\u{0000}/128"))

        // Go `netip.ParseAddrPort` + non-zero port parity (AuthSnapshotPeer.routeEndpoints).
        for ok in ["192.168.1.24:41820", "192.168.1.24:080", "[::1]:80", "[2001:db8::1]:41820", "[fe80::1%en0]:41820", "[::ffff:192.0.2.1]:443"] {
            XCTAssertTrue(ACCNetworkValidation.isValidAddrPort(ok), "isValidAddrPort should accept \(ok)")
        }
        for bad in [
            "192.168.1.24:0", "192.168.1.24:+80", "192.168.1.24:65536", "[192.168.1.24]:80",
            "::1:80", "[fe80::1%]:80", "[00001::1]:80", "[::ffff:192.0.2.01]:80", "[1:::2]:80", "host.example:80",
        ] {
            XCTAssertFalse(ACCNetworkValidation.isValidAddrPort(bad), "isValidAddrPort should reject \(bad)")
        }

        // Go `net.SplitHostPort` + `strconv.Atoi` + Go `strings.TrimSpace` parity (SUBNET_TCP.target).
        for ok in ["host:080", "host:+80", "host:1", "host:65535", "[::1]:080", "10.0.0.5:5432", "\u{200B}:80"] {
            XCTAssertTrue(ACCNetworkValidation.isValidHostPort(ok), "isValidHostPort should accept \(ok)")
        }
        for bad in ["host:0", "host:-1", "host:65536", ":80", "   :80", "\u{00A0}:80", "a:b:80", "[::1]80", "[::1]:80]", "host[1]:80"] {
            XCTAssertFalse(ACCNetworkValidation.isValidHostPort(bad), "isValidHostPort should reject \(bad)")
        }

        // Go `netip.ParsePrefix` parity (CIDR).
        for ok in ["192.168.1.0/24", "0.0.0.0/0", "2001:db8::/32", "::/0", "::1/128"] {
            XCTAssertTrue(ACCNetworkValidation.isValidCIDR(ok), "isValidCIDR should accept \(ok)")
        }
        for bad in ["192.168.1.0/08", "192.168.1.0/33", "fe80::1%en0/64", "2001:db8::/129", "192.168.1.01/24"] {
            XCTAssertFalse(ACCNetworkValidation.isValidCIDR(bad), "isValidCIDR should reject \(bad)")
        }
    }
}
