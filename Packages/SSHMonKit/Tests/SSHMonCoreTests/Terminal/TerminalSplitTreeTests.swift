import Foundation
import XCTest
import SSHMonCore

final class TerminalSplitTreeTests: XCTestCase {
    /// The layout rules are the same for every leaf ID type.
    private typealias Tree = TerminalSplitLayout<UUID>
    private let a = UUID(), b = UUID(), c = UUID(), d = UUID()

    func testHorizontalVerticalReadingOrderFocusAndClose() throws {
        var tree = Tree(leaf: a)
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
        var tree = Tree(leaf: a)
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
        var tree = Tree(leaf: a)
        tree.split(a, axis: .horizontal, inserting: b)
        tree.split(b, axis: .vertical, inserting: c)
        guard case let .split(root, .horizontal, _, .split(child, .vertical, _, _, _), initial) = tree.root
        else { return XCTFail("Missing nested split") }
        XCTAssertEqual(initial, 0.5)
        tree.setRatio(0.05, split: root)
        tree.setRatio(0.95, split: child)
        tree.focus(b)
        func layout(_ x: Double, _ y: Double) -> Tree.Node {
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
        var tree = Tree(leaf: a)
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
        var tree = Tree(leaf: a)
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
            let root: Tree.Node
            let focused: UUID?
        }
        for value in [
            Persisted(root: .leaf(a), focused: nil),
            Persisted(root: .leaf(a), focused: b),
            Persisted(root: .split(id: c, axis: .horizontal, first: .leaf(a), second: .leaf(a), ratio: 0.5), focused: a),
            Persisted(root: .split(id: c, axis: .horizontal, first: .leaf(a), second: .leaf(b), ratio: 1), focused: a)
        ] {
            let bytes = try JSONEncoder().encode(value)
            XCTAssertThrowsError(try JSONDecoder().decode(Tree.self, from: bytes))
        }
    }

    func testReplaceLeafSingleLeafUpdatesLeafAndFocus() throws {
        var tree = Tree(leaf: a)
        XCTAssertTrue(tree.replaceLeaf(a, with: b))
        XCTAssertEqual(tree.root, .leaf(b))
        XCTAssertEqual(tree.leaves, [b])
        XCTAssertEqual(tree.focused, b)
        XCTAssertEqual(try roundTrip(tree), tree)
    }

    func testReplaceLeafNestedPreservesSplitIDsRatiosOrderAndFocusSemantics() throws {
        let e = UUID(), f = UUID()
        var tree = Tree(leaf: a)
        tree.split(a, axis: .horizontal, inserting: b)
        tree.split(b, axis: .vertical, inserting: c)
        tree.split(c, axis: .horizontal, inserting: d, before: true)
        guard case let .split(rootID, .horizontal, .leaf(leaf0),
                              .split(rightID, .vertical, .leaf(leaf1),
                                     .split(innerID, .horizontal, .leaf(leaf2), .leaf(leaf3), _), _), _) = tree.root
        else { return XCTFail("Unexpected nested topology") }
        XCTAssertEqual([leaf0, leaf1, leaf2, leaf3], [a, b, d, c])

        tree.setRatio(0.25, split: rootID)
        tree.setRatio(0.70, split: rightID)
        tree.setRatio(0.35, split: innerID)

        // Replace focused leaf -> focus moves to replacement; topology, split IDs, ratios unchanged.
        tree.focus(d)
        XCTAssertTrue(tree.replaceLeaf(d, with: e))
        let expectedAfterFocusedReplace: Tree.Node = .split(
            id: rootID, axis: .horizontal,
            first: .leaf(a),
            second: .split(
                id: rightID, axis: .vertical,
                first: .leaf(b),
                second: .split(id: innerID, axis: .horizontal, first: .leaf(e), second: .leaf(c), ratio: 0.35),
                ratio: 0.70
            ),
            ratio: 0.25
        )
        XCTAssertEqual(tree.root, expectedAfterFocusedReplace)
        XCTAssertEqual(tree.leaves, [a, b, e, c])
        XCTAssertEqual(tree.focused, e)
        XCTAssertEqual(try roundTrip(tree), tree)

        // Replace non-focused leaf -> focus remains unchanged; topology, split IDs, ratios unchanged.
        XCTAssertTrue(tree.replaceLeaf(b, with: f))
        let expectedAfterNonFocusedReplace: Tree.Node = .split(
            id: rootID, axis: .horizontal,
            first: .leaf(a),
            second: .split(
                id: rightID, axis: .vertical,
                first: .leaf(f),
                second: .split(id: innerID, axis: .horizontal, first: .leaf(e), second: .leaf(c), ratio: 0.35),
                ratio: 0.70
            ),
            ratio: 0.25
        )
        XCTAssertEqual(tree.root, expectedAfterNonFocusedReplace)
        XCTAssertEqual(tree.leaves, [a, f, e, c])
        XCTAssertEqual(tree.focused, e)
        XCTAssertEqual(try roundTrip(tree), tree)
    }

    func testReplaceLeafFullEightLeafTreePreservesStructureAndRoundTrips() throws {
        let ids = (0..<8).map { _ in UUID() }
        let replacementFocused = UUID()
        let replacementUnfocused = UUID()

        var tree = Tree(leaf: ids[0])
        tree.split(ids[0], axis: .horizontal, inserting: ids[1])
        tree.split(ids[1], axis: .vertical, inserting: ids[2])
        tree.split(ids[2], axis: .horizontal, inserting: ids[3], before: true)
        tree.split(ids[0], axis: .vertical, inserting: ids[4])
        tree.split(ids[4], axis: .horizontal, inserting: ids[5])
        tree.split(ids[1], axis: .horizontal, inserting: ids[6])
        tree.split(ids[3], axis: .vertical, inserting: ids[7])
        XCTAssertEqual(tree.leaves.count, Tree.maxLeaves)

        let initialSplits = collectSplits(tree.root)
        XCTAssertEqual(initialSplits.count, 7)
        XCTAssertEqual(Set(initialSplits.map(\.id)).count, 7)
        let customRatios = [0.15, 0.25, 0.35, 0.45, 0.65, 0.75, 0.85]
        for (split, ratio) in zip(initialSplits, customRatios) {
            tree.setRatio(ratio, split: split.id)
        }

        let beforeSplits = collectSplits(tree.root)
        let beforeLeaves = tree.leaves
        let rightOfTarget = tree.neighbor(of: ids[3], .right)
        let downOfTarget = tree.neighbor(of: ids[3], .down)

        // Replace focused leaf in full 8-leaf tree.
        tree.focus(ids[3])
        XCTAssertTrue(tree.replaceLeaf(ids[3], with: replacementFocused))
        XCTAssertEqual(tree.leaves, beforeLeaves.map { $0 == ids[3] ? replacementFocused : $0 })
        XCTAssertEqual(tree.focused, replacementFocused)
        XCTAssertEqual(collectSplits(tree.root), beforeSplits)
        XCTAssertEqual(tree.neighbor(of: replacementFocused, .right), rightOfTarget)
        XCTAssertEqual(tree.neighbor(of: replacementFocused, .down), downOfTarget)
        XCTAssertEqual(try roundTrip(tree), tree)

        // Replace non-focused leaf in full 8-leaf tree.
        let leavesAfterFirst = tree.leaves
        XCTAssertTrue(tree.replaceLeaf(ids[5], with: replacementUnfocused))
        XCTAssertEqual(tree.leaves, leavesAfterFirst.map { $0 == ids[5] ? replacementUnfocused : $0 })
        XCTAssertEqual(tree.focused, replacementFocused)
        XCTAssertEqual(collectSplits(tree.root), beforeSplits)
        XCTAssertEqual(try roundTrip(tree), tree)
    }

    func testReplaceLeafRejectsInvalidInputsWithoutMutatingTree() {
        var tree = Tree(leaf: a)
        tree.split(a, axis: .horizontal, inserting: b)
        tree.split(b, axis: .vertical, inserting: c)
        if case let .split(rootID, _, _, _, _) = tree.root {
            tree.setRatio(0.3, split: rootID)
        }
        tree.focus(b)
        let snapshot = tree
        let missing = UUID()

        XCTAssertFalse(tree.replaceLeaf(a, with: a))
        XCTAssertEqual(tree, snapshot)
        XCTAssertFalse(tree.replaceLeaf(missing, with: missing))
        XCTAssertEqual(tree, snapshot)
        XCTAssertFalse(tree.replaceLeaf(missing, with: d))
        XCTAssertEqual(tree, snapshot)
        XCTAssertFalse(tree.replaceLeaf(a, with: b))
        XCTAssertEqual(tree, snapshot)

        // Empty tree also rejects cleanly.
        var empty = Tree(leaf: a)
        empty.remove(a)
        XCTAssertNil(empty.root)
        XCTAssertFalse(empty.replaceLeaf(a, with: b))
        XCTAssertNil(empty.root)
        XCTAssertNil(empty.focused)
    }

    /// A pane-keyed layout and the IDs themselves encode exactly as the bare UUIDs
    /// did, so no stored layout needs a migration.
    func testTypedIdentityEncodesAsTheBareUUID() throws {
        var raw = Tree(leaf: a)
        raw.split(a, axis: .horizontal, inserting: b)
        var typed = TerminalSplitTree(leaf: TerminalPaneID(a))
        typed.split(TerminalPaneID(a), axis: .horizontal, inserting: TerminalPaneID(b))
        guard case let .split(splitID, _, _, _, _) = raw.root else { return XCTFail("Expected a split") }
        let rawNode: Tree.Node = .split(id: splitID, axis: .horizontal, first: .leaf(a), second: .leaf(b), ratio: 0.5)
        let typedNode: TerminalSplitTree.Node = .split(id: splitID, axis: .horizontal,
            first: .leaf(TerminalPaneID(a)), second: .leaf(TerminalPaneID(b)), ratio: 0.5)
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        XCTAssertEqual(try encoder.encode(typedNode), try encoder.encode(rawNode))
        XCTAssertEqual(try encoder.encode([TerminalTabID(c)]), try encoder.encode([c]))
        XCTAssertEqual(try encoder.encode([TerminalPaneID(c)]), try encoder.encode([c]))
        let decoded = try JSONDecoder().decode(TerminalSplitTree.self, from: encoder.encode(raw))
        XCTAssertEqual(decoded.leaves, [TerminalPaneID(a), TerminalPaneID(b)])
        XCTAssertEqual(decoded.focused, TerminalPaneID(b))
        XCTAssertEqual(try encoder.encode(decoded), try encoder.encode(raw))
    }

    private struct SplitDescriptor: Equatable {
        let id: UUID
        let axis: Tree.Axis
        let ratio: Double
    }

    private func collectSplits(_ node: Tree.Node?) -> [SplitDescriptor] {
        guard let node else { return [] }
        switch node {
        case .leaf:
            return []
        case let .split(id, axis, first, second, ratio):
            return [SplitDescriptor(id: id, axis: axis, ratio: ratio)]
                + collectSplits(first)
                + collectSplits(second)
        }
    }

    private func roundTrip(_ tree: Tree) throws -> Tree {
        try JSONDecoder().decode(Tree.self, from: JSONEncoder().encode(tree))
    }
}
