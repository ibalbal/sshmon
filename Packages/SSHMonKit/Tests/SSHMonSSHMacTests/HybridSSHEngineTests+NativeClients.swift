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
