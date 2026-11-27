import AppKit
import SwiftUI

@MainActor
func floatingHostingView<Content: View>(
    rootView: Content,
    drag: ((Bool) -> Void)? = nil
) -> NSHostingView<AppLanguageHostedView<Content>> {
    let hosting = FloatingHostingView(rootView: rootView.withAppLanguageEnvironment())
    hosting.dragHandler = drag
    return hosting
}

final class FloatingHostingView<Content: View>: NSHostingView<Content> {
    var dragHandler: ((Bool) -> Void)?

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        (window as? FloatingMonitorPanel)?.onFloatingDrag = dragHandler
    }
}
