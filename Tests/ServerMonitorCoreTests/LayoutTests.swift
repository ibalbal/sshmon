import XCTest
@testable import ServerMonitorCore

final class LayoutTests: XCTestCase {
    func testRemovedDisplayRestoresPanelToVisibleScreen() {
        let screen = CGRect(x: 0, y: 0, width: 1440, height: 875)
        let restored = PanelLayout.clampedFrame(CGRect(x: 2400, y: 120, width: 320, height: 640), visibleFrames: [screen])
        XCTAssertTrue(screen.contains(restored))
        XCTAssertEqual(restored.size.width, 320)
    }

    func testPanelKeepsPositionOnSecondDisplay() {
        let screens = [CGRect(x: 0, y: 0, width: 1440, height: 875), CGRect(x: 1440, y: 0, width: 1920, height: 1055)]
        let frame = CGRect(x: 1800, y: 100, width: 320, height: 640)
        XCTAssertEqual(PanelLayout.clampedFrame(frame, visibleFrames: screens), frame)
    }

    func testSecretsAreNotPartOfServerSerialization() throws {
        let model = ServerDefinition(name: "test", host: "example.invalid", username: "monitor", authentication: .password)
        let json = String(decoding: try JSONEncoder().encode(model), as: UTF8.self)
        XCTAssertFalse(json.contains("password\":"))
        XCTAssertFalse(json.contains("passphrase"))
    }
}
