import SwiftUI
import SwiftTerm
import UIKit

private struct TerminalPresentationEnvironment: Equatable {
    let sessionID: UUID
    let isDark: Bool
    let dynamicTypeSize: DynamicTypeSize
}

/// Lightweight container UIView that attaches `session.terminalView` without recreating it on tab switches
/// and directly notifies `TerminalFirstResponderCoordinator` once mounted into a window.
final class TerminalHostContainerView: UIView {
    private var sessionID: UUID?
    private weak var responderCoordinator: TerminalFirstResponderCoordinator?

    func attach(
        _ terminalView: MobileTerminalView,
        sessionID: UUID,
        responderCoordinator: TerminalFirstResponderCoordinator
    ) {
        self.sessionID = sessionID
        self.responderCoordinator = responderCoordinator
        if terminalView.superview !== self {
            subviews.forEach { $0.removeFromSuperview() }
            terminalView.frame = bounds
            terminalView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            addSubview(terminalView)
        }
        notifyHostMountedIfInWindow()
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        notifyHostMountedIfInWindow()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        for sub in subviews {
            sub.frame = bounds
        }
    }

    private func notifyHostMountedIfInWindow() {
        guard window != nil, let sessionID else { return }
        responderCoordinator?.terminalHostDidMount(sessionID: sessionID)
    }
}

private struct TerminalHostViewRepresentable: UIViewRepresentable {
    let session: MobileTerminalSessionController
    let responderCoordinator: TerminalFirstResponderCoordinator

    func makeUIView(context: Context) -> TerminalHostContainerView {
        let container = TerminalHostContainerView(frame: CGRect(x: 0, y: 0, width: 390, height: 600))
        container.attach(session.terminalView, sessionID: session.id, responderCoordinator: responderCoordinator)
        return container
    }

    func updateUIView(_ uiView: TerminalHostContainerView, context: Context) {
        uiView.attach(session.terminalView, sessionID: session.id, responderCoordinator: responderCoordinator)
    }
}

/// Single SwiftUI environment sync owner for terminal appearance (`colorScheme` + `dynamicTypeSize`)
/// and direct host mount bridge to `TerminalFirstResponderCoordinator`.
struct MobileTerminalRepresentable: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    var session: MobileTerminalSessionController
    let responderCoordinator: TerminalFirstResponderCoordinator

    private var presentationEnvironment: TerminalPresentationEnvironment {
        TerminalPresentationEnvironment(
            sessionID: session.id,
            isDark: colorScheme == .dark,
            dynamicTypeSize: dynamicTypeSize
        )
    }

    var body: some View {
        TerminalHostViewRepresentable(
            session: session,
            responderCoordinator: responderCoordinator
        )
        .onChange(of: presentationEnvironment, initial: true) { _, next in
            session.syncPresentation(isDark: next.isDark, dynamicTypeSize: next.dynamicTypeSize)
        }
    }
}
