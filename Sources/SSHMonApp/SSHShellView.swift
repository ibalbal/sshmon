import AppKit
import SwiftTerm
import SSHMonCore

/// The emulator owns keyboard input, selection, bracketed paste and terminal
/// resizing. It is deliberately excluded from the monitor's drag recognizer.
final class SSHShellView: LocalProcessTerminalView, FloatingDragExcluding {
    var acceptsShellInput = true
    var viewportChanged: ((Int, Bool) -> Void)?
    var selectionDidChange: ((Bool) -> Void)?
    var fontAdjustment: ((CGFloat) -> Void)?
    var resetFontRequested: (() -> Void)?
    var clearRequested: (() -> Void)?
    var toggleOptionAsMetaRequested: (() -> Void)?
    var reconnectRequested: (() -> Void)?
    var bellTriggered: (() -> Void)?
    var outputActivityReceived: ((Bool) -> Void)?
    var commandLineSubmitted: ((String) -> Void)?
    var interruptSent: (() -> Void)?
    var connectionMenuAction: (() -> (title: String, action: () -> Void)?)?
    var appearanceChanged: (() -> Void)?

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

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        appearanceChanged?()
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
        if !slice.isEmpty {
            outputActivityReceived?(isAlternateScreen)
        }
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

    func findMatch(next: Bool) {
        let item = NSMenuItem()
        item.tag = Int((next ? NSTextFinder.Action.nextMatch : NSTextFinder.Action.previousMatch).rawValue)
        performTextFinderAction(item)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let mods = event.modifierFlags.intersection([.command, .control, .option])
        guard ownsInputResponder, mods == .command else {
            return super.performKeyEquivalent(with: event)
        }
        switch event.charactersIgnoringModifiers?.lowercased() {
        case "f": findInOutput()
        case "g": findMatch(next: !event.modifierFlags.contains(.shift))
        case "+", "=": fontAdjustment?(1)
        case "-": fontAdjustment?(-1)
        case "0": resetFontRequested?()
        case "k": clearRequested?()
        default: return super.performKeyEquivalent(with: event)
        }
        return true
    }

    override func keyDown(with event: NSEvent) {
        guard acceptsShellInput else {
            if event.modifierFlags.intersection([.command, .control, .option]).isEmpty
                && (event.keyCode == 36 || event.keyCode == 76) {
                reconnectRequested?()
                return
            }
            if event.modifierFlags.contains(.command) {
                nextResponder?.keyDown(with: event)
            }
            return
        }
        let mods = event.modifierFlags.intersection([.command, .control, .option])
        if !isAlternateScreen && !hasMarkedText() {
            if mods.isEmpty && (event.keyCode == 36 || event.keyCode == 76) {
                let rawRow = currentEchoedCursorRow()
                commandLineSubmitted?(rawRow)
            } else if mods == .control, event.charactersIgnoringModifiers?.lowercased() == "c" {
                interruptSent?()
            }
        }
        super.keyDown(with: event)
    }

    func currentEchoedCursorRow() -> String {
        let term = getTerminal()
        let raw = term.getLine(row: term.buffer.y)?.translateToString(trimRight: true, skipNullCellsFollowingWide: true) ?? ""
        // Strip Zsh/p10k right-aligned RPROMPT separated by >= 4 spaces
        if let rpromptGap = raw.range(of: "    ") {
            return String(raw[..<rpromptGap.lowerBound])
        }
        return raw
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        if allowMouseReporting && getTerminal().mouseMode != .off && !event.modifierFlags.contains(.option) {
            return nil
        }
        let menu = NSMenu(title: "终端")
        menu.autoenablesItems = false

        let copyItem = NSMenuItem(title: "复制", action: #selector(copy(_:)), keyEquivalent: "c")
        copyItem.target = self
        copyItem.isEnabled = hasSelection
        menu.addItem(copyItem)

        let pasteItem = NSMenuItem(title: "粘贴…", action: #selector(paste(_:)), keyEquivalent: "v")
        pasteItem.target = self
        pasteItem.isEnabled = acceptsShellInput
        menu.addItem(pasteItem)

        let selectAllItem = NSMenuItem(title: "全选", action: #selector(selectAll(_:)), keyEquivalent: "a")
        selectAllItem.target = self
        selectAllItem.isEnabled = true
        menu.addItem(selectAllItem)

        menu.addItem(.separator())

        let findItem = NSMenuItem(title: "查找输出…", action: #selector(contextFindInOutput(_:)), keyEquivalent: "f")
        findItem.target = self
        findItem.isEnabled = true
        menu.addItem(findItem)

        let clearItem = NSMenuItem(title: "清屏", action: #selector(contextClearScreen(_:)), keyEquivalent: "k")
        clearItem.target = self
        clearItem.isEnabled = true
        menu.addItem(clearItem)

        menu.addItem(.separator())

        let optionMetaItem = NSMenuItem(title: "将 Option 作为 Meta 键", action: #selector(contextToggleOptionAsMeta(_:)), keyEquivalent: "")
        optionMetaItem.target = self
        optionMetaItem.state = optionAsMetaKey ? .on : .off
        optionMetaItem.isEnabled = true
        menu.addItem(optionMetaItem)

        if let connectionItem = connectionMenuAction?() {
            menu.addItem(.separator())
            let sshItem = NSMenuItem(title: connectionItem.title, action: #selector(contextPerformConnectionAction(_:)), keyEquivalent: "")
            sshItem.target = self
            sshItem.representedObject = connectionItem.action
            sshItem.isEnabled = true
            menu.addItem(sshItem)
        }

        return menu
    }

    @objc private func contextFindInOutput(_ sender: Any?) { findInOutput() }
    @objc private func contextClearScreen(_ sender: Any?) { clearRequested?() }

    @objc private func contextToggleOptionAsMeta(_ sender: Any?) {
        if let toggleOptionAsMetaRequested {
            toggleOptionAsMetaRequested()
        } else {
            optionAsMetaKey.toggle()
        }
    }

    @objc private func contextPerformConnectionAction(_ sender: Any?) {
        if let item = sender as? NSMenuItem, let action = item.representedObject as? () -> Void {
            action()
        } else {
            connectionMenuAction?()?.action()
        }
    }

    override func validateUserInterfaceItem(_ item: NSValidatedUserInterfaceItem) -> Bool {
        switch item.action {
        case #selector(paste(_:)):
            return acceptsShellInput
        case #selector(contextFindInOutput(_:)),
             #selector(contextClearScreen(_:)),
             #selector(contextToggleOptionAsMeta(_:)),
             #selector(contextPerformConnectionAction(_:)):
            return true
        default:
            return super.validateUserInterfaceItem(item)
        }
    }

    nonisolated static func isAllowedLink(_ link: String) -> Bool {
        validatedWebURL(link) != nil
    }

    nonisolated private static func validatedWebURL(_ link: String) -> URL? {
        guard let url = URL(string: link),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = url.host, !host.isEmpty else {
            return nil
        }
        return url
    }

    override func requestOpenLink(source: TerminalView, link: String, params: [String: String]) {
        guard let url = Self.validatedWebURL(link) else { return }
        NSWorkspace.shared.open(url)
    }

    override func bell(source: TerminalView) {
        bellTriggered?()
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
