import AppKit
import Darwin
import SwiftUI
import SwiftTerm
import XCTest
@testable import SSHMonApp
@testable import SSHMonCore

final class MeshAppTests: XCTestCase {

    @MainActor
    func testDemoMeshControllerPopulatesDirectAndRelayPeers() async throws {
        _ = NSApplication.shared
        let model = AppModel(isDemo: true)
        defer { Task { await model.shutdown() } }

        let mesh = model.meshController
        XCTAssertTrue(mesh.status.running)
        XCTAssertTrue(mesh.status.loggedIn)
        XCTAssertTrue(mesh.status.signalConnected)
        XCTAssertEqual(mesh.status.peers.count, 2)

        let directPeer = try XCTUnwrap(mesh.status.peers.first { $0.linkType == .direct })
        let relayPeer = try XCTUnwrap(mesh.status.peers.first { $0.linkType == .relay })

        XCTAssertEqual(MeshDaemonController.linkBadgeText(for: directPeer), "🟢 P2P 直连 · 5ms")
        XCTAssertEqual(MeshDaemonController.linkBadgeText(for: relayPeer), "🟡 加密中继 · 29ms")
        XCTAssertEqual(mesh.onlinePeerCount, 2)
    }

    @MainActor
    func testAllowHostPTYRequiresDeviceOwnerAuthenticationBeforeUpdatingPolicy() async throws {
        let tempDir = URL(fileURLWithPath: "/tmp/sm-appmesh-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let sockPath = tempDir.appendingPathComponent("ctrl.sock").path

        let policyRecorder = PolicyStateRecorder()
        let ipcServer = AppMockUnixSocketPairServer { method, path, body in
            if method == "GET" && path == "/v1/status" {
                let st = MeshDaemonStatus(
                    running: true,
                    loggedIn: true,
                    serverUrl: "https://mesh.sshmon.app",
                    signalConnected: true,
                    selfNodeId: "node-local",
                    selfPolicy: policyRecorder.current
                )
                return try! MeshJSON.makeEncoder().encode(st)
            }
            if method == "PUT" && path == "/v1/self-policy" {
                let updated = try! MeshJSON.makeDecoder().decode(MeshNodeSelfPolicy.self, from: body)
                policyRecorder.record(updated)
                let st = MeshDaemonStatus(
                    running: true,
                    loggedIn: true,
                    serverUrl: "https://mesh.sshmon.app",
                    signalConnected: true,
                    selfNodeId: "node-local",
                    selfPolicy: updated
                )
                return try! MeshJSON.makeEncoder().encode(st)
            }
            return Data(#"{"ok":true}"#.utf8)
        }

        let authTracker = AuthPromptTracker(shouldApprove: false)
        let suiteName = "local.sshmon.tests.mesh.\(UUID().uuidString)"
        let testDefaults = UserDefaults(suiteName: suiteName)!
        defer { testDefaults.removePersistentDomain(forName: suiteName) }

        let customClient = MeshIPCClient(socketPath: sockPath, connectionProvider: { _ in try ipcServer.connectClientFD() })
        let controller = MeshDaemonController(
            isDemo: false,
            autoLaunchDaemon: false,
            customSocketPath: sockPath,
            customStateDirectory: tempDir.appendingPathComponent("state", isDirectory: true),
            ipcClient: customClient,
            defaults: testDefaults,
            ownerAuthenticator: { reason in
                authTracker.record(reason)
            }
        )
        defer { controller.shutdown() }

        await controller.refreshStatusSilently()
        XCTAssertFalse(controller.status.selfPolicy.allowHostPTY)

        // 1. Rejected Touch ID / password -> PUT /v1/self-policy must NOT be called
        var attemptPTY = controller.status.selfPolicy
        attemptPTY.allowHostPTY = true
        await controller.updateSelfPolicy(attemptPTY)

        XCTAssertEqual(authTracker.prompts.count, 1)
        XCTAssertTrue(authTracker.prompts[0].contains("开启本机直连终端授信"))
        XCTAssertEqual(policyRecorder.putCount, 0)
        XCTAssertFalse(controller.status.selfPolicy.allowHostPTY)

        // 2. Approved Touch ID / password -> PUT /v1/self-policy succeeds
        authTracker.setApproval(true)
        await controller.updateSelfPolicy(attemptPTY)

        XCTAssertEqual(authTracker.prompts.count, 2)
        XCTAssertEqual(policyRecorder.putCount, 1)
        XCTAssertTrue(controller.status.selfPolicy.allowHostPTY)

        // 3. Turning OFF allowHostPTY does not prompt Touch ID again
        attemptPTY.allowHostPTY = false
        await controller.updateSelfPolicy(attemptPTY)
        XCTAssertEqual(authTracker.prompts.count, 2)
        XCTAssertEqual(policyRecorder.putCount, 2)
        XCTAssertFalse(controller.status.selfPolicy.allowHostPTY)
    }

    @MainActor
    func testOneClickPeerSelfAndSubnetChannelAndDeepLinkAndArchiveRoundTrip() async throws {
        _ = NSApplication.shared
        let model = AppModel(isDemo: true)

        let peerNode = try XCTUnwrap(model.meshController.status.peers.first?.node)
        let initialCount = model.servers.count

        // 1-click add peer self host
        model.addOrSelectPeerSelfServer(peerNode)
        for _ in 0..<40 {
            if !model.isUpdatingServers && model.servers.count == initialCount + 1 { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(model.servers.count, initialCount + 1)
        let addedSelf = try XCTUnwrap(model.servers.first { $0.peerNodeID == peerNode.id && $0.isPeerSelfHost })
        XCTAssertEqual(addedSelf.host, "peer.local")
        XCTAssertNil(addedSelf.validationMessage)

        // Clicking again selects existing rather than duplicating
        model.addOrSelectPeerSelfServer(peerNode)
        XCTAssertEqual(model.servers.count, initialCount + 1)
        XCTAssertEqual(model.selectedID, addedSelf.id)

        // Preselect peer as subnet connector for adding internal server
        model.beginAddingServerViaPeer("peer-demo-relay")
        XCTAssertNil(model.selectedID)
        XCTAssertEqual(model.settingsRoute, .connection)
        XCTAssertEqual(model.pendingPeerNodeIDForNewServer, "peer-demo-relay")

        // Deep link sshmon://share/<code>?server=...
        let shareURL = try XCTUnwrap(URL(string: "sshmon://share/SM-7K9P-3M2W?server=https://mesh.sshmon.app"))
        let parsed = try XCTUnwrap(MeshShareLinkParser.parse(shareURL))
        model.handleMeshShareLink(parsed)
        XCTAssertEqual(model.settingsRoute, .mesh)
        try await Task.sleep(for: .milliseconds(40))
        XCTAssertTrue(model.meshController.status.receivedGrants.contains { $0.code == "SM-7K9P-3M2W" })

        // Config Archive export/import preserves distinct peerNodeIDs at overlapping internal IPs
        let subnetA = ServerDefinition(
            name: "lan-a-db",
            host: "192.168.1.50",
            port: 22,
            username: "postgres",
            authentication: .password,
            usesSSHConfig: false,
            peerNodeID: "peer-a",
            isPeerSelfHost: false
        )
        let subnetB = ServerDefinition(
            name: "lan-b-db",
            host: "192.168.1.50",
            port: 22,
            username: "postgres",
            authentication: .password,
            usesSSHConfig: false,
            peerNodeID: "peer-b",
            isPeerSelfHost: false
        )
        let archive = SSHMonConfigurationArchive(
            jumpChannels: [],
            servers: [addedSelf, subnetA, subnetB],
            defaultPanelPreferences: model.defaultPanelPreferences,
            dockPreferences: model.dockPreferences
        )
        let archiveData = try archive.encoded()
        let freshModel = AppModel(isDemo: true)
        let imported = try freshModel.importConfigurationData(archiveData)
        XCTAssertEqual(imported.addedServers, 3)

        let secondImport = try freshModel.importConfigurationData(archiveData)
        XCTAssertEqual(secondImport.addedServers, 0)

        await model.shutdown()
        await freshModel.shutdown()
    }

    @MainActor
    func testPeerSelfDirectTerminalLaunchesNetdAttachPTYInSwiftTerm() async throws {
        _ = NSApplication.shared
        let tempDir = URL(fileURLWithPath: "/tmp/sm-pty-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let mockNetd = tempDir.appendingPathComponent("sshmon-netd")
        let script = """
        #!/bin/sh
        if [ "$1" != "attach-pty" ] || [ "$2" != "--control-socket" ] || [ "$4" != "--peer" ]; then
          printf 'BAD_ARGS:%s\\r\\n' "$*"
          exit 3
        fi
        printf 'MESH_DIRECT_PTY_READY:%s\\r\\n' "$5"
        IFS= read -r line
        printf 'PEER_ECHO:%s\\r\\n' "$line"
        """
        try Data(script.utf8).write(to: mockNetd)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: mockNetd.path)

        let peerServer = ServerDefinition(
            name: "Studio Mac",
            host: "peer.local",
            port: 22,
            username: "",
            authentication: .agent,
            usesSSHConfig: false,
            peerNodeID: "node-studio-99",
            isPeerSelfHost: true
        )
        let sockPath = tempDir.appendingPathComponent("control.sock").path
        let session = SSHTerminalSession(
            server: peerServer,
            isDemo: false,
            presenter: AuthenticationPresenter(),
            netdURLProvider: { mockNetd },
            meshControlSocketProvider: { sockPath },
            ensureMeshDaemonReady: { true }
        )
        defer { session.stop() }

        XCTAssertTrue(session.isPeerDirect)
        XCTAssertEqual(session.userLabel, "组网直连")

        session.start()
        for _ in 0..<80 {
            if session.status == .connected && terminalText(session.terminal).contains("MESH_DIRECT_PTY_READY:node-studio-99") {
                break
            }
            try await Task.sleep(for: .milliseconds(25))
        }

        XCTAssertEqual(session.status, .connected)
        XCTAssertEqual(session.statusText, "直连终端")
        XCTAssertTrue(terminalText(session.terminal).contains("MESH_DIRECT_PTY_READY:node-studio-99"))

        session.terminal.send(source: session.terminal, data: Array("hello-mesh\r".utf8)[...])
        for _ in 0..<80 {
            if terminalText(session.terminal).contains("PEER_ECHO:hello-mesh") {
                break
            }
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertTrue(terminalText(session.terminal).contains("PEER_ECHO:hello-mesh"))
    }

    @MainActor
    func testSettingsViewRendersMeshCenterAndPeerRoutesCleanly() async throws {
        _ = NSApplication.shared
        let model = AppModel(isDemo: true)
        let rect = NSRect(x: 0, y: 0, width: 1040, height: 780)
        let window = NSWindow(contentRect: rect, styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }

        model.settingsRoute = .mesh
        let hosting = NSHostingView(rootView: SettingsView(model: model))
        hosting.frame = rect
        window.contentView = hosting
        hosting.layoutSubtreeIfNeeded()
        XCTAssertGreaterThan(hosting.fittingSize.width, 0)

        model.beginAddingServerViaPeer("peer-demo-direct")
        hosting.layoutSubtreeIfNeeded()

        await model.shutdown()
    }

    @MainActor
    func testNetdBinaryLookupAndIdleSleepConnectorToggle() throws {
        let tempDir = URL(fileURLWithPath: "/tmp/sm-netd-lookup-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let missing = tempDir.appendingPathComponent("missing/sshmon-netd")
        let fallbackExec = tempDir.appendingPathComponent(".build/mesh/sshmon-netd")
        try FileManager.default.createDirectory(at: fallbackExec.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("#!/bin/sh\nexit 0\n".utf8).write(to: fallbackExec)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fallbackExec.path)

        XCTAssertEqual(SSHAppSupport.netdURL(candidates: [missing, fallbackExec]), fallbackExec)
        XCTAssertNil(SSHAppSupport.netdURL(candidates: [missing]))

        let mesh = MeshDaemonController(isDemo: true)
        XCTAssertTrue(mesh.sleepAssertionActive)
        mesh.setPreventSleepWhenConnector(false)
        XCTAssertFalse(mesh.sleepAssertionActive)
        mesh.setPreventSleepWhenConnector(true)
        XCTAssertTrue(mesh.sleepAssertionActive)
        mesh.shutdown()
    }

    @MainActor
    private func terminalText(_ terminal: TerminalView) -> String {
        String(decoding: terminal.getTerminal().getBufferAsData(), as: UTF8.self)
    }
}

private final class PolicyStateRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var policy = MeshNodeSelfPolicy(allowHostMetrics: true, allowHostPTY: false, actAsConnector: false)
    private var puts = 0

    var current: MeshNodeSelfPolicy {
        lock.lock(); defer { lock.unlock() }
        return policy
    }

    var putCount: Int {
        lock.lock(); defer { lock.unlock() }
        return puts
    }

    func record(_ next: MeshNodeSelfPolicy) {
        lock.lock()
        policy = next
        puts += 1
        lock.unlock()
    }
}

private final class AuthPromptTracker: @unchecked Sendable {
    private let lock = NSLock()
    private var approve: Bool
    private(set) var prompts: [String] = []

    init(shouldApprove: Bool) {
        self.approve = shouldApprove
    }

    func setApproval(_ value: Bool) {
        lock.lock(); approve = value; lock.unlock()
    }

    func record(_ reason: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        prompts.append(reason)
        return approve
    }
}

private final class AppMockUnixSocketPairServer: @unchecked Sendable {
    private let handler: @Sendable (String, String, Data) -> Data

    init(handler: @escaping @Sendable (String, String, Data) -> Data) {
        self.handler = handler
    }

    func connectClientFD() throws -> Int32 {
        var pair: [Int32] = [-1, -1]
        guard Darwin.socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0 else {
            throw MeshIPCError.daemonUnavailable
        }
        let clientFD = pair[0]
        let serverFD = pair[1]
        DispatchQueue.global(qos: .userInitiated).async { [self] in
            self.serve(serverFD)
            Darwin.close(serverFD)
        }
        return clientFD
    }

    private func serve(_ fd: Int32) {
        var yes: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout<Int32>.size))
        var raw = Data()
        var buf = [UInt8](repeating: 0, count: 4096)
        let sep = Data("\r\n\r\n".utf8)
        var expected: Int?

        while true {
            let n = buf.withUnsafeMutableBytes { Darwin.recv(fd, $0.baseAddress!, $0.count, 0) }
            if n <= 0 { break }
            raw.append(contentsOf: buf[0..<n])
            if expected == nil, let range = raw.range(of: sep) {
                let headerStr = String(decoding: raw[..<range.lowerBound], as: UTF8.self)
                var cl = 0
                for line in headerStr.components(separatedBy: "\r\n") where line.lowercased().hasPrefix("content-length:") {
                    cl = Int(line.dropFirst("content-length:".count).trimmingCharacters(in: .whitespaces)) ?? 0
                }
                expected = range.upperBound + cl
            }
            if let expected, raw.count >= expected { break }
        }
        guard let range = raw.range(of: sep) else { return }
        let firstLine = String(decoding: raw[..<range.lowerBound], as: UTF8.self).components(separatedBy: "\r\n").first ?? ""
        let parts = firstLine.split(separator: " ")
        guard parts.count >= 2 else { return }
        let payload = handler(String(parts[0]), String(parts[1]), Data(raw[range.upperBound...]))
        let header = "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: \(payload.count)\r\nConnection: close\r\n\r\n"
        let out = Data(header.utf8) + payload
        _ = out.withUnsafeBytes { Darwin.send(fd, ptr_base($0), $0.count, 0) }
    }

    private func ptr_base(_ raw: UnsafeRawBufferPointer) -> UnsafeRawPointer {
        raw.baseAddress!
    }
}
