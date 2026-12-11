import Foundation
import XCTest
@testable import SSHMonCore

final class SSHConfigIncludeAndMultiHopTests: XCTestCase {
    func testRecursiveIncludeGlobsHostScopedIncludesForwardsCertsAndProxyJumpSynthesis() throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("sshcfg-\(UUID().uuidString)", isDirectory: true)
        let sshDir = tmp.appendingPathComponent(".ssh", isDirectory: true)
        let confD = sshDir.appendingPathComponent("config.d", isDirectory: true)
        let orbDir = tmp.appendingPathComponent(".orbstack/ssh", isDirectory: true)
        try FileManager.default.createDirectory(at: confD, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: orbDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let orbConfig = """
        Host orb-vm
            HostName 127.0.0.1
            Port 32222
            User dev
            IdentityAgent ~/.orbstack/run/ssh-agent.sock
        """
        try orbConfig.write(to: orbDir.appendingPathComponent("config"), atomically: true, encoding: .utf8)

        let corpFragment = """
        Host bastion-edge
            HostName 203.0.113.10
            Port 2200
            User edgeops
            IdentityFile ~/.ssh/id_edge_ed25519

        Host bastion-core
            HostName 10.10.0.5
            User coreops
            ProxyJump bastion-edge
            IdentityFile ~/.ssh/id_core_ed25519
            CertificateFile ~/.ssh/id_core_ed25519-cert.pub

        Host prod-db
            HostName 10.20.99.8
            Port 2222
            User postgres
            ProxyJump bastion-core
            IdentityFile ~/.ssh/id_db_primary
            IdentityFile ~/.ssh/id_db_backup
            CertificateFile ~/.ssh/id_db_primary-cert.pub
            IdentityAgent "~/Library/Group Containers/2BUA8C4S2C.com.1password/t/agent.sock"
            LocalForward 127.0.0.1:15432 10.20.99.8:5432
            LocalForward /tmp/local-docker.sock /var/run/docker.sock
            RemoteForward /tmp/remote-gpg.sock /Users/alice/.gnupg/S.gpg-agent
            DynamicForward 1080
        """
        try corpFragment.write(to: confD.appendingPathComponent("10-corp.conf"), atomically: true, encoding: .utf8)

        let scopedFragment = """
        Port 2299
        """
        try scopedFragment.write(to: confD.appendingPathComponent("scoped-port.inc"), atomically: true, encoding: .utf8)

        let rootConfigURL = sshDir.appendingPathComponent("config")
        let rootConfig = """
        Include ~/.orbstack/ssh/config
        Include config.d/*.conf

        Host scoped-box
            HostName 192.0.2.55
            User scoped
            Include config.d/scoped-port.inc
        """
        try rootConfig.write(to: rootConfigURL, atomically: true, encoding: .utf8)

        let entries = SSHConfigImporter.parseFile(at: rootConfigURL, homeDirectory: tmp.path)
        XCTAssertEqual(entries.map(\.alias), ["orb-vm", "bastion-edge", "bastion-core", "prod-db", "scoped-box"])

        let scoped = try XCTUnwrap(entries.first { $0.alias == "scoped-box" })
        XCTAssertEqual(scoped.port, 2299, "Host-scoped Include must inherit enclosing Host patterns")

        let prodDB = try XCTUnwrap(entries.first { $0.alias == "prod-db" })
        XCTAssertEqual(prodDB.identityFiles, ["~/.ssh/id_db_primary", "~/.ssh/id_db_backup"])
        XCTAssertEqual(prodDB.certificateFile, "~/.ssh/id_db_primary-cert.pub")
        XCTAssertEqual(prodDB.identityAgent, "~/Library/Group Containers/2BUA8C4S2C.com.1password/t/agent.sock")
        XCTAssertEqual(prodDB.portForwards.count, 4)
        XCTAssertEqual(prodDB.portForwards.map(\.kind), [.local, .localUnix, .remoteUnix, .dynamicSOCKS5])
        XCTAssertEqual(prodDB.portForwards[1].openSSHForwardSpec, "/tmp/local-docker.sock:/var/run/docker.sock")

        // Synthesize multi-hop SSHJumpChannel chain (`bastion-edge -> bastion-core -> prod-db`)!
        let plan = SSHConfigImporter.synthesizeImportPlan(
            entries: entries,
            selectedAliases: ["prod-db"],
            existingJumpChannels: []
        )
        XCTAssertEqual(plan.servers.count, 1)
        XCTAssertEqual(plan.synthesizedJumpChannels.count, 2)

        let server = plan.servers[0]
        let leafJumpID = try XCTUnwrap(server.jumpChannelID)
        let resolvedChain = try SSHJumpChannel.resolveChain(leafID: leafJumpID, channels: plan.synthesizedJumpChannels)
        XCTAssertEqual(resolvedChain.map(\.host), ["203.0.113.10", "10.10.0.5"])
        XCTAssertEqual(resolvedChain.map(\.username), ["edgeops", "coreops"])
        XCTAssertEqual(resolvedChain[1].certificatePath, "~/.ssh/id_core_ed25519-cert.pub")
        XCTAssertEqual(resolvedChain[1].parentJumpChannelID, resolvedChain[0].id)
    }

    func testJumpChainCycleDetectionAndMeshPlusJumpComposition() throws {
        let hopA = SSHJumpChannel(id: UUID(), name: "Hop A", host: "10.0.1.1", port: 22, username: "ops")
        var hopB = SSHJumpChannel(id: UUID(), name: "Hop B", host: "10.0.2.1", port: 22, username: "ops", parentJumpChannelID: hopA.id)

        // Valid 2-hop chain + validParentCandidates excludes Hop B as parent of Hop A (which would cycle!)
        let validChain = try SSHJumpChannel.resolveChain(leafID: hopB.id, channels: [hopA, hopB])
        XCTAssertEqual(validChain.map(\.id), [hopA.id, hopB.id])
        let parentsForA = SSHJumpChannel.validParentCandidates(for: hopA.id, among: [hopA, hopB])
        XCTAssertTrue(parentsForA.isEmpty, "Hop B depends on Hop A, so Hop B cannot be parent of Hop A")

        // Explicit cycle must throw invalidConfiguration
        var cyclicA = hopA
        cyclicA.parentJumpChannelID = hopB.id
        XCTAssertThrowsError(try SSHJumpChannel.resolveChain(leafID: hopB.id, channels: [cyclicA, hopB]))
        hopB.parentJumpChannelID = hopA.id

        // Mesh SUBNET_TCP + 2-hop JumpChain composition must pass validation & resolve via SSHJumpChannelRegistry!
        SSHJumpChannelRegistry.shared.replaceAll([hopA, hopB])
        defer { SSHJumpChannelRegistry.shared.replaceAll([]) }

        let meshAndJumpServer = ServerDefinition(
            name: "internal-gpu",
            host: "10.99.0.42",
            port: 22,
            username: "ubuntu",
            authentication: .password,
            usesSSHConfig: false,
            jumpChannelID: hopB.id,
            peerNodeID: "connector-hk-01"
        )
        XCTAssertNil(meshAndJumpServer.validationMessage, "Mesh SUBNET_TCP + JumpChannel composition must be allowed")

        let sshCfg = meshAndJumpServer.sshConfiguration()
        XCTAssertEqual(sshCfg.peerNodeID, "connector-hk-01")
        XCTAssertEqual(sshCfg.jumpChain.map(\.id), [hopA.id, hopB.id])
        XCTAssertNoThrow(try SSHConfigurationValidator.validate(sshCfg))

        let target = try sshCfg.connectionTarget { _ in .init() }
        XCTAssertEqual(target.jumpChain?.map(\.id), [hopA.id.uuidString.lowercased(), hopB.id.uuidString.lowercased()])
    }

    func testExplicitJumpRouteRequiresItsConfiguredUpstream() throws {
        let upstream = SSHJumpChannel(host: "198.51.100.1", username: "ops")
        let leaf = SSHJumpChannel(host: "192.0.2.1", username: "ops", parentJumpChannelID: upstream.id)
        let server = ServerDefinition(
            name: "internal", host: "192.0.2.2", username: "ops", usesSSHConfig: false, jumpChannelID: leaf.id
        )
        let unresolved = server.sshConfiguration(jumpHost: leaf)
        XCTAssertEqual(unresolved.jumpChannelID, leaf.id)
        XCTAssertTrue(unresolved.jumpChain.isEmpty)
        XCTAssertThrowsError(try SSHConfigurationValidator.validate(unresolved))

        let partial = server.sshConfiguration(jumpChain: [leaf])
        XCTAssertThrowsError(try SSHConfigurationValidator.validate(partial))

        let complete = server.sshConfiguration(jumpChain: [upstream, leaf])
        XCTAssertNoThrow(try SSHConfigurationValidator.validate(complete))
    }
}
