import AppKit
import Foundation
import SSHMonCore

extension SSHShellView {
    // MARK: - Drag & Drop (Routed Through Unified `MacTerminalPastePipeline`)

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
        let pasteboard = sender.draggingPasteboard
        let urls = (pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]) ?? []
        let fallbackString = pasteboard.string(forType: .string)
        return performDroppedPaths(urls, fallbackString: fallbackString)
    }

    @discardableResult
    func performDroppedPaths(_ urls: [URL], fallbackString: String? = nil) -> Bool {
        guard acceptsShellInput,
              let escaped = Self.escapeDroppedTerminalPaths(urls: urls, fallbackString: fallbackString) else {
            return false
        }
        enqueuePaste(escaped, mode: .interactive)
        _ = window?.makeFirstResponder(self)
        return true
    }

    private func extractDroppedTerminalPaths(from pasteboard: NSPasteboard) -> String? {
        let urls = (pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]) ?? []
        let fallbackString = pasteboard.string(forType: .string)
        return Self.escapeDroppedTerminalPaths(urls: urls, fallbackString: fallbackString)
    }

    nonisolated static func escapeDroppedTerminalPaths(urls: [URL], fallbackString: String?) -> String? {
        if !urls.isEmpty {
            return urls.map { shellEscapePath($0.path) }.joined(separator: " ") + " "
        }
        if let raw = fallbackString?.trimmingCharacters(in: .whitespacesAndNewlines),
           raw.hasPrefix("/"),
           !raw.contains("\n"),
           !raw.contains("\r") {
            return shellEscapePath(raw) + " "
        }
        return nil
    }
}
