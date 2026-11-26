import AppKit
import SwiftUI

// MARK: - Native AppKit Drag-Excluding & File-Drop Container

struct SFTPDropSurface<Content: View>: NSViewRepresentable {
    @Binding var isTargeted: Bool
    var quickLookController: SFTPQuickLookController? = nil
    let onDropURLs: ([URL]) -> Void
    @ViewBuilder let content: () -> Content

    func makeNSView(context: Context) -> SFTPInteractiveHostView<Content> {
        let view = SFTPInteractiveHostView(rootView: content())
        view.quickLookController = quickLookController
        view.onTargetChanged = { targeted in
            if isTargeted != targeted {
                isTargeted = targeted
            }
        }
        view.onDropFileURLs = onDropURLs
        return view
    }

    func updateNSView(_ nsView: SFTPInteractiveHostView<Content>, context: Context) {
        nsView.hosting.rootView = content()
        nsView.quickLookController = quickLookController
        nsView.onTargetChanged = { targeted in
            if isTargeted != targeted {
                isTargeted = targeted
            }
        }
        nsView.onDropFileURLs = onDropURLs
    }
}
