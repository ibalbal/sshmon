import Darwin
import Foundation
import XCTest
@testable import SSHMonCore
@testable import SSHMonSSHMac

extension HybridSSHEngineTests {
    // MARK: - 5. NativeSSHClient + PromptBridge Over Mock Unix Socket

    func testNativeSSHClientEndpointsAndPromptBridgeLifecycle() async throws {
        let state = NativeMockDaemonState()
        let server = MockUnixSocketPairServer { method, path, body in
            if method == "POST" && path == "/v1/ssh/keygen" {
                return .json(statusCode: 200, body: Data(#"{"publicKey":"ssh-ed25519 AAAATest user@sshmon","privateKeyPEM":"PEM","privateKeyPath":"/tmp/id_ed25519","publicKeyPath":"/tmp/id_ed25519.pub","fingerprint":"SHA256:KeyFP","comment":"user@sshmon"}"#.utf8))
            }
            if method == "POST" && path == "/v1/ssh/forwards/sync" {
                return .json(statusCode: 200, body: Data(#"{"ok":true,"serverId":"srv-1","statuses":[{"ruleId":"r-1","state":"active","boundAddress":"127.0.0.1:5432","activeConnections":1,"error":""}]}"#.utf8))
            }
            if method == "GET" && path.hasPrefix("/v1/ssh/forwards/status?serverId=") {
                return .json(statusCode: 200, body: Data(#"{"ok":true,"serverId":"srv-1","statuses":[{"ruleId":"r-1","state":"active","boundAddress":"127.0.0.1:5432","activeConnections":2,"error":""}]}"#.utf8))
            }
            if method == "POST" && path == "/v1/ssh/disconnect" {
                return .json(statusCode: 200, body: Data(#"{"ok":true}"#.utf8))
            }
            if method == "GET" && path.hasPrefix("/v1/ssh/prompts/poll") {
                if state.takePromptDelivery() {
                    let payload = """
                    {"prompts":[
                      {"promptId":"p-host","sessionId":"s-1","kind":"hostKeyUnknown","host":"10.0.0.9","port":22,"username":"ops","algorithm":"ssh-ed25519","fingerprint":"SHA256:HostFP","title":"首次连接","instruction":"","promptText":"确认指纹","echo":false},
                      {"promptId":"p-pw","sessionId":"s-1","kind":"password","host":"10.0.0.9","port":22,"username":"ops","algorithm":"","fingerprint":"","title":"","instruction":"","promptText":"Password:","echo":false},
                      {"promptId":"p-otp","sessionId":"s-1","kind":"oneTimeCode","host":"10.0.0.9","port":22,"username":"ops","algorithm":"","fingerprint":"","title":"2FA","instruction":"Authenticator","promptText":"Code:","echo":true}
                    ]}
                    """
                    return .json(statusCode: 200, body: Data(payload.utf8))
                }
                return .json(statusCode: 200, body: Data(#"{"prompts":[]}"#.utf8))
            }
            if method == "POST" && path == "/v1/ssh/prompts/respond" {
                if let resp = try? JSONDecoder().decode(NativeSSHPromptRespondRequest.self, from: body) {
                    state.recordResponse(resp)
                }
                return .json(statusCode: 200, body: Data(#"{"ok":true}"#.utf8))
            }
            if method == "POST" && path == "/v1/ssh/test" {
                let deadline = Date().addingTimeInterval(2)
                while state.responseCount < 3 && Date() < deadline {
                    Thread.sleep(forTimeInterval: 0.01)
                }
                return .json(statusCode: 200, body: Data(#"{"ok":true,"tcpConnectMs":10,"jumpConnectMs":0,"sshHandshakeMs":20,"totalMs":50,"serverVersion":"SSH-2.0-OpenSSH_9.6","hostKeyAlgorithm":"ssh-ed25519","hostKeyFingerprint":"SHA256:HostFP","availableAuthMethods":["password","keyboard-interactive"],"authenticated":true,"remoteSystemSummary":"Linux 6.8","failedStage":"","error":"","stages":[]}"#.utf8))
            }
            return .json(statusCode: 404, body: Data(#"{"error":"not found"}"#.utf8))
        }

        let client = NativeSSHClient(connectionProvider: { _ in try server.connectClientFD() })
        let key = try await client.generateEd25519Key(comment: "user@sshmon")
        XCTAssertEqual(key.fingerprint, "SHA256:KeyFP")

        let synced = try await client.syncPortForwards(
            serverID: "srv-1",
            rules: [SSHPortForwardRule(bindPort: 5432, targetPort: 5432)]
        )
        XCTAssertEqual(synced.first?.state, .active)

        let listed = try await client.listPortForwards(serverID: "srv-1")
        XCTAssertEqual(listed.first?.activeConnections, 2)

        try await client.disconnect(serverID: "srv-1")

        // Test connection with PromptBridge handling hostKeyUnknown + password (remembered) + oneTimeCode (never remembered)
        let store = InMemoryHybridCredentials()
        var config = SSHConnectionConfiguration(
            identifier: "srv-prompt-1",
            host: "10.0.0.9",
            username: "ops",
            port: 22,
            authentication: .password,
            usesSSHConfig: false,
            engineMode: .native
        )
        config.knownHostsPath = "/tmp/sm-hybrid-known-hosts-\(UUID().uuidString.prefix(8))"
        defer { if let path = config.knownHostsPath { try? FileManager.default.removeItem(atPath: path) } }

        let report = try await client.testConnection(
            configuration: config,
            credentialStore: store,
            interaction: { req in
                switch req.kind {
                case .hostTrust:
                    return .approveHost
                case .password:
                    return .provide("hunter2-secret", remember: true)
                case .oneTimeCode:
                    return .provide("654321", remember: true)
                default:
                    return .cancel
                }
            },
            timeout: 10
        )
        XCTAssertTrue(report.ok)
        XCTAssertEqual(state.responseCount, 3)
        let responses = state.allResponses
        XCTAssertEqual(responses["p-host"]?.accepted, true)
        XCTAssertEqual(responses["p-pw"]?.secret, "hunter2-secret")
        XCTAssertEqual(responses["p-pw"]?.remember, true)
        XCTAssertEqual(responses["p-otp"]?.secret, "654321")
        XCTAssertEqual(responses["p-otp"]?.remember, false, "OTP codes must never be marked rememberable")

        // Verify password was saved in Keychain store under OpenSSH-compatible reference, and OTP was NOT saved
        let savedPayload = NativeSSHConnectionPayload.from(configuration: config, credentialStore: store)
        XCTAssertEqual(savedPayload.password, "hunter2-secret")
        XCTAssertEqual(store.count, 1)
    }

    // MARK: - 6. Native Monitor and Exec Runners

    func testNativeSSHMonitorAndExecRunnersKeepSecretsOutOfArgv() async throws {
        let tempDir = URL(fileURLWithPath: "/tmp/sm-nat-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let socketPath = tempDir.appendingPathComponent("control.sock").path
        let mockServer = MockUnixSocketPairServer { method, path, _ in
            if method == "POST" && path == "/v1/ssh/ticket" {
                return .json(statusCode: 200, body: Data(#"{"ticket":"tok-ephemeral-12345","expiresAt":"2030-01-01T00:00:00Z"}"#.utf8))
            }
            if method == "GET" && path.hasPrefix("/v1/ssh/prompts/poll") {
                return .json(statusCode: 200, body: Data(#"{"prompts":[]}"#.utf8))
            }
            return .json(statusCode: 200, body: Data(#"{"ok":true}"#.utf8))
        }
        let client = NativeSSHClient(socketPath: socketPath, connectionProvider: { _ in try mockServer.connectClientFD() })

        let mockNetd = tempDir.appendingPathComponent("sshmon-netd")
        let tab = "\t"
        let script = """
        #!/bin/sh
        case "$*" in
          *super-secret-password-not-in-argv*) exit 3 ;;
        esac
        [ "$#" -eq 5 ] && [ "$SSH_ASKPASS_REQUIRE" = "never" ] || exit 4
        if [ "$1" = "ssh-monitor" ] && [ "$2" = "--control-socket" ] && [ "$4" = "--ticket" ] && [ "$5" = "tok-ephemeral-12345" ]; then
          cat <<'EOF'
        SM2\(tab){"kind":"basic","bootID":"boot-nat-1","uptime":50.0,"sequence":1,"hostname":"native-box","operatingSystem":"Ubuntu 24.04","kernel":"Linux 6.8","coreCount":4,"cpuPercent":12.5,"load":"0.40 0.30 0.20","memory":["MemTotal: 8388608 kB","MemAvailable: 4194304 kB"],"network":["eth0: 100 1 0 0 0 0 0 0 200 2 0 0 0 0 0 0"]}
        EOF
          exit 0
        fi
        if [ "$1" = "ssh-exec" ] && [ "$4" = "--ticket" ] && [ "$5" = "tok-ephemeral-12345" ]; then
          printf 'native-exec-ok\\n'
          exit 0
        fi
        echo "unexpected args: $@" >&2
        exit 2
        """
        try Data(script.utf8).write(to: mockNetd)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: mockNetd.path)

        var config = SSHConnectionConfiguration(
            identifier: "srv-native-run",
            host: "10.0.0.50",
            username: "deploy",
            port: 22,
            authentication: .password,
            usesSSHConfig: false,
            meshControlSocket: socketPath,
            netdURL: mockNetd,
            engineMode: .native,
            passwordOverride: "super-secret-password-not-in-argv"
        )
        config.knownHostsPath = tempDir.appendingPathComponent("known_hosts").path

        let snapBox = NativeSnapshotBox()
        let monitorRunner = try NativeSSHMonitorRunner(
            configuration: config,
            netdURL: mockNetd,
            controlSocket: socketPath,
            credentialStore: InMemoryHybridCredentials(),
            detailInitiallyActive: true,
            onFirstFrame: { snapBox.markFirst() },
            onSnapshot: { snapBox.record($0) },
            interaction: { _ in .cancel },
            clientOverride: client
        )
        let monTicket = try await monitorRunner.prepareTicket()
        let monResult = try monitorRunner.execute(ticket: monTicket)
        XCTAssertEqual(monResult.exitCode, 0)
        XCTAssertEqual(snapBox.firstCount, 1)
        XCTAssertEqual(snapBox.latestHostname, "native-box")

        let execRunner = try NativeSSHExecRunner(
            configuration: config,
            netdURL: mockNetd,
            controlSocket: socketPath,
            script: "uname -a",
            timeout: 10,
            credentialStore: InMemoryHybridCredentials(),
            interaction: { _ in .cancel },
            clientOverride: client
        )
        let execTicket = try await execRunner.prepareTicket()
        let execResult = try execRunner.execute(ticket: execTicket)
        XCTAssertEqual(execResult.exitCode, 0)
        XCTAssertEqual(execResult.standardOutput.trimmingCharacters(in: .whitespacesAndNewlines), "native-exec-ok")
    }

    func testMeshIPCClientRejectsPeerClosedOrShutdownSocketWithoutSIGPIPE() async {
        // Case 1: peer closed before client calls setsockopt(SO_NOSIGPIPE) -> EINVAL on Darwin;
        // client must fail cleanly instead of sending and raising SIGPIPE (13).
        let peerClosedClient = NativeSSHClient(connectionProvider: { _ in
            var pair: [Int32] = [-1, -1]
            guard Darwin.socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0 else {
                throw MeshIPCError.daemonUnavailable
            }
            Darwin.close(pair[1])
            return pair[0]
        })
        do {
            _ = try await peerClosedClient.pollPrompts(sessionID: "closed-peer", timeoutMs: 200)
            XCTFail("Expected daemonUnavailable on peer-closed socketpair")
        } catch MeshIPCError.daemonUnavailable {
            // Expected
        } catch {
            XCTFail("Unexpected error on peer-closed socketpair: \(error)")
        }

        // Case 2: socket already shut down before client calls setsockopt(SO_NOSIGPIPE) -> EINVAL on Darwin.
        let shutdownClient = NativeSSHClient(connectionProvider: { _ in
            var pair: [Int32] = [-1, -1]
            guard Darwin.socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0 else {
                throw MeshIPCError.daemonUnavailable
            }
            _ = Darwin.shutdown(pair[0], SHUT_RDWR)
            Darwin.close(pair[1])
            return pair[0]
        })
        do {
            _ = try await shutdownClient.pollPrompts(sessionID: "shutdown-sock", timeoutMs: 200)
            XCTFail("Expected daemonUnavailable on shut-down socketpair")
        } catch MeshIPCError.daemonUnavailable {
            // Expected
        } catch {
            XCTFail("Unexpected error on shut-down socketpair: \(error)")
        }
    }
}

private final class NativeSnapshotBox: @unchecked Sendable {
    private let lock = NSLock()
    private var first = 0
    private var hostname: String?
    func markFirst() { lock.withLock { first += 1 } }
    func record(_ snap: LinuxMetricsSnapshot) { lock.withLock { hostname = snap.host?.hostname } }
    var firstCount: Int { lock.withLock { first } }
    var latestHostname: String? { lock.withLock { hostname } }
}

private final class NativeMockDaemonState: @unchecked Sendable {
    private let lock = NSLock()
    private var delivered = false
    private var responses: [String: NativeSSHPromptRespondRequest] = [:]

    func takePromptDelivery() -> Bool {
        lock.lock(); defer { lock.unlock() }
        if delivered { return false }
        delivered = true
        return true
    }

    func recordResponse(_ req: NativeSSHPromptRespondRequest) {
        lock.lock()
        responses[req.promptId] = req
        lock.unlock()
    }

    var responseCount: Int {
        lock.lock(); defer { lock.unlock() }
        return responses.count
    }

    var allResponses: [String: NativeSSHPromptRespondRequest] {
        lock.lock(); defer { lock.unlock() }
        return responses
    }
}
