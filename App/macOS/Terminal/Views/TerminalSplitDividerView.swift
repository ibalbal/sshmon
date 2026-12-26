import AppKit
import Foundation
import SwiftUI
import SSHMonCore

struct TerminalSplitDividerView: View {
    let splitID: UUID
    let axis: TerminalSplitTree.Axis
    let mint: Color
    let lineSeparator: Color
    let onBeginDrag: () -> SplitDividerDragSession
    let onDoubleClickReset: () -> Void

    @State private var hovered = false
    @State private var dragging = false

    var body: some View {
        let activeColor = (dragging || hovered) ? mint.opacity(dragging ? 0.85 : 0.48) : lineSeparator
        Rectangle()
            .fill(activeColor)
            .frame(width: axis == .horizontal ? 1 : nil, height: axis == .vertical ? 1 : nil)
            .overlay {
                SplitDividerHandleRepresentable(
                    splitID: splitID,
                    axis: axis,
                    onHoverChanged: { hovered = $0 },
                    onBeginDrag: {
                        dragging = true
                        let session = onBeginDrag()
                        return SplitDividerDragSession(
                            onDelta: session.onDelta,
                            onEnd: {
                                dragging = false
                                session.onEnd()
                            }
                        )
                    },
                    onDoubleClick: onDoubleClickReset
                )
                .frame(width: axis == .horizontal ? 8 : nil, height: axis == .vertical ? 8 : nil)
            }
            .help(axis == .horizontal ? "左右拖动调整分屏宽度（双击恢复均分）" : "上下拖动调整分屏高度（双击恢复均分）")
    }
}
