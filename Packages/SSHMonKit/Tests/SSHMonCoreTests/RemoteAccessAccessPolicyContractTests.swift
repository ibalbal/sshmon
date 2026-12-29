import Foundation
import XCTest
@testable import SSHMonCore

/// Capabilities, policy intersection, `ACCESS_REQUEST`/`ACCESS_RESPONSE`, `AuthSnapshot`,
/// egress decision, `ConnScopeKey`, privacy, and transport wire contract tests (`ACC-00-G`).
final class RemoteAccessAccessPolicyContractTests: XCTestCase {
    private let decoder = AirTTYConnectionJSON.makeDecoder()
    private let encoder = AirTTYConnectionJSON.makeEncoder(sortedKeys: true)

    private func makeLocalHostID() throws -> LocalHostID {
        try LocalHostID(validating: "lh-550e8400-e29b-41d4-a716-446655440000")
    }
    private func makeServerFP() throws -> SHA256Fingerprint {
        try SHA256Fingerprint(validating: "sha256:0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef")
    }
    private func makeHostNodeID() throws -> NodeID {
        try NodeID(validating: "nd-8f91a2b3c4d5e6f708192a3b4c5d6e7f")
    }
    private func makeHostOnlineID() throws -> OnlineSessionID {
        try OnlineSessionID(validating: "os-3e8a00112233445566778899aabbccdd")
    }
    private func makeGuestOnlineID() throws -> OnlineSessionID {
        try OnlineSessionID(validating: "os-9a2f00112233445566778899aabbccdd")
    }
    private func makeAccessID() throws -> AccessID {
        try AccessID(validating: "ax-3e8a00112233445566778899aabbccdd")
    }
    private func makeRequestID() throws -> RequestID {
        try RequestID(validating: "ar-550e8400-e29b-41d4-a716-446655440001")
    }
    private func makeGrantID() throws -> GrantID {
        try GrantID(validating: "gr-550e8400-e29b-41d4-a716-446655440099")
    }

    // MARK: - Capabilities, Policy Intersection & AccessRequest/Response

    func testCapabilitiesExpansionPolicyAndAccessRequests() throws {
        let testRequestID = try makeRequestID()
        let testGuestOnlineID = try makeGuestOnlineID()
        let testHostOnlineID = try makeHostOnlineID()
        let testAccessID = try makeAccessID()
        let testGrantID = try makeGrantID()

        XCTAssertEqual(RemoteCapability.allCases.count, 9)
        XCTAssertFalse(RemoteCapability.metricsLive.allowsAsk)
        XCTAssertThrowsError(try CapabilityDecision.ask.validate(for: .metricsLive))
        XCTAssertEqual(try RemoteCapability.expand([.terminalOperate]), [.terminalObserve, .terminalOperate])
        XCTAssertEqual(try RemoteCapability.expand([.terminalManage]), [.terminalManage])

        // DENY > ASK > ALLOW: observe=deny + operate=allow MUST evaluate to .deny (§2.2).
        let policy = CapabilityPolicy(decisions: [
            .terminalObserve: .deny,
            .terminalOperate: .allow,
            .filesSFTP: .ask,
            .metricsLive: .allow,
        ])
        XCTAssertEqual(try policy.evaluate(requested: [.terminalOperate]), .deny)
        XCTAssertEqual(try policy.evaluate(requested: [.filesSFTP]), .ask)
        XCTAssertEqual(try policy.evaluate(requested: [.filesSFTP], alwaysAllowed: [.filesSFTP]), .allow)
        XCTAssertEqual(try policy.evaluate(requested: [.filesSFTP], requireConfirmEachTime: true, alwaysAllowed: [.filesSFTP]), .ask)

        let singleReq = AccessRequest(
            action: .request,
            requestID: testRequestID,
            peerOnlineSessionID: testGuestOnlineID,
            subject: AccessSubject(kind: .shareGrant, grantID: testGrantID),
            resource: AccessResource(kind: .terminalSession, sessionID: "mpty-ep7-1", expectedShellGeneration: 3),
            capabilities: [.terminalObserve],
            targets: AccessTargets(ports: [], cidrs: [])
        )
        XCTAssertNoThrow(try singleReq.validate())

        var badSingleCap = singleReq
        badSingleCap.capabilities = [.terminalManage]
        XCTAssertThrowsError(try badSingleCap.validate())

        var hostReq = AccessRequest(
            action: .request,
            requestID: testRequestID,
            peerOnlineSessionID: testGuestOnlineID,
            subject: AccessSubject(kind: .ownDevice),
            resource: AccessResource(kind: .host),
            capabilities: [.portForward]
        )
        XCTAssertThrowsError(try hostReq.validate())
        hostReq.targets = AccessTargets(ports: [8080], cidrs: [])
        XCTAssertNoThrow(try hostReq.validate())
        hostReq.capabilities = [.lanAccess]
        XCTAssertThrowsError(try hostReq.validate())
        hostReq.targets?.cidrs = ["192.168.1.0/24"]
        XCTAssertNoThrow(try hostReq.validate())
        hostReq.targets?.cidrs = ["192.168.1.0/33"]
        XCTAssertThrowsError(try hostReq.validate())

        let leaseExp = try ACCTimestamp(validatingWholeSeconds: 1_798_279_320)
        let allowed = AccessResponse(
            status: .allowed,
            requestID: testRequestID,
            accessID: testAccessID,
            hostOnlineSessionID: testHostOnlineID,
            grantedCapabilities: [.terminalObserve],
            visibleFromOffset: 0,
            leaseExpiresAt: leaseExp
        )
        XCTAssertNoThrow(try allowed.validate())
        let allowedJSON = String(decoding: try encoder.encode(allowed), as: UTF8.self)
        XCTAssertTrue(allowedJSON.contains(#""visibleFromOffset":0"#))

        let validPeerUpgrade = AccessResponse(
            status: .denied,
            requestID: testRequestID,
            errorCode: .upgradeRequired,
            error: "upgrade peer",
            upgrade: AirTTYUpgrade(target: .peerNetd, requiredVersion: "2.0")
        )
        XCTAssertNoThrow(try validPeerUpgrade.validate())
        for wrongTarget: AirTTYUpgrade.Target in [.app, .localNetd, .server] {
            let badUpgrade = AccessResponse(
                status: .denied,
                requestID: testRequestID,
                errorCode: .upgradeRequired,
                error: "wrong direction",
                upgrade: AirTTYUpgrade(target: wrongTarget, requiredVersion: "2.0")
            )
            XCTAssertThrowsError(try badUpgrade.validate(), "Peer AccessResponse must reject \(wrongTarget)")
        }
    }

    // MARK: - AuthSnapshot Viewer & Strict JSON Negative Matrix

    func testAuthSnapshotViewerAndStrictJSONNegatives() throws {
        let rawSnap = try ConnectionContractHarness.loadContractFixture(named: "acc/auth-snapshot.json")
        let snap = try decoder.decode(AuthSnapshot.self, from: rawSnap)
        let ownerPrincipal = snap.peers[1].principal
        let stdViewer = AuthSnapshotViewer(principal: ownerPrincipal, privacyMode: .standard)
        XCTAssertNoThrow(try snap.validate(for: stdViewer))

        var multiGrant = snap
        var secondGrant = snap.grants[0]
        secondGrant.grantID = try GrantID(validating: "gr-550e8400-e29b-41d4-a716-446655440098")
        multiGrant.grants = [snap.grants[0], secondGrant]
        XCTAssertNoThrow(try multiGrant.validate(for: stdViewer))
        multiGrant.grants[1].crossAccountRelayOnly = false
        XCTAssertThrowsError(try multiGrant.validate(for: stdViewer))

        var leakedRelay = snap
        leakedRelay.peers[1].privacyMode = .relayOnly
        XCTAssertThrowsError(try leakedRelay.validate())

        var badOffline = snap
        badOffline.peers[1].online = false
        XCTAssertThrowsError(try badOffline.validate())

        var badPort = snap
        badPort.peers[1].routeEndpoints = ["192.168.1.24:0"]
        XCTAssertThrowsError(try badPort.validate())

        let mutations: [(String, (inout [String: Any]) -> Void)] = [
            ("missingPrivacyRevision", { dict in
                var peers = dict["peers"] as? [[String: Any]] ?? []
                peers[0].removeValue(forKey: "privacyRevision")
                dict["peers"] = peers
            }),
            ("zeroPrivacyRevision", { dict in
                var peers = dict["peers"] as? [[String: Any]] ?? []
                peers[0]["privacyRevision"] = 0
                dict["peers"] = peers
            }),
            ("nullRouteEndpoints", { dict in
                var peers = dict["peers"] as? [[String: Any]] ?? []
                peers[0]["routeEndpoints"] = NSNull()
                dict["peers"] = peers
            }),
            ("missingGrantExpiresAt", { dict in
                var grants = dict["grants"] as? [[String: Any]] ?? []
                grants[0].removeValue(forKey: "grantExpiresAt")
                dict["grants"] = grants
            }),
            ("nullGrantExpiresAt", { dict in
                var grants = dict["grants"] as? [[String: Any]] ?? []
                grants[0]["grantExpiresAt"] = NSNull()
                dict["grants"] = grants
            }),
            ("missingRelayOnlyFlag", { dict in
                var grants = dict["grants"] as? [[String: Any]] ?? []
                grants[0].removeValue(forKey: "crossAccountRelayOnly")
                dict["grants"] = grants
            }),
        ]
        for (label, mutate) in mutations {
            var obj = try XCTUnwrap(try JSONSerialization.jsonObject(with: rawSnap) as? [String: Any])
            mutate(&obj)
            let badData = try JSONSerialization.data(withJSONObject: obj)
            XCTAssertThrowsError(try decoder.decode(AuthSnapshot.self, from: badData), "Expected AuthSnapshot failure for \(label)")
        }
    }

    // MARK: - Egress, ConnScopeKey, Privacy & Transport Types

    func testEgressScopePrivacyAndTransportWireTypes() throws {
        let testLocalHostID = try makeLocalHostID()
        let testServerFP = try makeServerFP()
        let testHostNodeID = try makeHostNodeID()
        let testHostOnlineID = try makeHostOnlineID()
        let userID = try ImmutableUserID(validating: "usr-1")

        let sshDecision = DialEgressDecision(mode: .bypassStrict, allowCoordinatorSTUN: true, canonicalHostKey: "srv-prod-01")
        XCTAssertNoThrow(try sshDecision.validate(for: .directSSH))
        XCTAssertThrowsError(try sshDecision.validate(for: .meshPeer))
        let meshDecision = DialEgressDecision(mode: .directOS, allowCoordinatorSTUN: true)
        XCTAssertNoThrow(try meshDecision.validate(for: .meshPeer))
        XCTAssertThrowsError(try meshDecision.validate(for: .directSSH))

        let principal = MeshPrincipal(serverFingerprint: testServerFP, userID: userID)
        let localKey = ConnScopeKey.local(localHostID: testLocalHostID)
        let meshKey = ConnScopeKey.mesh(localHostID: testLocalHostID, principal: principal, onlineSessionID: testHostOnlineID)
        let scopeMap: [ConnScopeKey: String] = [localKey: "local", meshKey: "mesh"]
        XCTAssertEqual(scopeMap.count, 2)
        XCTAssertThrowsError(try ConnScopeKey(kind: .local, localHostID: testLocalHostID, userID: userID).validate())
        XCTAssertThrowsError(try ConnScopeKey(kind: .mesh, localHostID: testLocalHostID).validate())

        XCTAssertNoThrow(try PrivacyModeUpdateRequest(privacyMode: .relayOnly, privacyRevision: 1).validate())
        XCTAssertThrowsError(try PrivacyModeUpdateRequest(privacyMode: .relayOnly, privacyRevision: 0).validate())
        let wake = RelayWakeSignal(targetNodeID: testHostNodeID, onlineSessionID: testHostOnlineID)
        XCTAssertEqual(try decoder.decode(RelayWakeSignal.self, from: try encoder.encode(wake)), wake)

        let peerHello = PeerHello(protocol: .local, instanceID: "epoch-1")
        XCTAssertNoThrow(try peerHello.validate())
        XCTAssertEqual(try decoder.decode(PeerHello.self, from: try encoder.encode(peerHello)), peerHello)

        let ping = PingDiag(clientTime: 1_000, serverTime: 1_005)
        XCTAssertEqual(try decoder.decode(PingDiag.self, from: try encoder.encode(ping)), ping)
    }
}
