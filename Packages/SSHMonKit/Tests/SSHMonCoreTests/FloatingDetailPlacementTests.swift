import XCTest
@testable import SSHMonCore

final class FloatingDetailPlacementTests: XCTestCase {
    func testDraggingOwnsPositionAcrossDockMovesResizesAndRelaunch() throws {
        let screen = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let dropped = CGRect(x: 90, y: 170, width: 961, height: 680)
        var placement = FloatingDetailPlacement(); placement.pin(dropped)
        let restored = try JSONDecoder().decode(FloatingDetailPlacement.self, from: JSONEncoder().encode(placement))
        let narrow = restored.frame(size: CGSize(width: 320, height: 680), dock: .zero, screens: [screen])
        XCTAssertEqual(narrow.minX, dropped.minX)
        XCTAssertEqual(narrow.maxY, dropped.maxY)
        XCTAssertEqual(restored.frame(size: dropped.size, dock: dropped, screens: [screen]), dropped,
                       "A user drop may overlap the dock; it must never snap back")
        placement.reset()
        XCTAssertEqual(placement.frame(size: narrow.size, dock: dropped, screens: [screen]),
                       MonitorDockLayout.previewFrame(anchor: dropped, size: narrow.size, screens: [screen]))
    }

    func testDetailDragKeepsItsHostAndCancelsPendingHover() {
        let a = UUID(), b = UUID()
        var interaction = MonitorDockInteraction()
        var preferences = MonitorDockPreferences()
        preferences.hoverPreview = true
        interaction.choose(a, hold: true, now: 0)
        interaction.setTerminalExpanded(true, now: 1)
        interaction.hover(b, entered: true, now: 2)
        interaction.setDragging(true, now: 2.1, dismissPreview: false)
        interaction.tick(ids: [a,b], preferences: preferences, now: 4)
        interaction.hover(b, entered: true, now: 5)
        interaction.tick(ids: [a,b], preferences: preferences, now: 6)
        XCTAssertEqual(interaction.previewID, a)
        XCTAssertTrue(interaction.dragging)
        interaction.setDragging(false, now: 7, dismissPreview: false)
        interaction.hover(b, entered: true, now: 8)
        interaction.tick(ids: [a,b], preferences: preferences, now: 9)
        XCTAssertEqual(interaction.previewID, b)
    }

    func testRemovedDisplayClampsIntoRemainingVisibleScreen() {
        var placement = FloatingDetailPlacement()
        placement.pin(CGRect(x: -1400, y: 100, width: 900, height: 600))
        let screen = CGRect(x: 0, y: 25, width: 1440, height: 875)
        XCTAssertTrue(screen.contains(placement.frame(size: CGSize(width: 900, height: 600), dock: .zero, screens: [screen])))
    }

    func testPartiallyOffScreenDropStaysWhereUserPlacedIt() {
        let screen = CGRect(x: 0, y: 0, width: 1440, height: 900)
        for dropped in [
            CGRect(x: 1000, y: 150, width: 961, height: 680),   // partly past right edge
            CGRect(x: -350, y: 150, width: 961, height: 680),   // partly past left edge
            CGRect(x: 200, y: -220, width: 961, height: 680)    // partly past bottom edge
        ] {
            var placement = FloatingDetailPlacement()
            placement.pin(dropped)
            let restored = placement.frame(size: dropped.size, dock: .zero, screens: [screen])
            XCTAssertEqual(restored, dropped, "Partially off-screen window must not snap back into screen bounds")
        }
    }
}
