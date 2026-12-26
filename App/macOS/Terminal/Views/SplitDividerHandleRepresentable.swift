import AppKit
import SwiftUI
import SSHMonCore

struct SplitDividerHandleRepresentable: NSViewRepresentable {
    let splitID: UUID
    let axis: TerminalSplitTree.Axis
    let onHoverChanged: (Bool) -> Void
    let onBeginDrag: () -> SplitDividerDragSession
    let onDoubleClick: () -> Void

    func makeNSView(context: Context) -> SplitDividerGrabNSView {
        let view = SplitDividerGrabNSView()
        view.updateTarget(
            splitID: splitID,
            axis: axis,
            onHoverChanged: onHoverChanged,
            onBeginDrag: onBeginDrag,
            onDoubleClick: onDoubleClick
        )
        return view
    }

    func updateNSView(_ nsView: SplitDividerGrabNSView, context: Context) {
        nsView.updateTarget(
            splitID: splitID,
            axis: axis,
            onHoverChanged: onHoverChanged,
            onBeginDrag: onBeginDrag,
            onDoubleClick: onDoubleClick
        )
    }

    static func dismantleNSView(_ nsView: SplitDividerGrabNSView, coordinator: ()) {
        nsView.finishActiveDrag(resetHover: true)
    }
}
