import AppKit
import Foundation
import SwiftTerm

extension SSHShellView {
    // MARK: - Drag & Drop (uses the drag event's own pasteboard)

    func handleDraggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        guard acceptsShellInput, extractDroppedTerminalPaths(from: sender.draggingPasteboard) != nil else {
            return []
        }
        return .copy
    }

    func handleDraggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation {
        guard acceptsShellInput, extractDroppedTerminalPaths(from: sender.draggingPasteboard) != nil else {
            return []
        }
        return .copy
    }

    func handlePerformDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        guard acceptsShellInput, let escaped = extractDroppedTerminalPaths(from: sender.draggingPasteboard) else {
            return false
        }
        send(source: self, data: Array(escaped.utf8)[...])
        window?.makeFirstResponder(self)
        return true
    }

    private func extractDroppedTerminalPaths(from pasteboard: NSPasteboard) -> String? {
        if let urls = pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL],
           !urls.isEmpty {
            let escaped = urls.map { Self.shellEscapePath($0.path) }.joined(separator: " ") + " "
            return escaped
        }
        if let raw = pasteboard.string(forType: .string)?.trimmingCharacters(in: .whitespacesAndNewlines),
           raw.hasPrefix("/"),
           !raw.contains("\n"),
           !raw.contains("\r") {
            return Self.shellEscapePath(raw) + " "
        }
        return nil
    }
}
