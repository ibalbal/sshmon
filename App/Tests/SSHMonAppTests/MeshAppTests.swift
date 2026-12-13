import AppKit
import Darwin
import SwiftUI
import SwiftTerm
import XCTest
@testable import SSHMonApp
@testable import SSHMonCore
@testable import SSHMonSSHMac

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

        let directPeer = try XCTUnwrap(mesh.status.peers.first { $0.route?.kind == .meshDirect || $0.route?.kind == .lan })
        let relayPeer = try XCTUnwrap(mesh.status.peers.first { $0.route?.kind == .meshRelay })

        let relay = AirTTYRouteBadgeSource.host(sessions: [], isMesh: true, peerRoute: relayPeer.route)
        XCTAssertEqual(directPeer.route?.rttMs, 5)
        XCTAssertEqual(relay.summary(languageCode: "zh"), "Mesh 中继 · 29 ms")
        XCTAssertEqual(mesh.onlinePeerCount, 2)
    }

    @MainActor
    func testAllowHostPTYRequiresDeviceOwnerAuthenticationBeforeUpdatingPolicy() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("sm-appmesh-\(UUID().uuidString.prefix(8))", isDirectory: true)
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
        let suiteName = "com.sshmon.tests.mesh.\(UUID().uuidString)"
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
        addTeardownBlock { @MainActor in await controller.shutdown() }

        await controller.refreshStatusSilently()
        XCTAssertFalse(controller.status.selfPolicy.allowHostPTY)

        var attemptPTY = controller.status.selfPolicy
        attemptPTY.allowHostPTY = true
        await controller.updateSelfPolicy(attemptPTY)

        XCTAssertEqual(authTracker.prompts.count, 1)
        XCTAssertTrue(authTracker.prompts[0].contains("开启本机直连终端授信"))
        XCTAssertEqual(policyRecorder.putCount, 0)
        XCTAssertFalse(controller.status.selfPolicy.allowHostPTY)

        authTracker.setApproval(true)
        await controller.updateSelfPolicy(attemptPTY)

        XCTAssertEqual(authTracker.prompts.count, 2)
        XCTAssertEqual(policyRecorder.putCount, 1)
        XCTAssertTrue(controller.status.selfPolicy.allowHostPTY)

        attemptPTY.allowHostPTY = false
        await controller.updateSelfPolicy(attemptPTY)
        XCTAssertEqual(authTracker.prompts.count, 2)
        XCTAssertEqual(policyRecorder.putCount, 2)
        XCTAssertFalse(controller.status.selfPolicy.allowHostPTY)

        authTracker.setApproval(false)
        var attemptConnector = controller.status.selfPolicy
        attemptConnector.actAsConnector = true
        attemptConnector.subnetPolicy.mode = .lanAuto
        await controller.updateSelfPolicy(attemptConnector)
        XCTAssertEqual(authTracker.prompts.count, 3)
        XCTAssertFalse(controller.status.selfPolicy.actAsConnector)

        authTracker.setApproval(true)
        await controller.updateSelfPolicy(attemptConnector)
        XCTAssertEqual(authTracker.prompts.count, 4)
        XCTAssertTrue(controller.status.selfPolicy.actAsConnector)
    }

    @MainActor
    func testOneClickPeerSelfAndSubnetChannelAndDeepLinkAndArchiveRoundTrip() async throws {
        _ = NSApplication.shared
        let model = AppModel(isDemo: true)

        let peerNode = try XCTUnwrap(model.meshController.status.peers.first?.node)
        let initialCount = model.servers.count

        model.addOrSelectPeerSelfServer(peerNode)
        for _ in 0..<40 {
            if !model.isUpdatingServers && model.servers.count == initialCount + 1 { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(model.servers.count, initialCount + 1)
        let addedSelf = try XCTUnwrap(model.servers.first { $0.peerNodeID == peerNode.id && $0.isPeerSelfHost })
        XCTAssertEqual(addedSelf.host, "peer.local")
        XCTAssertNil(addedSelf.validationMessage)

        model.addOrSelectPeerSelfServer(peerNode)
        XCTAssertEqual(model.servers.count, initialCount + 1)
        XCTAssertEqual(model.selectedID, addedSelf.id)

        model.beginAddingServerViaPeer("peer-demo-relay")
        XCTAssertNil(model.selectedID)
        XCTAssertEqual(model.settingsRoute, .connection)
        XCTAssertEqual(model.pendingPeerNodeIDForNewServer, "peer-demo-relay")

        let shareURL = try XCTUnwrap(URL(string: "airtty://share/AT-7K9P-3M2W?server=https://mesh.sshmon.app"))
        let parsed = try XCTUnwrap(MeshShareLinkParser.parse(shareURL))
        model.handleMeshShareLink(parsed)
        XCTAssertEqual(model.settingsRoute, .mesh)
        try await Task.sleep(for: .milliseconds(40))
        XCTAssertTrue(model.meshController.status.receivedGrants.contains { $0.code == "AT-7K9P-3M2W" })

        let subnetA = ServerDefinition(
            name: "lan-a-db", host: "192.168.1.50", port: 22, username: "postgres",
            authentication: .password, usesSSHConfig: false, peerNodeID: "peer-a", isPeerSelfHost: false
        )
        let subnetB = ServerDefinition(
            name: "lan-b-db", host: "192.168.1.50", port: 22, username: "postgres",
            authentication: .password, usesSSHConfig: false, peerNodeID: "peer-b", isPeerSelfHost: false
        )
        let archive = SSHMonConfigurationArchive(
            jumpChannels: [], servers: [addedSelf, subnetA, subnetB],
            defaultPanelPreferences: model.defaultPanelPreferences, dockPreferences: model.dockPreferences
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
    func testNetdBinaryLookupAndIdleSleepConnectorToggle() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("sm-netd-lookup-\(UUID().uuidString.prefix(8))", isDirectory: true)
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
        await mesh.shutdown()
    }

    @MainActor
    func testCrossDeviceSettingsPageRendersCloudSyncCardCleanly() async throws {
        _ = NSApplication.shared
        let model = AppModel(isDemo: true)
        defer { Task { await model.shutdown() } }

        XCTAssertEqual(GlobalSettingsPage.system.rawValue, "跨端与系统")
        XCTAssertEqual(GlobalSettingsPage.system.pageTitle, "跨端协同与系统")
        XCTAssertTrue(GlobalSettingsPage.system.pageSubtitle.contains("iPhone / iPad"))
        XCTAssertFalse(GlobalSettingsPage.system.pageSubtitle.localizedCaseInsensitiveContains("watch"))

        let rect = NSRect(x: 0, y: 0, width: 1040, height: 780)
        let window = NSWindow(contentRect: rect, styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }

        model.showGlobalSettings(page: .system)
        let hosting = NSHostingView(rootView: SettingsView(model: model))
        hosting.frame = rect
        window.contentView = hosting
        hosting.layoutSubtreeIfNeeded()
        XCTAssertGreaterThan(hosting.fittingSize.width, 0)

        await model.meshController.logout()
        hosting.layoutSubtreeIfNeeded()
    }

    @MainActor
    func testIdentitiesRouteUnifiedAccountSheetArchiveAndServerEditorIntegration() async throws {
        _ = NSApplication.shared
        let suiteName = "com.sshmon.tests.servereditor.\(UUID().uuidString)"
        let testDefaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { testDefaults.removePersistentDomain(forName: suiteName) }

        let sharedDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("sm-editor-shared-\(UUID().uuidString.prefix(8))", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: sharedDir) }

        let model = AppModel(
            isDemo: false,
            sharedDirectory: sharedDir,
            autoLaunchMeshDaemon: false,
            customDefaults: testDefaults,
            initialServers: []
        )

        // 1. Unified account modal state via MeshDaemonController
        XCTAssertFalse(model.meshController.isAccountSheetPresented)
        model.meshController.presentAccountSheet(registerMode: true)
        XCTAssertTrue(model.meshController.isAccountSheetPresented)
        XCTAssertTrue(model.meshController.accountSheetRegisterMode)
        model.meshController.dismissAccountSheet()
        XCTAssertFalse(model.meshController.isAccountSheetPresented)

        // 2. Identity creation + ServerEditorSheet.makeInitialDraft default selection
        let savedIdentity = try model.saveIdentity(
            SSHIdentityProfile(
                name: "生产通用密钥",
                username: "ubuntu",
                authentication: .privateKey,
                privateKeyPath: SSHIdentityProfile.keychainPrivateKeyPath(for: UUID()),
                publicKey: "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAITestKey ubuntu@prod",
                fingerprint: "SHA256:TestFingerprint123"
            ),
            credentialStore: nil
        )
        XCTAssertEqual(model.identities.count, 1)

        model.selectServer(nil)
        let freshDraft = ServerEditorSheet.makeInitialDraft(for: model)
        XCTAssertEqual(freshDraft.identityID, savedIdentity.id)
        XCTAssertEqual(freshDraft.username, "ubuntu")
        XCTAssertEqual(freshDraft.authentication, .privateKey)

        // 3. Manual sync validation requires mandatory identity name
        let missingNameErr = IdentityCredentialSelectorSection.validateManualSync(
            identityID: nil,
            saveAsIdentity: true,
            newIdentityName: "   "
        )
        XCTAssertEqual(missingNameErr?.field, .newIdentityName)
        XCTAssertNil(IdentityCredentialSelectorSection.validateManualSync(
            identityID: nil,
            saveAsIdentity: true,
            newIdentityName: "运维 root 账号"
        ))

        // 4. Smart Summary Pills for collapsible Advanced section + new-server restoreAtLaunch
        var customDraft = ServerDefinition(
            name: "prod-db",
            host: "10.0.1.20",
            port: 22,
            username: "ubuntu",
            authentication: .privateKey,
            usesSSHConfig: false,
            connectionTimeoutSeconds: 60,
            portForwards: [
                SSHPortForwardRule(enabled: true, label: "PG", kind: .local, bindHost: "127.0.0.1", bindPort: 15432, targetHost: "127.0.0.1", targetPort: 5432)
            ],
            identityID: savedIdentity.id
        )
        let defaultPills = ServerInspectorAdvancedSection.summaryPills(
            for: ServerDefinition(host: "10.0.1.20", username: "ubuntu", usesSSHConfig: false),
            restoreAtLaunch: false
        )
        XCTAssertTrue(defaultPills.isEmpty)

        let customPills = ServerInspectorAdvancedSection.summaryPills(
            for: customDraft,
            restoreAtLaunch: true,
            bypassOverride: .on
        )
        XCTAssertEqual(customPills.map(\.id), ["forwards", "restore", "tun", "timeout"])
        XCTAssertTrue(customPills.contains { $0.text == "⇄ 1 条转发" })
        XCTAssertTrue(customPills.contains { $0.text == "自启恢复" })

        customDraft.connectionTimeoutSeconds = 2
        XCTAssertTrue(ServerInspectorAdvancedSection.hasValidationIssue(in: customDraft))
        customDraft.connectionTimeoutSeconds = 60

        // New server restoreAtLaunch persists even before async session creation completes
        model.applyRestoreAtLaunchPreference(hostID: customDraft.id, enabled: true)
        model.save(server: customDraft, connect: false, reveal: false)
        for _ in 0..<50 where model.isUpdatingServers {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(model.restoreHostIDs.contains(customDraft.id))

        // 5. Export & import archive round-trips identities + jumpChannels + servers cleanly
        let jump = SSHJumpChannel(
            name: "BJ Bastion",
            host: "203.0.113.5",
            port: 2222,
            username: "",
            authentication: .privateKey,
            identityFile: savedIdentity.privateKeyPath,
            identityID: savedIdentity.id
        )
        model.saveJumpChannel(jump)
        for _ in 0..<50 where model.isUpdatingServers {
            try await Task.sleep(for: .milliseconds(10))
        }

        let exportedData = try model.exportConfigurationData()
        let restoredSuite = "com.sshmon.tests.servereditor.restore.\(UUID().uuidString)"
        let restoredDefaults = try XCTUnwrap(UserDefaults(suiteName: restoredSuite))
        defer { restoredDefaults.removePersistentDomain(forName: restoredSuite) }

        let targetModel = AppModel(
            isDemo: false,
            sharedDirectory: sharedDir,
            autoLaunchMeshDaemon: false,
            customDefaults: restoredDefaults,
            initialServers: []
        )
        let firstImport = try targetModel.importConfigurationData(exportedData)
        XCTAssertEqual(firstImport.addedIdentities, 1)
        XCTAssertEqual(firstImport.addedChannels, 1)
        XCTAssertEqual(firstImport.addedServers, 1)
        XCTAssertEqual(targetModel.identities.first?.name, "生产通用密钥")
        XCTAssertEqual(targetModel.servers.first?.identityID, savedIdentity.id)
        XCTAssertEqual(targetModel.jumpChannels.first?.identityID, savedIdentity.id)

        let secondImport = try targetModel.importConfigurationData(exportedData)
        XCTAssertEqual(secondImport.addedIdentities, 0)
        XCTAssertEqual(secondImport.addedChannels, 0)
        XCTAssertEqual(secondImport.addedServers, 0)

        // 6. SettingsView renders .identities route and Add/Edit ServerEditorSheet cleanly
        let rect = NSRect(x: 0, y: 0, width: 1040, height: 780)
        let window = NSWindow(contentRect: rect, styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }

        model.settingsRoute = .identities
        let hosting = NSHostingView(rootView: SettingsView(model: model))
        hosting.frame = rect
        window.contentView = hosting
        hosting.layoutSubtreeIfNeeded()
        XCTAssertGreaterThan(hosting.fittingSize.width, 0)

        model.settingsRoute = .connection
        model.selectServer(customDraft.id)
        hosting.layoutSubtreeIfNeeded()

        await model.shutdown()
        await targetModel.shutdown()
    }

    @MainActor
    func terminalText(_ terminal: TerminalView) -> String {
        String(decoding: terminal.getTerminal().getBufferAsData(), as: UTF8.self)
    }
}

private final class PolicyStateRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var policy = MeshNodeSelfPolicy(allowHostMetrics: true, allowHostPTY: false, actAsConnector: false)
    private var puts = 0

    var current: MeshNodeSelfPolicy { lock.withLock { policy } }
    var putCount: Int { lock.withLock { puts } }

    func record(_ next: MeshNodeSelfPolicy) {
        lock.withLock { policy = next; puts += 1 }
    }
}

private final class AuthPromptTracker: @unchecked Sendable {
    private let lock = NSLock()
    private var approve: Bool
    private(set) var prompts: [String] = []

    init(shouldApprove: Bool) { self.approve = shouldApprove }
    func setApproval(_ value: Bool) { lock.withLock { approve = value } }
    func record(_ reason: String) -> Bool { lock.withLock { prompts.append(reason); return approve } }
}

private final class AppMockUnixSocketPairServer: @unchecked Sendable {
    private static let instanceID = "app-mesh-fixture"
    private let handler: @Sendable (String, String, Data) -> Data
    init(handler: @escaping @Sendable (String, String, Data) -> Data) { self.handler = handler }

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
        let headerLines = String(decoding: raw[..<range.lowerBound], as: UTF8.self).components(separatedBy: "\r\n")
        let firstLine = headerLines.first ?? ""
        let parts = firstLine.split(separator: " ")
        guard parts.count >= 2 else { return }
        let protocolHeader = headerLines.dropFirst().first { $0.lowercased().hasPrefix("airtty-protocol:") }?
            .trimmingCharacters(in: .whitespaces).lowercased()
        XCTAssertEqual(protocolHeader, "airtty-protocol: \(AirTTYProtocolHandshake.local.protocolVersion)")
        let method = String(parts[0])
        let path = String(parts[1])
        let payload: Data
        if method == "GET" && path == "/v1/conn/hello" {
            let hello = AirTTYControlHello(protocol: .local, instanceId: Self.instanceID)
            payload = try! AirTTYConnectionJSON.makeEncoder().encode(hello)
        } else {
            payload = handler(method, path, Data(raw[range.upperBound...]))
        }
        let header = "HTTP/1.1 200 OK\r\nAirTTY-Instance: \(Self.instanceID)\r\nContent-Type: application/json\r\nContent-Length: \(payload.count)\r\nConnection: close\r\n\r\n"
        let out = Data(header.utf8) + payload
        _ = out.withUnsafeBytes { Darwin.send(fd, $0.baseAddress!, $0.count, 0) }
    }
}
