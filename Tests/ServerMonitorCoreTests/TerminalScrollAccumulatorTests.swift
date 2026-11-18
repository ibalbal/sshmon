import XCTest
@testable import ServerMonitorCore

final class TerminalScrollAccumulatorTests: XCTestCase {
    func testTrackpadKeepsFractionalMotionAndDoesNotJumpAPage() {
        var scroll = TerminalScrollAccumulator()
        XCTAssertEqual(scroll.consume(delta: 8, precise: true, rowHeight: 20), 0)
        XCTAssertEqual(scroll.consume(delta: 8, precise: true, rowHeight: 20), 0)
        XCTAssertEqual(scroll.consume(delta: 8, precise: true, rowHeight: 20), 1)
        XCTAssertEqual(scroll.consume(delta: 200, precise: true, rowHeight: 20), 10)
        XCTAssertEqual(scroll.consume(delta: -20, precise: true, rowHeight: 20), -1)
    }
    func testMouseWheelHasPredictableStepsAndNewGestureClearsRemainder() {
        var scroll = TerminalScrollAccumulator()
        XCTAssertEqual(scroll.consume(delta: 1, precise: false, rowHeight: 20), 3)
        XCTAssertEqual(scroll.consume(delta: 10, precise: false, rowHeight: 20), 30)
        XCTAssertEqual(scroll.consume(delta: 19, precise: true, rowHeight: 20), 0)
        XCTAssertEqual(scroll.consume(delta: 1, precise: true, rowHeight: 20, began: true), 0)
        XCTAssertEqual(scroll.consume(delta: .infinity, precise: true, rowHeight: 20), 0)
        XCTAssertEqual(scroll.consume(delta: 1, precise: true, rowHeight: 0), 0)
    }
}
