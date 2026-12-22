import AppKit
import Foundation
import QuartzCore
import SwiftTerm
import SSHMonCore

/// The emulator owns keyboard input, selection, bracketed paste and terminal
/// resizing. It is deliberately excluded from the monitor's drag recognizer.
final class SSHShellView: LocalProcessTerminalView, FloatingDragExcluding {
    struct AppliedColorKey: Equatable {
        let theme: TerminalColorTheme
        let paletteIsDark: Bool
    }

    struct InProcessTerminalCallbacks {
        var isRunning: () -> Bool
        var sendData: ([UInt8], InputScope) -> Void
        var deliverData: @MainActor ([UInt8]) async -> Bool
        var resize: (Int, Int) -> Void
        var terminate: () -> Void
    }

    enum InputScope {
        case interactive
        case currentAttachment
    }

    var inProcessCallbacks: InProcessTerminalCallbacks?
    var appliedColorKey: AppliedColorKey?

    var isSessionRunning: Bool {
        process.running || (inProcessCallbacks?.isRunning() == true)
    }

    func stopActiveSession() {
        if let callbacks = inProcessCallbacks {
            inProcessCallbacks = nil
            callbacks.terminate()
        }
        if process.running {
            terminate()
        }
    }

    func sendSessionBytes(_ data: ArraySlice<UInt8>) {
        guard acceptsShellInput, !data.isEmpty else { return }
        if scrollbackDistance > 0 || getTerminal().isUserScrolling || subRowPixelOffset > 0.01 {
            returnToLatest()
        }
        send(source: self, data: data)
    }

    func sendSessionBytes(_ bytes: [UInt8]) {
        guard !bytes.isEmpty else { return }
        sendSessionBytes(bytes[...])
    }

    /// Sends mirrored broadcast input bytes directly to this pane's transport without re-triggering
    /// `broadcastInputHandler` recursion.
    func sendBroadcastBytes(_ data: ArraySlice<UInt8>, scope: InputScope) {
        guard acceptsShellInput, !data.isEmpty else { return }
        if scrollbackDistance > 0 || getTerminal().isUserScrolling || subRowPixelOffset > 0.01 {
            returnToLatest()
        }
        outgoingDataObserver?(data)
        if let cb = inProcessCallbacks, cb.isRunning() {
            getTerminal().recordUserInput()
            cb.sendData(Array(data), scope)
            return
        }
        if process.running {
            getTerminal().recordUserInput()
            process.send(data: data)
        }
    }

    /// Delivers bytes strictly to this pane's active transport without broadcasting to split panes,
    /// returning `true` only when the transport confirms delivery.
    func deliverCurrentAttachmentBytes(_ data: ArraySlice<UInt8>) async -> Bool {
        guard acceptsShellInput, !data.isEmpty else { return false }
        if let cb = inProcessCallbacks {
            guard cb.isRunning(), await cb.deliverData(Array(data)) else { return false }
        } else if process.running {
            process.send(data: data)
        } else {
            return false
        }
        if scrollbackDistance > 0 || getTerminal().isUserScrolling || subRowPixelOffset > 0.01 { returnToLatest() }
        outgoingDataObserver?(data)
        getTerminal().recordUserInput()
        return true
    }

    /// Sends shell integration input without recording it as typing or broadcasting it to other panes.
    func sendShellIntegrationBytes(_ bytes: [UInt8]) {
        guard acceptsShellInput, !bytes.isEmpty else { return }
        outgoingDataObserver?(bytes[...])
        if let cb = inProcessCallbacks, cb.isRunning() {
            cb.sendData(bytes, .currentAttachment)
            return
        }
        if process.running {
            process.send(data: bytes[...])
        }
    }

    func receiveInProcessOutput(_ bytes: [UInt8]) {
        guard !bytes.isEmpty else { return }
        dataReceived(slice: bytes[...])
    }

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
    var osc52Policy: SSHTerminalSession.TerminalOSC52Policy = .allow
    var allowOSC52ClipboardEnabled: Bool {
        get { osc52Policy != .block }
        set { osc52Policy = newValue ? .allow : .block }
    }
    var osc52ConfirmRequested: ((String, Int) -> Void)?
    var visualBellEnabled = true
    var visualBellOverlayLayer: CALayer?
    var visualBellTask: Task<Void, Never>?
    var visualBellToken = UUID()
    var isVisualBellFlashing = false
    var visualBellFlashCountForTesting = 0

    var toggleCopyOnSelectRequested: (() -> Void)?
    var toggleAllowOSC52Requested: (() -> Void)?
    var selectOSC52PolicyRequested: ((SSHTerminalSession.TerminalOSC52Policy) -> Void)?
    var toggleAllowMouseReportingRequested: (() -> Void)?
    var toggleRightClickMouseReportingRequested: (() -> Void)?
    var toggleFontLigaturesRequested: (() -> Void)?
    var toggleVisualBellRequested: (() -> Void)?
    var injectShellIntegrationRequested: (() -> Void)?
    var resetTerminalStateRequested: (() -> Void)?
    var openSFTPRequested: (() -> Void)?
    var openCommandPaletteRequested: (() -> Void)?
    var toggleBroadcastInputRequested: (() -> Void)?
    var isBroadcastInputActiveProvider: (() -> Bool)?
    var linkStatusSummaryProvider: (() -> (summary: String, isRelay: Bool)?)?
    var clipboardCopiedFeedback: (() -> Void)?
    var bellTriggered: (() -> Void)?
    var osc777NotificationReceived: ((String, String) -> Void)?
    var semanticCommandStateChangedHandler: (() -> Void)?
    var currentDirectoryProvider: (() -> String?)?
    var semanticLinkOpened: ((SemanticLinkHit, String, [String: String]) -> Bool)?
    var openRemoteFileInQuickLookRequested: ((String) -> Void)?
    var openLocalhostDirectRequested: ((URL) -> Void)?
    var browserOpener: (URL) -> Void = { NSWorkspace.shared.open($0) }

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
    var windowKeyFocusChanged: ((Bool) -> Void)?
    var didBecomeFirstResponder: (() -> Void)?
    var splitRightRequested: (() -> Void)?
    var splitDownRequested: (() -> Void)?
    var closeSplitPaneRequested: (() -> Void)?
    var focusNextPaneRequested: (() -> Void)?
    var focusPreviousPaneRequested: (() -> Void)?
    var canSplitProvider: (() -> Bool)?
    var hasSplitsProvider: (() -> Bool)?
    var canReconnectProvider: (() -> Bool)?
    var metalRendererEnabled = SSHTerminalSession.isMetalHardwareSupported
    var toggleMetalRendererRequested: (() -> Void)?
    var outgoingDataObserver: ((ArraySlice<UInt8>) -> Void)?
    var broadcastInputHandler: ((ArraySlice<UInt8>) -> Void)?
    var clipboard: any TerminalClipboard = SystemTerminalClipboard.shared

    private(set) var lastUserTypingAt: ContinuousClock.Instant?
    private(set) var lastLiveOutputAt: ContinuousClock.Instant?
    private(set) var typedPromptBuffer = ""

    var isCursorHidden: Bool { getTerminal().isCursorHidden }

    func markUserTyping(_ instant: ContinuousClock.Instant?) { lastUserTypingAt = instant }
    func markLiveOutputReceived(_ instant: ContinuousClock.Instant = .now) { lastLiveOutputAt = instant }
    func mutateTypedPromptBuffer(_ mutate: (inout String) -> Void) { mutate(&typedPromptBuffer) }

    var ownsInputResponder: Bool {
        guard let responder = window?.firstResponder else { return false }
        if responder === self { return true }
        if let view = responder as? NSView, view.isDescendant(of: self) { return true }
        if let editor = responder as? NSTextView, let field = editor.delegate as? NSView {
            return field.isDescendant(of: self)
        }
        return false
    }

    static let winSizeCoalesceIntervalNs: UInt64 = 45_000_000
    static let liveResizeNormalWinSizeDebounceNs: UInt64 = 160_000_000
    static let liveResizeAlternateWinSizeDebounceNs: UInt64 = 95_000_000
    static let liveResizeHUDAutoHideDelay: DispatchTimeInterval = .milliseconds(450)

    let resizeWorkItems = ResizeWorkItemBox()
    var lastWinSizeSentNs: UInt64 = 0
    var liveResizeHUDView: NSView?
    var liveResizeHUDLabel: NSTextField?
    var onLiveResizeDimensionsChanged: (((cols: Int, rows: Int)?) -> Void)?
    var isInteractiveDividerResizing = false {
        didSet {
            guard oldValue != isInteractiveDividerResizing else { return }
            #if canImport(MetalKit)
            syncMetalPresentationMode()
            #endif
            if oldValue && !isInteractiveDividerResizing {
                flushPendingWindowSizeIfNeeded()
                scheduleLiveResizeHUDAutoHide()
            }
        }
    }

    #if canImport(MetalKit)
    override var isInteractiveLiveResizeActive: Bool {
        super.isInteractiveLiveResizeActive || isInteractiveDividerResizing
    }
    #endif
    var simulateRunningProcessForWinSizeTesting = false
    var winSizeApplyCountForTesting = 0
    var surfaceActivationRefreshCountForTesting = 0
    var onPtyWindowSizeAppliedForTesting: ((winsize) -> Void)?
    var hasPendingWinSizeForTesting: Bool { resizeWorkItems.pendingWinSize != nil }
    var lastSyncedPtyDimensions: (cols: Int, rows: Int)?
    var pendingFocusOnAttach = false
    var lastAppliedBackingScaleFactor: CGFloat = 0
    var windowObservers: [NotificationObserverToken] = []
    var pendingSyncNewOutput = false
    var isLiveResizeHUDVisible: Bool {
        guard let pill = liveResizeHUDView else { return false }
        return !pill.isHidden && pill.alphaValue > 0.01
    }
    var liveResizeHUDText: String? {
        guard isLiveResizeHUDVisible else { return nil }
        return liveResizeHUDLabel?.stringValue
    }

    var scrollAccumulator = TerminalScrollAccumulator()
    var tracking: NSTrackingArea?
    var fadeTask: Task<Void, Never>?
    var fadeToken = UUID()
    var viewportPending = false
    var pendingNewOutput = false
    var lastNotifiedScrollback = 0
    var geometryHolds = 0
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
        visualBellTask?.cancel()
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

    // MARK: - Superclass Overrides & Forwarding

    override func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) {
        handleTerminalSizeChanged(newCols: newCols, newRows: newRows)
    }

    override func viewDidEndLiveResize() {
        super.viewDidEndLiveResize()
        flushPendingWindowSizeIfNeeded()
        scheduleLiveResizeHUDAutoHide()
    }

    override func layout() {
        super.layout()
        layoutLiveResizeHUDIfNeeded()
        layoutVisualBellLayerIfNeeded()
        (superview as? TerminalContainer)?.refreshSemanticCommandGutter()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        appearanceChanged?()
    }

    override func becomeFirstResponder() -> Bool {
        let accepted = super.becomeFirstResponder()
        if accepted {
            pendingFocusOnAttach = false
            resetCursorBlink()
            didBecomeFirstResponder?()
        }
        return accepted
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        handleViewDidMoveToWindow()
    }

    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation { handleDraggingEntered(sender) }
    override func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation { handleDraggingUpdated(sender) }
    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool { handlePerformDragOperation(sender) }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: .zero, options: [.inVisibleRect, .mouseEnteredAndExited, .activeAlways], owner: self)
        addTrackingArea(area); tracking = area
    }

    override func mouseEntered(with event: NSEvent) { super.mouseEntered(with: event); showScrollIndicator() }
    override func mouseExited(with event: NSEvent) { super.mouseExited(with: event); fadeScrollIndicator() }

    override func scrollWheel(with event: NSEvent) {
        handleScrollWheel(with: event) { super.scrollWheel(with: $0) }
    }

    override func synchronizedOutputChanged(source: Terminal, active: Bool) {
        super.synchronizedOutputChanged(source: source, active: active)
        synchronizedOutputActiveChanged?(active)
        if !active {
            let hadPendingNewOutput = pendingSyncNewOutput
            pendingSyncNewOutput = false
            notifyViewport(newOutput: hadPendingNewOutput || (scrollbackDistance > 0 && pendingNewOutput))
            (superview as? TerminalContainer)?.refreshSemanticCommandGutter()
        }
    }

    override func progressReport(source: Terminal, report: Terminal.ProgressReport) {
        super.progressReport(source: source, report: report)
        progressReportReceived?(report)
    }

    override func bufferActivated(source: Terminal) {
        super.bufferActivated(source: source)
        alternateScreenChanged?(isAlternateScreen)
        (superview as? TerminalContainer)?.refreshSemanticCommandGutter()
        notifyViewport()
    }

    override func semanticCommandStateChanged(source: TerminalView) {
        super.semanticCommandStateChanged(source: source)
        (superview as? TerminalContainer)?.refreshSemanticCommandGutter()
        semanticCommandStateChangedHandler?()
    }

    override func terminalNotification(source: TerminalView, title: String, body: String) {
        super.terminalNotification(source: source, title: title, body: body)
        osc777NotificationReceived?(title, body)
    }

    override func scrolled(source: TerminalView, position: Double) {
        super.scrolled(source: source, position: position)
        if !getTerminal().isSynchronizedOutputActive {
            (superview as? TerminalContainer)?.refreshSemanticCommandGutter()
            notifyViewport()
        }
    }

    override func dataReceived(slice: ArraySlice<UInt8>) {
        let readingHistory = scrollbackDistance > 0 || getTerminal().isUserScrolling
        if !slice.isEmpty { markLiveOutputReceived() }
        super.dataReceived(slice: slice)
        if !slice.isEmpty { outputActivityReceived?(slice.count, isAlternateScreen) }
        if getTerminal().isSynchronizedOutputActive {
            if !slice.isEmpty && (readingHistory || scrollbackDistance > 0) {
                pendingSyncNewOutput = true
            }
            return
        }
        (superview as? TerminalContainer)?.refreshSemanticCommandGutter()
        let afterScrollback = scrollbackDistance
        if readingHistory || afterScrollback > 0 || afterScrollback != lastNotifiedScrollback {
            let hasFreshOutputWhileScrolled = !slice.isEmpty && (readingHistory || afterScrollback > 0)
            notifyViewport(newOutput: hasFreshOutputWhileScrolled)
        }
    }

    override func selectionChanged(source: Terminal) {
        super.selectionChanged(source: source)
        selectionDidChange?(hasSelection)
    }

    override func copy(_ sender: Any) {
        guard hasSelection, let selected = getSelection(), !selected.isEmpty else { return }
        clipboard.clearContents()
        clipboard.setString(selected, forType: .string)
        clipboardCopiedFeedback?()
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        handlePerformKeyEquivalent(with: event) { super.performKeyEquivalent(with: $0) }
    }

    override func keyDown(with event: NSEvent) {
        handleKeyDown(with: event) { super.keyDown(with: $0) }
    }

    override func insertText(_ string: Any, replacementRange: NSRange) {
        handleInsertText(string, replacementRange: replacementRange) {
            super.insertText($0, replacementRange: $1)
        }
    }

    override func mouseDown(with event: NSEvent) {
        handleMouseDown(with: event) { super.mouseDown(with: $0) }
    }

    override func rightMouseDown(with event: NSEvent) {
        handleRightMouseDown(with: event) { super.rightMouseDown(with: $0) }
    }

    override func menu(for event: NSEvent) -> NSMenu? { buildContextMenu(for: event) }

    override func validateUserInterfaceItem(_ item: NSValidatedUserInterfaceItem) -> Bool {
        validateTerminalUserInterfaceItem(item) { super.validateUserInterfaceItem($0) }
    }

    override func requestOpenSemanticLink(source: TerminalView, hit: SemanticLinkHit, rawLink: String, params: [String: String]) {
        handleSemanticLinkActivation(hit: hit, rawLink: rawLink, params: params)
    }

    override func requestOpenLink(source: TerminalView, link: String, params: [String: String]) {
        if let hit = SemanticLinkHit.classify(link, currentDirectory: currentDirectoryProvider?()) {
            handleSemanticLinkActivation(hit: hit, rawLink: link, params: params)
            return
        }
        guard let url = Self.validatedWebURL(link) else { return }
        browserOpener(url)
    }

    override func bell(source: TerminalView) {
        bellTriggered?()
    }

    override func send(source: TerminalView, data: ArraySlice<UInt8>) {
        guard acceptsShellInput else { return }
        outgoingDataObserver?(data)
        broadcastInputHandler?(data)
        if let cb = inProcessCallbacks, cb.isRunning() {
            source.terminal?.recordUserInput()
            cb.sendData(Array(data), .interactive)
            return
        }
        super.send(source: source, data: data)
    }

    override func clipboardCopy(source: TerminalView, content: Data) {
        handleOSC52ClipboardCopy(content: content)
    }

    override func paste(_ sender: Any) {
        guard acceptsShellInput else { return }
        let rawText = clipboard.string(forType: .string) ?? ""
        handlePasteText(rawText)
    }
}
