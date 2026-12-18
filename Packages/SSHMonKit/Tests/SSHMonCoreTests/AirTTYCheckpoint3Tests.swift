import Foundation
import XCTest
@testable import SSHMonCore

final class AirTTYCheckpoint3Tests: XCTestCase {
    func testHostSSHAndFullChain() throws {
        let registry = AirTTYCredentialBindingRegistry()
        let outer = SSHJumpChannel(name: "outer", host: "outer.example", username: "jump")
        var leaf = SSHJumpChannel(name: "inner", host: "inner.example", username: "jump")
        leaf.parentJumpChannelID = outer.id
        var server = ServerDefinition(host: "target", username: "ops", usesSSHConfig: false)
        server.peerNodeID = "node"
        server.peerRouteMode = .hostSSH
        server.jumpChannelID = leaf.id
        registry.syncSnapshot(servers: [server], jumps: [outer, leaf])
        let target = try server.sshConfiguration(jumpChain: [outer, leaf]).connectionTarget { _ in .init() }
        func valid(_ t: AirTTYConnectionTarget) -> Bool { registry.isCurrent(registry.snapshot(for: t), target: t) }
        XCTAssertTrue(valid(target))
        var changed = target
        changed.host = "other"
        XCTAssertFalse(valid(changed))
        changed = target
        changed.jumpChain?.removeFirst()
        XCTAssertFalse(valid(changed))
        changed = target
        changed.jumpChain?[0].authMethod = "invalid"
        XCTAssertFalse(valid(changed))
        changed = target
        changed.authMethod = "invalid"
        XCTAssertFalse(valid(changed))
        XCTAssertThrowsError(try server.sshConfiguration(jumpChain: []).connectionTarget { _ in .init() })
        server.jumpChannelID = nil
        registry.syncSnapshot(servers: [server], jumps: [])
        let direct = try server.sshConfiguration().connectionTarget { _ in .init() }
        XCTAssertTrue(valid(direct))
        changed = direct
        changed.host = "other"
        XCTAssertFalse(valid(changed))
        changed = direct
        changed.identityFiles = ["/unexpected"]
        XCTAssertFalse(valid(changed))
    }

    func testNoBackgroundRetryWithoutSilentMaterial() async throws {
        try await withAttachmentServer { server in
            let epoch = "auth-required"
            await server.enqueue(scriptEvents, .stream(epoch: epoch, try AttachmentWireFixture.sseSnapshot(epoch: epoch)))
            await server.enqueue(r2TestRoute, .response(status: "403 Forbidden",
                body: try wireFixture("p2-09/error.authRequired.credentialsRequired.json")))
            let client = ConnectionClient(transport: server)
            let source = P209R2CountingSource(credentials: nil)
            do {
                _ = try await client.maintenance.test(connectionTestTarget, interactive: false,
                    credentialSource: source, requestContext: .init(source: .background))
                XCTFail("Unexpected success")
            } catch let error as AirTTYConnError {
                XCTAssertEqual(error.authRequiredReason, .credentialsRequired)
            }
            let attempts = await server.requestCount(r2TestRoute)
            XCTAssertEqual(attempts, 1)
            XCTAssertEqual(source.readCount, 0)
        }
    }
}
