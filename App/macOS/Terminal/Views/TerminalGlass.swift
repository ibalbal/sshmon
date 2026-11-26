import AppKit
import SwiftUI

struct TerminalGlass: NSViewRepresentable, Equatable {
    let isDark: Bool

    nonisolated static func == (lhs: TerminalGlass, rhs: TerminalGlass) -> Bool {
        lhs.isDark == rhs.isDark
    }
    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = isDark ? .hudWindow : .underWindowBackground
        view.blendingMode = .behindWindow
        view.state = .active
        return view
    }
    func updateNSView(_ nsView: NSVisualEffectView, context: Context) {
        let targetMaterial: NSVisualEffectView.Material = isDark ? .hudWindow : .underWindowBackground
        if nsView.material != targetMaterial {
            nsView.material = targetMaterial
        }
    }
}
