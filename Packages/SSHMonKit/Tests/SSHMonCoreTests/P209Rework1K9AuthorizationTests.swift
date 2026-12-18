import Foundation
import SSHMonTestSupport
import XCTest
@testable import SSHMonCore

private let ctx = AirTTYConnectionRequestContext(source: .foreground)

final class P209Rework1K9AuthorizationTests: XCTestCase {
    func testK9_1_SFTPHandleAwaitingFirstByteRetainsNoMaterial() async throws {
        let server = ConnectionSocketScript()
        await server.enqueue(scriptTicket, .response(body: try wireFixture("ticket.response.json")))
        await server.enqueue(scriptEvents, .stream(epoch: "sftp-material"))
        await server.enqueue(scriptUpgrade("sftp"), try sftpReadyReply(server, epoch: "sftp-material"))
        let client = ConnectionClient(transport: server)
        let source = P209R2CountingSource(credentials: P209R2Canary.credentials)
        let sftp = try await client.openSFTP(
            connectionTestTarget, interactive: false, credentialSource: source, requestContext: ctx
        )
        XCTAssertEqual(source.readCount, 0)
        XCTAssertEqual(p209R2RetentionScan(sftp), [], "The ready SFTP handle holds no credential value even before its first read")
        await sftp.close()
        await server.stop()
    }
}
