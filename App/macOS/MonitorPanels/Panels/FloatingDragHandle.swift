import AppKit
import SwiftUI

struct FloatingDragHandle: NSViewRepresentable {
    func makeNSView(context: Context) -> HandleView { HandleView() }
    func updateNSView(_ view: HandleView, context: Context) {}

    final class HandleView: NSView {
        override func resetCursorRects() { addCursorRect(bounds, cursor: .openHand) }
        override func draw(_ dirtyRect: NSRect) {
            NSColor.secondaryLabelColor.withAlphaComponent(0.65).setFill()
            for x in [bounds.midX - 2, bounds.midX + 2] {
                for y in [bounds.midY - 4, bounds.midY, bounds.midY + 4] {
                    NSBezierPath(ovalIn: NSRect(x: x - 0.75, y: y - 0.75, width: 1.5, height: 1.5)).fill()
                }
            }
        }
    }
}
