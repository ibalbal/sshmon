import SwiftUI
import SwiftTerm
import UIKit

/// Lightweight container UIView that attaches `session.terminalView` without recreating it on tab switches.
final class TerminalHostContainerView: UIView {
    func attach(_ terminalView: MobileTerminalView) {
        guard terminalView.superview !== self else { return }
        subviews.forEach { $0.removeFromSuperview() }
        terminalView.frame = bounds
        terminalView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        addSubview(terminalView)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        for sub in subviews {
            sub.frame = bounds
        }
    }
}

struct MobileTerminalRepresentable: UIViewRepresentable {
    @Environment(\.colorScheme) private var colorScheme
    var session: MobileTerminalSessionController
    var isFocusedSession: Bool = true

    func makeUIView(context: Context) -> TerminalHostContainerView {
        let container = TerminalHostContainerView(frame: CGRect(x: 0, y: 0, width: 390, height: 600))
        session.terminalView.applyAppearance(isDark: colorScheme == .dark)
        container.attach(session.terminalView)
        #if DEBUG
        if DebugLaunchOptions.isRouteSnapshot { return container }
        #endif
        if isFocusedSession {
            let tv = session.terminalView
            DispatchQueue.main.async {
                _ = tv.becomeFirstResponder()
            }
        }
        return container
    }

    func updateUIView(_ uiView: TerminalHostContainerView, context: Context) {
        session.terminalView.applyAppearance(isDark: colorScheme == .dark)
        uiView.attach(session.terminalView)
    }
}
