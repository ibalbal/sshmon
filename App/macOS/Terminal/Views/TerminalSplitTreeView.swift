import Foundation
import SwiftUI
import SSHMonCore

/// Pure flat geometry projection of `TerminalSplitTree.Node` into visible leaf rects and
/// independent divider rects so single ↔ split ↔ nested-split mutations never alter the
/// SwiftUI structural depth of surviving leaf hosts.
struct TerminalSplitTreeLayout {
    struct LeafRect: Equatable {
        let paneID: TerminalPaneID
        let rect: CGRect
    }

    struct DividerRect: Equatable, Identifiable {
        let splitID: UUID
        let axis: TerminalSplitTree.Axis
        let ratio: Double
        let dragSpan: CGFloat
        let rect: CGRect
        var id: UUID { splitID }
    }

    let leaves: [LeafRect]
    let dividers: [DividerRect]

    static func compute(node: TerminalSplitTree.Node, in size: CGSize) -> TerminalSplitTreeLayout {
        var leaves: [LeafRect] = []
        var dividers: [DividerRect] = []
        let bounds = CGRect(x: 0, y: 0, width: max(0, size.width), height: max(0, size.height))
        collect(node: node, rect: bounds, leaves: &leaves, dividers: &dividers)
        return TerminalSplitTreeLayout(leaves: leaves, dividers: dividers)
    }

    private static func collect(
        node: TerminalSplitTree.Node,
        rect: CGRect,
        leaves: inout [LeafRect],
        dividers: inout [DividerRect]
    ) {
        switch node {
        case .leaf(let paneID):
            leaves.append(LeafRect(paneID: paneID, rect: rect))
        case .split(let splitID, let axis, let first, let second, let ratio):
            let totalSpan = axis == .horizontal ? rect.width : rect.height
            let dividerThickness: CGFloat = 1
            let availableSpan = max(0, totalSpan - dividerThickness)
            let dragSpan = max(1, availableSpan)
            let firstSpan = max(0, floor(availableSpan * CGFloat(ratio)))
            let secondSpan = max(0, availableSpan - firstSpan)

            let firstRect: CGRect
            let dividerRect: CGRect
            let secondRect: CGRect
            if axis == .horizontal {
                firstRect = CGRect(x: rect.minX, y: rect.minY, width: firstSpan, height: rect.height)
                dividerRect = CGRect(x: rect.minX + firstSpan, y: rect.minY, width: dividerThickness, height: rect.height)
                secondRect = CGRect(x: rect.minX + firstSpan + dividerThickness, y: rect.minY, width: secondSpan, height: rect.height)
            } else {
                firstRect = CGRect(x: rect.minX, y: rect.minY, width: rect.width, height: firstSpan)
                dividerRect = CGRect(x: rect.minX, y: rect.minY + firstSpan, width: rect.width, height: dividerThickness)
                secondRect = CGRect(x: rect.minX, y: rect.minY + firstSpan + dividerThickness, width: rect.width, height: secondSpan)
            }
            dividers.append(DividerRect(
                splitID: splitID,
                axis: axis,
                ratio: ratio,
                dragSpan: dragSpan,
                rect: dividerRect
            ))
            collect(node: first, rect: firstRect, leaves: &leaves, dividers: &dividers)
            collect(node: second, rect: secondRect, leaves: &leaves, dividers: &dividers)
        }
    }
}

/// View-instance-owned stable host slot mapper for visible leaves:
/// - Surviving panes across single ↔ split ↔ nested-split mutations keep their exact `slotID`
///   (zero `TerminalContainer` recreation or reparenting).
/// - Newly visible panes on tab switches reuse vacated `slotID`s before allocating new ones
///   (reusing existing `TerminalContainer`s without mounting hidden tabs).
@MainActor
final class TerminalStageSlotPool {
    struct Placement: Identifiable {
        let slotID: Int
        let paneID: TerminalPaneID
        let rect: CGRect
        var id: Int { slotID }
    }

    private var active: [TerminalPaneID: Int] = [:]
    private var nextSlotID = 0

    func placements(for leaves: [TerminalSplitTreeLayout.LeafRect]) -> [Placement] {
        let visibleSet = Set(leaves.map(\.paneID))
        var vacated = active
            .filter { !visibleSet.contains($0.key) }
            .values
            .sorted()
        var nextActive: [TerminalPaneID: Int] = [:]
        var result: [Placement] = []
        result.reserveCapacity(leaves.count)

        for leaf in leaves {
            let slotID: Int
            if let existing = active[leaf.paneID] {
                slotID = existing
            } else if !vacated.isEmpty {
                slotID = vacated.removeFirst()
            } else {
                slotID = nextSlotID
                nextSlotID += 1
            }
            nextActive[leaf.paneID] = slotID
            result.append(Placement(slotID: slotID, paneID: leaf.paneID, rect: leaf.rect))
        }
        active = nextActive
        return result
    }
}

struct SSHSplitTreeView: View {
    let node: TerminalSplitTree.Node
    let splitContainer: TerminalSplitContainer<SSHTerminalSession>
    let hostState: HostState
    let canvasColor: Color
    let isDark: Bool
    let primaryText: Color
    let secondary: Color
    let mint: Color
    let pillBackground: Color
    let lineSeparator: Color
    let reduceMotion: Bool
    let connectPane: (SSHTerminalSession) -> Void

    var body: some View {
        TerminalSplitTreeView(
            node: node,
            splitContainer: splitContainer,
            mint: mint,
            lineSeparator: lineSeparator
        ) { paneSession in
            SSHStageLeafView(
                paneSession: paneSession,
                splitContainer: splitContainer,
                hostState: hostState,
                canvasColor: canvasColor,
                isDark: isDark,
                primaryText: primaryText,
                secondary: secondary,
                mint: mint,
                pillBackground: pillBackground,
                lineSeparator: lineSeparator,
                reduceMotion: reduceMotion,
                connectPane: connectPane
            )
        }
    }
}

struct TerminalSplitTreeView<Content: View>: View {
    let node: TerminalSplitTree.Node
    let mint: Color
    let lineSeparator: Color
    let onBeginSplitDrag: (UUID, Double, CGFloat) -> SplitDividerDragSession
    let onResetRatio: (UUID) -> Void
    let leafView: (TerminalPaneID) -> Content

    @State private var slotPool = TerminalStageSlotPool()

    init(
        node: TerminalSplitTree.Node,
        mint: Color,
        lineSeparator: Color,
        onBeginSplitDrag: @escaping (UUID, Double, CGFloat) -> SplitDividerDragSession,
        onResetRatio: @escaping (UUID) -> Void,
        @ViewBuilder leafView: @escaping (TerminalPaneID) -> Content
    ) {
        self.node = node
        self.mint = mint
        self.lineSeparator = lineSeparator
        self.onBeginSplitDrag = onBeginSplitDrag
        self.onResetRatio = onResetRatio
        self.leafView = leafView
    }

    init<Pane: TerminalSplitPane, PaneContent: View>(
        node: TerminalSplitTree.Node,
        splitContainer: TerminalSplitContainer<Pane>,
        mint: Color,
        lineSeparator: Color,
        @ViewBuilder leafView: @escaping (Pane) -> PaneContent
    ) where Content == PaneContent? {
        self.init(
            node: node,
            mint: mint,
            lineSeparator: lineSeparator,
            onBeginSplitDrag: { splitID, initialRatio, dragSpan in
                Self.makeSplitDragSession(
                    splitContainer: splitContainer,
                    splitID: splitID,
                    initialRatio: initialRatio,
                    dragSpan: dragSpan
                )
            },
            onResetRatio: { splitID in
                Self.resetSplitRatio(splitContainer: splitContainer, splitID: splitID)
            },
            leafView: { paneID in
                splitContainer.session(for: paneID).map(leafView)
            }
        )
    }

    @MainActor
    static func makeSplitDragSession<Pane: TerminalSplitPane>(
        splitContainer: TerminalSplitContainer<Pane>,
        splitID: UUID,
        initialRatio: Double,
        dragSpan: CGFloat
    ) -> SplitDividerDragSession {
        let capturedPanes = splitContainer.panes
        for pane in capturedPanes {
            pane.terminal.isInteractiveDividerResizing = true
        }
        return SplitDividerDragSession(
            onDelta: { delta in
                var tx = Transaction(); tx.disablesAnimations = true
                withTransaction(tx) {
                    splitContainer.updateRatio(splitID: splitID, ratio: initialRatio + Double(delta / dragSpan))
                }
            },
            onEnd: {
                for pane in capturedPanes {
                    pane.terminal.isInteractiveDividerResizing = false
                    pane.terminal.recomputeLayoutAndCommitIfNeeded(force: true)
                    pane.refreshDimensions()
                }
            }
        )
    }

    @MainActor
    static func resetSplitRatio<Pane: TerminalSplitPane>(
        splitContainer: TerminalSplitContainer<Pane>,
        splitID: UUID
    ) {
        let panes = splitContainer.panes
        for pane in panes {
            pane.terminal.isInteractiveDividerResizing = false
        }
        splitContainer.resetRatio(splitID: splitID)
        for pane in panes {
            pane.terminal.recomputeLayoutAndCommitIfNeeded(force: true)
            pane.refreshDimensions()
        }
    }

    var body: some View {
        GeometryReader { geo in
            let layout = TerminalSplitTreeLayout.compute(node: node, in: geo.size)
            let placements = slotPool.placements(for: layout.leaves)
            ZStack(alignment: .topLeading) {
                ForEach(placements) { placement in
                    leafView(placement.paneID)
                        .frame(width: placement.rect.width, height: placement.rect.height)
                        .offset(x: placement.rect.minX, y: placement.rect.minY)
                }

                ForEach(layout.dividers) { divider in
                    TerminalSplitDividerView(
                        splitID: divider.splitID,
                        axis: divider.axis,
                        mint: mint,
                        lineSeparator: lineSeparator,
                        onBeginDrag: {
                            onBeginSplitDrag(divider.splitID, divider.ratio, divider.dragSpan)
                        },
                        onDoubleClickReset: { onResetRatio(divider.splitID) }
                    )
                    .frame(width: divider.rect.width, height: divider.rect.height)
                    .offset(x: divider.rect.minX, y: divider.rect.minY)
                    .zIndex(4)
                }
            }
            .frame(width: geo.size.width, height: geo.size.height, alignment: .topLeading)
        }
    }
}
