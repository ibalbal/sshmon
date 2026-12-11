import SSHMonCore
import XCTest

final class AirTTYEnginePresentationTests: XCTestCase {
    func testAutomaticChoiceRequiresAnAvailableSelectedEngine() {
        var options = AirTTYEngineOptions(
            auto: .init(engine: .sshcore),
            sshcore: .init(available: true),
            openssh: .init(available: false, reasons: [.platformUnsupported])
        )

        XCTAssertTrue(options.supports(.auto))
        XCTAssertTrue(options.supports(.sshcore))
        XCTAssertFalse(options.supports(.openssh))

        options.auto = .init(engine: .openssh, reasons: [.fido2, .platformUnsupported])
        options.sshcore = .init(available: false, reasons: [.fido2])
        XCTAssertFalse(options.supports(.auto))
        XCTAssertFalse(options.supports(.sshcore))
        XCTAssertFalse(options.supports(.openssh))
    }

    func testNativeMeshOffersOnlyAutomaticChoice() {
        let options = AirTTYEngineOptions(
            auto: .init(engine: .netd, reasons: [.meshPeer]),
            sshcore: .init(available: false, reasons: [.meshPeer]),
            openssh: .init(available: false, reasons: [.meshPeer])
        )

        XCTAssertTrue(options.supports(.auto))
        XCTAssertFalse(options.supports(.sshcore))
        XCTAssertFalse(options.supports(.openssh))
    }
}
