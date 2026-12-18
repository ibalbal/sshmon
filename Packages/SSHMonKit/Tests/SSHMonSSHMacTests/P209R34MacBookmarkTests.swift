#if os(macOS)
import Foundation
import XCTest
@testable import SSHMonCore
@testable import SSHMonSSHMac

final class P209R34MacBookmarkTests: XCTestCase {
    func testScopedAndLegacyBookmarksBothResolveSilently() throws {
        let data = Data("bookmark".utf8)
        let scoped = expectation(description: "Try security scope first")
        let legacy = expectation(description: "Retry a legacy bookmark without scope")
        let url = URL(fileURLWithPath: "/example")
        let bookmarks = CredentialBookmarkResolver { input, options, _ in
            XCTAssertEqual(input, data)
            XCTAssertTrue(options.contains([.withoutUI, .withoutMounting]))
            if options.contains(.withSecurityScope) {
                scoped.fulfill()
                throw CocoaError(.fileReadUnknown)
            }
            legacy.fulfill()
            return url
        }
        XCTAssertEqual(try bookmarks.url(for: data.base64EncodedString()), url)
        wait(for: [scoped, legacy], timeout: 1, enforceOrder: true)
    }

    func testLegacyStaleCertificateAndCompanionRejectReadablePaths() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".pub")
        try "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIAABAgMEBQYHCAkKCwwNDg8QERITFBUWFxgZGhscHR4f"
            .write(to: url, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: url) }
        let data = Data("bookmark".utf8).base64EncodedString()
        let config = SSHConnectionConfiguration(
            host: "example", identityFile: url.path, certificatePath: url.path,
            privateKeyBookmarkBase64: data, certificateBookmarkBase64: data
        )
        let bookmarks = CredentialBookmarkResolver { _, options, stale in
            XCTAssertTrue(options.contains([.withoutUI, .withoutMounting]))
            if options.contains(.withSecurityScope) { throw CocoaError(.fileReadUnknown) }
            stale = true
            return url
        }
        XCTAssertThrowsError(try CredentialsStore.resolveCertificateAuthorizedKey(for: config, bookmarks: bookmarks)) {
            guard case AirTTYCredentialReadError.stale = $0 else { return XCTFail("Expected stale certificate") }
        }
        XCTAssertThrowsError(try CredentialsStore.resolveCompanionPublicKeyLine(for: config, bookmarks: bookmarks)) {
            guard case AirTTYCredentialReadError.stale = $0 else { return XCTFail("Expected stale public key") }
        }
    }

    func testCredentialSourceRejectsStalePrivateKeyWithoutRetryOrPathFallback() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try "readable key".write(to: url, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: url) }
        let data = try url.bookmarkData(options: .minimalBookmark)
        let config = SSHConnectionConfiguration(
            host: "example", username: "ops", authentication: .privateKey, identityFile: url.path,
            usesSSHConfig: false, privateKeyBookmarkBase64: data.base64EncodedString()
        )
        let target = try config.connectionTarget()
        let bookmarks = CredentialBookmarkResolver { input, options, stale in
            XCTAssertEqual(input, data)
            XCTAssertEqual(options, [.withSecurityScope, .withoutUI, .withoutMounting])
            stale = true
            return url
        }
        let source = AirTTYMacCredentials.makeSource(
            for: config, target: target, registry: nil, snapshot: .standalone(for: target),
            local: false, peerNodeID: nil, credentialStore: nil, extractedOverride: nil, bookmarks: bookmarks
        )
        let prompt = AirTTYCredentialPrompt(
            kind: .credential, promptID: "p", flightID: "f", attemptID: "a",
            requestIDs: ["r"], serverID: target.serverID,
            endpoint: .init(index: 0, role: "target", recordID: target.serverID,
                            host: target.host, port: target.port, username: target.username),
            credentialRevision: try XCTUnwrap(source.snapshot.revisions.target), need: [.privateKey]
        )
        let operation = AirTTYProviderOperation(target: target, source: source, enabled: true)
        let request = operation.request(epoch: "epoch", snapshot: source.snapshot, interactive: true,
                                        context: .init(source: .foreground))
        guard case .stale = await request.read(prompt, recovering: true) else {
            return XCTFail("A stale bookmark must not return a credential or fall back to its path")
        }
    }
}
#endif
