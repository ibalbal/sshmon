#if SSHMON_MAS
import Foundation
import SSHMonCore
import SSHMonTestSupport
import XCTest

/// Opt-in MAS loopback SSH probe (`AIRTTY_MAS_SSH_FIXTURE` = the readiness file of an externally started
/// `Packages/SSHMonKit/Tests/Fixtures/connection-ssh.go` fixture, `AIRTTY_MAS_SSH_FIXTURE_PASSWORD`). It speaks
/// that fixture's protocol: the shell answers `pty-ready` then `pty-reply:<line>`; an exec script
/// `echo <marker>` prints the marker. One QuickConnect authorization action through the credential-source
/// interface. Only the first authentication may request the password.
enum AirTTYMASRemoteProbe {
    private struct Endpoint: Decodable {
        let port: Int
        let publicKey: String
    }

    /// Counts the raw-material reads of the wrapped source; never stores or exposes the material.
    private final class CountingSource: AirTTYCredentialSource, @unchecked Sendable {
        private let inner: any AirTTYCredentialSource
        private let lock = NSLock()
        private var reads = 0

        init(_ inner: any AirTTYCredentialSource) { self.inner = inner }

        var snapshot: AirTTYAuthSnapshot { inner.snapshot }
        var readCount: Int { lock.withLock { reads } }

        func isCurrent(for target: AirTTYConnectionTarget) -> Bool { inner.isCurrent(for: target) }

        func credentials(
            for prompt: AirTTYCredentialPrompt, target: AirTTYConnectionTarget, context: AirTTYConnectionRequestContext
        ) async throws -> AirTTYEndpointCredentials? {
            lock.withLock { reads += 1 }
            return try await inner.credentials(for: prompt, target: target, context: context)
        }
    }

    static func runIfConfigured(on client: ConnectionClient) async throws {
        let environment = ProcessInfo.processInfo.environment
        guard let fixturePath = environment["AIRTTY_MAS_SSH_FIXTURE"] else { return }
        let password = try XCTUnwrap(environment["AIRTTY_MAS_SSH_FIXTURE_PASSWORD"])
        let endpoint = try JSONDecoder().decode(
            Endpoint.self,
            from: Data(contentsOf: URL(fileURLWithPath: fixturePath))
        )
        let host = "127.0.0.1"
        try await client.trust.accept(host: host, port: endpoint.port, publicKey: endpoint.publicKey, replace: false)
        let target = AirTTYConnectionTarget(
            serverID: "mas-loopback-fixture", host: host, port: endpoint.port,
            username: "fixture", authMethod: "password"
        )
        let source = CountingSource(AirTTYQuickConnectCredentialSource(
            target: target, oneTimeTarget: AirTTYEndpointCredentials(password: password)
        ))
        let pty = try await client.openPTY(
            target, size: TerminalSize(cols: 80, rows: 24), term: "xterm-256color", interactive: false,
            credentialSource: source,
            requestContext: .init(source: .background)
        )
        let marker = "airtty-mas-remote"
        do {
            try await pty.write(Data("\(marker)\n".utf8))
            try await withAirTTYTestDeadline("MAS loopback SSH PTY reply", timeout: airTTYRealProcessTestHangLimit) {
                var bytes = Data()
                for await chunk in pty.output {
                    bytes.append(chunk)
                    if bytes.range(of: Data("pty-reply:\(marker)\n".utf8)) != nil { return }
                }
                throw AirTTYTestWaitError.streamFinished(label: marker)
            }
            XCTAssertEqual(pty.route.engine, .sshcore)
            XCTAssertEqual(source.readCount, 1, "netd requests the one-time password exactly once")
        } catch {
            await pty.close()
            throw error
        }
        await pty.close()

        let execMarker = "airtty-mas-exec"
        let exec = try await client.openExec(
            target, command: "echo \(execMarker)", interactive: false,
            credentialSource: source,
            requestContext: .init(source: .background)
        )
        let transcript = try await withAirTTYTestDeadline("MAS loopback SSH exec output", timeout: airTTYRealProcessTestHangLimit) {
            var bytes = Data()
            for await chunk in exec.stdout { bytes.append(chunk) }
            return String(decoding: bytes, as: UTF8.self)
        }
        let exitCode = try await exec.waitExit()
        let output = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        XCTAssertEqual(output, execMarker)
        XCTAssertEqual(exitCode, 0)
        XCTAssertEqual(source.readCount, 1, "exec reuses the transport without asking for more material")
        print("MAS loopback SSH on \(host):\(endpoint.port) received \(marker). Exec exit \(exitCode), stdout \(output).")
    }
}
#endif
