import Foundation
import Darwin
import XCTest
@testable import SSHMonCore
@testable import SSHMonSSHMac

final class MeshCoreTests: XCTestCase {

    func testMeshDaemonStatusAndGoNullSlicesDecodeCleanly() throws {
        let goJSON = """
        {
          "running": true,
          "loggedIn": true,
          "serverUrl": "https://mesh.sshmon.app",
          "signalConnected": true,
          "selfNodeId": "node-self-001",
          "selfPublicKey": "base64-ed25519-key",
          "selfNatType": "easy_cone",
          "selfPolicy": {
            "allowHostMetrics": true,
            "allowHostPTY": false,
            "actAsConnector": true,
            "subnetPolicy": {
              "mode": "custom_list",
              "allowedRules": ["192.168.1.0/24", "10.0.0.50:22"]
            }
          },
          "user": {
            "id": "u-1",
            "username": "alice",
            "role": "admin",
            "disabled": false,
            "maxNodes": 20,
            "relayKbpsCap": 4096,
            "createdAt": "2026-11-18T11:40:14.987654321Z"
          },
          "peers": [
            {
              "node": {
                "id": "node-peer-b",
                "ownerUserId": "u-2",
                "ownerUsername": "bob",
                "name": "Office Gateway",
                "hostname": "gw-01",
                "osType": "linux",
                "version": "0.6.1",
                "publicKey": "peer-pk",
                "natType": "hard_symmetric",
                "online": true,
                "endpoints": null,
                "lanSubnets": ["192.168.1.0/24"],
                "allowHostMetrics": true,
                "allowHostPTY": true,
                "actAsConnector": true,
                "subnetPolicy": {
                  "mode": "lan_auto"
                },
                "isSharedWithMe": true,
                "grantId": "g-1",
                "grantTicket": "signed.ticket",
                "lastSeenAt": "2026-11-18T11:40:14Z",
                "createdAt": "2026-11-01T08:00:00.123Z"
              },
              "linkType": "direct",
              "rttMillis": 6,
              "remoteAddr": "203.0.113.10:51820"
            }
          ],
          "myShares": null,
          "receivedGrants": null
        }
        """

        let decoded = try MeshJSON.makeDecoder().decode(MeshDaemonStatus.self, from: Data(goJSON.utf8))
        XCTAssertTrue(decoded.running)
        XCTAssertTrue(decoded.loggedIn)
        XCTAssertEqual(decoded.selfNatType, .easyCone)
        XCTAssertEqual(decoded.user?.username, "alice")
        XCTAssertEqual(decoded.selfPolicy.subnetPolicy.mode, .customList)
        XCTAssertEqual(decoded.selfPolicy.subnetPolicy.allowedRules, ["192.168.1.0/24", "10.0.0.50:22"])
        XCTAssertEqual(decoded.peers.count, 1)
        XCTAssertEqual(decoded.peers[0].linkType, .direct)
        XCTAssertEqual(decoded.peers[0].rttMillis, 6)
        XCTAssertTrue(decoded.peers[0].node.isSharedWithMe)
        XCTAssertTrue(decoded.peers[0].node.canActAsSubnetEntry)
        XCTAssertEqual(decoded.peers[0].node.endpoints, [])
        XCTAssertEqual(decoded.myShares, [])
        XCTAssertEqual(decoded.receivedGrants, [])

        // Round-trip encode & decode
        let reencoded = try MeshJSON.makeEncoder().encode(decoded)
        let roundTripped = try MeshJSON.makeDecoder().decode(MeshDaemonStatus.self, from: reencoded)
        XCTAssertEqual(roundTripped.selfNodeId, decoded.selfNodeId)
        XCTAssertEqual(roundTripped.peers, decoded.peers)
        XCTAssertEqual(roundTripped.selfPolicy, decoded.selfPolicy)
    }

    func testSubnetRuleParsingPreservesPortListsAndSplitsCommaOrNewline() {
        let raw = " 192.168.1.0/24 , 10.0.0.50:22 \n 10.20.0.0/24:80,443 ; 172.16.0.9:8000-8080 "
        let parsed = MeshSubnetPolicy.parseRules(raw)
        XCTAssertEqual(parsed, [
            "192.168.1.0/24",
            "10.0.0.50:22",
            "10.20.0.0/24:80,443",
            "172.16.0.9:8000-8080"
        ])
    }

    func testMeshShareLinkParserHandlesRawCodesAndDeepLinksSecurely() throws {
        // Raw code
        XCTAssertEqual(
            MeshShareLinkParser.parse("  at-8k2p-9x4a \n"),
            MeshParsedShareLink(code: "AT-8K2P-9X4A", serverURL: nil)
        )

        // Deep link without server
        let bareURL = try XCTUnwrap(URL(string: "airtty://share/AT-8K2P-9X4A"))
        XCTAssertEqual(
            MeshShareLinkParser.parse(bareURL),
            MeshParsedShareLink(code: "AT-8K2P-9X4A", serverURL: nil)
        )

        // Deep link with server query parameter
        let fullString = "airtty://share/at-8k2p-9x4a?server=https%3A%2F%2Fmesh.sshmon.app%2F"
        XCTAssertEqual(
            MeshShareLinkParser.parse(fullString),
            MeshParsedShareLink(code: "AT-8K2P-9X4A", serverURL: "https://mesh.sshmon.app")
        )

        // Local dev HTTP server
        let devString = "airtty://share/AT-1234-ABCD?server=http://127.0.0.1:8090/"
        XCTAssertEqual(
            MeshShareLinkParser.parse(devString),
            MeshParsedShareLink(code: "AT-1234-ABCD", serverURL: "http://127.0.0.1:8090")
        )

        // Reject legacy prefix/scheme, invalid codes, host URLs, embedded credentials, and unsafe server schemes
        XCTAssertNil(MeshShareLinkParser.parse(""))
        XCTAssertNil(MeshShareLinkParser.parse("INVALID-CODE"))
        XCTAssertNil(MeshShareLinkParser.parse("SM-8K2P-9X4A"))
        XCTAssertNil(MeshShareLinkParser.parse("sshmon://share/AT-8K2P-9X4A"))
        XCTAssertNil(MeshShareLinkParser.parse("AT-8K2P-9X4A;id"))
        XCTAssertNil(MeshShareLinkParser.parse("airtty://host/11111111-1111-1111-1111-111111111111"))
        XCTAssertNil(MeshShareLinkParser.parse("airtty://user:pass@share/AT-8K2P-9X4A"))
        XCTAssertNil(MeshShareLinkParser.parse("airtty://share/AT-8K2P-9X4A?server=file:///etc/passwd"))
        XCTAssertNil(MeshShareLinkParser.parse("airtty://share/AT-8K2P-9X4A?server=javascript:alert(1)"))
        XCTAssertNil(MeshShareLinkParser.parse("airtty://share/AT-8K2P-9X4A?server=https://user:secret@mesh.sshmon.app"))
        // Cleartext http:// MUST be rejected for non-loopback public domains!
        XCTAssertNil(MeshShareLinkParser.validateServerURL("http://mesh.public-attacker.example:8090"))
        XCTAssertNil(MeshShareLinkParser.parse("airtty://share/AT-8K2P-9X4A?server=http://mesh.public-attacker.example"))
        XCTAssertEqual(MeshShareLinkParser.validateServerURL("https://mesh.sshmon.app/"), "https://mesh.sshmon.app")
        XCTAssertEqual(MeshShareLinkParser.validateServerURL("http://localhost:8090/"), "http://localhost:8090")
    }

    func testServerDefinitionBackwardCompatibilityAndMeshValidationRules() throws {
        // Legacy servers.v1 payload without mesh keys
        let legacyJSON = #"{"id":"22222222-2222-2222-2222-222222222222","name":"prod","host":"10.0.0.5","username":"ubuntu","usesSSHConfig":false}"#
        let legacy = try JSONDecoder().decode(ServerDefinition.self, from: Data(legacyJSON.utf8))
        XCTAssertNil(legacy.peerNodeID)
        XCTAssertFalse(legacy.isPeerSelfHost)
        XCTAssertNil(legacy.validationMessage)

        // Mode A: Peer-self host (username not required)
        let peerSelf = ServerDefinition(
            name: "Remote Mac mini",
            host: "peer.local",
            port: 22,
            username: "",
            authentication: .agent,
            usesSSHConfig: false,
            peerNodeID: "node-mac-mini-01",
            isPeerSelfHost: true
        )
        XCTAssertNil(peerSelf.validationMessage)
        let roundTrippedSelf = try JSONDecoder().decode(ServerDefinition.self, from: JSONEncoder().encode(peerSelf))
        XCTAssertEqual(roundTrippedSelf, peerSelf)

        // Mode A without peerNodeID is invalid
        var orphanSelf = peerSelf
        orphanSelf.peerNodeID = nil
        XCTAssertNotNil(orphanSelf.validationMessage)

        // Mesh SUBNET_TCP + JumpChannel composition is supported (multi-hop bastion reached over Mesh)
        let meshPlusJump = ServerDefinition(
            name: "mesh-plus-jump",
            host: "192.168.1.50",
            port: 22,
            username: "root",
            usesSSHConfig: false,
            jumpChannelID: UUID(),
            peerNodeID: "node-gw-01",
            isPeerSelfHost: false
        )
        XCTAssertNil(meshPlusJump.validationMessage)

        // Zero-SSHD peer-self mode still cannot combine with jumpChannelID
        var selfPlusJump = meshPlusJump
        selfPlusJump.isPeerSelfHost = true
        XCTAssertNotNil(selfPlusJump.validationMessage)

        // Mode B: Subnet connector requires username just like jumpChannelID
        var subnetEntry = ServerDefinition(
            name: "internal-db",
            host: "192.168.1.50",
            port: 22,
            username: "",
            authentication: .password,
            usesSSHConfig: true,
            peerNodeID: "node-gw-01",
            isPeerSelfHost: false
        )
        XCTAssertNotNil(subnetEntry.validationMessage)
        subnetEntry.username = "postgres"
        XCTAssertNil(subnetEntry.validationMessage)

        // Reject shell/flag injection in peerNodeID
        for badID in ["-option", "node with space", "node'quote", "node;touch", "node\nline"] {
            var bad = subnetEntry
            bad.peerNodeID = badID
            XCTAssertNotNil(bad.validationMessage, "Must reject unsafe peerNodeID: \(badID)")
        }
    }

    func testMeshProxyCommandGenerationFailClosedAndRealOpenSSHEvaluation() throws {
        let netdURL = URL(fileURLWithPath: "/tmp/SSH Mon.app/Contents/Helpers/sshmon-netd")
        let socketPath = "/tmp/sm-mesh-501/control'percent%sock"

        var config = SSHConnectionConfiguration(
            identifier: "srv-1",
            host: "192.168.1.50",
            username: "ubuntu",
            port: 2222,
            authentication: .password,
            usesSSHConfig: false,
            peerNodeID: "peer-node-01",
            meshControlSocket: socketPath,
            netdURL: netdURL
        )
        XCTAssertNoThrow(try SSHArguments.validate(config))

        let proxyCmd = SSHArguments.meshProxyCommand(config)
        XCTAssertEqual(
            proxyCmd,
            "'/tmp/SSH Mon.app/Contents/Helpers/sshmon-netd' dial-tcp --control-socket '/tmp/sm-mesh-501/control'\\''percent%%sock' --peer 'peer-node-01' --target '%h:%p'"
        )

        // Evaluate via real macOS /usr/bin/ssh -G
        let masterEffective = try effectiveSSH(SSHArguments.monitorMaster(config, controlPath: "/tmp/test-mesh-master"))
        XCTAssertEqual(masterEffective["proxycommand"], proxyCmd)
        XCTAssertNil(masterEffective["proxyjump"], "ProxyJump=none must clear any inherited ProxyJump directive")
        XCTAssertNotNil(masterEffective["hostkeyalias"])

        // Verify shell quoting after OpenSSH expands %% -> %, %h -> host, %p -> port
        let expandedByOpenSSH = proxyCmd
            .replacingOccurrences(of: "%h", with: "192.168.1.50")
            .replacingOccurrences(of: "%p", with: "2222")
            .replacingOccurrences(of: "%%", with: "%")
        let argvDump = try runShell("set -- \(expandedByOpenSSH); printf '%s\\n' \"$@\"")
        XCTAssertEqual(argvDump.split(separator: "\n").map(String.init), [
            "/tmp/SSH Mon.app/Contents/Helpers/sshmon-netd",
            "dial-tcp",
            "--control-socket",
            "/tmp/sm-mesh-501/control'percent%sock",
            "--peer",
            "peer-node-01",
            "--target",
            "192.168.1.50:2222"
        ])

        // Mux slave sessions MUST fail-closed if master is gone, never redialing ProxyCommand
        let monitorEffective = try effectiveSSH(SSHArguments.monitorSession(config, controlPath: "/tmp/test-mesh-master"))
        let sftpEffective = try effectiveSSH(SSHArguments.sftpSubsystem(config, controlPath: "/tmp/test-mesh-sftp"))
        XCTAssertEqual(monitorEffective["proxycommand"], "/usr/bin/false")
        XCTAssertEqual(sftpEffective["proxycommand"], "/usr/bin/false")

        // Fail-closed when netdURL or meshControlSocket is missing — NEVER fall back to direct LAN!
        config.netdURL = nil
        XCTAssertEqual(SSHArguments.meshProxyCommand(config), "/usr/bin/false")
        let missingNetdEffective = try effectiveSSH(SSHArguments.make(config))
        XCTAssertEqual(missingNetdEffective["proxycommand"], "/usr/bin/false")

        config.netdURL = netdURL
        config.meshControlSocket = nil
        XCTAssertEqual(SSHArguments.meshProxyCommand(config), "/usr/bin/false")
    }

    func testHostKeyAliasAndCredentialIsolationAcrossMeshPeers() async throws {
        let peerA = SSHConnectionConfiguration(
            identifier: "same-server-id",
            host: "192.168.1.50",
            username: "ubuntu",
            port: 22,
            authentication: .password,
            usesSSHConfig: false,
            peerNodeID: "node-office-a"
        )
        let peerB = SSHConnectionConfiguration(
            identifier: "same-server-id",
            host: "192.168.1.50",
            username: "ubuntu",
            port: 22,
            authentication: .password,
            usesSSHConfig: false,
            peerNodeID: "node-office-b"
        )
        let direct = SSHConnectionConfiguration(
            identifier: "same-server-id",
            host: "192.168.1.50",
            username: "ubuntu",
            port: 22,
            authentication: .password,
            usesSSHConfig: false
        )

        XCTAssertNil(SSHArguments.hostKeyAlias(direct))
        let aliasA = try XCTUnwrap(SSHArguments.hostKeyAlias(peerA))
        let aliasB = try XCTUnwrap(SSHArguments.hostKeyAlias(peerB))
        XCTAssertNotEqual(aliasA, aliasB)

        let prompt = "ubuntu@192.168.1.50's password: "
        let refA = SSHCredentialReference.make(peerA, prompt: prompt)
        let refB = SSHCredentialReference.make(peerB, prompt: prompt)
        let refDirect = SSHCredentialReference.make(direct, prompt: prompt)
        XCTAssertNotEqual(refA, refB)
        XCTAssertNotEqual(refA, refDirect)

        let store = InMemoryMeshTestCredentials()
        try store.save("secret-a", reference: refA)
        try store.save("secret-b", reference: refB)

        let coordinator = SSHCoordinator(helperURL: URL(fileURLWithPath: "/usr/bin/true"), credentialStore: store)
        try await coordinator.forgetSavedCredentials(configuration: peerA)

        XCTAssertNil(try store.read(reference: refA))
        XCTAssertEqual(try store.read(reference: refB), "secret-b")
    }

    func testOrphanSweeperPreservesMeshSocketDirectory() throws {
        let sandboxTemp = URL(fileURLWithPath: "/tmp/sm-sweep-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: sandboxTemp, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: sandboxTemp) }

        let meshDir = sandboxTemp.appendingPathComponent("sm-mesh-\(getuid())", isDirectory: true)
        let staleSSHDir = sandboxTemp.appendingPathComponent("sm-deadbeef", isDirectory: true)
        try FileManager.default.createDirectory(at: meshDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: staleSSHDir, withIntermediateDirectories: true)

        let oldDate = Date().addingTimeInterval(-14 * 3_600)
        try FileManager.default.setAttributes([.modificationDate: oldDate], ofItemAtPath: meshDir.path)
        try FileManager.default.setAttributes([.modificationDate: oldDate], ofItemAtPath: staleSSHDir.path)

        SSHOrphanSweeper.sweep(in: sandboxTemp)

        XCTAssertTrue(FileManager.default.fileExists(atPath: meshDir.path), "sm-mesh-<uid> must never be swept by SSH orphan cleanup")
        XCTAssertFalse(FileManager.default.fileExists(atPath: staleSSHDir.path), "Stale sm-* SSH mux directory should be swept")
    }

    // MARK: - Helpers

    private func effectiveSSH(_ arguments: [String]) throws -> [String: String] {
        let task = Process(), output = Pipe()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
        task.arguments = ["-G"] + arguments
        task.environment = ["PATH": "/usr/bin:/bin", "LC_ALL": "C"]
        task.standardInput = FileHandle.nullDevice
        task.standardOutput = output
        task.standardError = FileHandle.nullDevice
        try task.run()
        let bytes = output.fileHandleForReading.readDataToEndOfFile()
        task.waitUntilExit()
        XCTAssertEqual(task.terminationStatus, 0)
        var map: [String: String] = [:]
        for line in String(decoding: bytes, as: UTF8.self).split(separator: "\n") {
            let parts = line.split(separator: " ", maxSplits: 1)
            if parts.count == 2 { map[String(parts[0])] = String(parts[1]) }
        }
        return map
    }

    private func runShell(_ command: String) throws -> String {
        let task = Process(), output = Pipe()
        task.executableURL = URL(fileURLWithPath: "/bin/sh")
        task.arguments = ["-c", command]
        task.environment = ["PATH": "/usr/bin:/bin", "LC_ALL": "C"]
        task.standardInput = FileHandle.nullDevice
        task.standardOutput = output
        task.standardError = FileHandle.nullDevice
        try task.run()
        let bytes = output.fileHandleForReading.readDataToEndOfFile()
        task.waitUntilExit()
        XCTAssertEqual(task.terminationStatus, 0)
        return String(decoding: bytes, as: UTF8.self)
    }
}

private final class InMemoryMeshTestCredentials: CredentialsStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [String: String] = [:]
    func read(reference: String) throws -> String? { lock.lock(); defer { lock.unlock() }; return entries[reference] }
    func save(_ secret: String, reference: String) throws { lock.lock(); defer { lock.unlock() }; entries[reference] = secret }
    func delete(reference: String) throws { lock.lock(); defer { lock.unlock() }; entries.removeValue(forKey: reference) }
    func delete(prefix: String) throws {
        lock.lock(); defer { lock.unlock() }
        for key in entries.keys where key.hasPrefix(prefix) { entries.removeValue(forKey: key) }
    }
}
