#if !SSHMON_MAS
import AppKit
import ApplicationServices

struct NetdAccessibilitySnapshot {
    struct ButtonEntry {
        let title: String
        let enabled: Bool
        let frame: CGRect
        let element: AnyObject

        @MainActor
        func performPress() -> Bool {
            element.accessibilityPerformPress?() ?? false
        }
    }

    struct TextEntry {
        let text: String
        let frame: CGRect
    }

    var identifiers: [String] = []
    var texts: [String] = []
    var textEntries: [TextEntry] = []
    var buttons: [ButtonEntry] = []
    /// Screen-coordinate frames of strictly non-root descendant elements.
    var descendantFrames: [CGRect] = []

    @MainActor
    static func collect(from root: NSView) -> NetdAccessibilitySnapshot {
        // SwiftUI's macOS NSHostingView lazily builds its AccessibilityNode
        // tree only after an AppKit/AX client probes the app or view.
        if (root.accessibilityChildren() ?? []).isEmpty {
            var windows: CFTypeRef?
            _ = AXUIElementCopyAttributeValue(AXUIElementCreateApplication(getpid()), kAXWindowsAttribute as CFString, &windows)
            let frame = root.accessibilityFrame()
            if frame.width > 0 && frame.height > 0 {
                _ = root.accessibilityHitTest(NSPoint(x: frame.midX, y: frame.midY))
            }
        }
        var snapshot = NetdAccessibilitySnapshot()
        var visited = Set<ObjectIdentifier>()
        collectNode(root, isRoot: true, visited: &visited, into: &snapshot)
        return snapshot
    }

    @MainActor
    private static func collectNode(
        _ node: AnyObject,
        isRoot: Bool,
        visited: inout Set<ObjectIdentifier>,
        into snapshot: inout NetdAccessibilitySnapshot
    ) {
        let oid = ObjectIdentifier(node)
        guard visited.insert(oid).inserted else { return }

        // SwiftUI's macOS AccessibilityNode implements AppKit's informal
        // NSAccessibility selectors without adopting NSAccessibilityProtocol.
        if let id = node.accessibilityIdentifier?(), !id.isEmpty { snapshot.identifiers.append(id) }
        let frame = node.accessibilityFrame?() ?? .zero
        if !isRoot && frame.width > 0 && frame.height > 0 { snapshot.descendantFrames.append(frame) }
        // Query the attributes of the role being tested. Responding to an
        // informal selector does not make a title valid for every AX element.
        let role = node.accessibilityRole?()
        let label = node.accessibilityLabel?() ?? ""
        let title = role == .button ? node.accessibilityTitle?() ?? "" : ""
        let rawValue: Any? = role == .staticText ? node.accessibilityValue?() : nil
        let value = rawValue as? String ?? ""
        for raw in [label, title, value] where !raw.isEmpty {
            snapshot.texts.append(raw)
            if !isRoot && frame.width > 0 && frame.height > 0 {
                snapshot.textEntries.append(TextEntry(text: raw, frame: frame))
            }
        }
        if role == .button {
            let buttonTitle = !title.isEmpty ? title : label
            if !buttonTitle.isEmpty {
                snapshot.buttons.append(ButtonEntry(
                    title: buttonTitle, enabled: node.isAccessibilityEnabled?() ?? false,
                    frame: frame, element: node
                ))
            }
        }
        if let children = node.accessibilityChildren?() ?? node.accessibilityChildrenInNavigationOrder?() {
            for case let child as AnyObject in children {
                collectNode(child, isRoot: false, visited: &visited, into: &snapshot)
            }
        }
        if let view = node as? NSView {
            let id = view.accessibilityIdentifier()
            if !id.isEmpty { snapshot.identifiers.append(id) }
            if let label = view.accessibilityLabel(), !label.isEmpty { snapshot.texts.append(label) }
            if let button = view as? NSButton {
                let buttonTitle = !button.title.isEmpty ? button.title : (button.accessibilityLabel() ?? "")
                if !buttonTitle.isEmpty {
                    snapshot.texts.append(buttonTitle)
                    snapshot.buttons.append(ButtonEntry(
                        title: buttonTitle, enabled: button.isEnabled,
                        frame: button.accessibilityFrame(), element: button
                    ))
                }
            }
            for subview in view.subviews { collectNode(subview, isRoot: false, visited: &visited, into: &snapshot) }
        }
    }
}
#endif
