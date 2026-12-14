import AppKit
import SwiftUI
import SSHMonCore

struct SplitDividerHandleRepresentable: NSViewRepresentable {
    let axis: TerminalSplitTree.Axis
    let onHoverChanged: (Bool) -> Void
    let onDragStart: () -> Void
    let onDragDelta: (CGFloat) -> Void
    let onDragEnd: () -> Void
    let onDoubleClick: () -> Void

    func makeNSView(context: Context) -> SplitDividerGrabNSView {
        let view = SplitDividerGrabNSView()
        view.axis = axis
        view.onHoverChanged = onHoverChanged
        view.onDragStart = onDragStart
        view.onDragDelta = onDragDelta
        view.onDragEnd = onDragEnd
        view.onDoubleClick = onDoubleClick
        return view
    }

    func updateNSView(_ nsView: SplitDividerGrabNSView, context: Context) {
        if nsView.axis != axis {
            nsView.axis = axis
            nsView.window?.invalidateCursorRects(for: nsView)
        }
        nsView.onHoverChanged = onHoverChanged
        nsView.onDragStart = onDragStart
        nsView.onDragDelta = onDragDelta
        nsView.onDragEnd = onDragEnd
        nsView.onDoubleClick = onDoubleClick
    }
}
