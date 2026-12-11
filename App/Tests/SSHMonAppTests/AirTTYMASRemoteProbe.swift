#if SSHMON_MAS
import Foundation
import SSHMonCore
import SSHMonTestSupport
import XCTest

enum AirTTYMASRemoteProbe {
    private struct Endpoint: Decodable {
        let port: Int
        let publicKey: String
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
        let target = AirTTYTarget(
            serverID: "mas-loopback-fixture", host: host, port: endpoint.port,
            username: "fixture", authMethod: "password", password: password
        )
        let pty = try await client.openPTY(
            target, size: TerminalSize(cols: 80, rows: 24), term: "xterm-256color", interactive: false,
            requestContext: .init(source: .background)
        )
        let marker = "airtty-mas-remote"
        do {
            try await pty.write(Data("echo \(marker)\r".utf8))
            try await withAirTTYTestDeadline("MAS loopback SSH PTY echo", timeout: airTTYRealProcessTestHangLimit) {
                var bytes = Data()
                for await chunk in pty.output {
                    bytes.append(chunk)
                    if bytes.range(of: Data("\r\n\(marker)\r\n".utf8)) != nil { return }
                }
                throw AirTTYTestWaitError.streamFinished(label: marker)
            }
            XCTAssertEqual(pty.route.engine, .sshcore)
        } catch {
            await pty.close()
            throw error
        }
        await pty.close()

        let execMarker = "airtty-mas-exec"
        let exec = try await client.openExec(
            target, command: "echo \(execMarker)", interactive: false,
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
        print("MAS loopback SSH on \(host):\(endpoint.port) received \(marker). Exec exit \(exitCode), stdout \(output).")
    }
}
#endif
