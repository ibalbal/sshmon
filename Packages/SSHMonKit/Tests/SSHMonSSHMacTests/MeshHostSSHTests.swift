import Darwin
import Foundation
import XCTest
@testable import SSHMonCore
@testable import SSHMonSSHMac

final class MeshHostSSHTests: XCTestCase {

    // MARK: - Shared Mesh Models JSON Round-Trip & Backward Compatibility

    func testLegacyMeshPayloadsDecodeDefaultsWithoutHostSSHFields() throws {
        let legacyPolicyJSON = """
        {
          "allowHostMetrics": true,
          "allowHostPTY": false,
          "actAsConnector": false,
          "subnetPolicy": { "mode": "none" }
        }
        """
        let policy = try MeshJSON.makeDecoder().decode(MeshNodeSelfPolicy.self, from: Data(legacyPolicyJSON.utf8))
        XCTAssertFalse(policy.allowHostSSH)
        XCTAssertEqual(policy.hostSSHPort, 0)
        XCTAssertEqual(policy.effectiveHostSSHPort, 22)
        XCTAssertEqual(policy.hostSSHUser, "")

        // Encoding default policy omits hostSSHPort (0) and hostSSHUser ("") to match Go omitempty.
        let encoded = try MeshJSON.makeEncoder().encode(policy)
        let dict = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        XCTAssertEqual(dict["allowHostSSH"] as? Bool, false)
        XCTAssertNil(dict["hostSSHPort"])
        XCTAssertNil(dict["hostSSHUser"])

        let legacyNodeJSON = """
        {
          "id": "node-legacy-1",
          "name": "Legacy Mac",
          "online": true,
          "allowHostMetrics": true,
          "allowHostPTY": false
        }
        """
        let node = try MeshJSON.makeDecoder().decode(MeshNodeInfo.self, from: Data(legacyNodeJSON.utf8))
        XCTAssertFalse(node.allowHostSSH)
        XCTAssertEqual(node.hostSSHPort, 0)
        XCTAssertEqual(node.effectiveHostSSHPort, 22)
        XCTAssertEqual(node.hostSSHUser, "")
        XCTAssertNil(node.sanitizedHostSSHUser)
        XCTAssertFalse(node.canUseHostSSH)
        XCTAssertTrue(node.offersHostAccess)

        let legacyShareJSON = """
        {
          "id": "share-1",
          "code": "SM-ABCD-1234",
          "nodeId": "node-legacy-1",
          "allowHostMetrics": true,
          "allowHostPTY": false
        }
        """
        let share = try MeshJSON.makeDecoder().decode(MeshShareCodeInfo.self, from: Data(legacyShareJSON.utf8))
        XCTAssertFalse(share.allowHostSSH)
        XCTAssertEqual(share.hostSSHPort, 0)

        let legacyGrantJSON = """
        {
          "id": "grant-1",
          "nodeId": "node-legacy-1",
          "allowHostMetrics": true,
          "allowHostPTY": false
        }
        """
        let grant = try MeshJSON.makeDecoder().decode(MeshShareGrantInfo.self, from: Data(legacyGrantJSON.utf8))
        XCTAssertFalse(grant.allowHostSSH)
        XCTAssertEqual(grant.hostSSHPort, 0)
    }

    func testHostSSHMeshModelsRoundTripAndUserSanitization() throws {
        let policy = MeshNodeSelfPolicy(
            allowHostMetrics: true,
            allowHostPTY: false,
            actAsConnector: false,
            allowHostSSH: true,
            hostSSHPort: 2222,
            hostSSHUser: "alice"
        )
        let policyData = try MeshJSON.makeEncoder().encode(policy)
        let decodedPolicy = try MeshJSON.makeDecoder().decode(MeshNodeSelfPolicy.self, from: policyData)
        XCTAssertEqual(decodedPolicy, policy)
        XCTAssertEqual(decodedPolicy.effectiveHostSSHPort, 2222)

        let nodeJSON = """
        {
          "id": "node-mas-mac",
          "name": "MacBook Pro (MAS)",
          "osType": "darwin",
          "online": true,
          "allowHostMetrics": true,
          "allowHostPTY": false,
          "allowHostSSH": true,
          "hostSSHPort": 2222,
          "hostSSHUser": "alice"
        }
        """
        let node = try MeshJSON.makeDecoder().decode(MeshNodeInfo.self, from: Data(nodeJSON.utf8))
        XCTAssertTrue(node.allowHostSSH)
        XCTAssertEqual(node.hostSSHPort, 2222)
        XCTAssertEqual(node.effectiveHostSSHPort, 2222)
        XCTAssertEqual(node.sanitizedHostSSHUser, "alice")
        XCTAssertTrue(node.canUseHostSSH)
        XCTAssertTrue(node.offersHostAccess)

        // Pending approval suppresses canUseHostSSH.
        var pendingNode = node
        pendingNode.pendingApproval = true
        XCTAssertFalse(pendingNode.canUseHostSSH)

        // Advisory user is strictly sanitized and ignored when allowHostSSH == false.
        XCTAssertEqual(MeshHostSSHPort.sanitizedUser("alice_1-dev"), "alice_1-dev")
        XCTAssertEqual(MeshHostSSHPort.sanitizedUser(".svc"), ".svc")
        XCTAssertNil(MeshHostSSHPort.sanitizedUser("-oProxyCommand=id"))
        XCTAssertNil(MeshHostSSHPort.sanitizedUser("alice bob"))
        XCTAssertNil(MeshHostSSHPort.sanitizedUser("alice\nroot"))
        XCTAssertNil(MeshHostSSHPort.sanitizedUser(" alice"))
        XCTAssertNil(MeshHostSSHPort.sanitizedUser(String(repeating: "a", count: 65)))

        var disabledNode = node
        disabledNode.allowHostSSH = false
        XCTAssertNil(disabledNode.sanitizedHostSSHUser)

        // CreateShareRequest round-trip + omitempty hostSSHPort
        let createReq = MeshCreateShareRequest(
            nodeId: "node-mas-mac",
            note: "remote ssh",
            allowHostMetrics: false,
            allowHostPTY: false,
            allowHostSSH: true,
            hostSSHPort: 0
        )
        let reqData = try MeshJSON.makeEncoder().encode(createReq)
        let reqDict = try XCTUnwrap(JSONSerialization.jsonObject(with: reqData) as? [String: Any])
        XCTAssertEqual(reqDict["allowHostSSH"] as? Bool, true)
        XCTAssertNil(reqDict["hostSSHPort"])
        let decodedReq = try MeshJSON.makeDecoder().decode(MeshCreateShareRequest.self, from: reqData)
        XCTAssertEqual(decodedReq, createReq)

        let pinnedReq = MeshCreateShareRequest(nodeId: "node-mas-mac", allowHostSSH: true, hostSSHPort: 2222)
        let pinnedData = try MeshJSON.makeEncoder().encode(pinnedReq)
        let pinnedDict = try XCTUnwrap(JSONSerialization.jsonObject(with: pinnedData) as? [String: Any])
        XCTAssertEqual(pinnedDict["hostSSHPort"] as? Int, 2222)
    }

    // MARK: - ServerDefinition & Transport Routing

    func testServerDefinitionBackwardCompatibilityAndHostSSHValidation() throws {
        // Legacy persisted ServerDefinition without peerRouteMode decodes as .subnet.
        let legacyJSON = """
        {
          "id": "11111111-2222-3333-4444-555555555555",
          "name": "LAN Box",
          "host": "192.168.1.50",
          "port": 22,
          "username": "ubuntu",
          "authentication": "password",
          "peerNodeID": "node-connector-1",
          "isPeerSelfHost": false
        }
        """
        let legacy = try JSONDecoder().decode(ServerDefinition.self, from: Data(legacyJSON.utf8))
        XCTAssertEqual(legacy.peerRouteMode, .subnet)
        XCTAssertFalse(legacy.usesPeerHostSSH)

        // HOST_SSH ServerDefinition round-trip & validation
        var hostSSH = ServerDefinition(
            name: "Office Mac",
            host: ServerDefinition.hostSSHPlaceholderHost,
            port: 2222,
            username: "alice",
            authentication: .password,
            usesSSHConfig: false,
            peerNodeID: "node-mas-mac",
            isPeerSelfHost: false,
            peerRouteMode: .hostSSH
        )
        XCTAssertTrue(hostSSH.usesPeerHostSSH)
        XCTAssertNil(hostSSH.validationMessage)

        let encoded = try JSONEncoder().encode(hostSSH)
        let decoded = try JSONDecoder().decode(ServerDefinition.self, from: encoded)
        XCTAssertEqual(decoded, hostSSH)
        XCTAssertEqual(decoded.peerRouteMode, .hostSSH)
        XCTAssertTrue(decoded.usesPeerHostSSH)

        // Missing username is rejected
        hostSSH.username = ""
        XCTAssertNotNil(hostSSH.validationMessage)

        // Leading hyphen in username is rejected
        hostSSH.username = "-baduser"
        XCTAssertNotNil(hostSSH.validationMessage)
    }

    func testHostSSHWirePayloadsProxyCommandAndKnownHostIsolation() throws {
        let hostSSHServer = ServerDefinition(
            id: UUID(),
            name: "Sandboxed Mac",
            host: ServerDefinition.hostSSHPlaceholderHost,
            port: 2222,
            username: "alice",
            authentication: .password,
            usesSSHConfig: false,
            peerNodeID: "Node-MAS-01",
            isPeerSelfHost: false,
            peerRouteMode: .hostSSH
        )
        let subnetServer = ServerDefinition(
            id: hostSSHServer.id,
            name: "LAN Linux",
            host: "192.168.1.50",
            port: 22,
            username: "ubuntu",
            authentication: .password,
            usesSSHConfig: false,
            peerNodeID: "Node-MAS-01",
            isPeerSelfHost: false,
            peerRouteMode: .subnet
        )

        let netdURL = URL(fileURLWithPath: "/Applications/SSHMon.app/Contents/Helpers/sshmon-netd")
        let sockPath = "/tmp/sshmon-test/control.sock"
        let hostSSHConfig = hostSSHServer.sshConfiguration(netdURL: netdURL, meshControlSocket: sockPath)
        let subnetConfig = subnetServer.sshConfiguration(netdURL: netdURL, meshControlSocket: sockPath)

        XCTAssertTrue(hostSSHConfig.usesPeerHostSSH)
        XCTAssertFalse(subnetConfig.usesPeerHostSSH)
        XCTAssertEqual(hostSSHConfig.host, "127.0.0.1")
        XCTAssertFalse(hostSSHConfig.usesSSHConfig)
        XCTAssertEqual(hostSSHConfig.hostSSHKnownHostToken, "mesh-host-ssh-node-mas-01")
        XCTAssertEqual(hostSSHConfig.hostSSHTrustScopeKey, "mesh-host-ssh:node-mas-01")
        XCTAssertNil(subnetConfig.hostSSHKnownHostToken)

        // NativeSSHConnectionPayload sets peerRoute = "HOST_SSH" only for hostSSH
        let hostPayload = NativeSSHConnectionPayload.from(configuration: hostSSHConfig)
        XCTAssertEqual(hostPayload.peerNodeId, "Node-MAS-01")
        XCTAssertEqual(hostPayload.peerRoute, "HOST_SSH")
        let subnetPayload = NativeSSHConnectionPayload.from(configuration: subnetConfig)
        XCTAssertEqual(subnetPayload.peerNodeId, "Node-MAS-01")
        XCTAssertNil(subnetPayload.peerRoute)

        // InProcess transport mode
        XCTAssertEqual(InProcessWireHelper.transportMode(for: hostSSHConfig), "mesh_host_ssh")
        XCTAssertEqual(InProcessWireHelper.transportMode(for: subnetConfig), "mesh_subnet")

        // OpenSSH ProxyCommand (Direct track) uses dial-host-ssh without --target
        let hostProxy = SSHArguments.meshProxyCommand(hostSSHConfig)
        XCTAssertTrue(hostProxy.contains("dial-host-ssh"))
        XCTAssertTrue(hostProxy.contains("--peer 'Node-MAS-01'"))
        XCTAssertFalse(hostProxy.contains("--target"))

        let subnetProxy = SSHArguments.meshProxyCommand(subnetConfig)
        XCTAssertTrue(subnetProxy.contains("dial-tcp"))
        XCTAssertTrue(subnetProxy.contains("--target '%h:%p'"))

        // Credential reference scoping separates HOST_SSH from SUBNET_TCP on the same peer
        XCTAssertNotEqual(
            SSHCredentialReference.serverPrefix(hostSSHConfig),
            SSHCredentialReference.serverPrefix(subnetConfig)
        )

        // Pure-Swift known_hosts reset removes mesh-host-ssh-<nodeId> without wiping unrelated 127.0.0.1
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("sm-hostssh-kh-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let khURL = tempDir.appendingPathComponent("known_hosts")
        let initialKH = """
        127.0.0.1 ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAILocalhostKeyShouldStay
        mesh-host-ssh-node-mas-01 ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIPeerKeyShouldBeRemoved
        """
        try Data(initialKH.utf8).write(to: khURL)

        try SSHKnownHostsStore.resetHostTrustPureSwift(for: hostSSHConfig, appFile: khURL)
        let afterKH = try String(contentsOf: khURL, encoding: .utf8)
        XCTAssertTrue(afterKH.contains("127.0.0.1"))
        XCTAssertFalse(afterKH.contains("mesh-host-ssh-node-mas-01"))
    }

    // MARK: - Probe Control Endpoint over Unix Socket IPC

    func testMeshIPCClientProbeHostSSHCallsExpectedEndpointAndDecodesResult() async throws {
        let recordedPath = PathBox()
        let server = HostSSHMockSocketServer { method, path in
            recordedPath.set("\(method) \(path)")
            return Data("""
            {"reachable":true,"port":2222,"banner":"SSH-2.0-OpenSSH_9.8","error":""}
            """.utf8)
        }
        let client = MeshIPCClient(connectionProvider: { _ in try server.connectClientFD() })
        let result = try await client.probeHostSSH(port: 2222, timeout: 5)
        XCTAssertEqual(recordedPath.value, "GET /v1/host-ssh/probe?port=2222")
        XCTAssertTrue(result.reachable)
        XCTAssertEqual(result.port, 2222)
        XCTAssertEqual(result.banner, "SSH-2.0-OpenSSH_9.8")
        XCTAssertEqual(result.error, "")

        // Default / invalid port 0 clamps to 22
        let defaultResult = try await client.probeHostSSH(port: 0, timeout: 5)
        XCTAssertEqual(recordedPath.value, "GET /v1/host-ssh/probe?port=22")
        XCTAssertTrue(defaultResult.reachable)
    }
}

private final class PathBox: @unchecked Sendable {
    private let lock = NSLock()
    private var storage = ""
    var value: String { lock.withLock { storage } }
    func set(_ next: String) { lock.withLock { storage = next } }
}

private final class HostSSHMockSocketServer: @unchecked Sendable {
    private let handler: @Sendable (String, String) -> Data

    init(handler: @escaping @Sendable (String, String) -> Data) {
        self.handler = handler
    }

    func connectClientFD() throws -> Int32 {
        var pair: [Int32] = [-1, -1]
        guard Darwin.socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0 else {
            throw MeshIPCError.daemonUnavailable
        }
        let clientFD = pair[0]
        let serverFD = pair[1]
        var yes: Int32 = 1
        _ = setsockopt(clientFD, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout<Int32>.size))
        _ = setsockopt(serverFD, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout<Int32>.size))
        DispatchQueue.global(qos: .userInitiated).async { [self] in
            self.handle(serverFD)
            Darwin.close(serverFD)
        }
        return clientFD
    }

    private func handle(_ fd: Int32) {
        var raw = Data()
        var buf = [UInt8](repeating: 0, count: 4096)
        let sep = Data("\r\n\r\n".utf8)
        while raw.range(of: sep) == nil {
            let n = buf.withUnsafeMutableBytes { Darwin.recv(fd, $0.baseAddress!, $0.count, 0) }
            if n <= 0 { break }
            raw.append(contentsOf: buf[0..<n])
        }
        guard let range = raw.range(of: sep) else { return }
        let firstLine = String(decoding: raw[..<range.lowerBound], as: UTF8.self)
            .components(separatedBy: "\r\n").first ?? ""
        let parts = firstLine.split(separator: " ")
        guard parts.count >= 2 else { return }
        let payload = handler(String(parts[0]), String(parts[1]))
        let head = "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: \(payload.count)\r\nConnection: close\r\n\r\n"
        var wire = Data(head.utf8)
        wire.append(payload)
        _ = wire.withUnsafeBytes { Darwin.send(fd, $0.baseAddress!, $0.count, 0) }
    }
}
