import Foundation
import SSHMonTestSupport
import XCTest
@testable import SSHMonCore

private let ctx = AirTTYConnectionRequestContext(source: .foreground)

final class P209R2AuthorizationTests: XCTestCase {
    func testConcurrentBusinessCallsOnlyDeclareRevisions() async throws {
        let service = FakeConnectionService()
        let source = P209R2CountingSource(credentials: P209R2Canary.credentials)
        async let pty = service.openPTY(connectionTestTarget, size: connectionTestSize, term: "xterm",
                                        interactive: false, credentialSource: source, requestContext: ctx)
        async let exec = service.openExec(connectionTestTarget, command: "true", timeoutSeconds: 5,
                                          interactive: false, credentialSource: source, requestContext: ctx)
        let (terminal, command) = try await (pty, exec)
        let expected = try XCTUnwrap(source.snapshot.revisions.target)
        XCTAssertEqual(service.openedPTYRequests.first?.target.credentialRevision, expected)
        XCTAssertEqual(service.openedExecRequests.first?.target.credentialRevision, expected)
        XCTAssertEqual(source.readCount, 0)
        XCTAssertEqual(p209R2RetentionScan(service), [])
        await command.close()
        await terminal.close()
    }

    func testChangedConfigurationStopsBeforeRecording() async throws {
        let service = FakeConnectionService()
        let source = P209R2CountingSource(credentials: P209R2Canary.credentials)
        source.invalidate()
        do {
            _ = try await service.openSFTP(connectionTestTarget, interactive: false, credentialSource: source, requestContext: ctx)
            XCTFail("Unexpected stale request")
        } catch let error as AirTTYConnError {
            XCTAssertEqual(error.authRequiredReason, .configChanged)
        }
        XCTAssertTrue(service.openedSFTPRequests.isEmpty)
        XCTAssertEqual(source.readCount, 0)
    }

    func testR2MonitorTaskRetainsNoSecretOverrides() async throws {
        let service = FakeConnectionService()
        let source = AirTTYOneTimeOverrideCredentialSource(
            snapshot: .standalone(for: connectionTestTarget), validity: { _ in true },
            oneTimeTargetOverride: AirTTYEndpointCredentials(password: P209R2Canary.password),
            savedResolver: { _, _, _ in nil }
        )
        let monitor = try await service.openMonitor(
            connectionTestTarget, options: .init(), interactive: false, credentialSource: source, requestContext: ctx
        )
        let prompt = p209Prompt(source)
        let answer = try await source.credentials(for: prompt, target: connectionTestTarget, context: ctx)
        XCTAssertEqual(answer?.password, P209R2Canary.password)
        let reread = try await source.credentials(for: prompt, target: connectionTestTarget, context: ctx)
        XCTAssertNil(reread)
        XCTAssertEqual(p209R2RetentionScan(source), [])
        XCTAssertEqual(p209R2RetentionScan(monitor), [])
        XCTAssertEqual(p209R2RetentionScan(service), [])
        await monitor.close()
    }

}
