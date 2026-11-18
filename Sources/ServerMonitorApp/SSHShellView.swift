import AppKit
import SwiftTerm
import ServerMonitorCore

/// The emulator owns keyboard input, selection, bracketed paste and terminal
/// resizing. It is deliberately excluded from the monitor's drag recognizer.
final class SSHShellView: LocalProcessTerminalView, FloatingDragExcluding {
    var acceptsShellInput = true
    var viewportChanged: ((Int, Bool) -> Void)?
    var selectionDidChange: ((Bool) -> Void)?
    var fontAdjustment: ((CGFloat) -> Void)?
    var resetFontRequested: (() -> Void)?
    var clearRequested: (() -> Void)?
    var ownsInputResponder: Bool {
        guard let responder = window?.firstResponder else { return false }
        if responder === self { return true }
        if let view = responder as? NSView, view.isDescendant(of: self) { return true }
        if let editor = responder as? NSTextView, let field = editor.delegate as? NSView {
            return field.isDescendant(of: self)
        }
        return false
    }
    private var scrollAccumulator = TerminalScrollAccumulator()
    private var tracking: NSTrackingArea?
    private var fadeTask: Task<Void, Never>?
    private var viewportPending = false
    private var pendingNewOutput = false
    private var geometryHolds = 0
    var geometrySuspended: Bool { geometryHolds > 0 }
    func beginGeometryTransition() { geometryHolds += 1 }
    func endGeometryTransition() { geometryHolds = max(0, geometryHolds - 1) }
    override var isOpaque: Bool { false }
    override var mouseDownCanMoveWindow: Bool { false }
    override func draw(_ dirtyRect: NSRect) {
        NSGraphicsContext.current?.cgContext.clear(dirtyRect)
        super.draw(dirtyRect)
    }
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: .zero, options: [.inVisibleRect, .mouseEnteredAndExited, .activeAlways], owner: self)
        addTrackingArea(area); tracking = area
    }
    override func mouseEntered(with event: NSEvent) { super.mouseEntered(with: event); showScrollIndicator() }
    override func mouseExited(with event: NSEvent) { super.mouseExited(with: event); fadeScrollIndicator() }
    override func scrollWheel(with event: NSEvent) {
        // Keep alternate-screen behavior with the emulator, never scroll normal
        // history over a full-screen program.
        if isAlternateScreen { super.scrollWheel(with: event); return }
        let lines = scrollAccumulator.consume(delta: event.scrollingDeltaY,
            precise: event.hasPreciseScrollingDeltas, rowHeight: Double(rowHeight), began: event.phase == .began)
        if lines > 0 { scrollUp(lines: lines) }
        else if lines < 0 { scrollDown(lines: -lines) }
        showScrollIndicator(); fadeScrollIndicator()
        notifyViewport()
    }
    override func scrolled(source: TerminalView, position: Double) {
        super.scrolled(source: source, position: position)
        notifyViewport()
    }
    override func dataReceived(slice: ArraySlice<UInt8>) {
        let readingHistory = scrollbackDistance > 0
        super.dataReceived(slice: slice)
        notifyViewport(newOutput: readingHistory)
    }
    override func selectionChanged(source: Terminal) {
        super.selectionChanged(source: source)
        selectionDidChange?(hasSelection)
    }
    override func copy(_ sender: Any) {
        guard hasSelection else { return }
        super.copy(sender)
    }
    func returnToLatest() {
        scrollAccumulator.reset()
        scroll(toPosition: 1)
        notifyViewport()
    }
    func findInOutput() {
        window?.makeFirstResponder(self)
        let item = NSMenuItem()
        item.tag = Int(NSTextFinder.Action.showFindInterface.rawValue)
        performTextFinderAction(item)
    }
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard window?.firstResponder === self,
              event.modifierFlags.intersection([.command, .control, .option]) == .command else {
            return super.performKeyEquivalent(with: event)
        }
        switch event.charactersIgnoringModifiers?.lowercased() {
        case "f": findInOutput()
        case "+", "=": fontAdjustment?(1)
        case "-": fontAdjustment?(-1)
        case "0": resetFontRequested?()
        case "k": clearRequested?()
        default: return super.performKeyEquivalent(with: event)
        }
        return true
    }
    func configureScrollIndicator() {
        scrollerStyle = .overlay
        for indicator in subviews.compactMap({ $0 as? NSScroller }) {
            indicator.knobStyle = .light
            indicator.alphaValue = 0
            indicator.setAccessibilityLabel("终端输出历史")
        }
    }
    private func showScrollIndicator() {
        fadeTask?.cancel()
        for indicator in subviews.compactMap({ $0 as? NSScroller }) { indicator.alphaValue = 0.65 }
    }
    private func fadeScrollIndicator() {
        fadeTask?.cancel()
        fadeTask = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .milliseconds(850)) } catch { return }
            guard let self else { return }
            await NSAnimationContext.runAnimationGroup { context in
                context.duration = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 0 : 0.18
                for indicator in self.subviews.compactMap({ $0 as? NSScroller }) {
                    indicator.animator().alphaValue = 0
                }
            }
        }
    }
    private func notifyViewport(newOutput: Bool = false) {
        pendingNewOutput = pendingNewOutput || newOutput
        guard !viewportPending else { return }
        viewportPending = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.viewportPending = false
            let pending = self.pendingNewOutput; self.pendingNewOutput = false
            self.viewportChanged?(self.scrollbackDistance, pending)
        }
    }
    override func send(source: TerminalView, data: ArraySlice<UInt8>) {
        if acceptsShellInput { super.send(source: source, data: data) }
    }
    // Remote OSC 52 must not silently replace the Mac clipboard. Normal user
    // Copy/Paste remains available through TerminalView and the Edit menu.
    override func clipboardCopy(source: TerminalView, content: Data) {}
    override func paste(_ sender: Any) {
        guard acceptsShellInput else { return }
        let text = NSPasteboard.general.string(forType: .string) ?? ""
        if text.contains("\n") || text.contains("\r") {
            let alert = NSAlert()
            alert.messageText = "粘贴多行命令？"
            alert.informativeText = String(text.prefix(1_200))
            alert.addButton(withTitle: "粘贴"); alert.addButton(withTitle: "取消")
            guard alert.runModal() == .alertFirstButtonReturn else { return }
        }
        super.paste(sender)
    }
}

