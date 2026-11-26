import AppKit
import SwiftUI

/// 1pt visual separator line with a 7pt interactive AppKit resize handle overlay
/// (conforming to `FloatingDragExcluding` so dragging the divider never moves the window).
struct WorkspaceColumnResizerLine: View {
    private struct HandleRepresentable: NSViewRepresentable {
        let onHoverChanged: (Bool) -> Void
        let onDragStart: () -> Void
        let onDragDelta: (CGFloat) -> Void
        let onDragEnd: () -> Void
        let onDoubleClick: () -> Void

        func makeNSView(context: Context) -> DividerGrabNSView {
            let view = DividerGrabNSView()
            view.onHoverChanged = onHoverChanged
            view.onDragStart = onDragStart
            view.onDragDelta = onDragDelta
            view.onDragEnd = onDragEnd
            view.onDoubleClick = onDoubleClick
            return view
        }

        func updateNSView(_ nsView: DividerGrabNSView, context: Context) {
            nsView.onHoverChanged = onHoverChanged
            nsView.onDragStart = onDragStart
            nsView.onDragDelta = onDragDelta
            nsView.onDragEnd = onDragEnd
            nsView.onDoubleClick = onDoubleClick
        }
    }

    let isDragging: Bool
    let isAnimating: Bool
    let onDragStart: () -> Void
    let onDragDelta: (CGFloat) -> Void
    let onDragEnd: () -> Void
    let onDoubleClickReset: () -> Void

    @State private var hovered = false

    init(
        isDragging: Bool,
        isAnimating: Bool = false,
        onDragStart: @escaping () -> Void,
        onDragDelta: @escaping (CGFloat) -> Void,
        onDragEnd: @escaping () -> Void,
        onDoubleClickReset: @escaping () -> Void
    ) {
        self.isDragging = isDragging
        self.isAnimating = isAnimating
        self.onDragStart = onDragStart
        self.onDragDelta = onDragDelta
        self.onDragEnd = onDragEnd
        self.onDoubleClickReset = onDoubleClickReset
    }

    var body: some View {
        Rectangle()
            .fill((isDragging || hovered) ? MonitorColor.mint.opacity(isDragging ? 0.85 : 0.48) : MonitorColor.line)
            .frame(width: 1)
            .overlay {
                HandleRepresentable(
                    onHoverChanged: { hovered = $0 },
                    onDragStart: onDragStart,
                    onDragDelta: onDragDelta,
                    onDragEnd: onDragEnd,
                    onDoubleClick: onDoubleClickReset
                )
                .frame(width: 7)
            }
            .allowsHitTesting(!isAnimating)
            .help("按住左右拖动调整分栏宽度（双击恢复默认比例）")
    }
}
