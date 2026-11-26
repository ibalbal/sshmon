import Foundation
@testable import SwiftTerm

/// Records bytes sent by a `TerminalView` while optionally forwarding every delegate callback.
final class TerminalOutputSpy: TerminalViewDelegate {
    weak var forwardTo: (any TerminalViewDelegate)?
    var sentPayloads: [String] = []

    init(forwardTo: (any TerminalViewDelegate)? = nil) {
        self.forwardTo = forwardTo
    }

    func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) {
        forwardTo?.sizeChanged(source: source, newCols: newCols, newRows: newRows)
    }

    func setTerminalTitle(source: TerminalView, title: String) {
        forwardTo?.setTerminalTitle(source: source, title: title)
    }

    func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {
        forwardTo?.hostCurrentDirectoryUpdate(source: source, directory: directory)
    }

    func send(source: TerminalView, data: ArraySlice<UInt8>) {
        sentPayloads.append(String(decoding: data, as: UTF8.self))
        forwardTo?.send(source: source, data: data)
    }

    func scrolled(source: TerminalView, position: Double) {
        forwardTo?.scrolled(source: source, position: position)
    }

    func requestOpenLink(source: TerminalView, link: String, params: [String: String]) {
        forwardTo?.requestOpenLink(source: source, link: link, params: params)
    }

    func bell(source: TerminalView) {
        forwardTo?.bell(source: source)
    }

    func clipboardCopy(source: TerminalView, content: Data) {
        forwardTo?.clipboardCopy(source: source, content: content)
    }

    func iTermContent(source: TerminalView, content: ArraySlice<UInt8>) {
        forwardTo?.iTermContent(source: source, content: content)
    }

    func rangeChanged(source: TerminalView, startY: Int, endY: Int) {
        forwardTo?.rangeChanged(source: source, startY: startY, endY: endY)
    }
}
