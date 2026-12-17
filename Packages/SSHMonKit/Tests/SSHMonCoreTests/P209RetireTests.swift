import Foundation
import XCTest
import SSHMonTestSupport
@testable import SSHMonCore

final class P209RetireTests: XCTestCase, @unchecked Sendable {
    private func identity(_ fingerprint: String) -> [AirTTYExternalKeySpec] {
        [.init(keyRef: "se://same", publicKey: "ssh-ed25519 key", certificateFingerprint: fingerprint)]
    }

    func testObservationOrderDoesNotChangeTargetOrHopIdentity() throws {
        let jump = SSHJumpChannel(host: "relay", username: "ops")
        var record = ServerDefinition(host: "build-box", username: "ops", usesSSHConfig: false)
        record.jumpChannelID = jump.id
        let configuration = record.sshConfiguration(jumpChain: [jump])
        let first = try configuration.connectionTarget { _ in .init() }
        var second = try configuration.connectionTarget { _ in .init() }
        XCTAssertGreaterThan(second.observedSeq, first.observedSeq)
        XCTAssertEqual(Set([first, second]).count, 1)
        XCTAssertEqual(Set([try XCTUnwrap(first.jumpChain?.first), try XCTUnwrap(second.jumpChain?.first)]).count, 1)
        let json = try AirTTYConnectionJSON.makeEncoder().encode(second)
        XCTAssertFalse(String(decoding: json, as: UTF8.self).contains("observedSeq"))
        second.jumpChain?[0].externalKeys = identity("C2")
        XCTAssertNotEqual(first, second)
    }

    func testReissuedCertificateRejectsOldBusinessAndRetiresOnlyPreviousDeclaration() async throws {
        let record = ServerDefinition(host: "build-box", username: "ops", usesSSHConfig: false)
        let registry = AirTTYCredentialBindingRegistry()
        registry.syncSnapshot(servers: [record], jumps: [])
        var target = try record.sshConfiguration().connectionTarget { _ in AirTTYTargetIdentityMetadata() }
        target.externalKeys = identity("C1")
        let first = registry.snapshot(for: target)
        let source = AirTTYBoundCredentialSource(snapshot: first, registry: registry) { _, _, _ in nil }
        let previous = target
        target.externalKeys = identity("C2")
        let current = target

        let socket = ConnectionSocketScript()
        try await withSocketScriptCleanup(server: socket, gates: []) { cleanup in
            let path = "POST /v1/conn/servers/\(current.serverID)/retire"
            await socket.enqueue(scriptEvents, .stream(epoch: "retire", try AttachmentWireFixture.sseSnapshot(epoch: "retire")))
            await socket.enqueue(path, .response(status: "204 No Content"))
            let client = ConnectionClient(transport: socket)
            let observer = client.bindCredentialRegistry(registry)
            cleanup { registry.removeRetirementObserver(observer); await client.events.stop() }
            let second = registry.snapshot(for: current)
            XCTAssertTrue(registry.isCurrent(second, target: current))
            XCTAssertEqual(second.configVersion, registry.snapshot(for: current).configVersion)
            XCTAssertFalse(source.isCurrent(for: previous))
            let operation = AirTTYProviderOperation(target: previous, source: source, enabled: true)
            XCTAssertThrowsError(try operation.writeGate())
            _ = registry.readVerifiedCredentials(binding: first.binding, target: previous) { _ -> Bool? in
                XCTFail("Retired declaration read credentials")
                return true
            }
            let request = try await socket.request(path, timeout: .seconds(3))
            let posted = try JSONDecoder().decode(AirTTYConnectionTarget.self, from: request.body)
            XCTAssertEqual(posted.externalKeys, current.externalKeys)
            XCTAssertEqual(posted.credentialRevision, second.revisions.target)
            let late = registry.snapshot(for: previous)
            XCTAssertFalse(registry.isCurrent(late, target: previous))
            XCTAssertTrue(registry.isCurrent(second, target: current))
            let fields = try XCTUnwrap(JSONSerialization.jsonObject(with: request.body) as? [String: Any])
            XCTAssertEqual(fields["publishSeq"] as? UInt64, second.publishSeq)
            XCTAssertGreaterThan(second.publishSeq, first.publishSeq)
        }
    }

    func testLateFirstObservationCannotPublishAfterNewerTarget() throws {
        let record = ServerDefinition(host: "build-box", username: "ops", usesSSHConfig: false)
        let registry = AirTTYCredentialBindingRegistry()
        registry.syncSnapshot(servers: [record], jumps: [])
        var delayed = try record.sshConfiguration().connectionTarget { _ in .init() }
        delayed.externalKeys = identity("C1")
        var live = delayed
        live.externalKeys = identity("C2")
        let snapshot = registry.snapshot(for: live)
        let old = AirTTYAuthSnapshot(binding: snapshot.binding, configVersion: snapshot.configVersion,
                                    revisions: snapshot.revisions, publishSeq: snapshot.publishSeq - 1)
        XCTAssertFalse(registry.isCurrent(old, target: live))
        let stale = registry.snapshot(for: delayed)
        XCTAssertFalse(registry.isCurrent(stale, target: delayed))
        XCTAssertEqual(registry.snapshot(for: live), snapshot)
    }

    func testRestartSkipsPreviouslyReservedSequences() throws {
        let suite = "P209RetireTests.\(UUID())"
        let storage = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { storage.removePersistentDomain(forName: suite) }
        let process = AirTTYPublicationSequence(defaults: storage)
        let last = (0...4096).map { _ in process.next() }.last!
        let restarted = AirTTYPublicationSequence(defaults: try XCTUnwrap(UserDefaults(suiteName: suite)))
        XCTAssertGreaterThan(restarted.next(), last)
    }

    func testEditedJumpPublishesBothRecordIDsWithoutWaitingForNewBusiness() async throws {
        let registry = AirTTYCredentialBindingRegistry()
        var jump = SSHJumpChannel(name: "bastion", host: "old", username: "ops")
        registry.syncSnapshot(servers: [], jumps: [jump])
        jump.host = "new"
        jump.credentialRevision = AirTTYSourceRevisions.generate()
        let target = try jump.configuration().connectionTarget { _ in AirTTYTargetIdentityMetadata() }
        registry.setRetirementTargetResolver { _ in target }
        let updated = jump
        let socket = ConnectionSocketScript()
        try await withSocketScriptCleanup(server: socket, gates: []) { cleanup in
            let ids = [target.serverID, updated.id.uuidString.lowercased()]
            func path(_ id: String) -> String { "POST /v1/conn/servers/\(AirTTYConnectionHTTP.segment(id))/retire" }
            await socket.enqueue(scriptEvents, .stream(epoch: "edited", try AttachmentWireFixture.sseSnapshot(epoch: "edited")))
            for id in ids { await socket.enqueue(path(id), .response(status: "204 No Content")) }
            let client = ConnectionClient(transport: socket)
            let observer = client.bindCredentialRegistry(registry)
            cleanup { registry.removeRetirementObserver(observer); await client.events.stop() }
            registry.syncSnapshot(servers: [], jumps: [updated])
            for id in ids {
                let request = try await socket.request(path(id), timeout: .seconds(3))
                let posted = try JSONDecoder().decode(AirTTYConnectionTarget.self, from: request.body)
                XCTAssertEqual(posted.serverID, id)
                XCTAssertEqual(posted.host, "new")
                XCTAssertEqual(posted.credentialRevision, updated.credentialRevision)
            }
        }
    }

    func testObservedTransitCertificateChangeRetiresTransitRecord() async throws {
        let registry = AirTTYCredentialBindingRegistry()
        let jump = SSHJumpChannel(name: "bastion", host: "jump", username: "ops")
        var server = ServerDefinition(host: "app", username: "ops")
        server.jumpChannelID = jump.id
        registry.syncSnapshot(servers: [server], jumps: [jump])
        let keys = identity("C2")
        var transit = try jump.configuration().connectionTarget { _ in AirTTYTargetIdentityMetadata() }
        transit.externalKeys = keys
        registry.setRetirementTargetResolver { [transit] _ in transit }
        var target = try server.sshConfiguration(jumpChain: [jump]).connectionTarget { _ in AirTTYTargetIdentityMetadata() }
        target.jumpChain?[0].externalKeys = identity("C1")
        _ = registry.snapshot(for: target)
        target.jumpChain?[0].externalKeys = keys
        let updated = target
        let socket = ConnectionSocketScript()
        let ids = [target.serverID, transit.serverID, jump.id.uuidString.lowercased()]
        try await withSocketScriptCleanup(server: socket, gates: []) { cleanup in
            func path(_ id: String) -> String { "POST /v1/conn/servers/\(AirTTYConnectionHTTP.segment(id))/retire" }
            await socket.enqueue(scriptEvents, .stream(epoch: "edited", try AttachmentWireFixture.sseSnapshot(epoch: "edited")))
            for id in ids { await socket.enqueue(path(id), .response(status: "204 No Content")) }
            let client = ConnectionClient(transport: socket)
            let observer = client.bindCredentialRegistry(registry)
            cleanup { registry.removeRetirementObserver(observer); await client.events.stop() }
            let live = registry.snapshot(for: updated)
            let request = try await socket.request(path(ids[2]), timeout: .seconds(3))
            let posted = try JSONDecoder().decode(AirTTYConnectionTarget.self, from: request.body)
            XCTAssertEqual(posted.externalKeys, keys)
            XCTAssertEqual(posted.credentialRevision, live.revisions.hops[ids[2]])
        }
    }

    func testReissuedTransitCertificateRetiresEveryDependentSnapshot() throws {
        let jump = SSHJumpChannel(name: "bastion", host: "bastion", username: "ops")
        var a = ServerDefinition(host: "a", username: "ops")
        var b = ServerDefinition(host: "b", username: "ops")
        a.jumpChannelID = jump.id
        b.jumpChannelID = jump.id
        let registry = AirTTYCredentialBindingRegistry()
        registry.syncSnapshot(servers: [a, b], jumps: [jump])
        func makeTarget(_ server: ServerDefinition, _ certificate: String) throws -> AirTTYConnectionTarget {
            var target = try server.sshConfiguration(jumpChain: [jump]).connectionTarget { _ in AirTTYTargetIdentityMetadata() }
            target.jumpChain?[0].externalKeys = identity(certificate)
            return target
        }
        let one = try makeTarget(a, "C1"), two = try makeTarget(b, "C1")
        let first = registry.snapshot(for: one), sibling = registry.snapshot(for: two)
        let replacement = try makeTarget(a, "C2")
        let live = registry.snapshot(for: replacement)
        XCTAssertTrue(registry.isCurrent(live, target: replacement))
        XCTAssertFalse(registry.isCurrent(first, target: one))
        XCTAssertFalse(registry.isCurrent(sibling, target: two))
        let late = registry.snapshot(for: two)
        XCTAssertFalse(registry.isCurrent(late, target: two))
        XCTAssertTrue(registry.isCurrent(live, target: replacement))
    }
}
