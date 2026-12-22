import AppKit
import Foundation
import XCTest
@testable import SwiftTerm
@testable import SSHMonApp
@testable import SSHMonCore
@testable import SSHMonSSHMac
import SSHMonTestSupport

final class MacAppStoreSandboxComplianceTests: XCTestCase {

    // MARK: - 1. In-Process Terminal Stream & Debounced Live Resize on SSHShellView

    @MainActor
    func testInProcessTerminalStreamAndDebouncedResizeOnSSHShellView() async throws {
        _ = NSApplication.shared
        let view = SSHShellView(frame: NSRect(x: 0, y: 0, width: 640, height: 320))
        XCTAssertFalse(view.process.running, "In-process terminal mode must not spawn a child LocalProcess")
        XCTAssertFalse(view.isSessionRunning)

        var running = true
        var sentChunks: [[UInt8]] = []
        var resizeEvents: [(cols: Int, rows: Int)] = []
        var terminateCount = 0
        var activityBytes = 0
        var observedOutgoing: [UInt8] = []

        view.outputActivityReceived = { count, _ in activityBytes += count }
        view.outgoingDataObserver = { observedOutgoing.append(contentsOf: $0) }
        view.inProcessCallbacks = SSHShellView.InProcessTerminalCallbacks(
            isRunning: { running },
            sendData: { bytes, _ in sentChunks.append(bytes) },
            deliverData: { bytes in sentChunks.append(bytes); return running },
            resize: { cols, rows in resizeEvents.append((cols: cols, rows: rows)) },
            terminate: { running = false; terminateCount += 1 }
        )

        XCTAssertTrue(view.isSessionRunning)
        XCTAssertFalse(view.process.running)

        let banner = "inproc-mas-ready$ echo ok\r\n"
        view.receiveInProcessOutput(Array(banner.utf8))
        XCTAssertTrue(String(decoding: view.getTerminal().getBufferAsData(), as: UTF8.self).contains("inproc-mas-ready$ echo ok"))
        XCTAssertEqual(activityBytes, banner.utf8.count)

        view.sendSessionBytes(Array("uname -a\r".utf8))
        let directCommand: [UInt8] = Array("pwd\r".utf8)
        view.send(source: view, data: directCommand[...])
        XCTAssertEqual(sentChunks.map { String(decoding: $0, as: UTF8.self) }, ["uname -a\r", "pwd\r"])
        XCTAssertEqual(String(decoding: observedOutgoing, as: UTF8.self), "uname -a\rpwd\r")
        XCTAssertFalse(view.process.running)

        let cellWidth = max(view.cellDimension.width, 7)
        let baseWidth = view.bounds.width
        view.isInteractiveDividerResizing = true
        for step in 1...3 {
            view.setFrameSize(NSSize(width: baseWidth + CGFloat(step * 6) * cellWidth, height: 320))
            if step < 3 { try await Task.sleep(for: .milliseconds(35)) }
        }
        XCTAssertTrue(resizeEvents.isEmpty, "Continuous divider drag must defer in-process resize via trailing debounce")
        XCTAssertTrue(view.hasPendingWinSizeForTesting)
        XCTAssertTrue(view.isLiveResizeHUDVisible)

        try await Task.sleep(for: .milliseconds(210))
        XCTAssertEqual(resizeEvents.count, 1)
        XCTAssertEqual(resizeEvents.last?.cols, view.getTerminal().cols)
        XCTAssertEqual(resizeEvents.last?.rows, view.getTerminal().rows)
        XCTAssertFalse(view.hasPendingWinSizeForTesting)

        view.setFrameSize(NSSize(width: baseWidth + CGFloat(24) * cellWidth, height: 360))
        XCTAssertEqual(resizeEvents.count, 1)
        XCTAssertTrue(view.hasPendingWinSizeForTesting)
        view.isInteractiveDividerResizing = false
        XCTAssertEqual(resizeEvents.count, 2)
        XCTAssertEqual(resizeEvents.last?.cols, view.getTerminal().cols)
        XCTAssertEqual(resizeEvents.last?.rows, view.getTerminal().rows)
        XCTAssertFalse(view.hasPendingWinSizeForTesting)

        view.stopActiveSession()
        XCTAssertEqual(terminateCount, 1)
        XCTAssertNil(view.inProcessCallbacks)
        XCTAssertFalse(view.isSessionRunning)
        XCTAssertFalse(view.process.running)
        view.stopActiveSession()
        XCTAssertEqual(terminateCount, 1, "Repeated stopActiveSession must be idempotent")
    }

    // MARK: - 2. SSH Config Import, Keychain Key URI / Bookmark Round-Trip & Deduplication

    @MainActor
    func testSSHConfigImportIntoAppModelWithKeychainKeyAndDeduplication() async throws {
        let suiteName = "com.sshmon.tests.mas.sshimport.\(UUID().uuidString)"
        let suiteDefaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { suiteDefaults.removePersistentDomain(forName: suiteName) }

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("sshmon-mas-import-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let sharedDir = tempDir.appendingPathComponent("shared", isDirectory: true)
        let keyURL = tempDir.appendingPathComponent("id_ed25519_mas_test")
        let pubURL = tempDir.appendingPathComponent("id_ed25519_mas_test.pub")
        let testPEM = "-----BEGIN OPENSSH PRIVATE KEY-----\nb3BlbnNzaC1rZXktdjEAAAAABG5vbmU=\n-----END OPENSSH PRIVATE KEY-----\n"
        let testPub = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAITestMASImportedKey mas@test"
        try Data(testPEM.utf8).write(to: keyURL)
        try Data(testPub.utf8).write(to: pubURL)

        let sshConfig = """
        # Global defaults inherited by concrete hosts
        Host *
            User globalops
            Port 2200
            ConnectTimeout 20
        Host prod-api
            HostName 10.20.30.40
            User deploy
            Port 2222
            IdentityFile "\(keyURL.path)"
        Host staging-db
            HostName db.staging.internal
            ProxyJump bastion.internal
        Host extra-worker
            HostName 10.20.30.99
            User worker
        Host *.wildcard.internal
            User ignored-wildcard
        """

        let parsed = SSHConfigImporter.parse(sshConfig)
        XCTAssertEqual(parsed.map(\.alias), ["prod-api", "staging-db", "extra-worker"])
        XCTAssertEqual(parsed[0].hostName, "10.20.30.40")
        XCTAssertEqual(parsed[0].port, 2222)
        XCTAssertEqual(parsed[0].username, "deploy")
        XCTAssertEqual(parsed[0].identityFile, keyURL.path)
        XCTAssertEqual(parsed[0].connectTimeout, 20)
        XCTAssertEqual(parsed[1].hostName, "db.staging.internal")
        XCTAssertEqual(parsed[1].port, 2200)
        XCTAssertEqual(parsed[1].username, "globalops")
        XCTAssertEqual(parsed[1].proxyJump, "bastion.internal")
        XCTAssertNil(parsed[1].identityFile)

        let store = CredentialsStore(allowInteraction: false)
        var importedAccount: String?
        defer {
            if let importedAccount { try? store.delete(reference: importedAccount) }
        }

        let model = AppModel(
            isDemo: false, sharedDirectory: sharedDir, autoLaunchMeshDaemon: false,
            customDefaults: suiteDefaults, initialServers: []
        )

        let first = model.importSSHConfigHosts(parsed, selectedIDs: ["prod-api", "staging-db"])
        XCTAssertEqual(first.added, 2)
        XCTAssertEqual(first.skipped, 0)
        XCTAssertEqual(model.servers.count, 2)
        XCTAssertNil(model.servers.first { $0.name == "extra-worker" })

        let prod = try XCTUnwrap(model.servers.first { $0.name == "prod-api" })
        let staging = try XCTUnwrap(model.servers.first { $0.name == "staging-db" })

        XCTAssertEqual(prod.enginePreference, .auto)
        XCTAssertFalse(prod.usesSSHConfig)
        XCTAssertEqual(prod.authentication, .privateKey)
        XCTAssertEqual(staging.enginePreference, .auto)
        XCTAssertFalse(staging.usesSSHConfig)
        XCTAssertEqual(staging.port, 2200)
        XCTAssertEqual(staging.username, "globalops")

        if first.keysImportedToKeychain == 1 {
            XCTAssertTrue(prod.usesKeychainPrivateKey)
            XCTAssertEqual(prod.privateKeyPath, ServerDefinition.keychainPrivateKeyPath(for: prod.id))
            XCTAssertNil(prod.privateKeyBookmarkBase64)
            let field = CredentialsStore.sshPrivateKeyReference(for: prod.id)
            let revision = try XCTUnwrap(prod.credentialFields?[field])
            importedAccount = try XCTUnwrap(CredentialRevisionStore.account(field, revision: revision))
            XCTAssertEqual(revision, prod.credentialRevision)
            XCTAssertNil(try store.readSSHPrivateKey(for: prod.id))
            let live = try XCTUnwrap(model.states[prod.id]?.server)
            XCTAssertEqual(live, prod)
            XCTAssertEqual(store.resolvePrivateKeyPEM(for: live.sshConfiguration()), testPEM)
            XCTAssertEqual(model.cachedKeychainPublicKey(for: prod.id)?.publicKey, testPub)
        } else {
            XCTAssertEqual(prod.privateKeyPath, keyURL.path)
        }

        let second = model.importSSHConfigHosts(parsed, selectedIDs: ["prod-api", "staging-db", "extra-worker"])
        XCTAssertEqual(second.added, 1)
        XCTAssertEqual(second.skipped, 2)
        let third = model.importSSHConfigHosts(parsed, selectedIDs: ["prod-api", "staging-db", "extra-worker"])
        XCTAssertEqual(third.added, 0)
        XCTAssertEqual(third.skipped, 3)

        let bookmarkBase64 = try keyURL.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil)
            .base64EncodedString()
        let bookmarkServer = ServerDefinition(
            name: "bookmark-key-host", host: "10.20.30.55", port: 22, username: "deploy",
            authentication: .privateKey, privateKeyPath: keyURL.path, usesSSHConfig: false,
            enginePreference: .auto, privateKeyBookmarkBase64: bookmarkBase64
        )
        let keychainURIServerID = UUID()
        let keychainURIServer = ServerDefinition(
            id: keychainURIServerID, name: "keychain-uri-host", host: "10.20.30.56", port: 22, username: "deploy",
            authentication: .privateKey, privateKeyPath: ServerDefinition.keychainPrivateKeyPath(for: keychainURIServerID),
            usesSSHConfig: false, enginePreference: .auto
        )
        for extra in [bookmarkServer, keychainURIServer] {
            model.save(server: extra, connect: false, reveal: false)
            await waitUntilServerUpdateFinishes(model)
        }
        await model.shutdown()

        let reloaded = AppModel(
            isDemo: false, sharedDirectory: sharedDir, autoLaunchMeshDaemon: false, customDefaults: suiteDefaults
        )
        XCTAssertEqual(reloaded.servers.count, 5)
        if importedAccount != nil {
            let saved = try XCTUnwrap(reloaded.servers.first { $0.id == prod.id })
            XCTAssertEqual(saved.credentialFields, prod.credentialFields)
            let credentials = AirTTYMacCredentials.resolveEndpointCredentials(
                for: saved.sshConfiguration(), credentialStore: store)
            XCTAssertEqual(credentials?.privateKeyPEM, testPEM)
        }
        let reloadedBookmark = try XCTUnwrap(reloaded.servers.first { $0.id == bookmarkServer.id })
        XCTAssertEqual(reloadedBookmark.privateKeyBookmarkBase64, bookmarkBase64)
        XCTAssertEqual(reloadedBookmark.enginePreference, .auto)
        XCTAssertFalse(reloadedBookmark.usesSSHConfig)
        let bookmarkConfig = reloadedBookmark.sshConfiguration()
        XCTAssertEqual(bookmarkConfig.privateKeyBookmarkBase64, bookmarkBase64)
        XCTAssertEqual(CredentialsStore.resolvePrivateKeyPEM(for: bookmarkConfig, credentialStore: nil), testPEM)

        let reloadedKeychain = try XCTUnwrap(reloaded.servers.first { $0.id == keychainURIServer.id })
        XCTAssertTrue(reloadedKeychain.usesKeychainPrivateKey)
        XCTAssertEqual(reloadedKeychain.privateKeyPath, "keychain://server/\(keychainURIServerID.uuidString.lowercased())")

        for server in reloaded.servers {
            reloaded.delete(server: server)
            await waitUntilServerUpdateFinishes(reloaded)
        }
        XCTAssertTrue(reloaded.servers.isEmpty, "delete(server:) failed: \(reloaded.credentialMessage)")
        XCTAssertTrue(reloaded.states.isEmpty)
        XCTAssertTrue(reloaded.connections.isEmpty)
        XCTAssertNil(reloaded.cachedKeychainPublicKey(for: prod.id))
        if let importedAccount { XCTAssertNil(try store.read(reference: importedAccount)) }
        await reloaded.shutdown()

        let afterDelete = AppModel(
            isDemo: false, sharedDirectory: sharedDir, autoLaunchMeshDaemon: false, customDefaults: suiteDefaults
        )
        XCTAssertTrue(afterDelete.servers.isEmpty)
        await afterDelete.shutdown()
    }

    // MARK: - 3. In-Process Mesh IPC Client Status Dispatch via Mock Backend

    func testInProcessMeshIPCClientDispatchesStatusViaMockBackend() async throws {
        let expectedPeer = MeshPeerRuntimeStatus(
            node: MeshNodeInfo(
                id: "peer-linux-01", ownerUsername: "alice", name: "prod-eu-01",
                hostname: "prod-eu-01.internal", osType: "linux", version: "0.7.9",
                online: true, allowHostMetrics: true, allowHostPTY: true
            ),
            route: AirTTYRoute(kind: .meshDirect, engine: .netd, rttMs: 12, peerService: .peer, observedAt: .now), remoteAddr: "203.0.113.10:41641"
        )
        let expectedStatus = MeshDaemonStatus(
            running: true, version: "0.7.9", pid: 0, loggedIn: true,
            serverUrl: "https://mesh.example.test", signalConnected: true,
            selfNodeId: "node-mas-inproc", selfPublicKey: "pub-mas-inproc", selfNatType: .easyCone,
            selfPolicy: MeshNodeSelfPolicy(allowHostMetrics: true, allowHostPTY: false, actAsConnector: false),
            netPrefs: MeshNetPreferences(enablePortMap: true, enablePublicStun: true, directOnly: false),
            portMapStatus: "mapped", udpRelayActive: false,
            user: MeshUserInfo(id: "u-1", username: "alice"), peers: [expectedPeer]
        )
        let statusBodyJSON = String(decoding: try MeshJSON.makeEncoder().encode(expectedStatus), as: UTF8.self)
        let mock = MockMeshControlBackend(statusBodyJSON: statusBodyJSON)
        let client = InProcessMeshIPCClient(meshCall: mock.meshCall)

        let decoded = try await client.status(timeout: 5)
        XCTAssertTrue(decoded.running && decoded.loggedIn && decoded.signalConnected)
        XCTAssertEqual(decoded.version, "0.7.9")
        XCTAssertEqual(decoded.serverUrl, "https://mesh.example.test")
        XCTAssertEqual(decoded.selfNodeId, "node-mas-inproc")
        XCTAssertEqual(decoded.selfNatType, .easyCone)
        XCTAssertFalse(decoded.selfPolicy.allowHostPTY)
        XCTAssertEqual(decoded.user?.username, "alice")
        let decodedPeer = try XCTUnwrap(decoded.peers.first)
        XCTAssertEqual(decodedPeer.node.id, "peer-linux-01")
        XCTAssertEqual(decodedPeer.route?.kind, .meshDirect)
        XCTAssertEqual(decodedPeer.route?.rttMs, 12)
        XCTAssertEqual(mock.recordedCalls, [RecordedMeshControlCall(action: "meshControl", method: "GET", path: "/v1/status")])

        try await client.shutdown(timeout: 2)
        XCTAssertEqual(mock.recordedCalls.count, 1, "shutdown() must be a safe no-op for in-process daemon")

        mock.overrideResponse = (503, #"{"error":"mesh paused"}"#)
        do {
            _ = try await client.status(timeout: 5)
            XCTFail("Expected MeshIPCError.apiError for HTTP 503 response")
        } catch let MeshIPCError.apiError(statusCode, message) {
            XCTAssertEqual(statusCode, 503)
            XCTAssertEqual(message, "mesh paused")
        }

        do {
            _ = try await InProcessMeshIPCClient { _ in
                throw NSError(domain: "MeshFixture", code: 1, userInfo: [NSLocalizedDescriptionKey: "Mesh response missing"])
            }.status(timeout: 2)
            XCTFail("Expected the bridge failure to reach the Mesh caller")
        } catch let MeshIPCError.apiError(statusCode, message) {
            XCTAssertEqual(statusCode, 500)
            XCTAssertEqual(message, "Mesh response missing")
        }
    }

    @MainActor
    func testDefaultServerURLMigration() async throws {
        // Verify default server URL & legacy https://mesh.sshmon.app migration
        XCTAssertEqual(MeshDaemonController.defaultServerURL, "https://api.sshmon.com")
        let suiteName = "sshmon.test.defaulturl.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        defaults.set("https://mesh.sshmon.app", forKey: "mesh.server-url.v1")
        let migrated = MeshDaemonController(isDemo: false, autoLaunchDaemon: false, defaults: defaults)
        XCTAssertEqual(migrated.serverURLInput, "https://api.sshmon.com")
        await migrated.shutdown()
    }

    #if SSHMON_MAS
    static let inProcessStateDirectory = FileManager.default.temporaryDirectory
        .appendingPathComponent("sm-live-inproc-\(UUID().uuidString.prefix(8))", isDirectory: true)

    override class func tearDown() {
        do {
            if FileManager.default.fileExists(atPath: inProcessStateDirectory.path) {
                try FileManager.default.removeItem(at: inProcessStateDirectory)
            }
        } catch {
            XCTFail("Could not clean up in-process daemon fixture: \(error)")
        }
        super.tearDown()
    }

    func testRealInProcessRuntimeSharesMeshAndLocalPTY() async throws {
        let tmpState = Self.inProcessStateDirectory
        let runtime = try AirTTYInProcessRuntime.start(stateDirectory: tmpState)
        let second = try AirTTYInProcessRuntime.start(stateDirectory: tmpState)
        XCTAssertTrue(runtime.connectionClient === second.connectionClient)

        let liveClient = InProcessMeshIPCClient(meshCall: runtime.meshCall)
        let status = try await liveClient.status(timeout: 5)
        XCTAssertTrue(status.running)
        XCTAssertFalse(status.selfPolicy.allowHostPTY)

        // Exercise POST/PUT with JSON request body string -> Go meshControl unwrap -> Go nested JSON object response
        let updated = try await liveClient.updateSelfPolicy(
            MeshNodeSelfPolicy(allowHostMetrics: false, allowHostPTY: false, actAsConnector: false),
            timeout: 5
        )
        XCTAssertTrue(updated.running)
        XCTAssertFalse(updated.selfPolicy.allowHostMetrics)

        let client = runtime.connectionClient
        let link = await client.events.updates()
        try await nextAirTTYTestEvent(link, "MAS connection service snapshot", timeout: airTTYRealProcessTestHangLimit) {
            if case .up = $0.link { return true }
            return false
        }
        try await AirTTYMASRemoteProbe.runIfConfigured(on: client)
        let pty: any PTYHandle
        do {
            pty = try await client.openPTY(
                AirTTYConnectionTarget(serverID: WorkbenchNodeItem.localMacNodeID.uuidString, local: true),
                size: TerminalSize(cols: 80, rows: 24),
                term: "xterm-256color",
                interactive: false,
                requestContext: .init(source: .background)
            )
        } catch let error as AirTTYConnError where error.code == .internal
            && error.message.hasPrefix("start pty: fork/exec ")
            && error.message.hasSuffix(": operation not permitted") {
            throw XCTSkip("The MAS App Sandbox rejected the local PTY launch. \(error.message)")
        }
        addTeardownBlock { await pty.close() }
        XCTAssertEqual(pty.route.kind, .local)

        try await pty.write(Data("printf '<%s>%s\\n' airtty mas; exit\n".utf8))
        let transcript = try await withAirTTYTestDeadline("MAS local shell output", timeout: airTTYRealProcessTestHangLimit) {
            var output = Data()
            for await bytes in pty.output { output.append(bytes) }
            return String(decoding: output, as: UTF8.self)
        }
        XCTAssertTrue(transcript.contains("<airtty>mas"), transcript)
        let exitCode = try await pty.waitExit()
        XCTAssertEqual(exitCode, 0)
    }
    #endif

    // MARK: - 4. Distribution Track Build Flags & Apple Privacy Manifest Integrity

    func testMacAppStoreBuildFlagsAndPrivacyManifestIntegrity() throws {
        #if SSHMON_MAS
        XCTAssertEqual(SSHMonEdition.current, .appStoreSandbox)
        XCTAssertFalse(SSHMonEdition.current.supportsHostPTY)
        #else
        XCTAssertEqual(SSHMonEdition.current, .developerIDDirect)
        XCTAssertTrue(SSHMonEdition.current.supportsHostPTY)
        #endif
        XCTAssertEqual(
            Bundle.main.object(forInfoDictionaryKey: "LSApplicationCategoryType") as? String,
            "public.app-category.developer-tools"
        )
        let privacyURL = try XCTUnwrap(Bundle.main.url(forResource: "PrivacyInfo", withExtension: "xcprivacy"))
        let plist = try XCTUnwrap(
            PropertyListSerialization.propertyList(from: Data(contentsOf: privacyURL), options: [], format: nil) as? [String: Any]
        )
        XCTAssertEqual(plist["NSPrivacyTracking"] as? Bool, false)
        XCTAssertEqual((plist["NSPrivacyTrackingDomains"] as? [Any])?.isEmpty, true)
        XCTAssertEqual((plist["NSPrivacyCollectedDataTypes"] as? [Any])?.isEmpty, true)

        let apiEntries = try XCTUnwrap(plist["NSPrivacyAccessedAPITypes"] as? [[String: Any]])
        var reasonsByCategory: [String: Set<String>] = [:]
        for entry in apiEntries {
            if let apiType = entry["NSPrivacyAccessedAPIType"] as? String,
               let reasons = entry["NSPrivacyAccessedAPITypeReasons"] as? [String] {
                reasonsByCategory[apiType] = Set(reasons)
            }
        }
        XCTAssertEqual(reasonsByCategory["NSPrivacyAccessedAPICategoryUserDefaults"], ["CA92.1"])
        XCTAssertEqual(reasonsByCategory["NSPrivacyAccessedAPICategoryFileTimestamp"], ["C617.1"])
        XCTAssertEqual(reasonsByCategory["NSPrivacyAccessedAPICategorySystemBootTime"], ["35F9.1"])
        XCTAssertEqual(reasonsByCategory["NSPrivacyAccessedAPICategoryDiskSpace"], ["E174.1"])
    }

    @MainActor
    func testDirectEditionUsesExternalNetdInsteadOfSandboxedInProcessBridge() async throws {
        _ = NSApplication.shared
        let suiteName = "com.sshmon.tests.direct.netd.\(UUID().uuidString)"
        let suiteDefaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { suiteDefaults.removePersistentDomain(forName: suiteName) }

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("sm-direct-engine-\(UUID().uuidString.prefix(8))", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let model = AppModel(
            isDemo: false,
            sharedDirectory: tempDir.appendingPathComponent("shared", isDirectory: true),
            autoLaunchMeshDaemon: true,
            customDefaults: suiteDefaults,
            initialServers: []
        )
        defer { Task { await model.shutdown() } }

        #if !SSHMON_MAS
        XCTAssertFalse(model.meshController.usesInProcessEngine,
                       "Direct Developer ID build must use external non-sandboxed sshmon-netd so allowHostPTY works")
        #endif

        // Defense-in-depth: if an engine ever strips allowHostPTY back to false, surface an error banner.
        let mockStatus = #"{"running":true,"loggedIn":true,"selfNodeId":"n1","selfPolicy":{"allowHostMetrics":true,"allowHostPTY":false,"actAsConnector":false}}"#
        let restrictedBackend = MockMeshControlBackend(statusBodyJSON: mockStatus)
        let controller = MeshDaemonController(
            isDemo: false,
            autoLaunchDaemon: false,
            customSocketPath: tempDir.appendingPathComponent("ctrl.sock").path,
            customStateDirectory: tempDir.appendingPathComponent("state", isDirectory: true),
            ipcClient: InProcessMeshIPCClient(meshCall: restrictedBackend.meshCall),
            defaults: suiteDefaults,
            ownerAuthenticator: { _ in true }
        )
        await controller.updateSelfPolicy(MeshNodeSelfPolicy(allowHostMetrics: true, allowHostPTY: true, actAsConnector: false))
        XCTAssertFalse(controller.status.selfPolicy.allowHostPTY)
        XCTAssertTrue(controller.bannerIsError, "Refused allowHostPTY must display an error banner instead of silent success")
    }

    @MainActor
    private func waitUntilServerUpdateFinishes(_ model: AppModel) async {
        for _ in 0..<80 where model.isUpdatingServers { try? await Task.sleep(for: .milliseconds(10)) }
    }
}


private struct RecordedMeshControlCall: Equatable, Sendable { let action, method, path: String }

private final class MockMeshControlBackend: @unchecked Sendable {
    private let lock = NSLock()
    private let statusBodyJSON: String
    private var calls: [RecordedMeshControlCall] = []
    private var _overrideResponse: (Int, String)?
    init(statusBodyJSON: String) { self.statusBodyJSON = statusBodyJSON }
    var recordedCalls: [RecordedMeshControlCall] { lock.withLock { calls } }
    var overrideResponse: (Int, String)? {
        get { lock.withLock { _overrideResponse } }
        set { lock.withLock { _overrideResponse = newValue } }
    }
    func meshCall(requestJSON: String) -> String {
        let obj = (try? JSONSerialization.jsonObject(with: Data(requestJSON.utf8)) as? [String: Any]) ?? [:]
        let call = RecordedMeshControlCall(action: obj["action"] as? String ?? "", method: obj["method"] as? String ?? "", path: obj["path"] as? String ?? "")
        let (code, body) = lock.withLock { () -> (Int, String) in calls.append(call); return _overrideResponse ?? (200, statusBodyJSON) }
        let env = InProcessMeshControlResponse(ok: (200..<300).contains(code), statusCode: code, body: body, error: "")
        return String(decoding: (try? MeshJSON.makeEncoder().encode(env)) ?? Data("{}".utf8), as: UTF8.self)
    }
}
