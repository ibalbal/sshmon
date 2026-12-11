import Foundation
import XCTest
@testable import SSHMonCore
@testable import SSHMonSSHMac

final class SSHInteractiveTests: XCTestCase {
    func testTerminalWidthBudgetPreservesResizedWindowWidthsWithoutJump() {
        let screen = CGSize(width: 1440, height: 900)
        XCTAssertEqual(ServerDetailLayout.size(monitorWidth: 320, terminalExpanded: true, screen: screen).width, 961)
        XCTAssertEqual(ServerDetailLayout.terminalWidthBudget(windowWidth: 660, monitorWidth: 320), 339)

        for width in 641...961 {
            let budget = ServerDetailLayout.terminalWidthBudget(windowWidth: CGFloat(width), monitorWidth: 320)
            let resized = ServerDetailLayout.size(monitorWidth: 320, terminalExpanded: true, terminalWidth: budget, screen: screen)
            XCTAssertEqual(resized.width, CGFloat(width), "Window width \(width) must not jump")
        }

        let clampedBudget = ServerDetailLayout.terminalWidthBudget(windowWidth: 500, monitorWidth: 320)
        XCTAssertEqual(ServerDetailLayout.size(monitorWidth: 320, terminalExpanded: true, terminalWidth: clampedBudget, screen: screen).width, 641)
    }
}
