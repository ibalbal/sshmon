// Layout and focus rules from macOS TerminalSplitNode.swift and TerminalSplitContainer.swift.
// The tree owns only leaf IDs. Platform views supply dimensions and any narrower pane limit.
import Foundation

/// Horizontal is left/right. Vertical is top/bottom.
public enum TerminalSplitAxis: String, Sendable, Codable { case horizontal, vertical }
public enum TerminalSplitDirection: Sendable { case left, right, up, down }

/// A tab's layout: macOS tabs arrange their panes, named by `TerminalPaneID`.
public typealias TerminalSplitTree = TerminalSplitLayout<TerminalPaneID>

/// Layout and focus over leaf IDs of one kind. Each leaf encodes as its ID's single
/// value, so the stored layout keeps the same bytes whichever ID type names it.
public struct TerminalSplitLayout<Leaf: Hashable & Sendable & Codable>: Sendable, Equatable, Codable {
    public indirect enum Node: Sendable, Equatable, Codable {
        case leaf(Leaf)
        case split(id: UUID, axis: Axis, first: Node, second: Node, ratio: Double)
    }

    public typealias Axis = TerminalSplitAxis
    public typealias Direction = TerminalSplitDirection
    public static var maxLeaves: Int { 8 }

    public private(set) var root: Node?
    public private(set) var focused: Leaf?
    public var leaves: [Leaf] { root?.leaves ?? [] }

    public init(leaf: Leaf) {
        root = .leaf(leaf)
        focused = leaf
    }

    public mutating func split(_ leaf: Leaf, axis: Axis, inserting new: Leaf, before: Bool = false) {
        let ids = leaves
        guard ids.count < Self.maxLeaves, ids.contains(leaf), !ids.contains(new) else { return }
        root = root?.mapLeaves { id in
            guard id == leaf else { return .leaf(id) }
            return .split(
                id: UUID(), axis: axis,
                first: .leaf(before ? new : leaf), second: .leaf(before ? leaf : new), ratio: 0.5
            )
        }
        focused = new
    }

    public mutating func remove(_ leaf: Leaf) {
        guard let root, leaves.contains(leaf) else { return }
        let result = root.removing(leaf)
        self.root = result.remaining
        focused = result.focus
    }

    /// 把叶子 `old` 换成 `new`：拓扑、split ID、比例全部保持不变；若 `old` 是焦点，焦点移到 `new`。
    /// `old == new`、`old` 不在树中、`new` 已在树中 → 不改树，返回 false。
    @discardableResult
    public mutating func replaceLeaf(_ old: Leaf, with new: Leaf) -> Bool {
        let ids = leaves
        guard old != new, ids.contains(old), !ids.contains(new) else { return false }
        root = root?.mapLeaves { $0 == old ? .leaf(new) : .leaf($0) }
        if focused == old { focused = new }
        return true
    }

    public mutating func setRatio(_ ratio: Double, split: UUID) {
        let clamped = ratio.isFinite ? min(0.9, max(0.1, ratio)) : 0.5
        root = root?.mapRatios { id, current in id == split ? clamped : current }
    }

    /// Restore the midpoint of every divider, including nested dividers.
    public mutating func equalize() {
        root = root?.mapRatios { _, _ in 0.5 }
    }

    public mutating func focus(_ leaf: Leaf) {
        if leaves.contains(leaf) { focused = leaf }
    }

    public func neighbor(of leaf: Leaf, _ direction: Direction) -> Leaf? {
        var panes: [(id: Leaf, rect: PaneRect)] = []
        root?.layout(in: PaneRect(), into: &panes)
        guard let source = panes.first(where: { $0.id == leaf })?.rect else { return nil }
        var best: (id: Leaf, overlap: Double, distance: Double)?
        for pane in panes where pane.id != leaf {
            let (overlap, distance) = source.measure(to: pane.rect, direction: direction)
            guard distance >= 0, overlap > 0 else { continue }
            // Keep the first pane in reading order if both measures tie.
            if let best {
                let difference = overlap - best.overlap
                if difference < -1e-12 || (abs(difference) <= 1e-12 && distance >= best.distance) {
                    continue
                }
            }
            best = (pane.id, overlap, distance)
        }
        return best?.id
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        root = try container.decodeIfPresent(Node.self, forKey: .root)
        focused = try container.decodeIfPresent(Leaf.self, forKey: .focused)
        let ids = leaves
        var splitIDs = Set<UUID>()
        guard ids.count <= Self.maxLeaves, Set(ids).count == ids.count,
              root?.isValid(splitIDs: &splitIDs) ?? true,
              focused.map(ids.contains) ?? ids.isEmpty else {
            throw DecodingError.dataCorruptedError(
                forKey: .root, in: container, debugDescription: "Invalid terminal layout or focus"
            )
        }
    }
}

private extension TerminalSplitLayout.Node {
    var leaves: [Leaf] {
        switch self {
        case .leaf(let id): [id]
        case .split(_, _, let first, let second, _): first.leaves + second.leaves
        }
    }

    func isValid(splitIDs: inout Set<UUID>) -> Bool {
        guard case .split(let id, _, let first, let second, let ratio) = self else { return true }
        return (0.1...0.9).contains(ratio) && splitIDs.insert(id).inserted
            && first.isValid(splitIDs: &splitIDs) && second.isValid(splitIDs: &splitIDs)
    }

    func mapLeaves(_ transform: (Leaf) -> Self) -> Self {
        switch self {
        case .leaf(let id): transform(id)
        case let .split(id, axis, first, second, ratio):
            .split(id: id, axis: axis, first: first.mapLeaves(transform), second: second.mapLeaves(transform), ratio: ratio)
        }
    }

    func mapRatios(_ transform: (UUID, Double) -> Double) -> Self {
        guard case let .split(id, axis, first, second, ratio) = self else { return self }
        return .split(
            id: id, axis: axis, first: first.mapRatios(transform), second: second.mapRatios(transform),
            ratio: transform(id, ratio)
        )
    }

    /// Focus the adjacent end of the surviving sibling subtree.
    func removing(_ target: Leaf) -> (remaining: Self?, focus: Leaf?) {
        switch self {
        case .leaf(let id): return (id == target ? nil : self, nil)
        case let .split(id, axis, first, second, ratio):
            let left = first.removing(target)
            guard let lhs = left.remaining else { return (second, second.leaves.first) }
            let right = second.removing(target)
            guard let rhs = right.remaining else { return (first, first.leaves.last) }
            return (.split(id: id, axis: axis, first: lhs, second: rhs, ratio: ratio), left.focus ?? right.focus)
        }
    }

    func layout(in rect: PaneRect, into panes: inout [(id: Leaf, rect: PaneRect)]) {
        switch self {
        case .leaf(let id):
            panes.append((id, rect))
        case let .split(_, axis, first, second, ratio):
            var leading = rect
            var trailing = rect
            switch axis {
            case .horizontal:
                leading.right = rect.left + (rect.right - rect.left) * ratio
                trailing.left = leading.right
            case .vertical:
                leading.bottom = rect.top + (rect.bottom - rect.top) * ratio
                trailing.top = leading.bottom
            }
            first.layout(in: leading, into: &panes)
            second.layout(in: trailing, into: &panes)
        }
    }
}

/// Normalized edges share the exact same split coordinate on both sides of a divider.
private struct PaneRect {
    var left = 0.0, top = 0.0, right = 1.0, bottom = 1.0

    func measure(to other: Self, direction: TerminalSplitDirection) -> (overlap: Double, distance: Double) {
        let width = min(right, other.right) - max(left, other.left)
        let height = min(bottom, other.bottom) - max(top, other.top)
        switch direction {
        case .left: return (height, left - other.right)
        case .right: return (height, other.left - right)
        case .up: return (width, top - other.bottom)
        case .down: return (width, other.top - bottom)
        }
    }
}
