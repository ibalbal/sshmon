import Foundation
import XCTest
import SSHMonCore

final class TerminalSplitTreeTests: XCTestCase {
    private let a = UUID(), b = UUID(), c = UUID(), d = UUID()

    func testHorizontalVerticalReadingOrderFocusAndClose() throws {
        var tree = TerminalSplitTree(leaf: a)
        XCTAssertEqual(tree.focused, a)
        tree.split(a, axis: .horizontal, inserting: b)
        XCTAssertEqual(tree.focused, b)
        tree.split(b, axis: .vertical, inserting: c, before: true)
        XCTAssertEqual(tree.leaves, [a, c, b])
        XCTAssertEqual(tree.focused, c)
        tree.focus(b)
        tree.focus(UUID())
        XCTAssertEqual(tree.focused, b)
        tree.remove(b)
        XCTAssertEqual(tree.focused, c)
        tree.remove(a)
        XCTAssertEqual(tree.root, .leaf(c))
        XCTAssertEqual(tree.focused, c)
        tree.remove(c)
        XCTAssertNil(tree.root)
        XCTAssertNil(tree.focused)
        XCTAssertEqual(try roundTrip(tree), tree)
    }

    func testPrimaryRemovalSelectsSurvivingSiblingEdge() {
        var tree = TerminalSplitTree(leaf: a)
        tree.split(a, axis: .horizontal, inserting: b)
        tree.split(b, axis: .vertical, inserting: c)
        tree.focus(a)
        tree.remove(a)
        XCTAssertEqual(tree.focused, b)
        XCTAssertEqual(tree.leaves, [b, c])
        tree.split(b, axis: .horizontal, inserting: d)
        tree.focus(c)
        tree.remove(c)
        XCTAssertEqual(tree.focused, d)
    }

    func testNestedRatiosAndCodablePreserveIDsAndFocus() throws {
        var tree = TerminalSplitTree(leaf: a)
        tree.split(a, axis: .horizontal, inserting: b)
        tree.split(b, axis: .vertical, inserting: c)
        guard case let .split(root, .horizontal, _, .split(child, .vertical, _, _, _), initial) = tree.root
        else { return XCTFail("Missing nested split") }
        XCTAssertEqual(initial, 0.5)
        tree.setRatio(0.05, split: root)
        tree.setRatio(0.95, split: child)
        tree.focus(b)
        func layout(_ x: Double, _ y: Double) -> TerminalSplitTree.Node {
            .split(id: root, axis: .horizontal, first: .leaf(a), second:
                .split(id: child, axis: .vertical, first: .leaf(b), second: .leaf(c), ratio: y), ratio: x)
        }
        XCTAssertEqual(tree.root, layout(0.1, 0.9))
        XCTAssertEqual(try roundTrip(tree), tree)
        tree.equalize()
        XCTAssertEqual(tree.root, layout(0.5, 0.5))
        XCTAssertEqual(tree.focused, b)
    }

    func testAsymmetricNeighborsPreferLargestOverlapThenSmallestGap() {
        var tree = TerminalSplitTree(leaf: a)
        tree.split(a, axis: .horizontal, inserting: b)
        tree.split(b, axis: .vertical, inserting: c)
        guard case let .split(_, _, _, .split(child, _, _, _, _), _) = tree.root
        else { return XCTFail("Missing vertical split") }
        tree.setRatio(0.2, split: child)
        tree.split(c, axis: .horizontal, inserting: d)
        XCTAssertEqual(tree.neighbor(of: a, .right), c)
        XCTAssertEqual(tree.neighbor(of: d, .left), c)
        XCTAssertEqual(tree.neighbor(of: c, .up), b)
        XCTAssertEqual(tree.neighbor(of: b, .down), c)
        XCTAssertNil(tree.neighbor(of: b, .right))
        XCTAssertNil(tree.neighbor(of: a, .left))
        XCTAssertNil(tree.neighbor(of: UUID(), .down))
        tree.setRatio(0.8, split: child)
        XCTAssertEqual(tree.neighbor(of: a, .right), b)
    }

    func testCapAndInvalidOperationsAreNoOps() throws {
        var tree = TerminalSplitTree(leaf: a)
        tree.split(a, axis: .horizontal, inserting: a)
        tree.split(UUID(), axis: .horizontal, inserting: b)
        XCTAssertEqual(tree.leaves, [a])
        for _ in 1..<8 { tree.split(a, axis: .horizontal, inserting: UUID()) }
        let full = tree
        tree.split(a, axis: .vertical, inserting: c)
        tree.remove(UUID())
        XCTAssertEqual(tree.leaves.count, 8)
        XCTAssertEqual(tree, full)
        XCTAssertEqual(try roundTrip(tree), full)
    }

    func testDecodeRejectsMissingFocusDuplicateLeavesAndInvalidRatios() throws {
        struct Persisted: Encodable {
            let root: TerminalSplitTree.Node
            let focused: UUID?
        }
        for value in [
            Persisted(root: .leaf(a), focused: nil),
            Persisted(root: .leaf(a), focused: b),
            Persisted(root: .split(id: c, axis: .horizontal, first: .leaf(a), second: .leaf(a), ratio: 0.5), focused: a),
            Persisted(root: .split(id: c, axis: .horizontal, first: .leaf(a), second: .leaf(b), ratio: 1), focused: a)
        ] {
            let bytes = try JSONEncoder().encode(value)
            XCTAssertThrowsError(try JSONDecoder().decode(TerminalSplitTree.self, from: bytes))
        }
    }

    private func roundTrip(_ tree: TerminalSplitTree) throws -> TerminalSplitTree {
        try JSONDecoder().decode(TerminalSplitTree.self, from: JSONEncoder().encode(tree))
    }
}
