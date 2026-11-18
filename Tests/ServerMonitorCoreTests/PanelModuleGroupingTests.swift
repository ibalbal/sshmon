import XCTest
@testable import ServerMonitorCore

final class PanelModuleGroupingTests: XCTestCase {
    func testAdjacentResourcesShareRowWithoutMovingOtherModules() {
        XCTAssertEqual(PanelModuleGrouping.groups(order: [.network, .cpu, .memory, .disks], hidden: []),
                       [[.network], [.cpu, .memory], [.disks]])
    }
    func testReversedResourceOrderIsPreserved() {
        XCTAssertEqual(PanelModuleGrouping.groups(order: [.memory, .cpu, .processes], hidden: []),
                       [[.memory, .cpu], [.processes]])
    }
    func testSeparatedResourcesRemainInRequestedPositions() {
        XCTAssertEqual(PanelModuleGrouping.groups(order: [.cpu, .network, .memory], hidden: []),
                       [[.cpu], [.network], [.memory]])
    }
    func testHidingResourceDoesNotCreateAnEmptyPair() {
        XCTAssertEqual(PanelModuleGrouping.groups(order: [.cpu, .memory, .network], hidden: [.memory]), [[.cpu], [.network]])
        XCTAssertEqual(PanelModuleGrouping.groups(order: [.cpu, .memory], hidden: [.cpu, .memory]), [])
    }
}
