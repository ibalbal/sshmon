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
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    var session: MobileTerminalSessionController
    var isFocusedSession: Bool = true

    @MainActor
    final class Coordinator {
        var pendingSyncTask: Task<Void, Never>?
        var latestIsDark: Bool = true
        var latestDynamicTypeSize: DynamicTypeSize = .large
        weak var latestSession: MobileTerminalSessionController?

        deinit {
            pendingSyncTask?.cancel()
        }

        func scheduleSyncIfNeeded(
            session: MobileTerminalSessionController,
            isDark: Bool,
            dynamicTypeSize: DynamicTypeSize
        ) {
            latestSession = session
            latestIsDark = isDark
            latestDynamicTypeSize = dynamicTypeSize
            pendingSyncTask?.cancel()
            pendingSyncTask = nil

            session.applyTerminalViewThemeOnly(appIsDark: isDark)
            guard session.needsPresentationSync(isDark: isDark, dynamicTypeSize: dynamicTypeSize) else {
                return
            }
            pendingSyncTask = Task { @MainActor [weak self] in
                guard let self, !Task.isCancelled, let currentSession = self.latestSession else { return }
                currentSession.syncPresentation(
                    isDark: self.latestIsDark,
                    dynamicTypeSize: self.latestDynamicTypeSize
                )
            }
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeUIView(context: Context) -> TerminalHostContainerView {
        let container = TerminalHostContainerView(frame: CGRect(x: 0, y: 0, width: 390, height: 600))
        context.coordinator.scheduleSyncIfNeeded(
            session: session,
            isDark: colorScheme == .dark,
            dynamicTypeSize: dynamicTypeSize
        )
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
        context.coordinator.scheduleSyncIfNeeded(
            session: session,
            isDark: colorScheme == .dark,
            dynamicTypeSize: dynamicTypeSize
        )
        uiView.attach(session.terminalView)
    }
}
