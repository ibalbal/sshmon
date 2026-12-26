import Foundation
import XCTest
@testable import SSHMonCore

final class MonitorDockTests: XCTestCase {
    private let a = UUID(), b = UUID(), c = UUID()
    func testEdgeDockKeepsHandleAndDrawerOnTheVisibleDisplay() throws {
        let screen = CGRect(x: -1300, y: 120, width: 1300, height: 740)
        let right = MonitorDockEdgeLayout(edge: .right, screen: screen)
        XCTAssertEqual(right.handle.maxX, screen.maxX)
        XCTAssertEqual(right.drawer.maxX, right.handle.minX)
        XCTAssertEqual(right.expandedFrame.maxX, right.handle.maxX)
        XCTAssertEqual(right.drawer.midY, right.handle.midY)
        XCTAssertEqual(right.drawer.width, 280)
        let rightPreview = try XCTUnwrap(right.adjacentPreviewFrame(size: CGSize(width: 340, height: 620), screen: screen))
        XCTAssertEqual(rightPreview.maxX, right.drawer.minX - 8)
        XCTAssertEqual(rightPreview.midY, right.drawer.midY)
        XCTAssertTrue(screen.contains(right.drawer))

        let left = MonitorDockEdgeLayout(edge: .left, screen: screen)
        XCTAssertEqual(left.handle.minX, screen.minX)
        XCTAssertEqual(left.drawer.minX, left.handle.maxX)
        XCTAssertEqual(left.expandedFrame.minX, left.handle.minX)
        XCTAssertTrue(screen.contains(left.drawer))
        let leftPreview = try XCTUnwrap(left.adjacentPreviewFrame(size: CGSize(width: 340, height: 620), screen: screen))
        XCTAssertEqual(leftPreview.minX, left.drawer.maxX + 8)
        XCTAssertEqual(leftPreview.midY, left.drawer.midY)
    }

    private var rotating: MonitorDockPreferences { var p = MonitorDockPreferences(); p.expanded = false; p.hoverPreview = true; return p }

    func testDefaultsAndOldEmptyPreferenceDataAreSafe() throws {
        let p = try JSONDecoder().decode(MonitorDockPreferences.self, from: Data("{}".utf8))
        XCTAssertTrue(p.expanded); XCTAssertTrue(p.carouselEnabled); XCTAssertFalse(p.hoverPreview)
        XCTAssertEqual(p.carouselInterval, 5)
        XCTAssertEqual(p.edge, .right)
        let legacy = Data(#"{"hoverPreview":true}"#.utf8)
        XCTAssertFalse(try JSONDecoder().decode(MonitorDockPreferences.self, from: legacy).hoverPreview)
        var changed = p; changed.carouselInterval = .infinity; changed.sanitize()
        XCTAssertEqual(changed.carouselInterval, 5)
        changed.carouselInterval = 500; changed.sanitize(); XCTAssertEqual(changed.carouselInterval, 60)
        changed.carouselInterval = 0; changed.sanitize(); XCTAssertEqual(changed.carouselInterval, 2)
    }
    func testPreferencesPersistFavoritesExclusionsAndManualOrder() throws {
        var p = rotating; p.carouselInterval = 12; p.favorites = [b]; p.rotationExcluded = [c]; p.order = [c,b,a]; p.selectedHostID = a
        p.edge = .left
        XCTAssertEqual(try JSONDecoder().decode(MonitorDockPreferences.self, from: JSONEncoder().encode(p)), p)
        XCTAssertEqual(p.orderedIDs([a,b,c]), [b,c,a])
    }
    func testAllServersRemainReachableAfterAddingReorderingOrExcluding() {
        let ids = (0..<40).map { _ in UUID() }
        var p = rotating; p.order = [ids[12], ids[12], UUID()]; p.favorites = [ids[30]]; p.rotationExcluded = Set(ids)
        let ordered = p.orderedIDs(ids)
        XCTAssertEqual(ordered.count, 40); XCTAssertEqual(Set(ordered), Set(ids)); XCTAssertEqual(ordered.first, ids[30])
    }
    func testCarouselAdvancesEveryFiveSecondsAndWraps() {
        var s = MonitorDockInteraction(); s.synchronize(ids: [a,b,c], preferred: nil, now: 0)
        s.tick(ids: [a,b,c], preferences: rotating, now: 4.99); XCTAssertEqual(s.currentID, a)
        s.tick(ids: [a,b,c], preferences: rotating, now: 5); XCTAssertEqual(s.currentID, b)
        s.tick(ids: [a,b,c], preferences: rotating, now: 10); XCTAssertEqual(s.currentID, c)
        s.tick(ids: [a,b,c], preferences: rotating, now: 15); XCTAssertEqual(s.currentID, a)
    }
    func testHoverPausesRotationAndLeavingRestartsFullInterval() {
        var s = MonitorDockInteraction(); s.synchronize(ids: [a,b], preferred: nil, now: 0)
        s.pointer(dock: true, now: 3)
        s.tick(ids: [a,b], preferences: rotating, now: 90); XCTAssertEqual(s.currentID, a)
        s.pointer(dock: false, now: 100)
        s.tick(ids: [a,b], preferences: rotating, now: 104.99); XCTAssertEqual(s.currentID, a)
        s.tick(ids: [a,b], preferences: rotating, now: 105); XCTAssertEqual(s.currentID, b)
    }
    func testHoverPreviewSurvivesTravelAcrossGapAndCardInteraction() {
        var s = MonitorDockInteraction(); s.synchronize(ids: [a,b], preferred: nil, now: 0)
        s.pointer(dock: true, now: 0); s.hover(a, entered: true, now: 0)
        s.tick(ids: [a,b], preferences: rotating, now: 0.24); XCTAssertNil(s.previewID)
        s.tick(ids: [a,b], preferences: rotating, now: 0.25); XCTAssertEqual(s.previewID, a)
        s.pointer(dock: false, now: 0.3); s.pointer(preview: true, now: 0.5)
        s.tick(ids: [a,b], preferences: rotating, now: 10); XCTAssertEqual(s.previewID, a)
        s.pointer(preview: false, now: 10)
        s.tick(ids: [a,b], preferences: rotating, now: 10.34); XCTAssertEqual(s.previewID, a)
        s.tick(ids: [a,b], preferences: rotating, now: 10.36); XCTAssertNil(s.previewID)
    }
    func testFastHoverSwitchDoesNotOpenWrongServer() {
        var s = MonitorDockInteraction(); s.synchronize(ids: [a,b], preferred: nil, now: 0)
        s.pointer(dock: true, now: 0); s.hover(a, entered: true, now: 0)
        XCTAssertEqual(s.nextTransitionTime, 0.25)
        s.hover(a, entered: false, now: 0.1); XCTAssertNil(s.nextTransitionTime)
        s.hover(b, entered: true, now: 0.1)
        XCTAssertEqual(s.nextTransitionTime, 0.35)
        s.tick(ids: [a,b], preferences: rotating, now: 0.3); XCTAssertNil(s.previewID)
        s.tick(ids: [a,b], preferences: rotating, now: 0.36); XCTAssertEqual(s.previewID, b)
        XCTAssertNil(s.nextTransitionTime)
        s.pointer(dock: false, preview: false, now: 1.0)
        XCTAssertEqual(s.nextTransitionTime, 1.35)
        s.dismiss(now: 1.1)
        XCTAssertNil(s.nextTransitionTime)
    }
    func testClickLocksCardUntilDismissedAndPreventsHoverReplacement() {
        var s = MonitorDockInteraction(); s.synchronize(ids: [a,b], preferred: nil, now: 0)
        s.choose(a, hold: true, now: 0); s.hover(b, entered: true, now: 1)
        s.pointer(dock: false, preview: false, now: 2)
        s.tick(ids: [a,b], preferences: rotating, now: 90)
        XCTAssertTrue(s.held); XCTAssertEqual(s.previewID, a); XCTAssertEqual(s.currentID, a)
        s.dismiss(now: 100); s.tick(ids: [a,b], preferences: rotating, now: 105)
        XCTAssertNil(s.previewID); XCTAssertFalse(s.held); XCTAssertEqual(s.currentID, b)
    }
    func testDeletingCurrentOrPreviewSelectsExistingHostAndCancelsLateHover() {
        var s = MonitorDockInteraction(); s.synchronize(ids: [a,b], preferred: a, now: 0)
        s.choose(a, hold: true, now: 0); s.synchronize(ids: [b,c], preferred: a, now: 1)
        XCTAssertEqual(s.currentID, b); XCTAssertNil(s.previewID); XCTAssertFalse(s.held)
        s.hover(c, entered: true, now: 2); s.synchronize(ids: [b], preferred: nil, now: 2.1)
        s.tick(ids: [b], preferences: rotating, now: 3); XCTAssertNil(s.previewID)
    }
    func testAddingOrReorderingHostsPreservesCurrentSelection() {
        var s = MonitorDockInteraction(); s.synchronize(ids: [a,b], preferred: b, now: 0)
        s.synchronize(ids: [c,b,a], preferred: a, now: 2)
        XCTAssertEqual(s.currentID, b)
    }
    func testExcludedHostsRemainManuallyAccessibleAndAllExcludedStopsRotation() {
        var p = rotating; p.rotationExcluded = [b]
        var s = MonitorDockInteraction(); s.synchronize(ids: [a,b,c], preferred: nil, now: 0)
        s.tick(ids: [a,b,c], preferences: p, now: 5); XCTAssertEqual(s.currentID, c)
        s.step(-1, ids: [a,b,c], now: 6); XCTAssertEqual(s.currentID, b)
        p.rotationExcluded = [a,b,c]; s.tick(ids: [a,b,c], preferences: p, now: 100)
        XCTAssertEqual(s.currentID, b)
    }
    func testExpandedOrDisabledCarouselNeverCycles() {
        var s = MonitorDockInteraction(); s.synchronize(ids: [a,b], preferred: nil, now: 0)
        var p = MonitorDockPreferences()
        s.tick(ids: [a,b], preferences: p, now: 100); XCTAssertEqual(s.currentID, a)
        p.expanded = false; p.carouselEnabled = false
        s.tick(ids: [a,b], preferences: p, now: 200); XCTAssertEqual(s.currentID, a)
    }
    func testMenusAndDraggingPauseAndPreventAccidentalPreview() {
        var s = MonitorDockInteraction(); s.synchronize(ids: [a,b], preferred: nil, now: 0)
        s.pointer(dock: true, now: 0); s.hover(a, entered: true, now: 0)
        XCTAssertEqual(s.nextTransitionTime, 0.25)
        s.setMenuOpen(true, now: 0.1)
        XCTAssertNil(s.nextTransitionTime, "Opening a menu must suspend executable transition deadlines")
        s.tick(ids: [a,b], preferences: rotating, now: 1)
        XCTAssertNil(s.previewID); XCTAssertEqual(s.currentID, a)
        s.setMenuOpen(false, now: 2)
        XCTAssertEqual(s.nextTransitionTime, 0.25, "Closing the menu restores the pending hover deadline")
        s.setDragging(true, now: 2)
        XCTAssertNil(s.nextTransitionTime)
        s.tick(ids: [a,b], preferences: rotating, now: 100)
        XCTAssertNil(s.previewID); XCTAssertEqual(s.currentID, a)
    }
    func testDisablingHoverStillAllowsExplicitClick() {
        var p = rotating; p.hoverPreview = false
        var s = MonitorDockInteraction(); s.synchronize(ids: [a], preferred: nil, now: 0)
        s.hover(a, entered: true, now: 0); s.tick(ids: [a], preferences: p, now: 1); XCTAssertNil(s.previewID)
        s.choose(a, hold: true, now: 2); s.tick(ids: [a], preferences: p, now: 3); XCTAssertEqual(s.previewID, a)
    }
    func testDockResizesForNewServersAndBoundsLargeLists() {
        let screen = CGSize(width: 1440, height: 875)
        XCTAssertGreaterThan(MonitorDockLayout.size(expanded: true, hostCount: 6, screen: screen).height,
                             MonitorDockLayout.size(expanded: true, hostCount: 1, screen: screen).height)
        XCTAssertEqual(MonitorDockLayout.size(expanded: true, hostCount: 100, screen: screen).height, 600)
        XCTAssertEqual(MonitorDockLayout.size(expanded: false, hostCount: 100, screen: screen).height, 40)
    }
    func testPreviewAvoidsDockAndFitsNegativeOriginMonitor() {
        let screen = CGRect(x: -1920, y: 0, width: 1920, height: 1080)
        let left = CGRect(x: -1900, y: 24, width: 360, height: 500)
        let right = CGRect(x: -380, y: 24, width: 360, height: 500)
        for anchor in [left,right] {
            let preview = MonitorDockLayout.previewFrame(anchor: anchor, size: CGSize(width: 340, height: 680),
                screens: [screen, CGRect(x: 0,y: 0,width: 1440,height: 900)])
            XCTAssertTrue(screen.contains(preview)); XCTAssertFalse(preview.intersects(anchor))
        }
    }
    func testSmallScreenAndOversizedPreviewStayVisible() {
        let screen = CGRect(x: 0, y: 0, width: 640, height: 480)
        let preview = MonitorDockLayout.previewFrame(anchor: CGRect(x: 140,y: 20,width: 360,height: 300),
            size: CGSize(width: 900,height: 1200), screens: [screen])
        XCTAssertTrue(screen.contains(preview))
        let dock = MonitorDockLayout.size(expanded: true, hostCount: 99, screen: screen.size)
        XCTAssertLessThanOrEqual(dock.height, screen.height); XCTAssertLessThanOrEqual(dock.width, screen.width)
    }
    func testPreviewPrefersAboveOrBelowAndFallsBackToHorizontal() {
        let screen = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let previewSize = CGSize(width: 320, height: 560)

        // Dock at bottom-right -> enough space above -> place directly above dock
        let bottomDock = CGRect(x: 1132, y: 24, width: 284, height: 40)
        let above = MonitorDockLayout.previewFrame(anchor: bottomDock, size: previewSize, screens: [screen])
        XCTAssertEqual(above.minY, bottomDock.maxY + 8, accuracy: 0.5)
        XCTAssertFalse(above.intersects(bottomDock))

        // Dock at top-right -> enough space below -> place directly below dock
        let topDock = CGRect(x: 1132, y: 836, width: 284, height: 40)
        let below = MonitorDockLayout.previewFrame(anchor: topDock, size: previewSize, screens: [screen])
        XCTAssertEqual(below.maxY, topDock.minY - 8, accuracy: 0.5)
        XCTAssertFalse(below.intersects(topDock))

        // Tall expanded dock in middle/bottom -> neither above nor below fits 560pt -> fall back to left/right
        let tallDock = CGRect(x: 1132, y: 24, width: 284, height: 520)
        let side = MonitorDockLayout.previewFrame(anchor: tallDock, size: previewSize, screens: [screen])
        XCTAssertEqual(side.maxX, tallDock.minX - 8, accuracy: 0.5)
        XCTAssertFalse(side.intersects(tallDock))
    }
}
