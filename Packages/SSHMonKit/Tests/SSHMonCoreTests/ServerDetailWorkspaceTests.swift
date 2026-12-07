import Foundation
import XCTest
@testable import SSHMonCore

final class ServerDetailWorkspaceTests: XCTestCase {
    private let a = UUID(), b = UUID()

    func testExpandedMonitorGivesItsSavedWidthToTheShellWithinTheSameBudget() {
        XCTAssertEqual(ServerDetailLayout.monitorColumnWidth(320, terminalExpanded: true), 240)
        XCTAssertEqual(ServerDetailLayout.monitorColumnWidth(320, terminalExpanded: false), 320)
        XCTAssertEqual(ServerDetailLayout.monitorColumnWidth(280, terminalExpanded: true), 240)
        XCTAssertEqual(ServerDetailLayout.monitorColumnWidth(440, terminalExpanded: true), 240)
        let size = ServerDetailLayout.size(monitorWidth: 320, terminalExpanded: true, screen: CGSize(width: 1440, height: 900))
        XCTAssertEqual(size.width, 961)
        XCTAssertEqual(size.width - ServerDetailLayout.monitorColumnWidth(320, terminalExpanded: true) - 1, 720)
    }

    func testExpandedHeldDetailsAllowHoverSwitchAndPauseCarousel() {
        var state = MonitorDockInteraction()
        var preferences = MonitorDockPreferences(); preferences.expanded = false; preferences.hoverPreview = true
        state.synchronize(ids: [a,b], preferred: a, now: 0)
        state.choose(a, hold: true, now: 0)
        state.setTerminalExpanded(true, now: 1)
        state.pointer(dock: true, now: 1)
        state.hover(b, entered: true, now: 2)
        state.tick(ids: [a,b], preferences: preferences, now: 2.24)
        XCTAssertEqual(state.previewID, a)
        state.tick(ids: [a,b], preferences: preferences, now: 2.26)
        XCTAssertEqual(state.previewID, b)
        state.pointer(dock: false, preview: false, now: 3)
        state.tick(ids: [a,b], preferences: preferences, now: 100)
        XCTAssertEqual(state.previewID, b)
        XCTAssertTrue(state.paused)
    }

    func testTerminalFocusCancelsPendingHoverAndExplicitClickChangesTarget() {
        var state = MonitorDockInteraction()
        var preferences = MonitorDockPreferences(); preferences.hoverPreview = true
        state.synchronize(ids: [a,b], preferred: a, now: 0)
        state.choose(a, hold: true, now: 0)
        state.setTerminalExpanded(true, now: 1)
        state.hover(b, entered: true, now: 2)
        state.setTerminalInputFocused(true, now: 2.1)
        state.tick(ids: [a,b], preferences: preferences, now: 3)
        XCTAssertEqual(state.previewID, a)
        state.hover(b, entered: true, now: 4)
        state.tick(ids: [a,b], preferences: preferences, now: 5)
        XCTAssertEqual(state.previewID, a)
        state.choose(b, hold: true, now: 6)
        XCTAssertEqual(state.previewID, b)
        XCTAssertTrue(state.terminalExpanded)
        XCTAssertFalse(state.terminalInputFocused)
    }

    func testCollapsingAndDismissingResetOnlyWorkspaceInteraction() {
        var state = MonitorDockInteraction()
        var preferences = MonitorDockPreferences(); preferences.hoverPreview = true
        state.choose(a, hold: true, now: 0)
        state.setTerminalExpanded(true, now: 1)
        state.setTerminalInputFocused(true, now: 2)
        state.setTerminalExpanded(false, now: 3)
        XCTAssertEqual(state.previewID, a)
        XCTAssertFalse(state.terminalInputFocused)
        state.hover(b, entered: true, now: 4)
        state.tick(ids: [a,b], preferences: preferences, now: 5)
        XCTAssertEqual(state.previewID, a, "A held narrow detail keeps its original behavior")
        state.dismiss(now: 6)
        XCTAssertFalse(state.terminalExpanded)
        XCTAssertNil(state.previewID)
    }

    func testExpansionKeepsLeftColumnPositionWhenRoomExistsAndClampsAtScreenEdge() {
        let screen = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let original = CGRect(x: 100, y: 100, width: 320, height: 680)
        let size = ServerDetailLayout.size(monitorWidth: 320, terminalExpanded: true, screen: screen.size)
        let expanded = ServerDetailLayout.resizedFrame(original, size: size, screens: [screen])
        XCTAssertEqual(expanded.minX, original.minX)
        XCTAssertEqual(expanded.maxY, original.maxY)
        XCTAssertEqual(expanded.width - original.width, 641)
        let edge = ServerDetailLayout.resizedFrame(CGRect(x: 1100, y: 100, width: 320, height: 680), size: size, screens: [screen])
        XCTAssertTrue(screen.contains(edge))
        let secondary = CGRect(x: -1280, y: 0, width: 1280, height: 800)
        let secondaryFrame = ServerDetailLayout.resizedFrame(CGRect(x: -600, y: 100, width: 320, height: 680), size: size, screens: [secondary, screen])
        XCTAssertTrue(secondary.contains(secondaryFrame))
    }

    func testMonitorCollapseHandsFullWindowWidthToTerminalWithoutShrinkingWindow() {
        let screen = CGSize(width: 1440, height: 900)
        let splitSize = ServerDetailLayout.size(monitorWidth: 320, terminalExpanded: true, monitorCollapsed: false, screen: screen)
        let collapsedSize = ServerDetailLayout.size(monitorWidth: 320, terminalExpanded: true, monitorCollapsed: true, screen: screen)
        XCTAssertEqual(splitSize.width, 961)
        XCTAssertEqual(collapsedSize.width, 961, "Collapsing the left monitor pushes terminal width leftward within the same outer window width")
        XCTAssertEqual(ServerDetailLayout.monitorColumnWidth(320, terminalExpanded: true, monitorCollapsed: true), 0)
        XCTAssertEqual(ServerDetailLayout.monitorColumnWidth(320, terminalExpanded: false, monitorCollapsed: true), 320,
                       "Pure monitor view always keeps its normal width even if monitorCollapsed was previously toggled")

        // Shrinking a pure-terminal window to 480pt and then re-expanding the left monitor gracefully widens to 641pt
        let budgetAfterNarrowResize = ServerDetailLayout.terminalWidthBudget(windowWidth: 480, monitorWidth: 320, monitorCollapsed: true)
        let stillCollapsed = ServerDetailLayout.size(monitorWidth: 320, terminalExpanded: true, monitorCollapsed: true,
                                                     terminalWidth: budgetAfterNarrowResize, screen: screen)
        XCTAssertEqual(stillCollapsed.width, 480)
        let restoredSplit = ServerDetailLayout.size(monitorWidth: 320, terminalExpanded: true, monitorCollapsed: false,
                                                    terminalWidth: budgetAfterNarrowResize, screen: screen)
        XCTAssertEqual(restoredSplit.width, 641)
    }
}
