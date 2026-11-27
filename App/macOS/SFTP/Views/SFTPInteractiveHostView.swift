import AppKit
import Quartz
import QuickLookUI
import SwiftUI

@MainActor
final class SFTPLocalizedHostingAdapter<Content: View> {
    fileprivate let view: NSHostingView<AppLanguageHostedView<Content>>
    var rootView: Content {
        didSet {
            view.rootView = rootView.withAppLanguageEnvironment()
        }
    }

    init(rootView: Content) {
        self.rootView = rootView
        self.view = NSHostingView(rootView: rootView.withAppLanguageEnvironment())
    }
}

final class SFTPInteractiveHostView<Content: View>: NSView, FloatingDragExcluding {
    let hosting: SFTPLocalizedHostingAdapter<Content>
    weak var quickLookController: SFTPQuickLookController?
    var onTargetChanged: ((Bool) -> Void)?
    var onDropFileURLs: (([URL]) -> Void)?

    init(rootView: Content) {
        let adapter = SFTPLocalizedHostingAdapter(rootView: rootView)
        self.hosting = adapter
        super.init(frame: .zero)
        let hostView = adapter.view
        hostView.sizingOptions = []
        hostView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(hostView)
        NSLayoutConstraint.activate([
            hostView.leadingAnchor.constraint(equalTo: leadingAnchor),
            hostView.trailingAnchor.constraint(equalTo: trailingAnchor),
            hostView.topAnchor.constraint(equalTo: topAnchor),
            hostView.bottomAnchor.constraint(equalTo: bottomAnchor)
        ])
        registerForDraggedTypes([.fileURL])
    }

    required init?(coder: NSCoder) { nil }

    override var mouseDownCanMoveWindow: Bool { false }

    private func isInternalDrag(_ sender: any NSDraggingInfo) -> Bool {
        if let sourceView = sender.draggingSource as? NSView, sourceView.isDescendant(of: self) {
            return true
        }
        return false
    }

    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        guard !isInternalDrag(sender), hasFileURLs(in: sender) else { return [] }
        onTargetChanged?(true)
        return .copy
    }

    override func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation {
        guard !isInternalDrag(sender), hasFileURLs(in: sender) else {
            onTargetChanged?(false)
            return []
        }
        return .copy
    }

    override func draggingExited(_ sender: (any NSDraggingInfo)?) {
        onTargetChanged?(false)
    }

    override func draggingEnded(_ sender: any NSDraggingInfo) {
        onTargetChanged?(false)
    }

    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        onTargetChanged?(false)
        guard !isInternalDrag(sender) else { return false }
        let urls = (sender.draggingPasteboard.readObjects(
            forClasses: [NSURL.self],
            options: [.urlReadingFileURLsOnly: true]
        ) as? [URL]) ?? []
        guard !urls.isEmpty else { return false }
        onDropFileURLs?(urls)
        return true
    }

    private func hasFileURLs(in sender: any NSDraggingInfo) -> Bool {
        sender.draggingPasteboard.canReadObject(
            forClasses: [NSURL.self],
            options: [.urlReadingFileURLsOnly: true]
        )
    }

    override nonisolated func acceptsPreviewPanelControl(_ panel: QLPreviewPanel!) -> Bool {
        guard Thread.isMainThread else { return false }
        return MainActor.assumeIsolated {
            quickLookController != nil
        }
    }

    override nonisolated func beginPreviewPanelControl(_ panel: QLPreviewPanel!) {
        guard Thread.isMainThread else { return }
        let rawPanel = panel
        MainActor.assumeIsolated {
            guard let controller = quickLookController else { return }
            rawPanel?.dataSource = controller
            rawPanel?.delegate = controller
        }
    }

    override nonisolated func endPreviewPanelControl(_ panel: QLPreviewPanel!) {
        guard Thread.isMainThread else { return }
        let rawPanel = panel
        MainActor.assumeIsolated {
            guard let controller = quickLookController else { return }
            if (rawPanel?.dataSource as AnyObject?) === controller {
                rawPanel?.dataSource = nil
                rawPanel?.delegate = nil
            }
        }
    }
}
