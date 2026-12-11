import XCTest
import Foundation
@testable import SSHMonCore
@testable import SSHMonSSHMac

final class SSHJumpChannelTests: XCTestCase {
    private var jump: SSHJumpChannel { SSHJumpChannel(name: "Company", host: "jump.example.invalid", port: 2222, username: "relay") }
    func testTargetFormPasswordIsNotConsumedOrSentToJumpEvenAtSameAddress() {
        let submission = PasswordSubmission(host: "10.0.0.2", username: "operator", password: "synthetic", remember: false)
        let prompt = "operator@10.0.0.2's password: "
        XCTAssertNil(submission.response(for: .init(kind: .password, prompt: prompt, isJumpHost: true)))
        XCTAssertNotNil(submission.response(for: .init(kind: .password, prompt: prompt)))
    }
    func testOldServerDataDecodesAsDirectAndChannelMetadataRoundTrips() throws {
        let server = try JSONDecoder().decode(ServerDefinition.self, from: Data("{\"id\":\"11111111-1111-1111-1111-111111111111\",\"host\":\"host.test\"}".utf8))
        XCTAssertNil(server.jumpChannelID)
        let channel = jump
        XCTAssertEqual(try JSONDecoder().decode(SSHJumpChannel.self, from: JSONEncoder().encode(channel)), channel)
        for invalid in ["-bad", "host;id", "host with space", "$(id)"] {
            var edited = channel; edited.host = invalid
            XCTAssertNotNil(edited.validationMessage)
        }
    }
}
