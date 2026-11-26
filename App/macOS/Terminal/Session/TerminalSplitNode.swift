import CoreGraphics
import Foundation

enum SplitAxis: String, CaseIterable, Equatable, Sendable {
    /// Side-by-side split (left / right), triggered by `⌘D`.
    case horizontal
    /// Stacked split (top / bottom), triggered by `⌘⇧D`.
    case vertical
}

indirect enum SplitNode {
    case leaf(SSHTerminalSession)
    case split(id: UUID, axis: SplitAxis, first: SplitNode, second: SplitNode, ratio: CGFloat)
}

extension TerminalSplitContainer {
    indirect enum LayoutNode: Equatable {
        case leaf(UUID)
        case split(id: UUID, axis: SplitAxis, first: LayoutNode, second: LayoutNode, ratio: CGFloat)

        var leafIDs: [UUID] {
            switch self {
            case .leaf(let id):
                return [id]
            case .split(_, _, let first, let second, _):
                return first.leafIDs + second.leafIDs
            }
        }

        var leafCount: Int {
            switch self {
            case .leaf:
                return 1
            case .split(_, _, let first, let second, _):
                return first.leafCount + second.leafCount
            }
        }

        func contains(_ targetID: UUID) -> Bool {
            switch self {
            case .leaf(let id):
                return id == targetID
            case .split(_, _, let first, let second, _):
                return first.contains(targetID) || second.contains(targetID)
            }
        }

        func replacingLeaf(_ targetID: UUID, with replacement: LayoutNode) -> (node: LayoutNode, replaced: Bool) {
            switch self {
            case .leaf(let id):
                if id == targetID {
                    return (replacement, true)
                }
                return (self, false)
            case .split(let id, let axis, let first, let second, let ratio):
                let firstRes = first.replacingLeaf(targetID, with: replacement)
                if firstRes.replaced {
                    return (.split(id: id, axis: axis, first: firstRes.node, second: second, ratio: ratio), true)
                }
                let secondRes = second.replacingLeaf(targetID, with: replacement)
                if secondRes.replaced {
                    return (.split(id: id, axis: axis, first: first, second: secondRes.node, ratio: ratio), true)
                }
                return (self, false)
            }
        }

        func updatingRatio(splitID: UUID, ratio nextRatio: CGFloat) -> (node: LayoutNode, updated: Bool) {
            switch self {
            case .leaf:
                return (self, false)
            case .split(let id, let axis, let first, let second, let currentRatio):
                if id == splitID {
                    return (.split(id: id, axis: axis, first: first, second: second, ratio: nextRatio), currentRatio != nextRatio)
                }
                let firstRes = first.updatingRatio(splitID: splitID, ratio: nextRatio)
                if firstRes.updated {
                    return (.split(id: id, axis: axis, first: firstRes.node, second: second, ratio: currentRatio), true)
                }
                let secondRes = second.updatingRatio(splitID: splitID, ratio: nextRatio)
                if secondRes.updated {
                    return (.split(id: id, axis: axis, first: first, second: secondRes.node, ratio: currentRatio), true)
                }
                return (self, false)
            }
        }

        /// Removes `targetID` leaf and returns the surviving tree plus the preferred neighbor leaf ID to focus.
        func removingLeaf(_ targetID: UUID) -> (remaining: LayoutNode?, preferredFocusID: UUID?, removed: Bool) {
            switch self {
            case .leaf(let id):
                if id == targetID {
                    return (nil, nil, true)
                }
                return (self, nil, false)
            case .split(let id, let axis, let first, let second, let ratio):
                if case .leaf(let leftID) = first, leftID == targetID {
                    return (second, second.leafIDs.first, true)
                }
                if case .leaf(let rightID) = second, rightID == targetID {
                    return (first, first.leafIDs.last, true)
                }
                let firstRes = first.removingLeaf(targetID)
                if firstRes.removed {
                    if let survivingFirst = firstRes.remaining {
                        return (
                            .split(id: id, axis: axis, first: survivingFirst, second: second, ratio: ratio),
                            firstRes.preferredFocusID ?? second.leafIDs.first,
                            true
                        )
                    }
                    return (second, firstRes.preferredFocusID ?? second.leafIDs.first, true)
                }
                let secondRes = second.removingLeaf(targetID)
                if secondRes.removed {
                    if let survivingSecond = secondRes.remaining {
                        return (
                            .split(id: id, axis: axis, first: first, second: survivingSecond, ratio: ratio),
                            secondRes.preferredFocusID ?? first.leafIDs.last,
                            true
                        )
                    }
                    return (first, secondRes.preferredFocusID ?? first.leafIDs.last, true)
                }
                return (self, nil, false)
            }
        }
    }
}
