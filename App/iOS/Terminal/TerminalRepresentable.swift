import SwiftTerm
import SwiftUI
import UIKit

private struct TerminalPresentationEnvironment: Equatable {
    let sessionID: UUID
    let isDark: Bool
    let dynamicTypeSize: DynamicTypeSize
    let accessibility: TerminalAccessibilityPreferences
}

/// Lightweight container UIView that attaches `session.hostView` without recreating it on tab/split switches
/// and notifies `TerminalFirstResponderCoordinator` once mounted into a `UIWindow`.
final class TerminalHostContainerView: UIView {
    private var sessionID: UUID?
    private weak var responderCoordinator: TerminalFirstResponderCoordinator?

    func attach(
        _ hostView: any MobileTerminalHostView,
        sessionID: UUID,
        responderCoordinator: TerminalFirstResponderCoordinator
    ) {
        self.sessionID = sessionID
        self.responderCoordinator = responderCoordinator
        if let uiView = hostView as? UIView, uiView.superview !== self {
            subviews.forEach { $0.removeFromSuperview() }
            uiView.frame = bounds
            uiView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            addSubview(uiView)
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
        container.attach(session.hostView, sessionID: session.id, responderCoordinator: responderCoordinator)
        return container
    }

    func updateUIView(_ uiView: TerminalHostContainerView, context: Context) {
        uiView.attach(session.hostView, sessionID: session.id, responderCoordinator: responderCoordinator)
    }
}

/// Single SwiftUI environment sync owner for terminal appearance (`colorScheme`, `dynamicTypeSize`,
/// and system accessibility preferences) and direct host mount bridge to `TerminalFirstResponderCoordinator`.
struct MobileTerminalRepresentable: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.accessibilityReduceMotion) private var accessibilityReduceMotion
    @Environment(\.accessibilityReduceTransparency) private var accessibilityReduceTransparency
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @Environment(\.accessibilityDifferentiateWithoutColor) private var accessibilityDifferentiateWithoutColor

    var session: MobileTerminalSessionController
    let responderCoordinator: TerminalFirstResponderCoordinator

    private var presentationEnvironment: TerminalPresentationEnvironment {
        TerminalPresentationEnvironment(
            sessionID: session.id,
            isDark: colorScheme == .dark,
            dynamicTypeSize: dynamicTypeSize,
            accessibility: TerminalAccessibilityPreferences(
                increasedContrast: colorSchemeContrast == .increased,
                reduceMotion: accessibilityReduceMotion,
                reduceTransparency: accessibilityReduceTransparency,
                prefersNonBlinkingCursor: accessibilityReduceMotion,
                differentiateWithoutColor: accessibilityDifferentiateWithoutColor
            )
        )
    }

    var body: some View {
        TerminalHostViewRepresentable(
            session: session,
            responderCoordinator: responderCoordinator
        )
        .onChange(of: presentationEnvironment, initial: true) { _, next in
            session.syncPresentation(
                isDark: next.isDark,
                dynamicTypeSize: next.dynamicTypeSize,
                accessibility: next.accessibility
            )
        }
    }
}
