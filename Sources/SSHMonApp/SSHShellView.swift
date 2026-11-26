import AppKit
import QuartzCore
import SwiftTerm
import SSHMonCore

private final class LiveResizeOverlayPillView: NSView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

private final class ResizeWorkItemBox: @unchecked Sendable {
    var pendingWinSize: DispatchWorkItem?
    var hudAutoHide: DispatchWorkItem?

    func cancelAll() {
        pendingWinSize?.cancel()
        pendingWinSize = nil
        hudAutoHide?.cancel()
        hudAutoHide = nil
    }
}

/// The emulator owns keyboard input, selection, bracketed paste and terminal
/// resizing. It is deliberately excluded from the monitor's drag recognizer.
final class SSHShellView: LocalProcessTerminalView, FloatingDragExcluding {
    struct AppliedColorKey: Equatable {
        let theme: TerminalColorTheme
        let paletteIsDark: Bool
    }

    var appliedColorKey: AppliedColorKey?
    var acceptsShellInput = true
    var viewportChanged: ((Int, Bool) -> Void)?
    var selectionDidChange: ((Bool) -> Void)?
    var fontAdjustment: ((CGFloat) -> Void)?
    var resetFontRequested: (() -> Void)?
    var clearRequested: (() -> Void)?
    var toggleOptionAsMetaRequested: (() -> Void)?
    var reconnectRequested: (() -> Void)?
    var newTabRequested: (() -> Void)?
    var newTabInCurrentDirectoryRequested: (() -> Void)?
    var closeTabRequested: (() -> Void)?
    var switchTabByDeltaRequested: ((Int) -> Void)?
    var selectTabIndexRequested: ((Int) -> Void)?
    var multilinePasteRequested: ((String) -> Void)?
    var confirmMultilinePasteEnabled = true
    var copyOnSelectEnabled = true
    var allowOSC52ClipboardEnabled = true
    var toggleCopyOnSelectRequested: (() -> Void)?
    var toggleAllowOSC52Requested: (() -> Void)?
    var toggleAllowMouseReportingRequested: (() -> Void)?
    var toggleRightClickMouseReportingRequested: (() -> Void)?
    var resetTerminalStateRequested: (() -> Void)?
    var openSFTPRequested: (() -> Void)?
    var upgradePeerDirectRequested: (() -> Void)?
    var linkStatusSummaryProvider: (() -> (summary: String, isRelay: Bool)?)?
    var clipboardCopiedFeedback: (() -> Void)?
    var bellTriggered: (() -> Void)?
    var outputActivityReceived: ((Int, Bool) -> Void)?
    var commandLineSubmitted: ((String) -> Void)?
    var isInteractiveCLISessionProvider: (() -> Bool)?
    var interruptSent: (() -> Void)?
    var synchronizedOutputActiveChanged: ((Bool) -> Void)?
    var progressReportReceived: ((Terminal.ProgressReport) -> Void)?
    var alternateScreenChanged: ((Bool) -> Void)?
    var connectionMenuAction: (() -> (title: String, action: () -> Void)?)?
    var appearanceChanged: (() -> Void)?
    var windowAttachmentChanged: ((Bool) -> Void)?
    var didBecomeFirstResponder: (() -> Void)?
    var splitRightRequested: (() -> Void)?
    var splitDownRequested: (() -> Void)?
    var closeSplitPaneRequested: (() -> Void)?
    var focusNextPaneRequested: (() -> Void)?
    var focusPreviousPaneRequested: (() -> Void)?
    var canSplitProvider: (() -> Bool)?
    var hasSplitsProvider: (() -> Bool)?
    var canReconnectProvider: (() -> Bool)?
    var metalRendererEnabled = false
    var toggleMetalRendererRequested: (() -> Void)?
    private(set) var lastUserTypingAt: ContinuousClock.Instant?
    private(set) var isCursorHidden = false
    private var typedPromptBuffer = ""

    var ownsInputResponder: Bool {
        guard let responder = window?.firstResponder else { return false }
        if responder === self { return true }
        if let view = responder as? NSView, view.isDescendant(of: self) { return true }
        if let editor = responder as? NSTextView, let field = editor.delegate as? NSView {
            return field.isDescendant(of: self)
        }
        return false
    }

    private static let winSizeCoalesceIntervalNs: UInt64 = 45_000_000
    private static let liveResizeHUDAutoHideDelay: DispatchTimeInterval = .milliseconds(450)

    private let resizeWorkItems = ResizeWorkItemBox()
    private var lastWinSizeSentNs: UInt64 = 0
    private var liveResizeHUDView: NSView?
    private var liveResizeHUDLabel: NSTextField?
    var onLiveResizeDimensionsChanged: (((cols: Int, rows: Int)?) -> Void)?
    var isInteractiveDividerResizing = false {
        didSet {
            if oldValue && !isInteractiveDividerResizing {
                scheduleLiveResizeHUDAutoHide()
            }
        }
    }
    var simulateRunningProcessForWinSizeTesting = false
    private(set) var winSizeApplyCountForTesting = 0
    var onPtyWindowSizeAppliedForTesting: ((winsize) -> Void)?
    var hasPendingWinSizeForTesting: Bool { resizeWorkItems.pendingWinSize != nil }
    var isLiveResizeHUDVisible: Bool {
        guard let pill = liveResizeHUDView else { return false }
        return !pill.isHidden && pill.alphaValue > 0.01
    }
    var liveResizeHUDText: String? {
        guard isLiveResizeHUDVisible else { return nil }
        return liveResizeHUDLabel?.stringValue
    }

    private var scrollAccumulator = TerminalScrollAccumulator()
    private var tracking: NSTrackingArea?
    private var fadeTask: Task<Void, Never>?
    private var fadeToken = UUID()
    private var viewportPending = false
    private var pendingNewOutput = false
    private var lastNotifiedScrollback = 0
    private var geometryHolds = 0
    var geometrySuspended: Bool { geometryHolds > 0 }
    func beginGeometryTransition() { geometryHolds += 1 }
    func endGeometryTransition() { geometryHolds = max(0, geometryHolds - 1) }

    override init(frame: CGRect) {
        super.init(frame: frame)
        configureBackingStoreAndSelectionHandler()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        configureBackingStoreAndSelectionHandler()
    }

    deinit {
        resizeWorkItems.cancelAll()
    }

    private func configureBackingStoreAndSelectionHandler() {
        wantsLayer = true
        layerContentsPlacement = .topLeft
        layerContentsRedrawPolicy = .duringViewResize
        clearsDefaultBackground = false
        disableFullRedrawOnAnyChanges = true
        selectionCompleted = { [weak self] in
            guard let self, self.copyOnSelectEnabled else { return }
            self.copy(self)
        }
    }

    override var isOpaque: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }

    private var isPtyRunningForWinSize: Bool {
        process.running || simulateRunningProcessForWinSizeTesting
    }

    func applyPtyWindowSizeNow() {
        resizeWorkItems.pendingWinSize?.cancel()
        resizeWorkItems.pendingWinSize = nil
        guard isPtyRunningForWinSize else { return }
        lastWinSizeSentNs = DispatchTime.now().uptimeNanoseconds
        var size = getWindowSize()
        if process.running {
            _ = PseudoTerminalHelpers.setWinSize(masterPtyDescriptor: process.childfd, windowSize: &size)
        }
        winSizeApplyCountForTesting &+= 1
        onPtyWindowSizeAppliedForTesting?(size)
    }

    func flushPendingWindowSizeIfNeeded() {
        guard resizeWorkItems.pendingWinSize != nil else { return }
        applyPtyWindowSizeNow()
    }

    func cancelPendingResizeWork() {
        let wasHUDVisible = isLiveResizeHUDVisible
        resizeWorkItems.cancelAll()
        if let pill = liveResizeHUDView {
            pill.isHidden = true
            pill.alphaValue = 0
        }
        if wasHUDVisible {
            onLiveResizeDimensionsChanged?(nil)
        }
    }

    override func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) {
        processDelegate?.sizeChanged(source: self, newCols: newCols, newRows: newRows)
        if inLiveResize || isInteractiveDividerResizing {
            showLiveResizeHUD(cols: newCols, rows: newRows)
        }
        guard isPtyRunningForWinSize else { return }
        let nowNs = DispatchTime.now().uptimeNanoseconds
        let elapsedNs = nowNs >= lastWinSizeSentNs ? (nowNs - lastWinSizeSentNs) : Self.winSizeCoalesceIntervalNs
        if !inLiveResize
            && !isInteractiveDividerResizing
            && elapsedNs >= Self.winSizeCoalesceIntervalNs
            && resizeWorkItems.pendingWinSize == nil {
            applyPtyWindowSizeNow()
            return
        }
        if resizeWorkItems.pendingWinSize == nil {
            let item = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.resizeWorkItems.pendingWinSize = nil
                self.applyPtyWindowSizeNow()
            }
            resizeWorkItems.pendingWinSize = item
            DispatchQueue.main.asyncAfter(
                deadline: .now() + .nanoseconds(Int(Self.winSizeCoalesceIntervalNs)),
                execute: item
            )
        }
    }

    override func viewDidEndLiveResize() {
        super.viewDidEndLiveResize()
        flushPendingWindowSizeIfNeeded()
        scheduleLiveResizeHUDAutoHide()
    }

    override func layout() {
        super.layout()
        layoutLiveResizeHUDIfNeeded()
    }

    private func showLiveResizeHUD(cols: Int, rows: Int) {
        let (container, label) = ensureLiveResizeHUDView()
        let text = "\(cols) × \(rows)"
        if label.stringValue != text {
            label.stringValue = text
        }
        let paletteIsDark = appliedColorKey?.paletteIsDark ?? true
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if paletteIsDark {
            container.layer?.backgroundColor = NSColor(srgbRed: 0.14, green: 0.17, blue: 0.21, alpha: 0.90).cgColor
            container.layer?.borderColor = NSColor(white: 1.0, alpha: 0.16).cgColor
            label.textColor = NSColor(white: 0.96, alpha: 1.0)
        } else {
            container.layer?.backgroundColor = NSColor(srgbRed: 0.96, green: 0.97, blue: 0.99, alpha: 0.92).cgColor
            container.layer?.borderColor = NSColor(white: 0.0, alpha: 0.14).cgColor
            label.textColor = NSColor(srgbRed: 0.12, green: 0.15, blue: 0.18, alpha: 1.0)
        }
        container.isHidden = false
        container.alphaValue = 1
        CATransaction.commit()
        layoutLiveResizeHUDIfNeeded()
        onLiveResizeDimensionsChanged?((cols: cols, rows: rows))
        scheduleLiveResizeHUDAutoHide()
    }

    private func scheduleLiveResizeHUDAutoHide() {
        resizeWorkItems.hudAutoHide?.cancel()
        resizeWorkItems.hudAutoHide = nil
        guard isLiveResizeHUDVisible else { return }
        let item = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.resizeWorkItems.hudAutoHide = nil
            guard let pill = self.liveResizeHUDView else { return }
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            pill.isHidden = true
            pill.alphaValue = 0
            CATransaction.commit()
            self.onLiveResizeDimensionsChanged?(nil)
        }
        resizeWorkItems.hudAutoHide = item
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.liveResizeHUDAutoHideDelay, execute: item)
    }

    private func ensureLiveResizeHUDView() -> (container: NSView, label: NSTextField) {
        if let container = liveResizeHUDView, let label = liveResizeHUDLabel {
            return (container, label)
        }
        let container = LiveResizeOverlayPillView(frame: .zero)
        container.wantsLayer = true
        container.layer?.cornerRadius = 11
        container.layer?.cornerCurve = .continuous
        container.layer?.masksToBounds = true
        container.layer?.borderWidth = 0.75
        container.layer?.actions = [
            "bounds": NSNull(),
            "position": NSNull(),
            "frame": NSNull(),
            "hidden": NSNull(),
            "opacity": NSNull(),
            "backgroundColor": NSNull()
        ]

        let label = NSTextField(labelWithString: "")
        label.font = NSFont.monospacedDigitSystemFont(ofSize: 11.5, weight: .semibold)
        label.alignment = .center
        label.lineBreakMode = .byClipping
        label.drawsBackground = false
        label.isBordered = false
        label.isEditable = false
        label.isSelectable = false
        container.addSubview(label)
        container.isHidden = true
        addSubview(container)

        liveResizeHUDView = container
        liveResizeHUDLabel = label
        return (container, label)
    }

    private func layoutLiveResizeHUDIfNeeded() {
        guard let container = liveResizeHUDView, !container.isHidden, let label = liveResizeHUDLabel else { return }
        label.sizeToFit()
        let labelSize = label.frame.size
        let padX: CGFloat = 10
        let padY: CGFloat = 4
        let pillWidth = ceil(labelSize.width + padX * 2)
        let pillHeight = max(22, ceil(labelSize.height + padY * 2))
        let marginX: CGFloat = 12
        let marginY: CGFloat = 10
        let originX = max(marginX, bounds.width - pillWidth - marginX)
        let originY = isFlipped
            ? marginY
            : max(marginY, bounds.height - pillHeight - marginY)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        container.frame = NSRect(x: originX, y: originY, width: pillWidth, height: pillHeight)
        label.frame = NSRect(
            x: floor((pillWidth - labelSize.width) * 0.5),
            y: floor((pillHeight - labelSize.height) * 0.5),
            width: ceil(labelSize.width),
            height: ceil(labelSize.height)
        )
        CATransaction.commit()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        appearanceChanged?()
    }

    override func becomeFirstResponder() -> Bool {
        let accepted = super.becomeFirstResponder()
        if accepted {
            didBecomeFirstResponder?()
        }
        return accepted
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil {
            registerForDraggedTypes([.fileURL, .string])
        }
        windowAttachmentChanged?(window != nil)
    }

    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        guard acceptsShellInput, extractDroppedTerminalPaths(from: sender.draggingPasteboard) != nil else {
            return []
        }
        return .copy
    }

    override func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation {
        guard acceptsShellInput, extractDroppedTerminalPaths(from: sender.draggingPasteboard) != nil else {
            return []
        }
        return .copy
    }

    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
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

    static func shellEscapePath(_ raw: String) -> String {
        let safe = String(raw.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) })
        return "'" + safe.replacingOccurrences(of: "'", with: "'\\''") + "'"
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
        let term = getTerminal()
        // Only forward wheel steps as VT/SGR mouse wheel events inside alternate screen
        // (e.g. tmux, vim, full-screen OpenCode/Codex TUI) unless Option is held to bypass.
        // In normal screen (`!isAlternateScreen`), always scroll terminal history so normal-screen
        // AI CLIs or stale `mouseMode` flags never hijack trackpad history scrolling or echo raw SGR garbage.
        if isAlternateScreen {
            if allowMouseReporting && term.mouseMode != .off && !event.modifierFlags.contains(.option) {
                let lines = scrollAccumulator.consume(
                    delta: event.scrollingDeltaY,
                    precise: event.hasPreciseScrollingDeltas,
                    rowHeight: Double(rowHeight),
                    began: event.phase == .began
                )
                _ = sendMouseWheel(lines: lines, with: event)
                return
            }
            super.scrollWheel(with: event)
            return
        }
        if event.hasPreciseScrollingDeltas {
            smoothScroll(
                pixelDeltaY: event.scrollingDeltaY,
                began: event.phase == .began,
                ended: event.phase == .ended || event.momentumPhase == .ended
            )
            showScrollIndicator()
            fadeScrollIndicator()
            notifyViewport()
            return
        }
        let lines = scrollAccumulator.consume(
            delta: event.scrollingDeltaY,
            precise: false,
            rowHeight: Double(rowHeight),
            began: event.phase == .began
        )
        if lines > 0 { scrollUp(lines: lines) }
        else if lines < 0 { scrollDown(lines: -lines) }
        showScrollIndicator(); fadeScrollIndicator()
        notifyViewport()
    }

    override func synchronizedOutputChanged(source: Terminal, active: Bool) {
        super.synchronizedOutputChanged(source: source, active: active)
        synchronizedOutputActiveChanged?(active)
        if !active {
            notifyViewport()
        }
    }

    override func progressReport(source: Terminal, report: Terminal.ProgressReport) {
        super.progressReport(source: source, report: report)
        progressReportReceived?(report)
    }

    override func bufferActivated(source: Terminal) {
        super.bufferActivated(source: source)
        alternateScreenChanged?(isAlternateScreen)
    }

    override func showCursor(source: Terminal) {
        isCursorHidden = false
        super.showCursor(source: source)
    }

    override func hideCursor(source: Terminal) {
        isCursorHidden = true
        super.hideCursor(source: source)
    }

    override func scrolled(source: TerminalView, position: Double) {
        super.scrolled(source: source, position: position)
        if !getTerminal().isSynchronizedOutputActive {
            notifyViewport()
        }
    }

    override func dataReceived(slice: ArraySlice<UInt8>) {
        let readingHistory = scrollbackDistance > 0
        super.dataReceived(slice: slice)
        if !slice.isEmpty {
            outputActivityReceived?(slice.count, isAlternateScreen)
        }
        guard !getTerminal().isSynchronizedOutputActive else { return }
        let afterScrollback = scrollbackDistance
        if readingHistory || afterScrollback != lastNotifiedScrollback {
            notifyViewport(newOutput: readingHistory)
        }
    }

    override func selectionChanged(source: Terminal) {
        super.selectionChanged(source: source)
        selectionDidChange?(hasSelection)
    }

    override func copy(_ sender: Any) {
        guard hasSelection, let selected = getSelection(), !selected.isEmpty else { return }
        super.copy(sender)
        clipboardCopiedFeedback?()
    }

    func returnToLatest() {
        scrollAccumulator.reset()
        scroll(toPosition: 1)
        subRowPixelOffset = 0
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
        let mods = event.modifierFlags.intersection([.command, .control, .option, .shift])
        guard ownsInputResponder else {
            return super.performKeyEquivalent(with: event)
        }

        // Ctrl+Tab / Ctrl+Shift+Tab switches terminal tabs
        if event.keyCode == 48 && (mods == [.control] || mods == [.control, .shift]) {
            if let switchTabByDeltaRequested {
                switchTabByDeltaRequested(mods.contains(.shift) ? -1 : 1)
                return true
            }
        }

        // Cmd+Shift+[ / Cmd+Shift+] / Cmd+Shift+Left / Cmd+Shift+Right switches terminal tabs;
        // Cmd+Shift+D splits the focused terminal pane vertically (top/bottom).
        if mods == [.command, .shift] {
            let chars = event.charactersIgnoringModifiers ?? ""
            if chars.lowercased() == "d" {
                if let splitDownRequested {
                    splitDownRequested()
                    return true
                }
            }
            if chars == "[" || chars == "{" || event.keyCode == 123 {
                if let switchTabByDeltaRequested {
                    switchTabByDeltaRequested(-1)
                    return true
                }
            }
            if chars == "]" || chars == "}" || event.keyCode == 124 {
                if let switchTabByDeltaRequested {
                    switchTabByDeltaRequested(1)
                    return true
                }
            }
            if chars == "+" || chars == "=" {
                fontAdjustment?(1)
                return true
            }
            if chars == "-" || chars == "_" {
                fontAdjustment?(-1)
                return true
            }
            if chars.lowercased() == "g" {
                findMatch(next: false)
                return true
            }
        }

        // Option+Cmd+Arrow cycles focus across split panes
        if mods == [.command, .option] {
            let scalarVal = event.charactersIgnoringModifiers?.unicodeScalars.first.map { Int($0.value) }
            if event.keyCode == 123 || event.keyCode == 126
                || scalarVal == NSLeftArrowFunctionKey || scalarVal == NSUpArrowFunctionKey {
                if let focusPreviousPaneRequested {
                    focusPreviousPaneRequested()
                    return true
                }
            }
            if event.keyCode == 124 || event.keyCode == 125
                || scalarVal == NSRightArrowFunctionKey || scalarVal == NSDownArrowFunctionKey {
                if let focusNextPaneRequested {
                    focusNextPaneRequested()
                    return true
                }
            }
        }

        guard mods == [.command] else {
            return super.performKeyEquivalent(with: event)
        }
        let key = event.charactersIgnoringModifiers?.lowercased() ?? ""
        let isEditingTextField = (window?.firstResponder is NSTextView)
        let isDirectTerminalResponder = (window?.firstResponder === self) || (!isEditingTextField && ownsInputResponder)
        if isDirectTerminalResponder && !isAlternateScreen {
            switch event.keyCode {
            case 126: // Cmd+Up Arrow: jump to top of scrollback
                scrollAccumulator.reset()
                scroll(toPosition: 0)
                subRowPixelOffset = 0
                showScrollIndicator()
                fadeScrollIndicator()
                notifyViewport()
                return true
            case 125: // Cmd+Down Arrow: jump to latest bottom
                returnToLatest()
                return true
            case 116: // Cmd+PageUp
                scrollAccumulator.reset()
                pageUp()
                subRowPixelOffset = 0
                showScrollIndicator()
                fadeScrollIndicator()
                notifyViewport()
                return true
            case 121: // Cmd+PageDown
                scrollAccumulator.reset()
                pageDown()
                subRowPixelOffset = 0
                showScrollIndicator()
                fadeScrollIndicator()
                notifyViewport()
                return true
            default:
                break
            }
        }
        if isDirectTerminalResponder {
            switch key {
            case "c":
                if hasSelection, let text = getSelection(), !text.isEmpty {
                    copy(self)
                }
                return true
            case "v":
                if acceptsShellInput {
                    paste(self)
                }
                return true
            case "a":
                selectAll(self)
                return true
            default:
                break
            }
        }
        if let digit = Int(key), (1...9).contains(digit), let selectTabIndexRequested {
            selectTabIndexRequested(digit)
            return true
        }
        switch key {
        case "d":
            if let splitRightRequested {
                splitRightRequested()
                return true
            }
            return super.performKeyEquivalent(with: event)
        case "t":
            if let newTabRequested {
                newTabRequested()
                return true
            }
            return super.performKeyEquivalent(with: event)
        case "w":
            if let closeTabRequested {
                closeTabRequested()
                return true
            }
            return super.performKeyEquivalent(with: event)
        case "f": findInOutput()
        case "g": findMatch(next: true)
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
        let hasShift = event.modifierFlags.contains(.shift)
        let term = getTerminal()
        let isReturnKey = event.keyCode == 36 || event.keyCode == 76
        let isShiftedNewlineEdit = isReturnKey && hasShift && (!term.keyboardEnhancementFlags.isEmpty || term.modifyOtherKeys > 0)
        let isControlC = (mods == .control && event.charactersIgnoringModifiers?.lowercased() == "c")
        let isControlUOrD = (mods == .control && {
            let ch = event.charactersIgnoringModifiers?.lowercased()
            return ch == "u" || ch == "d"
        }())
        if isShiftedNewlineEdit {
            lastUserTypingAt = .now
            if !typedPromptBuffer.isEmpty && typedPromptBuffer.count < 240 {
                typedPromptBuffer.append(" ")
            }
        } else if isReturnKey || isControlC {
            lastUserTypingAt = nil
        } else if !mods.contains(.command) {
            lastUserTypingAt = .now
        }
        if !hasMarkedText() {
            if isControlUOrD || event.keyCode == 53 || event.keyCode == 126 || event.keyCode == 125 {
                typedPromptBuffer = ""
            } else if mods.isEmpty && event.keyCode == 51 && !typedPromptBuffer.isEmpty {
                typedPromptBuffer.removeLast()
            }
            let inInteractiveCLI = isInteractiveCLISessionProvider?() == true
            if mods.isEmpty && !hasShift && isReturnKey {
                if inInteractiveCLI {
                    let candidate = currentInteractivePromptLine() ?? ""
                    typedPromptBuffer = ""
                    commandLineSubmitted?(candidate)
                } else if !isAlternateScreen {
                    let rawRow = currentEchoedCursorRow()
                    typedPromptBuffer = ""
                    commandLineSubmitted?(rawRow)
                } else {
                    typedPromptBuffer = ""
                }
            } else if isControlC {
                typedPromptBuffer = ""
                if !isAlternateScreen {
                    interruptSent?()
                }
            }
        }
        super.keyDown(with: event)
    }

    override func insertText(_ string: Any, replacementRange: NSRange) {
        let committedText = (string as? NSAttributedString)?.string ?? (string as? String)
        if acceptsShellInput, let committedText, !committedText.isEmpty,
           !committedText.contains("\r"), !committedText.contains("\n") {
            lastUserTypingAt = .now
            let printable = String(committedText.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) })
            if !printable.isEmpty && typedPromptBuffer.count < 240 {
                typedPromptBuffer.append(String(printable.prefix(240 - typedPromptBuffer.count)))
            }
        }
        super.insertText(string, replacementRange: replacementRange)
    }

    private func activeScreenLine(_ term: Terminal, screenRow: Int) -> BufferLine? {
        term.getActiveLine(row: screenRow)
    }

    /// Translates an active screen row while omitting dim/faint ghost placeholder text
    /// that appears after an AI CLI input prompt (e.g. Claude Code's `❯ Try "..."`).
    private func renderLineExcludingDimPlaceholders(_ line: BufferLine, term: Terminal) -> String {
        var sawPromptGlyph = false
        let translated = line.translateToString(trimRight: true, skipNullCellsFollowingWide: true) { cell in
            let ch = term.getCharacter(for: cell)
            if !sawPromptGlyph {
                if ch == "❯" || ch == "›" || ch == "➜" || ch == ">" || ch == "λ" {
                    sawPromptGlyph = true
                }
                return ch
            }
            return cell.attribute.style.contains(.dim) ? " " : ch
        }
        return translated.trimmingCharacters(in: CharacterSet(charactersIn: " "))
    }

    /// Scans the active screen bottom-up to locate the actual AI CLI input prompt row
    /// (`❯` / `›` / `➜` / `>`) even when Ink/TUI frameworks hide the hardware cursor
    /// and park `buffer.y` on the bottom footer/status line.
    func currentInteractivePromptLine() -> String? {
        let term = getTerminal()
        let rows = term.rows
        guard rows > 0 else { return nil }

        let boxAndSpaceChars = CharacterSet(charactersIn: "│┃▏╭╮╰╯─━═╌╍┄┅┈┉").union(.whitespacesAndNewlines)
        let promptGlyphs: Set<Character> = ["❯", "›", "➜", ">", "λ"]

        // Find the bottom-most non-empty row on the active screen.
        var lastContentRow = min(rows - 1, max(0, term.buffer.y))
        for r in stride(from: rows - 1, through: 0, by: -1) {
            if let line = activeScreenLine(term, screenRow: r), line.getTrimmedLength() > 0 {
                lastContentRow = r
                break
            }
        }

        let scanFloor = max(0, lastContentRow - 16)
        for r in stride(from: lastContentRow, through: scanFloor, by: -1) {
            guard let line = activeScreenLine(term, screenRow: r) else { continue }
            let raw = renderLineExcludingDimPlaceholders(line, term: term)
            let trimmed = raw.trimmingCharacters(in: boxAndSpaceChars)
            guard !trimmed.isEmpty else { continue }
            if TerminalTitleResolver.looksLikeTUIStatusOrChrome(trimmed) {
                continue
            }
            guard let first = trimmed.first, promptGlyphs.contains(first) else {
                continue
            }

            // Found the bottom-most active prompt row. Collect up to 2 wrapped continuation lines
            // inside the input box (before closing box rule `───` / `╰──` or footer chrome).
            var combined = trimmed
            if r + 1 <= lastContentRow {
                for contRow in (r + 1)...min(lastContentRow, r + 2) {
                    guard let nextLine = activeScreenLine(term, screenRow: contRow) else { break }
                    let nextRaw = renderLineExcludingDimPlaceholders(nextLine, term: term)
                    let nextTrimmed = nextRaw.trimmingCharacters(in: boxAndSpaceChars)
                    if nextTrimmed.isEmpty { break }
                    if TerminalTitleResolver.looksLikeTUIStatusOrChrome(nextTrimmed) { break }
                    if let nextFirst = nextTrimmed.first, promptGlyphs.contains(nextFirst) { break }
                    combined += " " + nextTrimmed
                }
            }

            let parsed = TerminalTitleResolver.extractInteractiveCLIPromptTopic(
                fromEchoedRow: combined,
                requirePromptMarker: true
            )
            if parsed.isSessionReset || parsed.topic != nil {
                return combined
            }
            // The active input prompt itself was empty (or rejected like `yes` / `1` / `/usage`).
            // Stop scanning so we never pick up an older historical `❯` turn higher on the screen.
            return nil
        }

        // Clean fallback for AI CLIs that do not render a recognized prompt glyph:
        // use locally typed text (still filtered by `extractInteractiveCLIPromptTopic`), never footer chrome.
        let typed = typedPromptBuffer.trimmingCharacters(in: .whitespacesAndNewlines)
        if typed.count >= 2 {
            return "❯ \(typed)"
        }
        return nil
    }

    func currentEchoedCursorRow() -> String {
        let term = getTerminal()
        let raw = activeScreenLine(term, screenRow: term.buffer.y)?
            .translateToString(trimRight: true, skipNullCellsFollowingWide: true) ?? ""
        // Strip Zsh/p10k right-aligned RPROMPT separated by >= 4 spaces
        if let rpromptGap = raw.range(of: "    ") {
            return String(raw[..<rpromptGap.lowerBound])
        }
        return raw
    }

    private func shouldForwardRightClickToRemote(with event: NSEvent) -> Bool {
        allowRightClickMouseReporting
            && isAlternateScreen
            && allowMouseReporting
            && getTerminal().mouseMode != .off
            && !event.modifierFlags.contains(.shift)
            && !event.modifierFlags.contains(.option)
    }

    override func mouseDown(with event: NSEvent) {
        didBecomeFirstResponder?()
        let mods = event.modifierFlags.intersection([.control, .option, .command])
        if mods == [.control] && !shouldForwardRightClickToRemote(with: event) {
            if let contextMenu = menu(for: event) {
                NSMenu.popUpContextMenu(contextMenu, with: event, for: self)
                return
            }
        }
        super.mouseDown(with: event)
    }

    override func rightMouseDown(with event: NSEvent) {
        if window?.firstResponder !== self {
            window?.makeFirstResponder(self)
        }
        didBecomeFirstResponder?()
        if shouldForwardRightClickToRemote(with: event) {
            super.rightMouseDown(with: event)
            return
        }
        if let contextMenu = menu(for: event) {
            NSMenu.popUpContextMenu(contextMenu, with: event, for: self)
            return
        }
        super.rightMouseDown(with: event)
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        if shouldForwardRightClickToRemote(with: event) {
            return nil
        }
        let menu = NSMenu(title: "终端")
        menu.autoenablesItems = false

        let selectedText = hasSelection ? (getSelection() ?? "") : ""
        let canCopySelection = !selectedText.isEmpty
        let clipboardText = NSPasteboard.general.string(forType: .string) ?? ""
        let hasClipboardText = !clipboardText.isEmpty

        if bounds.width > 0 && bounds.height > 0,
           let rawLink = linkText(at: event),
           let validURL = Self.validatedWebURL(rawLink) {
            let openLinkItem = NSMenuItem(title: "打开链接", action: #selector(contextOpenLink(_:)), keyEquivalent: "")
            openLinkItem.target = self
            openLinkItem.representedObject = validURL
            openLinkItem.isEnabled = true
            menu.addItem(openLinkItem)

            let copyLinkItem = NSMenuItem(title: "复制链接地址", action: #selector(contextCopyLink(_:)), keyEquivalent: "")
            copyLinkItem.target = self
            copyLinkItem.representedObject = validURL.absoluteString
            copyLinkItem.isEnabled = true
            menu.addItem(copyLinkItem)

            menu.addItem(.separator())
        }

        let copyItem = NSMenuItem(title: "复制", action: #selector(copy(_:)), keyEquivalent: "c")
        copyItem.target = self
        copyItem.isEnabled = canCopySelection
        menu.addItem(copyItem)

        let pasteItem = NSMenuItem(title: "粘贴", action: #selector(paste(_:)), keyEquivalent: "v")
        pasteItem.target = self
        pasteItem.isEnabled = acceptsShellInput && hasClipboardText
        menu.addItem(pasteItem)

        let clipboardHasMultilineOrEscape = clipboardText.contains("\n")
            || clipboardText.contains("\r")
            || clipboardText.contains("\u{1b}[201~")
            || clipboardText.contains("\u{009b}201~")
        if acceptsShellInput && hasClipboardText && clipboardHasMultilineOrEscape {
            let directPasteItem = NSMenuItem(title: "直接粘贴（跳过多行确认）", action: #selector(contextPasteDirectly(_:)), keyEquivalent: "")
            directPasteItem.target = self
            directPasteItem.isEnabled = true
            menu.addItem(directPasteItem)
        }

        let selectAllItem = NSMenuItem(title: "全选", action: #selector(selectAll(_:)), keyEquivalent: "a")
        selectAllItem.target = self
        selectAllItem.isEnabled = true
        menu.addItem(selectAllItem)

        if canCopySelection {
            let clearSelectionItem = NSMenuItem(title: "清除选区", action: #selector(contextClearSelection(_:)), keyEquivalent: "")
            clearSelectionItem.target = self
            clearSelectionItem.isEnabled = true
            menu.addItem(clearSelectionItem)
        }

        menu.addItem(.separator())

        let findItem = NSMenuItem(title: "查找输出…", action: #selector(contextFindInOutput(_:)), keyEquivalent: "f")
        findItem.target = self
        findItem.isEnabled = true
        menu.addItem(findItem)

        let clearItem = NSMenuItem(title: "清屏", action: #selector(contextClearScreen(_:)), keyEquivalent: "k")
        clearItem.target = self
        clearItem.isEnabled = true
        menu.addItem(clearItem)

        let resetItem = NSMenuItem(title: "重置终端状态（修复卡死/鼠标乱码）", action: #selector(contextResetTerminalState(_:)), keyEquivalent: "")
        resetItem.target = self
        resetItem.isEnabled = true
        menu.addItem(resetItem)

        let hasSplitActions = splitRightRequested != nil || splitDownRequested != nil
        let isCurrentlySplit = hasSplitsProvider?() ?? false
        if hasSplitActions || newTabInCurrentDirectoryRequested != nil || newTabRequested != nil || openSFTPRequested != nil {
            menu.addItem(.separator())
            if splitRightRequested != nil {
                let splitRightItem = NSMenuItem(
                    title: "向右分屏 (⌘D)",
                    action: #selector(sshmonSplitRight(_:)),
                    keyEquivalent: ""
                )
                splitRightItem.target = self
                splitRightItem.isEnabled = canSplitProvider?() ?? true
                menu.addItem(splitRightItem)
            }
            if splitDownRequested != nil {
                let splitDownItem = NSMenuItem(
                    title: "向下分屏 (⌘⇧D)",
                    action: #selector(sshmonSplitDown(_:)),
                    keyEquivalent: ""
                )
                splitDownItem.target = self
                splitDownItem.isEnabled = canSplitProvider?() ?? true
                menu.addItem(splitDownItem)
            }
            if isCurrentlySplit, closeSplitPaneRequested != nil {
                let closeSplitItem = NSMenuItem(
                    title: "关闭当前分屏",
                    action: #selector(contextCloseSplitPane(_:)),
                    keyEquivalent: ""
                )
                closeSplitItem.target = self
                closeSplitItem.isEnabled = true
                menu.addItem(closeSplitItem)
            }
            if newTabInCurrentDirectoryRequested != nil {
                let newTabInDirItem = NSMenuItem(
                    title: "在当前路径新开标签页",
                    action: #selector(contextOpenNewTabInCurrentDirectory(_:)),
                    keyEquivalent: ""
                )
                newTabInDirItem.target = self
                newTabInDirItem.isEnabled = true
                menu.addItem(newTabInDirItem)
            }
            if newTabRequested != nil {
                let newTabItem = NSMenuItem(
                    title: "新建同主机标签页",
                    action: #selector(contextOpenNewTab(_:)),
                    keyEquivalent: "t"
                )
                newTabItem.target = self
                newTabItem.isEnabled = true
                menu.addItem(newTabItem)
            }
            if openSFTPRequested != nil {
                let sftpItem = NSMenuItem(
                    title: "打开 SFTP 文件管理",
                    action: #selector(contextOpenSFTP(_:)),
                    keyEquivalent: ""
                )
                sftpItem.target = self
                sftpItem.isEnabled = true
                menu.addItem(sftpItem)
            }
        }

        menu.addItem(.separator())

        let copyOnSelectItem = NSMenuItem(title: "划选松手自动复制", action: #selector(contextToggleCopyOnSelect(_:)), keyEquivalent: "")
        copyOnSelectItem.target = self
        copyOnSelectItem.state = copyOnSelectEnabled ? .on : .off
        copyOnSelectItem.isEnabled = true
        menu.addItem(copyOnSelectItem)

        let osc52Item = NSMenuItem(title: "允许远程写入剪贴板 (OSC 52)", action: #selector(contextToggleAllowOSC52(_:)), keyEquivalent: "")
        osc52Item.target = self
        osc52Item.state = allowOSC52ClipboardEnabled ? .on : .off
        osc52Item.isEnabled = true
        menu.addItem(osc52Item)

        let mouseReportingItem = NSMenuItem(title: "向远程上报鼠标事件（关闭可在 tmux/vim 直接划选）", action: #selector(contextToggleMouseReporting(_:)), keyEquivalent: "")
        mouseReportingItem.target = self
        mouseReportingItem.state = allowMouseReporting ? .on : .off
        mouseReportingItem.isEnabled = true
        menu.addItem(mouseReportingItem)

        let rightClickMouseItem = NSMenuItem(title: "右键透传给远程应用（Shift+右键仍弹菜单）", action: #selector(contextToggleRightClickMouseReporting(_:)), keyEquivalent: "")
        rightClickMouseItem.target = self
        rightClickMouseItem.state = allowRightClickMouseReporting ? .on : .off
        rightClickMouseItem.isEnabled = true
        menu.addItem(rightClickMouseItem)

        let optionMetaItem = NSMenuItem(title: "将 Option 作为 Meta 键", action: #selector(contextToggleOptionAsMeta(_:)), keyEquivalent: "")
        optionMetaItem.target = self
        optionMetaItem.state = optionAsMetaKey ? .on : .off
        optionMetaItem.isEnabled = true
        menu.addItem(optionMetaItem)

        let metalItem = NSMenuItem(title: "GPU 硬件加速渲染 (Metal)", action: #selector(contextToggleMetalRenderer(_:)), keyEquivalent: "")
        metalItem.target = self
        metalItem.state = metalRendererEnabled ? .on : .off
        metalItem.isEnabled = true
        menu.addItem(metalItem)

        let linkSummary = linkStatusSummaryProvider?()
        let connectionItem = connectionMenuAction?()
        if linkSummary != nil || connectionItem != nil {
            menu.addItem(.separator())
            if let linkSummary {
                let statusItem = NSMenuItem(title: linkSummary.summary, action: nil, keyEquivalent: "")
                statusItem.isEnabled = false
                menu.addItem(statusItem)
                if linkSummary.isRelay, upgradePeerDirectRequested != nil {
                    let upgradeItem = NSMenuItem(
                        title: "立即尝试切换 P2P 直连",
                        action: #selector(contextUpgradePeerDirect(_:)),
                        keyEquivalent: ""
                    )
                    upgradeItem.target = self
                    upgradeItem.isEnabled = true
                    menu.addItem(upgradeItem)
                }
            }
            if let connectionItem {
                let sshItem = NSMenuItem(title: connectionItem.title, action: #selector(contextPerformConnectionAction(_:)), keyEquivalent: "")
                sshItem.target = self
                sshItem.representedObject = connectionItem.action
                sshItem.isEnabled = true
                menu.addItem(sshItem)
            }
        }

        return menu
    }

    func resetLocalTerminalState() {
        // Soft reset DECSTR + disable stuck mouse reporting / bracketed paste / kitty flags
        feed(text: "\u{1b}[!p\u{1b}[?1000l\u{1b}[?1002l\u{1b}[?1003l\u{1b}[?1006l\u{1b}[?2004l\u{1b}[?25h")
        selectNone()
    }

    @objc private func contextOpenLink(_ sender: Any?) {
        guard let item = sender as? NSMenuItem, let url = item.representedObject as? URL else { return }
        NSWorkspace.shared.open(url)
    }

    @objc private func contextCopyLink(_ sender: Any?) {
        guard let item = sender as? NSMenuItem, let urlText = item.representedObject as? String, !urlText.isEmpty else { return }
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(urlText, forType: .string)
        clipboardCopiedFeedback?()
    }

    @objc private func contextPasteDirectly(_ sender: Any?) {
        guard acceptsShellInput, let text = NSPasteboard.general.string(forType: .string), !text.isEmpty else { return }
        sendPasteTextDirectly(text)
    }

    @objc private func contextClearSelection(_ sender: Any?) { selectNone() }
    @objc private func contextFindInOutput(_ sender: Any?) { findInOutput() }
    @objc private func contextClearScreen(_ sender: Any?) { clearRequested?() }
    @objc private func contextResetTerminalState(_ sender: Any?) {
        if let resetTerminalStateRequested {
            resetTerminalStateRequested()
        } else {
            resetLocalTerminalState()
        }
    }
    @objc private func contextOpenNewTab(_ sender: Any?) { newTabRequested?() }
    @objc private func contextOpenNewTabInCurrentDirectory(_ sender: Any?) { newTabInCurrentDirectoryRequested?() }
    @objc private func contextOpenSFTP(_ sender: Any?) { openSFTPRequested?() }
    @objc private func contextUpgradePeerDirect(_ sender: Any?) { upgradePeerDirectRequested?() }

    @objc private func contextToggleOptionAsMeta(_ sender: Any?) {
        if let toggleOptionAsMetaRequested {
            toggleOptionAsMetaRequested()
        } else {
            optionAsMetaKey.toggle()
        }
    }

    @objc private func contextToggleCopyOnSelect(_ sender: Any?) {
        if let toggleCopyOnSelectRequested {
            toggleCopyOnSelectRequested()
        } else {
            copyOnSelectEnabled.toggle()
        }
    }

    @objc private func contextToggleAllowOSC52(_ sender: Any?) {
        if let toggleAllowOSC52Requested {
            toggleAllowOSC52Requested()
        } else {
            allowOSC52ClipboardEnabled.toggle()
        }
    }

    @objc private func contextToggleMouseReporting(_ sender: Any?) {
        if let toggleAllowMouseReportingRequested {
            toggleAllowMouseReportingRequested()
        } else {
            allowMouseReporting.toggle()
        }
    }

    @objc private func contextToggleRightClickMouseReporting(_ sender: Any?) {
        if let toggleRightClickMouseReportingRequested {
            toggleRightClickMouseReportingRequested()
        } else {
            allowRightClickMouseReporting.toggle()
        }
    }

    @objc private func contextCloseSplitPane(_ sender: Any?) { closeSplitPaneRequested?() }

    @objc private func contextToggleMetalRenderer(_ sender: Any?) {
        if let toggleMetalRendererRequested {
            toggleMetalRendererRequested()
        } else {
            metalRendererEnabled.toggle()
        }
    }

    // MARK: - AppKit Responder Chain Actions (Main Menu Integration)

    @objc func sshmonSplitRight(_ sender: Any?) {
        splitRightRequested?()
    }

    @objc func sshmonSplitDown(_ sender: Any?) {
        splitDownRequested?()
    }

    @objc func sshmonCloseSplitOrTab(_ sender: Any?) {
        closeTabRequested?()
    }

    @objc func sshmonFocusNextPane(_ sender: Any?) {
        focusNextPaneRequested?()
    }

    @objc func sshmonFocusPreviousPane(_ sender: Any?) {
        focusPreviousPaneRequested?()
    }

    @objc func sshmonClearScrollback(_ sender: Any?) {
        clearRequested?()
    }

    @objc func sshmonZoomIn(_ sender: Any?) {
        fontAdjustment?(1)
    }

    @objc func sshmonZoomOut(_ sender: Any?) {
        fontAdjustment?(-1)
    }

    @objc func sshmonZoomReset(_ sender: Any?) {
        resetFontRequested?()
    }

    @objc func sshmonReconnectSession(_ sender: Any?) {
        reconnectRequested?()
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
        case #selector(copy(_:)):
            return hasSelection && !(getSelection()?.isEmpty ?? true)
        case #selector(paste(_:)), #selector(contextPasteDirectly(_:)):
            return acceptsShellInput
        case #selector(selectAll(_:)),
             #selector(contextClearSelection(_:)),
             #selector(contextOpenLink(_:)),
             #selector(contextCopyLink(_:)),
             #selector(contextFindInOutput(_:)),
             #selector(contextClearScreen(_:)),
             #selector(contextResetTerminalState(_:)),
             #selector(contextToggleOptionAsMeta(_:)),
             #selector(contextToggleCopyOnSelect(_:)),
             #selector(contextToggleAllowOSC52(_:)),
             #selector(contextToggleMouseReporting(_:)),
             #selector(contextToggleRightClickMouseReporting(_:)),
             #selector(contextToggleMetalRenderer(_:)),
             #selector(contextPerformConnectionAction(_:)):
            return true
        case #selector(sshmonSplitRight(_:)):
            return splitRightRequested != nil && (canSplitProvider?() ?? true)
        case #selector(sshmonSplitDown(_:)):
            return splitDownRequested != nil && (canSplitProvider?() ?? true)
        case #selector(contextCloseSplitPane(_:)):
            return closeSplitPaneRequested != nil && (hasSplitsProvider?() ?? false)
        case #selector(sshmonCloseSplitOrTab(_:)):
            return closeTabRequested != nil
        case #selector(sshmonFocusNextPane(_:)):
            return focusNextPaneRequested != nil && (hasSplitsProvider?() ?? false)
        case #selector(sshmonFocusPreviousPane(_:)):
            return focusPreviousPaneRequested != nil && (hasSplitsProvider?() ?? false)
        case #selector(sshmonClearScrollback(_:)):
            return clearRequested != nil
        case #selector(sshmonZoomIn(_:)), #selector(sshmonZoomOut(_:)):
            return fontAdjustment != nil
        case #selector(sshmonZoomReset(_:)):
            return resetFontRequested != nil
        case #selector(sshmonReconnectSession(_:)):
            return reconnectRequested != nil && (canReconnectProvider?() ?? true)
        case #selector(contextOpenNewTab(_:)):
            return newTabRequested != nil
        case #selector(contextOpenNewTabInCurrentDirectory(_:)):
            return newTabInCurrentDirectoryRequested != nil
        case #selector(contextOpenSFTP(_:)):
            return openSFTPRequested != nil
        case #selector(contextUpgradePeerDirect(_:)):
            return upgradePeerDirectRequested != nil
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
        fadeToken = UUID()
        fadeTask?.cancel()
        fadeTask = nil
        for indicator in subviews.compactMap({ $0 as? NSScroller }) { indicator.alphaValue = 0.65 }
    }

    private func fadeScrollIndicator() {
        fadeTask?.cancel()
        let token = UUID()
        fadeToken = token
        fadeTask = Task { @MainActor [weak self] in
            defer {
                if let self, self.fadeToken == token {
                    self.fadeTask = nil
                }
            }
            do { try await Task.sleep(for: .milliseconds(850)) } catch { return }
            guard let self, !Task.isCancelled, self.fadeToken == token else { return }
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
            let currentDist = self.scrollbackDistance
            self.lastNotifiedScrollback = currentDist
            self.viewportChanged?(currentDist, pending)
        }
    }

    var outgoingDataObserver: ((ArraySlice<UInt8>) -> Void)?

    override func send(source: TerminalView, data: ArraySlice<UInt8>) {
        if acceptsShellInput {
            outgoingDataObserver?(data)
            super.send(source: source, data: data)
        }
    }

    static let maxOSC52ClipboardBytes = 1_048_576

    // Safe write-only OSC 52 support (never allows clipboard reads; bounded to 1 MB UTF-8).
    override func clipboardCopy(source: TerminalView, content: Data) {
        guard allowOSC52ClipboardEnabled,
              !content.isEmpty,
              content.count <= Self.maxOSC52ClipboardBytes,
              let text = String(data: content, encoding: .utf8),
              !text.isEmpty else {
            return
        }
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
        clipboardCopiedFeedback?()
    }

    /// Strips bracketed-paste framing sequences (`\u{1b}[200~`, `\u{1b}[201~`, C1 CSI variants)
    /// and any remaining raw `ESC` (`0x1B`), C1 `CSI` (`0x9B`), or `NUL` (`0x00`) scalars.
    nonisolated static func sanitizePastedText(_ raw: String, bracketedMode: Bool = true) -> String {
        _ = bracketedMode
        return TerminalView.sanitizePastedText(raw)
    }

    override func paste(_ sender: Any) {
        guard acceptsShellInput else { return }
        let rawText = NSPasteboard.general.string(forType: .string) ?? ""
        handlePasteText(rawText)
    }

    func handlePasteText(_ rawText: String) {
        guard acceptsShellInput, !rawText.isEmpty else { return }
        let bracketed = getTerminal().bracketedPasteMode
        let sanitized = Self.sanitizePastedText(rawText, bracketedMode: bracketed)
        guard !sanitized.isEmpty else { return }
        let requiresConfirmation = rawText.contains("\u{1b}[201~")
            || rawText.contains("\u{009b}201~")
            || rawText.contains("\n")
            || rawText.contains("\r")
        if requiresConfirmation, confirmMultilinePasteEnabled, let multilinePasteRequested {
            multilinePasteRequested(sanitized)
            return
        }
        sendPasteTextDirectly(sanitized)
    }

    func sendPasteTextDirectly(_ text: String) {
        guard acceptsShellInput, !text.isEmpty else { return }
        let bracketed = getTerminal().bracketedPasteMode
        let sanitized = Self.sanitizePastedText(text, bracketedMode: bracketed)
        guard !sanitized.isEmpty else { return }
        let normalized = sanitized
            .replacingOccurrences(of: "\r\n", with: "\r")
            .replacingOccurrences(of: "\n", with: "\r")
        if bracketed {
            let payload = "\u{1b}[200~\(normalized)\u{1b}[201~"
            send(source: self, data: Array(payload.utf8)[...])
        } else {
            send(source: self, data: Array(normalized.utf8)[...])
        }
        window?.makeFirstResponder(self)
    }
}
