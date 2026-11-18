import Foundation
import XCTest
@testable import ServerMonitorCore

final class FloatingDragTests: XCTestCase {
    func testClickJitterDoesNotMoveOrTurnIntoADrag() {
        var drag = FloatingDragInteraction()
        drag.begin(screenPoint: CGPoint(x: 40, y: 20), windowOrigin: CGPoint(x: 100, y: 200))
        XCTAssertNil(drag.update(screenPoint: CGPoint(x: 42, y: 22)))
        XCTAssertFalse(drag.finish())
        XCTAssertNil(drag.update(screenPoint: CGPoint(x: 80, y: 20)))
    }
    func testDragTracksScreenDeltaAndRemainsADragAfterReturningToStart() {
        var drag = FloatingDragInteraction()
        drag.begin(screenPoint: CGPoint(x: 40, y: 20), windowOrigin: CGPoint(x: 100, y: 200))
        XCTAssertEqual(drag.update(screenPoint: CGPoint(x: 44, y: 20)), CGPoint(x: 104, y: 200))
        XCTAssertTrue(drag.moving)
        XCTAssertEqual(drag.update(screenPoint: CGPoint(x: 70, y: 10)), CGPoint(x: 130, y: 190))
        XCTAssertEqual(drag.update(screenPoint: CGPoint(x: 40, y: 20)), CGPoint(x: 100, y: 200))
        XCTAssertTrue(drag.finish())
        XCTAssertFalse(drag.moving)
    }
    func testNewDragUsesNewOriginAndSupportsNegativeCoordinateScreens() {
        var drag = FloatingDragInteraction()
        drag.begin(screenPoint: CGPoint(x: 10, y: 10), windowOrigin: .zero)
        _ = drag.update(screenPoint: CGPoint(x: 30, y: 20)); drag.finish()
        drag.begin(screenPoint: CGPoint(x: -100, y: 50), windowOrigin: CGPoint(x: -400, y: 20))
        XCTAssertEqual(drag.update(screenPoint: CGPoint(x: -130, y: 80)), CGPoint(x: -430, y: 50))
        XCTAssertTrue(drag.finish())
        XCTAssertFalse(drag.finish())
    }
    func testCompactMetricsFitTheirNarrowWindow() {
        let screen = CGSize(width: 1440, height: 900)
        XCTAssertEqual(MonitorDockLayout.size(expanded: false, hostCount: 20, screen: screen), CGSize(width: 252, height: 40))
        XCTAssertEqual(MonitorDockLayout.size(expanded: true, hostCount: 1, screen: screen).width, 284)
        XCTAssertLessThan(MonitorDockLayout.size(expanded: true, hostCount: 1, screen: screen).height,
                          MonitorDockLayout.size(expanded: true, hostCount: 6, screen: screen).height)
    }
}
