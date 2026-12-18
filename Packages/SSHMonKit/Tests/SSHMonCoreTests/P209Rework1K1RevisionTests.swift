import Foundation
import XCTest
@testable import SSHMonCore

/// P2-09 返工 1 · K1-1/2: endpoint `credentialRevision` — Swift registry maintenance, wire coding against the Go
/// goldens (`mesh/conn/testdata/contract/p2-09/`, R1-W hand-off `p2-09-r12-rw1-R1W-k1-wire.md`) and declaration on
/// proof-bearing requests only.
final class P209Rework1K1RevisionTests: XCTestCase {
    private static let goldenTargetRevision = "3f2c8a51-9d4e-4b7a-8c1f-2e6d5a9b0c13"

    // MARK: Wire coding (Go goldens)

    func testK1GoldenTargetDecodesAndEncodesEveryEndpointRevision() throws {
        let target = try AirTTYConnectionJSON.makeDecoder().decode(
            AirTTYConnectionTarget.self, from: wireFixture("p2-09/target.credentialRevision.json")
        )
        XCTAssertEqual(target.credentialRevision, Self.goldenTargetRevision)
        XCTAssertEqual(target.jumpChain?.map(\.credentialRevision), [
            "a7e1c9d2-5b3f-4e8a-9d6c-1f0b2a4c6e85", "c4b8e2f1-7a9d-4c3e-b5f6-0d1e2f3a4b57",
        ])
        let encoded = try ContractJSONValue.parse(AirTTYConnectionJSON.makeEncoder().encode(target))
        XCTAssertEqual(encoded, try ContractJSONValue.parse(wireFixture("p2-09/target.credentialRevision.json")))
        XCTAssertEqual(AirTTYSourceRevisions.violations(in: target), [])

        // Unset revisions are omitted (Go `omitempty`), never placeholders.
        let plain = try AirTTYConnectionJSON.makeEncoder().encode(connectionTestTarget)
        XCTAssertFalse(String(decoding: plain, as: UTF8.self).contains("credentialRevision"))
    }

    func testK1BusinessTicketGoldensCarryTheTargetRevision() throws {
        for name in ["ticket.pty.request.json", "ticket.sftp.request.json"] {
            let request = try AirTTYConnectionJSON.makeDecoder().decode(AirTTYTicketRequest.self, from: wireFixture("p2-09/\(name)"))
            XCTAssertEqual(request.target.credentialRevision, Self.goldenTargetRevision, name)
            XCTAssertEqual(AirTTYSourceRevisions.violations(in: request.target), [], name)
        }
    }

    /// The Go reverse goldens: a v1 target revision and a hop without a revision are both violations by the same rule.
    func testK1ReverseGoldensAreViolationsOfTheSameCanonicalRule() throws {
        let invalid = try AirTTYConnectionJSON.makeDecoder().decode(
            AirTTYTicketRequest.self, from: wireFixture("p2-09/ticket.credentialRevision.invalid.request.json")
        )
        XCTAssertNotNil(invalid.target.credentialRevision)
        XCTAssertEqual(AirTTYSourceRevisions.violations(in: invalid.target), ["target"])
        let missingHop = try AirTTYConnectionJSON.makeDecoder().decode(
            AirTTYTicketRequest.self, from: wireFixture("p2-09/ticket.credentialRevision.missingHop.request.json")
        )
        XCTAssertEqual(AirTTYSourceRevisions.violations(in: missingHop.target).count, 1)
        for bad in ["", "3F2C8A51-9D4E-1B7A-8C1F-2E6D5A9B0C13", "{3f2c8a51-9d4e-4b7a-8c1f-2e6d5a9b0c13}",
                    " 3f2c8a51-9d4e-4b7a-8c1f-2e6d5a9b0c13", "3f2c8a51-9d4e-4b7a-cc1f-2e6d5a9b0c13", "not-a-uuid"] {
            XCTAssertFalse(AirTTYSourceRevisions.isCanonical(bad), bad)
        }
        XCTAssertTrue(AirTTYSourceRevisions.isCanonical(Self.goldenTargetRevision))
        XCTAssertTrue(AirTTYSourceRevisions.isCanonical(Self.goldenTargetRevision.uppercased()), "case-insensitive like Go")
    }

    /// Go-resolved ProxyJump hops (`sshconfig:<alias>`) are accepted on decode and never re-declared by Swift.
    func testK1GoResolvedProxyJumpHopsAreAcceptedAndNeverRewritten() throws {
        let goRevision = "0b6f2d4e-8a1c-4f3e-9b7d-5c2a1e0f9d83"
        var plan = try AirTTYConnectionJSON.makeDecoder().decode(AirTTYRoutePlan.self, from: wireFixture("plan.response.json"))
        plan.target.jumpChain = [AirTTYConnectionHop(id: "sshconfig:bastion", host: "bastion", username: "ops",
                                                     credentialRevision: goRevision)]
        let decoded = try AirTTYConnectionJSON.makeDecoder().decode(
            AirTTYRoutePlan.self, from: AirTTYConnectionJSON.makeEncoder().encode(plan)
        )
        XCTAssertEqual(decoded.target.jumpChain?.first?.credentialRevision, goRevision)

        let snapshot = AirTTYAuthSnapshot.standalone(for: decoded.target)
        XCTAssertNil(snapshot.revisions.hops["sshconfig:bastion"], "Swift must not issue a revision for a Go-resolved hop")
        let declared = snapshot.revisions.declare(decoded.target)
        XCTAssertEqual(declared.jumpChain?.first?.credentialRevision, goRevision, "a Go-resolved hop is never rewritten")
        XCTAssertTrue(AirTTYSourceRevisions.isCanonical(declared.credentialRevision))
    }

    // MARK: Registry maintenance (K1-2 change table)

    private struct Fixture {
        var server = ServerDefinition(name: "db", host: "10.0.0.20", username: "ops", authentication: .password,
                                      usesSSHConfig: false)
        var sibling = ServerDefinition(name: "cache", host: "10.0.0.21", username: "ops", authentication: .password,
                                       usesSSHConfig: false)
        var jump = SSHJumpChannel(name: "bastion", host: "bastion.example", username: "jumper")

        init() {
            server.jumpChannelID = jump.id
            sibling.jumpChannelID = jump.id
        }

        func target(_ server: ServerDefinition) throws -> AirTTYConnectionTarget {
            try server.sshConfiguration(jumpChain: [jump]).connectionTarget { _ in AirTTYTargetIdentityMetadata() }
        }
    }

    private func revisions(_ registry: AirTTYCredentialBindingRegistry, _ target: AirTTYConnectionTarget) -> (String?, String?) {
        let snapshot = registry.snapshot(for: target)
        XCTAssertTrue(registry.isCurrent(snapshot, target: target))
        return (snapshot.revisions.target, target.jumpChain?.first.flatMap { snapshot.revisions.hops[$0.id] })
    }

    func testColdSnapshotUsesPersistedImmutableEndpointRevisions() throws {
        var fixture = Fixture()
        fixture.server.credentialRevision = UUID().uuidString.lowercased()
        fixture.jump.credentialRevision = UUID().uuidString.lowercased()
        for _ in 0..<2 {
            let registry = AirTTYCredentialBindingRegistry()
            registry.syncSnapshot(servers: [fixture.server], jumps: [fixture.jump])
            let values = revisions(registry, try fixture.target(fixture.server))
            XCTAssertEqual(values.0, fixture.server.credentialRevision)
            XCTAssertEqual(values.1, fixture.jump.credentialRevision)
        }
    }

    func testK1RegistryRevisionsAreStableAndFollowTheChangeTable() throws {
        var fixture = Fixture()
        let registry = AirTTYCredentialBindingRegistry()
        registry.syncSnapshot(servers: [fixture.server, fixture.sibling], jumps: [fixture.jump])
        let base = revisions(registry, try fixture.target(fixture.server))
        XCTAssertTrue(AirTTYSourceRevisions.isCanonical(base.0) && AirTTYSourceRevisions.isCanonical(base.1), "\(base)")
        XCTAssertEqual(base.0, base.0?.lowercased())
        XCTAssertTrue(revisions(registry, try fixture.target(fixture.server)) == base, "stable across connectionTarget()")

        // Shared jump: the same jump record has one revision for every target referencing it.
        XCTAssertEqual(revisions(registry, try fixture.target(fixture.sibling)).1, base.1)
        XCTAssertNotEqual(revisions(registry, try fixture.target(fixture.sibling)).0, base.0, "records never share a revision")

        // Display name only: no change.
        fixture.server.name = "db-renamed"
        registry.syncSnapshot(servers: [fixture.server, fixture.sibling], jumps: [fixture.jump])
        XCTAssertTrue(revisions(registry, try fixture.target(fixture.server)) == base, "display name must not rotate")

        // Material revision (password updated / cleared, key replaced): the record's revision rotates, the hop's not.
        fixture.server.credentialRevision = UUID().uuidString.lowercased()
        registry.syncSnapshot(servers: [fixture.server, fixture.sibling], jumps: [fixture.jump])
        let material = revisions(registry, try fixture.target(fixture.server))
        XCTAssertNotEqual(material.0, base.0)
        XCTAssertEqual(material.1, base.1)

        // Authentication source / policy change.
        fixture.server.authentication = .privateKey
        registry.syncSnapshot(servers: [fixture.server, fixture.sibling], jumps: [fixture.jump])
        let policy = revisions(registry, try fixture.target(fixture.server))
        XCTAssertNotEqual(policy.0, material.0)

        // Identity profile A → B.
        fixture.server.identityID = UUID()
        registry.syncSnapshot(servers: [fixture.server, fixture.sibling], jumps: [fixture.jump])
        let profile = revisions(registry, try fixture.target(fixture.server))
        XCTAssertNotEqual(profile.0, policy.0)

        // Jump material change: the jump's revision rotates for every dependent target.
        fixture.jump.credentialRevision = UUID().uuidString.lowercased()
        registry.syncSnapshot(servers: [fixture.server, fixture.sibling], jumps: [fixture.jump])
        let jumpEdit = revisions(registry, try fixture.target(fixture.server))
        XCTAssertNotEqual(jumpEdit.1, base.1)
        XCTAssertEqual(revisions(registry, try fixture.target(fixture.sibling)).1, jumpEdit.1)
        XCTAssertEqual(jumpEdit.0, profile.0, "a jump edit does not rotate the target record's own revision")
    }

    func testK1TemporaryActionsEachGetTheirOwnRevisionStableAcrossBusinesses() throws {
        let fixture = Fixture()
        let registry = AirTTYCredentialBindingRegistry()
        registry.syncSnapshot(servers: [], jumps: [fixture.jump])
        var unsaved = ServerDefinition(host: "10.9.9.9", username: "ops", usesSSHConfig: false)
        unsaved.jumpChannelID = fixture.jump.id
        var quick = try fixture.target(unsaved)
        quick.credentialRef = nil
        let saved = registry.snapshot(for: quick)
        let first = AirTTYQuickConnectCredentialSource(target: quick, oneTimeTarget: nil,
                                                       jumpSource: AirTTYBoundCredentialSource(snapshot: saved, registry: registry) { _, _, _ in nil })
        let second = AirTTYQuickConnectCredentialSource(target: quick, oneTimeTarget: nil)
        XCTAssertTrue(AirTTYSourceRevisions.isCanonical(first.snapshot.revisions.target))
        XCTAssertNotEqual(first.snapshot.revisions.target, second.snapshot.revisions.target, "each QuickConnect action rotates")
        XCTAssertEqual(first.snapshot.revisions, first.snapshot.revisions, "one action keeps its revision across businesses")
        let hopID = try XCTUnwrap(quick.jumpChain?.first?.id)
        XCTAssertEqual(first.snapshot.revisions.hops[hopID], saved.revisions.hops[hopID], "a saved jump keeps its registry revision")
        XCTAssertTrue(AirTTYSourceRevisions.isCanonical(second.snapshot.revisions.hops[hopID]))
    }

    // MARK: Declaration on the wire

    func testK1SSHRequestsDeclareSnapshotRevisionsWhilePlanDoesNot() async throws {
        let fixture = Fixture()
        let registry = AirTTYCredentialBindingRegistry()
        registry.syncSnapshot(servers: [fixture.server], jumps: [fixture.jump])
        let target = try fixture.target(fixture.server)
        let snapshot = registry.snapshot(for: target)
        let source = AirTTYBoundCredentialSource(snapshot: snapshot, registry: registry) { _, _, _ in
            XCTFail("Declaring revisions must not read any endpoint material")
            return nil
        }
        let server = ConnectionSocketScript()
        await server.enqueue(scriptEvents, .stream(epoch: "revisions", try AttachmentWireFixture.sseSnapshot(epoch: "revisions")))
        let client = ConnectionClient(transport: server)
        let context = AirTTYConnectionRequestContext(source: .foreground)
        await server.enqueue("POST /v1/conn/plan", .response(body: try wireFixture("plan.response.json")))
        await server.enqueue(r2TestRoute, try r2TestReply())
        await server.enqueue("POST /v1/conn/deploy-key", .response(body: try wireFixture("deploy-key.response.json")))

        _ = try await client.plan(target)
        _ = try await client.maintenance.test(target, interactive: false, credentialSource: source, requestContext: context)
        _ = try await client.maintenance.deployKey(target, publicKey: "ssh-ed25519 AAAA", interactive: false,
                                                   credentialSource: source, requestContext: context)

        let plan = try await server.request("POST /v1/conn/plan")
        XCTAssertFalse(String(decoding: plan.body, as: UTF8.self).contains("credentialRevision"), "plan carries no revision")
        let hopID = try XCTUnwrap(target.jumpChain?.first?.id)
        for route in [r2TestRoute, "POST /v1/conn/deploy-key"] {
            let sent = try await server.request(route)
            XCTAssertNotNil(sent.headers["airtty-instance"], route)
            let object = try XCTUnwrap(JSONSerialization.jsonObject(with: sent.body) as? [String: Any])
            XCTAssertNotNil(object["requestId"], route)
            XCTAssertNil(object["credentials"], route)
            let body = try AirTTYConnectionJSON.makeDecoder().decode(DeclaredTarget.self, from: sent.body).target
            XCTAssertEqual(body.credentialRevision, snapshot.revisions.target, route)
            XCTAssertNotNil(body.credentialRevision, route)
            XCTAssertEqual(body.jumpChain?.first?.credentialRevision, snapshot.revisions.hops[hopID], route)
            XCTAssertEqual(AirTTYSourceRevisions.violations(in: body), [], route)
        }
        await server.stop()
    }

    private struct DeclaredTarget: Decodable {
        let target: AirTTYConnectionTarget
    }
}
