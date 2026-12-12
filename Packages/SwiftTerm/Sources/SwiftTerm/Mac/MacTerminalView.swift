//
//  MacTerminalView.swift
//
// This is the AppKit version of the TerminalView and holds the state
// variables in the `TerminalView` class, but as much of the terminal
// implementation details live in the Apple/AppleTerminalView which
// contains the shared AppKit/UIKit code
//
//  Created by Miguel de Icaza on 3/4/20.
//
#if os(macOS)
import Foundation
import AppKit
import CoreText
import CoreGraphics
import QuartzCore
import Carbon.HIToolbox
#if canImport(MetalKit)
import MetalKit
#endif

/**
 * TerminalView provides an AppKit front-end to the `Terminal` termininal emulator.
 * It is up to a subclass to either wire the terminal emulator to a remote terminal
 * via some socket, to an application that wants to run with terminal emulation, or
 * wiring this up to a pseudo-terminal.
 *
 * Users are notified of interesting events in their implementation of the `TerminalViewDelegate`
 * methods - an instance must be provided to the constructor of `TerminalView`.
 *
 * Developers might want to surface UIs for `optionAsMetaKey` and `allowMouseReporting` in
 * their application.  They both default to true, but this means that Option-Letter is hijacked for
 * terminal purposes to send the sequence ESC-Letter, instead of the macOS specific character and
 * means that when mouse-aware applications are running, they hijack the normal selection process.
 *
 * Call the `getTerminal` method to get a reference to the underlying `Terminal` that backs this
 * view.
 *
 * Use the `configureNativeColors()` to set the defaults colors for the view to match the OS
 * defaults, otherwise, this uses its own set of defaults colors.
 */
open class TerminalView: NSView, NSTextInputClient, NSUserInterfaceValidations, TerminalDelegate {
    private static let regularArrowKeyCodes: Set<UInt16> = [
        UInt16(kVK_LeftArrow),
        UInt16(kVK_RightArrow),
        UInt16(kVK_DownArrow),
        UInt16(kVK_UpArrow)
    ]

    struct FontSet {
        public let normal: NSFont
        let bold: NSFont
        let italic: NSFont
        let boldItalic: NSFont
        
        static var defaultFont: NSFont {
            if #available(macOS 10.15, *)  {
                return NSFont.monospacedSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)
            } else {
                return NSFont(name: "Menlo Regular", size: NSFont.systemFontSize) ?? NSFont(name: "Courier", size: NSFont.systemFontSize)!
            }
        }
        
        public init(font baseFont: NSFont, fontSize: CGFloat? = nil) {
            let cascade = baseFont.fontDescriptor.object(forKey: .cascadeList)
            func preservingCascade(_ candidate: NSFont) -> NSFont {
                guard let cascade else { return candidate }
                let desc = candidate.fontDescriptor.addingAttributes([.cascadeList: cascade])
                return NSFont(descriptor: desc, size: candidate.pointSize) ?? candidate
            }
            self.normal = baseFont
            self.bold = preservingCascade(NSFontManager.shared.convert(baseFont, toHaveTrait: [.boldFontMask]))
            self.italic = preservingCascade(NSFontManager.shared.convert(baseFont, toHaveTrait: [.italicFontMask]))
            self.boldItalic = preservingCascade(NSFontManager.shared.convert(baseFont, toHaveTrait: [.italicFontMask, .boldFontMask]))
        }

        // Expected by the shared rendering code
        func underlinePosition () -> CGFloat
        {
            return normal.underlinePosition
        }

        // Expected by the shared rendering code
        func underlineThickness () -> CGFloat
        {
            return normal.underlineThickness
        }
    }
    
    /**
     * The delegate that the TerminalView uses to interact with its hosting
     */
    public weak var terminalDelegate: TerminalViewDelegate?
    
    /// If true, the caret view will show different shapes depending on the focus
    /// otherwise, it will behave like it is focused
    public var caretViewTracksFocus: Bool {
        get {
            return caretView.tracksFocus
        }
        set {
            caretView.tracksFocus = newValue
            caretView.updateCursorStyle()
            #if canImport(MetalKit)
            if useMetalRenderer {
                metalRenderer?.handleCursorStateChanged(resetBlink: false)
                queueMetalDisplay()
            }
            #endif
        }
    }

    var accessibility: AccessibilityService = AccessibilityService()
    var search: SearchService!
    private var findBar: TerminalFindBarView?
    private var searchTickBar: TerminalSearchTickBarView?
    private var findBarTerm: String = ""
    private var findBarOptions: SearchOptions = SearchOptions()
    private var activePromptNavigationRow: Int?

    var findBarViewForTesting: TerminalFindBarView? { findBar }
    var searchTickBarForTesting: TerminalSearchTickBarView? { searchTickBar }
    struct CommittedViewportSnapshot {
        let lines: [BufferLine]
        let yDisp: Int
        let yBase: Int
        let linesTop: Int
        let cols: Int
        let rows: Int
        let totalLines: Int
    }

    var debug: TerminalDebugView?
    let displayScheduler = TerminalDisplayScheduler()
    var pendingDisplay: Bool {
        get { displayScheduler.pendingDisplay }
        set { displayScheduler.pendingDisplay = newValue }
    }
    var displayWorkItem: DispatchWorkItem? {
        get { displayScheduler.displayWorkItem }
        set { displayScheduler.displayWorkItem = newValue }
    }
    var coalesceWindowStartNs: UInt64 {
        get { displayScheduler.coalesceWindowStartNs }
        set { displayScheduler.coalesceWindowStartNs = newValue }
    }
    var pendingFrameHasErase: Bool {
        get { displayScheduler.pendingFrameHasErase }
        set { displayScheduler.pendingFrameHasErase = newValue }
    }
    var completedSyncFrameInFeed: Bool {
        get { displayScheduler.completedSyncFrameInFeed }
        set { displayScheduler.completedSyncFrameInFeed = newValue }
    }
    var isFeeding: Bool = false
    var committedViewport: CommittedViewportSnapshot?
    var lastDisplayNanoseconds: UInt64 {
        get { displayScheduler.lastDisplayNanoseconds }
        set { displayScheduler.lastDisplayNanoseconds = newValue }
    }
    var lastAccessibilityNotificationNs: UInt64 = 0
    var rowRenderCache: [UInt64: CachedRowRenderEntry] = [:]
    var rowRenderCacheTick: UInt64 = 0
    var renderPaletteVersion: UInt64 = 0
    private var isViewInLiveResize = false
    private var lastBackingScaleFactor: CGFloat = 0
    private weak var observedWindow: NSWindow?
    private var windowObservers: [NSObjectProtocol] = []
#if canImport(MetalKit)
    var metalView: MTKView?
    var metalRenderer: MetalTerminalRenderer?
    /// Experimental GPU path: CoreText glyph atlas + Metal quads.
    /// Limitations: image caching is basic; GPU path is still evolving.
    private var useMetalRenderer = false
    var metalDirtyRange: ClosedRange<Int>?
    var pendingMetalDisplay: Bool = false
    var lastMetalDisplayNanoseconds: UInt64 = 0

    /// True while AppKit or a host view (such as a split/column divider) is actively live-resizing.
    /// Metal only enables `presentsWithTransaction` during live resize so normal interactive typing
    /// and streaming frames stay fully asynchronous without main-thread `waitUntilScheduled()` stalls.
    open var isInteractiveLiveResizeActive: Bool {
        isViewInLiveResize || inLiveResize || (window?.inLiveResize == true)
    }

    public func syncMetalPresentationMode() {
        guard let mtkView = metalView else { return }
        let shouldPresentWithTransaction = isInteractiveLiveResizeActive
        if mtkView.presentsWithTransaction != shouldPresentWithTransaction {
            mtkView.presentsWithTransaction = shouldPresentWithTransaction
        }
    }

    func markMetalDirtyRange(_ range: ClosedRange<Int>?) {
        guard let range else {
            let buffer = terminal.displayBuffer
            if buffer.lines.isEmpty {
                metalDirtyRange = nil
            } else {
                let maxRow = buffer.lines.count - 1
                let start = max(0, min(buffer.yDisp, maxRow))
                let end = max(start, min(buffer.yDisp + buffer.rows, maxRow))
                if let existing = metalDirtyRange {
                    metalDirtyRange = min(existing.lowerBound, start)...max(existing.upperBound, end)
                } else {
                    metalDirtyRange = start...end
                }
            }
            return
        }
        if let existing = metalDirtyRange {
            metalDirtyRange = min(existing.lowerBound, range.lowerBound)...max(existing.upperBound, range.upperBound)
        } else {
            metalDirtyRange = range
        }
    }
    /// Controls how the Metal renderer builds GPU buffers each frame.
    ///
    /// The default is ``MetalBufferingMode/perRowPersistent``, which caches
    /// per-row vertex data and only rebuilds dirty rows. Switch to
    /// ``MetalBufferingMode/perFrameAggregated`` for workloads that repaint
    /// most of the screen every frame.
    ///
    /// You can change this property at any time; the renderer picks up the
    /// new mode on the next frame.
    public var metalBufferingMode: MetalBufferingMode = .perRowPersistent

    /// Whether the terminal view is currently using the Metal GPU renderer.
    ///
    /// Returns `true` after a successful call to ``setUseMetal(_:)`` with
    /// `true`, and `false` otherwise.
    public var isUsingMetalRenderer: Bool {
        return useMetalRenderer
    }
#endif

    var cellDimension: CellDimension!
    var caretView: CaretView!
    public var terminal: Terminal!
    private var progressBarView: TerminalProgressBarView?
    private var progressReportTimer: Timer?
    private var lastProgressValue: UInt8?

    var selection: SelectionService!
    private var scroller: NSScroller!
    
    // Attribute dictionary, maps a console attribute (color, flags) to the corresponding dictionary
    // of attributes for an NSAttributedString
    var attributes: [Attribute: [NSAttributedString.Key:Any]] = [:]
    var urlAttributes: [Attribute: [NSAttributedString.Key:Any]] = [:]
    
    
    // Cache for the colors in the 0..255 range
    var colors: [NSColor?] = Array(repeating: nil, count: 256)
    var trueColors: [Attribute.Color:NSColor] = [:]
    var transparent = TTColor.transparent ()
    var isBigSur = true
    
    /// This flag is automatically set to true after the initializer is called, if running on a system older than BigSur.
    /// Starting with BigSur any screen updates will invoke the draw() method with the whole region, regardless
    /// of how much changed.   Setting this to true, will disable this OS behavior, setting it to false, will keep
    /// the original BigSur behavior to redraw the whole region.
    ///
    /// For more details on this see:
    /// https://gist.github.com/lukaskubanek/9a61ac71dc0db8bb04db2028f2635779
    /// https://developer.apple.com/forums/thread/663256?answerId=646653022#646653022
    public var disableFullRedrawOnAnyChanges = false
    var fontSet: FontSet

    /// Vertical cell spacing; the grid and PTY dimensions use this same metric.
    public var lineHeightMultiplier: CGFloat = 1 {
        didSet {
            if !lineHeightMultiplier.isFinite || !(1...1.5).contains(lineHeightMultiplier) { lineHeightMultiplier = oldValue; return }
            if lineHeightMultiplier != oldValue { resetFont() }
        }
    }

    /// Enables contextual programming font ligatures (`calt` / `liga`, e.g. `->`, `=>`, `!==`, `===`, `::`, `>=`)
    /// across both CoreGraphics and Metal while preserving per-cell selection and cursor un-ligation.
    public var fontLigaturesEnabled: Bool = false {
        didSet {
            guard fontLigaturesEnabled != oldValue else { return }
            attributes.removeAll(keepingCapacity: true)
            urlAttributes.removeAll(keepingCapacity: true)
            rowRenderCache.removeAll(keepingCapacity: true)
            #if canImport(MetalKit)
            if metalView != nil {
                metalRenderer?.invalidateRowCaches()
                markMetalDirtyRange(nil)
                requestMetalDisplay()
                return
            }
            #endif
            setNeedsDisplay(bounds)
        }
    }
    public var rowHeight: CGFloat { cellDimension.height }
    public var subRowPixelOffset: CGFloat = 0
    public var scrollbackDistance: Int {
        terminal.isDisplayBufferAlternate ? 0 : max(0, terminal.displayBuffer.yBase - terminal.displayBuffer.yDisp)
    }
    public var isAlternateScreen: Bool { terminal.isDisplayBufferAlternate }
    public var hasSelection: Bool { selection.active }

    /// Smoothly scrolls the terminal viewport pixel-by-pixel using continuous sub-row offsets in `[0, cellHeight)`.
    public func smoothScroll(pixelDeltaY: CGFloat, began: Bool = false, ended: Bool = false) {
        guard cellDimension != nil,
              cellDimension.height > 0,
              terminal != nil,
              !terminal.isDisplayBufferAlternate,
              canScroll else {
            if subRowPixelOffset != 0 {
                subRowPixelOffset = 0
                updateCursorPosition()
                #if canImport(MetalKit)
                if metalView != nil {
                    markMetalDirtyRange(nil)
                    requestMetalDisplay()
                } else {
                    setNeedsDisplay(bounds)
                }
                #else
                setNeedsDisplay(bounds)
                #endif
            }
            return
        }

        if pixelDeltaY == 0 && !began && !ended {
            return
        }

        let H = cellDimension.height
        let displayBuffer = terminal.displayBuffer
        let maxYDisp = max(0, displayBuffer.yBase)
        let maxTotalPx = CGFloat(maxYDisp) * H
        let currentTotalPx = CGFloat(displayBuffer.yDisp) * H + subRowPixelOffset
        let nextTotalPx = min(maxTotalPx, max(0, currentTotalPx - pixelDeltaY))

        var newYDisp = min(maxYDisp, max(0, Int(floor(nextTotalPx / H))))
        var newFrac: CGFloat = (newYDisp >= maxYDisp) ? 0 : max(0, nextTotalPx - CGFloat(newYDisp) * H)
        if newFrac >= H - 1e-4 {
            if newYDisp < maxYDisp {
                newYDisp += 1
            }
            newFrac = 0
        } else if newFrac < 1e-4 {
            newFrac = 0
        }

        let oldYDisp = displayBuffer.yDisp
        let oldFrac = subRowPixelOffset
        let atLiveBottom = newYDisp >= maxYDisp && newFrac <= 0.01
        guard newYDisp != oldYDisp || abs(newFrac - oldFrac) > 1e-4 || (atLiveBottom && terminal.isUserScrolling) else {
            if ended {
                accessibility.invalidate()
            }
            return
        }

        subRowPixelOffset = newFrac
        if atLiveBottom {
            terminal.scrollToBottom()
        } else {
            terminal.setViewYDisp(newYDisp)
            terminal.userScrolling = (newYDisp < displayBuffer.yBase) || (newFrac > 0.01)
        }
        terminal.clearUpdateRange()

        displayScheduler.cancelPendingWork(clearEraseGuard: true)

        if newYDisp != oldYDisp && newYDisp + displayBuffer.rows > displayBuffer.yBase {
            captureCommittedViewport()
        }

        updateCursorPosition()
        #if canImport(MetalKit)
        if metalView != nil {
            if !displayBuffer.lines.isEmpty {
                let maxRow = max(0, displayBuffer.lines.count - 1)
                let start = max(0, min(newYDisp, maxRow))
                let end = max(start, min(newYDisp + displayBuffer.rows, maxRow))
                markMetalDirtyRange(start...end)
            }
            requestMetalDisplay()
        } else {
            setNeedsDisplay(bounds)
        }
        #else
        setNeedsDisplay(bounds)
        #endif

        updateScroller()
        terminalDelegate?.scrolled(source: self, position: scrollPosition)
        if ended {
            accessibility.invalidate()
        }
    }

    /// The font to use to render the terminal
    public var font: NSFont {
        get {
            return fontSet.normal
        }
        set {
            fontSet = FontSet (font: newValue)
            resetFont()
            selectNone()
        }
    }
    
    public init(frame: CGRect, font: NSFont?) {
        self.fontSet = FontSet (font: font ?? FontSet.defaultFont)

        super.init (frame: frame)
        setup()
    }
    
    public override init (frame: CGRect)
    {
        self.fontSet = FontSet (font: FontSet.defaultFont)
        super.init (frame: frame)
        setup()
    }
    
    public required init? (coder: NSCoder)
    {
        self.fontSet = FontSet (font: FontSet.defaultFont)
        super.init (coder: coder)
        setup()
    }
    
    private func setup()
    {
        wantsLayer = true
        layerContentsPlacement = .topLeft
        layerContentsRedrawPolicy = .duringViewResize
        self.layer?.isOpaque = !clearsDefaultBackground
        self.layer?.actions = [
            "bounds": NSNull(),
            "position": NSNull(),
            "contents": NSNull(),
            "backgroundColor": NSNull(),
            "sublayers": NSNull(),
            "contentsScale": NSNull()
        ]
        isBigSur = ProcessInfo.processInfo.isOperatingSystemAtLeast(OperatingSystemVersion(majorVersion: 11, minorVersion: 0, patchVersion: 0))
        if isBigSur {
            disableFullRedrawOnAnyChanges = true
        }
        if #available(macOS 14, *) {
            self.clipsToBounds = true
        }
        setupScroller()
        setupOptions()
        setupProgressBar()
        setupFocusNotification()
    }

#if canImport(MetalKit)
    /// Enables or disables GPU-accelerated rendering via Metal.
    ///
    /// When enabled, the terminal view replaces its CoreGraphics rendering
    /// path with a Metal-based renderer that rasterizes glyphs into a
    /// texture atlas and draws cells as GPU quads. This can significantly
    /// reduce CPU usage for large or rapidly-updating terminals.
    ///
    /// Metal rendering is **disabled by default**. Call this method after
    /// the view has been added to a window:
    ///
    /// ```swift
    /// try terminalView.setUseMetal(true)
    /// ```
    ///
    /// You can switch back to CoreGraphics at any time by passing `false`.
    ///
    /// - Parameter enabled: Pass `true` to activate Metal rendering, or
    ///   `false` to revert to CoreGraphics.
    /// - Throws: ``MetalError`` if the Metal device or pipeline cannot be
    ///   initialized (for example, on hardware without Metal support).
    public func setUseMetal(_ enabled: Bool) throws {
        if enabled == useMetalRenderer {
            return
        }
        if enabled {
            try updateMetalRenderer(enabled: true)
            useMetalRenderer = true
        } else {
            useMetalRenderer = false
            try updateMetalRenderer(enabled: false)
        }
    }

    private func resolvedMetalClearColor() -> MTLClearColor {
        MetalColorSpace.linearClearColor(from: _nativeBg, clearsDefaultBackground: clearsDefaultBackground)
    }

    func syncMetalViewAppearance() {
        guard let mtkView = metalView else { return }
        let isOpaqueSurface = !clearsDefaultBackground
        syncMetalPresentationMode()
        mtkView.clearColor = resolvedMetalClearColor()
        mtkView.layer?.isOpaque = isOpaqueSurface
        mtkView.layer?.backgroundColor = isOpaqueSurface ? (_nativeBg?.cgColor ?? NSColor.black.cgColor) : NSColor.clear.cgColor
        mtkView.layer?.contentsScale = backingScaleFactor()
        if let metalLayer = mtkView.layer as? CAMetalLayer {
            metalLayer.colorspace = CGColorSpace(name: CGColorSpace.sRGB)
        }
    }

    private func updateMetalRenderer(enabled: Bool) throws {
        if enabled {
            if metalView != nil {
                syncMetalViewAppearance()
                return
            }
            guard let device = MTLCreateSystemDefaultDevice() else {
                throw MetalError.deviceUnavailable
            }
            let mtkView = MTKView(frame: bounds, device: device)
            mtkView.wantsLayer = true
            mtkView.autoResizeDrawable = false
            mtkView.presentsWithTransaction = isInteractiveLiveResizeActive
            mtkView.layerContentsPlacement = .topLeft
            mtkView.layerContentsRedrawPolicy = .duringViewResize
            mtkView.layer?.actions = [
                "bounds": NSNull(),
                "position": NSNull(),
                "contents": NSNull(),
                "backgroundColor": NSNull(),
                "sublayers": NSNull(),
                "contentsScale": NSNull()
            ]
            mtkView.autoresizingMask = [.width, .height]
            mtkView.isPaused = true
            mtkView.enableSetNeedsDisplay = true
            mtkView.framebufferOnly = true
            mtkView.colorPixelFormat = MetalPipelineSet.preferredColorPixelFormat
            if let metalLayer = mtkView.layer as? CAMetalLayer {
                metalLayer.colorspace = CGColorSpace(name: CGColorSpace.sRGB)
            }
            let renderer = try MetalTerminalRenderer(view: mtkView, terminalView: self)
            mtkView.delegate = renderer
            if let caretView = caretView {
                addSubview(mtkView, positioned: .below, relativeTo: caretView)
                caretView.disableAnimations()
                caretView.isHidden = true
            } else {
                addSubview(mtkView, positioned: .below, relativeTo: nil)
            }
            metalView = mtkView
            metalRenderer = renderer
            committedViewport = nil
            syncMetalViewAppearance()
            markMetalDirtyRange(nil)
            needsDisplay = false
            mtkView.setNeedsDisplay(mtkView.bounds)
        } else {
            metalRenderer?.tearDownDisplayLink()
            metalRenderer?.stopCursorBlinkTimer()
            metalView?.delegate = nil
            metalView?.removeFromSuperview()
            metalView = nil
            metalRenderer = nil
            captureCommittedViewport()
            updateCursorPosition()
            caretView?.updateCursorStyle()
            setNeedsDisplay(bounds)
        }
    }
#endif
    
    func startDisplayUpdates ()
    {
        // Not used on Mac
    }
    
    func suspendDisplayUpdates()
    {
        // Not used on Mac
    }
    
    deinit {
        removeWindowObservers()
        displayScheduler.tearDownDisplayLink()
        displayScheduler.cancelPendingWork(clearEraseGuard: true)
        progressReportTimer?.invalidate()
    }

    func setupFocusNotification() {
        rebindWindowObservers(to: window)
    }

    private func removeWindowObservers() {
        for observer in windowObservers {
            NotificationCenter.default.removeObserver(observer)
        }
        windowObservers.removeAll()
        observedWindow = nil
    }

    private func rebindWindowObservers(to targetWindow: NSWindow?) {
        if observedWindow === targetWindow && (!windowObservers.isEmpty || targetWindow == nil) {
            return
        }
        removeWindowObservers()
        guard let targetWindow else { return }
        observedWindow = targetWindow

        let nc = NotificationCenter.default
        let becomeKey = nc.addObserver(forName: NSWindow.didBecomeKeyNotification, object: targetWindow, queue: .main) { [weak self] _ in
            self?.handleWindowKeyStateChanged(isKey: true)
        }
        let resignKey = nc.addObserver(forName: NSWindow.didResignKeyNotification, object: targetWindow, queue: .main) { [weak self] _ in
            self?.handleWindowKeyStateChanged(isKey: false)
        }
        let occlusion = nc.addObserver(forName: NSWindow.didChangeOcclusionStateNotification, object: targetWindow, queue: .main) { [weak self] _ in
            guard let self, let win = self.window else { return }
            let isVisible = win.occlusionState.contains(.visible)
            self.handleWindowVisibilityChanged(isVisible: isVisible)
        }
        windowObservers = [becomeKey, resignKey, occlusion]
    }

    private func handleWindowKeyStateChanged(isKey: Bool) {
        if isKey {
            caretView?.updateCursorStyle()
            #if canImport(MetalKit)
            if useMetalRenderer {
                metalRenderer?.handleCursorStateChanged(resetBlink: hasFocus)
                if metalRenderer?.needsSurfaceRecovery == true {
                    refreshDisplayForSurfaceActivation(forceFullRedraw: true)
                } else {
                    queueMetalDisplay()
                }
            }
            #endif
        } else {
            caretView?.disableAnimations()
            caretView?.updateView()
            #if canImport(MetalKit)
            if useMetalRenderer {
                metalRenderer?.handleCursorStateChanged(resetBlink: false)
                queueMetalDisplay()
            }
            #endif
        }
    }

    private func handleWindowVisibilityChanged(isVisible: Bool) {
        if isVisible {
            #if canImport(MetalKit)
            if useMetalRenderer {
                metalRenderer?.handleWindowVisibilityChanged(isVisible: true)
                let needsRecovery = metalRenderer?.needsSurfaceRecovery ?? false
                refreshDisplayForSurfaceActivation(forceFullRedraw: needsRecovery)
            } else {
                caretView?.updateCursorStyle()
            }
            #else
            caretView?.updateCursorStyle()
            #endif
        } else {
            caretView?.disableAnimations()
            #if canImport(MetalKit)
            if useMetalRenderer {
                metalRenderer?.handleWindowVisibilityChanged(isVisible: false)
            }
            #endif
        }
    }

    func syncBackingScaleIfNeeded() {
        let newScale = backingScaleFactor()
        guard newScale > 0 else { return }
        if lastBackingScaleFactor == 0 {
            lastBackingScaleFactor = newScale
            layer?.contentsScale = newScale
            caretView?.layer?.contentsScale = newScale
            return
        }
        guard abs(newScale - lastBackingScaleFactor) > 0.001 else { return }
        lastBackingScaleFactor = newScale
        layer?.contentsScale = newScale
        caretView?.layer?.contentsScale = newScale
        rowRenderCache.removeAll(keepingCapacity: true)
        if cellDimension != nil {
            cellDimension = computeFontDimensions()
            _ = processSizeChange(newSize: bounds.size)
            updateCaretView()
            updateCursorPosition()
        }
        #if canImport(MetalKit)
        if useMetalRenderer {
            metalRenderer?.handleBackingPropertiesChanged()
            markMetalDirtyRange(nil)
            requestMetalDisplay()
        } else {
            setNeedsDisplay(bounds)
        }
        #else
        setNeedsDisplay(bounds)
        #endif
    }

    open override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        rebindWindowObservers(to: window)
        if let window {
            syncBackingScaleIfNeeded()
            let isVisible = window.occlusionState.contains(.visible)
            handleWindowVisibilityChanged(isVisible: isVisible)
        } else {
            caretView?.disableAnimations()
            #if canImport(MetalKit)
            if useMetalRenderer {
                metalRenderer?.handleWindowVisibilityChanged(isVisible: false)
            }
            #endif
        }
    }

    open override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        syncBackingScaleIfNeeded()
    }

    private func setupProgressBar() {
        let bar = TerminalProgressBarView(frame: .zero)
        bar.isHidden = true
        if let scroller {
            addSubview(bar, positioned: .above, relativeTo: scroller)
        } else {
            addSubview(bar)
        }
        progressBarView = bar
        updateProgressBarFrame()
    }

    private func updateProgressBarFrame() {
        guard let progressBarView else { return }
        let height: CGFloat = 2
        progressBarView.frame = CGRect(x: 0, y: bounds.height - height, width: bounds.width, height: height)
    }

    private func resolveProgress(for report: Terminal.ProgressReport) -> UInt8? {
        switch report.state {
        case .remove:
            return nil
        case .set:
            return report.progress ?? 0
        case .error:
            return report.progress ?? lastProgressValue
        case .indeterminate:
            return nil
        case .pause:
            return report.progress ?? lastProgressValue ?? 100
        }
    }

    private func resetProgressReportTimer() {
        progressReportTimer?.invalidate()
        progressReportTimer = Timer.scheduledTimer(withTimeInterval: 15.0, repeats: false) { [weak self] _ in
            self?.clearProgressReport()
        }
    }

    private func clearProgressReport() {
        progressReportTimer?.invalidate()
        progressReportTimer = nil
        lastProgressValue = nil
        progressBarView?.apply(state: .remove, progress: nil)
    }

    private func handleProgressReport(_ report: Terminal.ProgressReport) {
        if report.state == .remove {
            clearProgressReport()
            return
        }

        let resolvedProgress = resolveProgress(for: report)
        if let resolvedProgress {
            lastProgressValue = resolvedProgress
        }
        progressBarView?.apply(state: report.state, progress: resolvedProgress)
        resetProgressReportTimer()
    }
    
    func setupOptions ()
    {
        setupOptions (width: getEffectiveWidth (size: bounds.size), height: bounds.height)
        layer?.isOpaque = !clearsDefaultBackground
        layer?.backgroundColor = clearsDefaultBackground ? NSColor.clear.cgColor : nativeBackgroundColor.cgColor
        #if canImport(MetalKit)
        syncMetalViewAppearance()
        #endif
    }

    /// This controls whether the backspace should send ^? or ^H, the default is ^?
    public var backspaceSendsControlH: Bool = false
    
    var _nativeFg, _nativeBg: TTColor!
    var settingFg = false, settingBg = false
    /**
     * This will set the native foreground color to the specified native color (UIColor or NSColor)
     * and will have this reflected into the underlying's terminal `foregroundColor` and
     * `backgroundColor`
     */
    public var nativeForegroundColor: NSColor {
        get { _nativeFg }
        set {
            if settingFg { return }
            settingFg = true
            _nativeFg = newValue
            terminal.foregroundColor = nativeForegroundColor.getTerminalColor ()
            rowRenderCache.removeAll(keepingCapacity: true)
            renderPaletteVersion &+= 1
            settingFg = false
        }
    }

    /**
     * This will set the native foreground color to the specified native color (UIColor or NSColor)
     * and will have this reflected into the underlying's terminal `foregroundColor` and
     * `backgroundColor`
     */
    public var nativeBackgroundColor: NSColor {
        get { _nativeBg }
        set {
            if settingBg { return }
            settingBg = true
            _nativeBg = newValue
            terminal.backgroundColor = nativeBackgroundColor.getTerminalColor ()
            layer?.isOpaque = !clearsDefaultBackground
            if clearsDefaultBackground {
                layer?.backgroundColor = NSColor.clear.cgColor
            } else {
                layer?.backgroundColor = nativeBackgroundColor.cgColor
            }
            #if canImport(MetalKit)
            syncMetalViewAppearance()
            #endif
            rowRenderCache.removeAll(keepingCapacity: true)
            renderPaletteVersion &+= 1
            settingBg = false
        }
    }

    /// When true, un-inverted default cell backgrounds render transparent so window vibrance shows through,
    /// while `nativeBackgroundColor` remains an opaque semantic surface color for inverse video, dim blending, and previews.
    public var clearsDefaultBackground: Bool = false {
        didSet {
            layer?.isOpaque = !clearsDefaultBackground
            if clearsDefaultBackground {
                layer?.backgroundColor = NSColor.clear.cgColor
                disableFullRedrawOnAnyChanges = false
                if layer?.contentsFormat == .RGBA8Uint {
                    layer?.contentsFormat = .automatic
                }
            } else if let bg = _nativeBg {
                layer?.backgroundColor = bg.cgColor
            }
            #if canImport(MetalKit)
            syncMetalViewAppearance()
            #endif
            colorsChanged()
        }
    }
    
    /// Controls weather to use high ansi colors, if false terminal will use bold text instead of high ansi colors
    public var useBrightColors: Bool = true

    /// When true, block element (U+2580-U+259F) and box drawing (U+2500-U+257F) characters use custom rendering.
    public var customBlockGlyphs: Bool = true {
        didSet {
            renderPaletteVersion &+= 1
            terminal.updateFullScreen()
            queuePendingDisplay()
        }
    }

    /// When true, custom block/box glyphs use anti-aliasing instead of pixel-aligned edges.
    public var antiAliasCustomBlockGlyphs: Bool = false {
        didSet {
            renderPaletteVersion &+= 1
            terminal.updateFullScreen()
            queuePendingDisplay()
        }
    }
    
    /// Controls the color for the caret
    public var caretColor: NSColor {
        get { caretView.caretColor }
        set {
            caretView.caretColor = newValue
            #if canImport(MetalKit)
            if useMetalRenderer {
                queueMetalDisplay()
            }
            #endif
        }
    }

    /// Controls the color for the text in the caret when using a block cursor, if not set
    /// the cursor will render with the foreground color
    public var caretTextColor: NSColor? {
        get { caretView.caretTextColor }
        set {
            caretView.caretTextColor = newValue
            #if canImport(MetalKit)
            if useMetalRenderer {
                queueMetalDisplay()
            }
            #endif
        }
    }

    var _selectedTextBackgroundColor = NSColor.selectedTextBackgroundColor
    /// The color used to render the selection
    public var selectedTextBackgroundColor: NSColor {
        get {
            return _selectedTextBackgroundColor
        }
        set {
            _selectedTextBackgroundColor = newValue
            rowRenderCache.removeAll(keepingCapacity: true)
            renderPaletteVersion &+= 1
        }
    }

    func backingScaleFactor () -> CGFloat
    {
        window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 1
    }
    
    @objc
    func scrollerActivated ()
    {
        switch scroller.hitPart {
        case .decrementPage:
            pageUp()
            scroller.doubleValue =  scrollPosition
        case .incrementPage:
            pageDown()
            scroller.doubleValue =  scrollPosition
        case .knob:
            scroll(toPosition: scroller.doubleValue)
        case .knobSlot:
            print ("Scroller .knobSlot clicked")
        case .noPart:
            print ("Scroller .noPart clicked")
        case .decrementLine:
            print ("Scroller .decrementLine clicked")
        case .incrementLine:
            print ("Scroller .incrementLine clicked")
        default:
            print ("Scroller: New value introduced")
        }
    }

    public var scrollerStyle: NSScroller.Style = .legacy {
        didSet {
            guard scrollerStyle != oldValue else { return }
            setupScroller()
            scrollerWidthConstraint?.constant = scrollerWidth
            _ = processSizeChange(newSize: bounds.size)
        }
    }
    private var scrollerWidthConstraint: NSLayoutConstraint?

    func getScrollerFrame() -> CGRect {
        let scrollerWidth = NSScroller.scrollerWidth(for: .regular, scrollerStyle: scrollerStyle)
        return NSRect(x: bounds.maxX - scrollerWidth, y: 0, width: scrollerWidth, height: bounds.height)
    }

    func setupScroller()
    {
        if scroller == nil {
            scroller = NSScroller(frame: .zero)
            scroller.translatesAutoresizingMaskIntoConstraints = false
            addSubview(scroller)

            // Use Auto Layout to position the scroller. This ensures correct layout
            // whether the parent view uses frame-based or constraint-based layout.
            scrollerWidthConstraint = scroller.widthAnchor.constraint(equalToConstant: scrollerWidth)
            NSLayoutConstraint.activate([
                scroller.trailingAnchor.constraint(equalTo: trailingAnchor),
                scroller.topAnchor.constraint(equalTo: topAnchor),
                scroller.bottomAnchor.constraint(equalTo: bottomAnchor),
                scrollerWidthConstraint!
            ])
        }
        scroller.scrollerStyle = scrollerStyle
        scroller.knobProportion = 0.1
        scroller.isEnabled = false
        if let progressBarView {
            addSubview(progressBarView, positioned: .above, relativeTo: scroller)
        }
        scroller.action = #selector(scrollerActivated)
        scroller.target = self
    }

    func updateScrollerFrame() {
        // Scroller position is managed by Auto Layout constraints
    }

    /// This method sents the `nativeForegroundColor` and `nativeBackgroundColor`
    /// to match macOS default colors for text and its background.
    public func configureNativeColors ()
    {
        self.nativeForegroundColor = NSColor.textColor
        self.nativeBackgroundColor = NSColor.textBackgroundColor
    }
    
    open func bufferActivated(source: Terminal) {
        subRowPixelOffset = 0
        committedViewport = nil
        updateCursorPosition()
        updateScroller ()
        #if canImport(MetalKit)
        if useMetalRenderer {
            markMetalDirtyRange(nil)
        }
        #endif
    }

    open func synchronizedOutputChanged(source: Terminal, active: Bool) {
        displayScheduler.onSynchronizedOutputChanged(active: active)
        if active { TerminalViewDeadline.arm(source); return }
        updateScroller()
        if !isFeeding {
            queuePendingDisplay()
        }
    }
    
    open func send(source: Terminal, data: ArraySlice<UInt8>) {
        terminalDelegate?.send (source: self, data: data)
    }
        
    private var scrollerWidth: CGFloat {
        NSScroller.scrollerWidth(for: .regular, scrollerStyle: scrollerStyle)
    }

    /**
     * Given the current set of columns and rows returns a frame that would host this control.
     */
    open func getOptimalFrameSize () -> NSRect
    {
        return NSRect (x: 0, y: 0, width: cellDimension.width * CGFloat(terminal.cols) + scrollerWidth, height: cellDimension.height * CGFloat(terminal.rows))
    }

    func getEffectiveWidth (size: CGSize) -> CGFloat
    {
        return (size.width - scrollerWidth)
    }
    
    open func scrolled(source terminal: Terminal, yDisp: Int) {
        //selectionView.notifyScrolled(source: terminal)
        if !terminal.userScrolling && terminal.displayBuffer.yDisp == terminal.displayBuffer.yBase {
            subRowPixelOffset = 0
        }
        updateScroller()
        terminalDelegate?.scrolled(source: self, position: scrollPosition)
    }
    
    open func linefeed(source: Terminal) {
        // Preserve manual selection while output is streaming (including Option-drag selection inside TUIs).
    }
    
    /// This vaiable controls whether mouse events are sent to the application running under the
    /// terminal if it has requested the data.   This poses a problem for selection, so users
    /// need a way of toggling this behavior.
    public var allowMouseReporting: Bool = true

    /// Controls how link tracking resolves hovered links:
    /// `.explicit` = OSC 8 only, `.implicit` = explicit + implicit fallback, `.none` = off.
    public var linkReporting: LinkReporting = .implicit

    /// Controls link highlighting and link activation behavior.
    public var linkHighlightMode: LinkHighlightMode = .hoverWithModifier {
        didSet {
            linkHighlightRange = nil
            renderPaletteVersion &+= 1
            updateLinkHighlightTracking()
            terminal.updateFullScreen()
            queuePendingDisplay()
        }
    }

    var linkHighlightRange: [Terminal.LinkMatch.RowRange]?

    /**
     * If set to true, this will call the TerminalViewDelegate's rangeChanged method
     * when there are changes that are being performed on the UI
     */
    public var notifyUpdateChanges = false

    func updateDebugDisplay()
    {
        debug?.update()
    }
    
    func updateScroller () {
        guard let scroller else { return }
        let enabled = canScroll
        if scroller.isEnabled != enabled {
            scroller.isEnabled = enabled
        }
        if scrollerStyle == .overlay {
            let hidden = !enabled
            if scroller.isHidden != hidden {
                scroller.isHidden = hidden
            }
        }
        let newPosition = scrollPosition
        if abs(scroller.doubleValue - newPosition) > 0.0005 {
            scroller.doubleValue = newPosition
        }
        let newThumb = scrollThumbsize
        if abs(scroller.knobProportion - newThumb) > 0.0005 {
            scroller.knobProportion = newThumb
        }
        if let search, !search.activeTerm.isEmpty {
            updateSearchTickBar(snapshot: search.currentSnapshot)
        }
    }
    
    var userScrolling = false

    override open func viewWillDraw() {
        // Starting with BigSur, it looks like even sending one pixel to be redrawn will trigger
        // a call to draw() for the whole surface
        if disableFullRedrawOnAnyChanges && !clearsDefaultBackground {
            if self.layer?.contentsFormat != .RGBA8Uint {
                self.layer?.contentsFormat = .RGBA8Uint
            }
        } else if self.layer?.contentsFormat == .RGBA8Uint {
            self.layer?.contentsFormat = .automatic
        }
    }

    open override func viewWillStartLiveResize() {
        isViewInLiveResize = true
        super.viewWillStartLiveResize()
        #if canImport(MetalKit)
        syncMetalPresentationMode()
        #endif
    }

    open override func viewDidEndLiveResize() {
        isViewInLiveResize = false
        super.viewDidEndLiveResize()
        #if canImport(MetalKit)
        syncMetalPresentationMode()
        #endif
    }
    #if false
    override open func setNeedsDisplay(_ invalidRect: NSRect) {
        print ("setNeeds: \(invalidRect)")
        super.setNeedsDisplay(invalidRect)
    }
    #endif
    
    func getCurrentGraphicsContext () -> CGContext?
    {
        NSGraphicsContext.current?.cgContext
    }
    
    override open func draw (_ dirtyRect: NSRect) {
        guard let currentContext = getCurrentGraphicsContext() else {
            return
        }
        currentContext.saveGState()
        currentContext.clip(to: dirtyRect)
        if clearsDefaultBackground {
            currentContext.clear(dirtyRect)
        } else if let bg = _nativeBg {
            currentContext.setFillColor(bg.cgColor)
            currentContext.fill(dirtyRect)
        }
#if canImport(MetalKit)
        if metalView != nil {
            currentContext.restoreGState()
            return
        }
#endif
        drawTerminalContents (dirtyRect: dirtyRect, context: currentContext, bufferOffset: terminal.displayBuffer.yDisp)
        drawMarkedTextOverlay(in: currentContext)
        currentContext.restoreGState()
    }
    
    public override func cursorUpdate(with event: NSEvent)
    {
        NSCursor.iBeam.set ()
    }
    
    func makeFirstResponder ()
    {
        window?.makeFirstResponder (self)
    }

    open override func setFrameSize(_ newSize: NSSize) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }

        subRowPixelOffset = 0
        displayScheduler.cancelPendingWork(clearEraseGuard: true)

        super.setFrameSize(newSize)
        updateScrollerFrame()
        updateProgressBarFrame()
        guard cellDimension != nil else { return }
        _ = processSizeChange(newSize: bounds.size)
#if canImport(MetalKit)
        if useMetalRenderer {
            syncMetalPresentationMode()
            if let mtkView = metalView {
                mtkView.frame = bounds
            }
            markMetalDirtyRange(nil)
            requestMetalDisplay()
        } else {
            setNeedsDisplay(bounds)
        }
#else
        setNeedsDisplay(bounds)
#endif
        updateCursorPosition()
    }

    public override func resizeSubviews(withOldSize oldSize: NSSize) {
        super.resizeSubviews(withOldSize: oldSize)
        updateScroller()
        updateProgressBarFrame()
    }
    
    private var _hasFocus = false
    open var hasFocus : Bool {
        get {
            //print ("hasFocus: \(_hasFocus) window=\(window?.isKeyWindow)")
            return _hasFocus && (window?.isKeyWindow ?? true)
        }
        set {
            let changed = _hasFocus != newValue
            _hasFocus = newValue
            caretView.focused = newValue
            #if canImport(MetalKit)
            if changed && useMetalRenderer {
                metalRenderer?.handleCursorStateChanged(resetBlink: newValue)
                queueMetalDisplay()
            }
            #endif
        }
    }

    //
    // NSTextInputClient protocol implementation
    //
    open override func becomeFirstResponder() -> Bool {
        let response = super.becomeFirstResponder()
        if response {
            hasFocus = true
            caretView.updateCursorStyle()
            caretView.resetBlinkPhase()
            terminal.setTerminalFocus(true)
            #if canImport(MetalKit)
            if useMetalRenderer {
                metalRenderer?.handleCursorStateChanged(resetBlink: true)
                queueMetalDisplay()
            }
            #endif
        }
        return response
    }
    
    public override func resignFirstResponder() -> Bool {
        let response = super.resignFirstResponder()
        if response {
            caretView.disableAnimations()
            hasFocus = false
            terminal.setTerminalFocus(false)
            #if canImport(MetalKit)
            if useMetalRenderer {
                metalRenderer?.handleCursorStateChanged(resetBlink: false)
                queueMetalDisplay()
            }
            #endif
        }
        return response
    }
    
    public override var acceptsFirstResponder: Bool {
        get {
            return true
        }
    }

    public override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        true
    }

    @objc(_wantsKeyDownForEvent:)
    public func _wantsKeyDownForEvent(_ event: NSEvent) -> Bool {
        true
    }
    
    // Tracking object, maintained by `startTracking` and `deregisterTrackingInterest`
    var tracking: NSTrackingArea? = nil
    
    // Turns on AppKit mouse event tracking - used both by the url highlighter and the mouse move,
    // when the client application has set MouseMove.anyEvent
    //
    // Can be invoked multiple times, use the "deregisterTrackingInterest" method to turn it off
    // which will take into account both the url highlighter state (which is bound to the command
    // key being pressed) and the client requirements
    func startTracking ()
    {
        if tracking == nil {
            tracking = NSTrackingArea (rect: frame, options: [.activeAlways, .mouseMoved, .mouseEnteredAndExited], owner: self, userInfo: [:])
            addTrackingArea(tracking!)
        }
    }
    
    func shouldTrackMouse () -> Bool
    {
        if terminal.mouseMode == .anyEvent {
            return true
        }
        if commandActive {
            return true
        }
        if linkHighlightMode == .hover {
            return true
        }
        if linkHighlightMode == .hoverWithModifier && commandActive {
            return true
        }
        return false
    }

    // Can be invoked by both the keyboard handler monitoring the command key, and the
    // mouse tracking system, only when both are off, this is turned off.
    func deregisterTrackingInterest ()
    {
        if !shouldTrackMouse() {
            if tracking != nil {
                removeTrackingArea(tracking!)
                tracking = nil
            }
        }
    }

    func updateLinkHighlightTracking ()
    {
        if shouldTrackMouse() {
            startTracking()
        } else {
            deregisterTrackingInterest()
        }
    }
    
    func turnOffUrlPreview ()
    {
        if commandActive {
            deregisterTrackingInterest()
            removePreviewUrl()
            commandActive = false
            lastReportedLink = nil
            if linkHighlightMode == .hoverWithModifier {
                let oldRange = linkHighlightRange
                linkHighlightRange = nil
                invalidateLinkHighlight(oldRange: oldRange, newRange: nil)
                queuePendingDisplay()
            }
            if linkHighlightMode == .alwaysWithModifier {
                terminal.updateFullScreen()
                queuePendingDisplay()
            }
        }
    }
    
    // If true, the Command key has been pressed
    var commandActive = false
    
    // We monitor the flags changed to enable URL previews on mouse-hover like iTerm
    // when the Command key is pressed.
    
    public override func flagsChanged(with event: NSEvent) {
        if event.modifierFlags.contains(.command){
            commandActive = true
            startTracking()

            if let hit = currentMouseHit() {
                if let payload = payloadString(at: hit) {
                    previewUrl(payload: payload)
                }
                reportLink(at: hit)
                updateHoverLink(at: hit)
            } else if let payload = getPayload(for: event) as? String {
                previewUrl (payload: payload)
            }
            if linkHighlightMode == .alwaysWithModifier {
                terminal.updateFullScreen()
                queuePendingDisplay()
            }
        } else {
            turnOffUrlPreview ()
        }
        if terminal.keyboardEnhancementFlags.contains(.reportAllKeys),
           !kittyIsComposing,
           let modifierKey = kittyModifierKey(from: event.keyCode),
           let modifierFlag = modifierFlag(for: modifierKey) {
            let isDown = event.modifierFlags.contains(modifierFlag)
            let eventType: KittyKeyboardEventType = isDown ? .press : .release
            if eventType == .release && !terminal.keyboardEnhancementFlags.contains(.reportEvents) {
                super.flagsChanged(with: event)
                return
            }
            let modifiers = kittyModifiers(from: event, includeOption: true)
            let kittyEvent = KittyKeyEvent(key: .functional(modifierKey),
                                           modifiers: modifiers,
                                           eventType: eventType,
                                           text: nil,
                                           shiftedKey: nil,
                                           baseLayoutKey: nil,
                                           composing: kittyIsComposing)
            _ = sendKittyEvent(kittyEvent)
        }
        super.flagsChanged(with: event)
    }
    
    open override func mouseExited(with event: NSEvent) {
        turnOffUrlPreview()
        if linkHighlightMode == .hover || linkHighlightMode == .hoverWithModifier {
            let oldRange = linkHighlightRange
            linkHighlightRange = nil
            invalidateLinkHighlight(oldRange: oldRange, newRange: nil)
            queuePendingDisplay()
        }
        super.mouseExited(with: event)
    }
    
    /// If set to true, the terminal treats the "Option" key as the Meta key in old terminals,
    /// which has the effect of sending the ESC character before the character that was
    /// entered.  Applications use this to provide bindings for Alt-keys, or in Emacs terms
    /// the Meta key (M-x stands for Meta-x, or pressing the option key and x).
    ///
    /// If this is set to `false`, then the key is passed to the OS, which produces the
    /// OS specific feature.
    public var optionAsMetaKey: Bool = true

    private struct PendingKittyKeyEvent {
        let event: NSEvent
        let eventType: KittyKeyboardEventType
    }

    private var pendingKittyKeyEvent: PendingKittyKeyEvent?
    private var kittyIsComposing = false
    private var markedTextStorage: NSAttributedString?
    private var markedSelectedRange: NSRange = NSRange(location: NSNotFound, length: 0)

    var markedTextString: String? {
        guard let marked = markedTextStorage, marked.length > 0 else { return nil }
        return marked.string
    }

    private func drawMarkedTextOverlay(in context: CGContext) {
        guard let marked = markedTextStorage, marked.length > 0, let caretView else { return }
        let text = marked.string
        guard !text.isEmpty else { return }
        let attrs: [NSAttributedString.Key: Any] = [
            .font: fontSet.normal,
            .foregroundColor: nativeForegroundColor,
            .ligature: 0
        ]
        let attrStr = NSAttributedString(string: text, attributes: attrs)
        let ctLine = CTLineCreateWithAttributedString(attrStr)
        let textWidth = ceil(CGFloat(CTLineGetTypographicBounds(ctLine, nil, nil, nil)))
        let padX: CGFloat = 2
        let pillWidth = max(cellDimension.width, textWidth + padX * 2)
        let originX = min(max(0, caretView.frame.origin.x), max(0, bounds.width - pillWidth))
        let originY = caretView.frame.origin.y
        let pillRect = CGRect(x: originX, y: originY, width: pillWidth, height: cellDimension.height)

        context.saveGState()
        context.setFillColor(nativeBackgroundColor.withAlphaComponent(0.96).cgColor)
        context.fill(pillRect)
        let underlineRect = CGRect(x: originX, y: originY, width: pillWidth, height: max(1.5, fontSet.underlineThickness()))
        context.setFillColor(caretColor.cgColor)
        context.fill(underlineRect)

        let descent = CTFontGetDescent(fontSet.normal)
        let leading = CTFontGetLeading(fontSet.normal)
        let yOffset = ceil(descent + leading)
        context.textMatrix = .identity
        context.textPosition = CGPoint(x: originX + padX, y: originY + yOffset)
        CTLineDraw(ctLine, context)
        context.restoreGState()
    }
    
    //
    // We capture a handful of keydown events and pre-process those, and then let
    // interpretKeyEvents do the rest of the work, that includes text-insertion, and
    // keybinding mapping.
    //
    // That is why we do not handle things like the return key here, instead those are
    // handled by doCommand below.
    //
    // This currently handles the function keys here, but probably should be done in
    // doCommand/noop: - but more research needs to take place to figure out the priority
    // of those keys.
    //
    open override func keyDown(with event: NSEvent) {
        let eventFlags = event.modifierFlags
        if !eventFlags.contains(.command) {
            selection.active = false
        }

        // While macOS Chinese/CJK IME has active uncommitted marked text, route all keys
        // directly through `interpretKeyEvents` so Arrow/Backspace/Enter/Escape control the
        // IME candidate window rather than sending raw Kitty/VT keys to the remote CLI.
        if hasMarkedText() {
            pendingKittyKeyEvent = nil
            interpretKeyEvents([event])
            return
        }

        if !terminal.keyboardEnhancementFlags.isEmpty {
            pendingKittyKeyEvent = nil
            if eventFlags.contains([.option, .command]), event.charactersIgnoringModifiers == "o" {
                optionAsMetaKey.toggle()
                return
            }

            let wantsEvents = terminal.keyboardEnhancementFlags.contains(.reportEvents)
            let wantsAllKeys = terminal.keyboardEnhancementFlags.contains(.reportAllKeys)
            let repeatEventType: KittyKeyboardEventType = (event.isARepeat && wantsEvents) ? .repeatPress : .press
            let textEventType: KittyKeyboardEventType = (event.isARepeat && wantsEvents && wantsAllKeys) ? .repeatPress : .press
            if let functionKey = kittyFunctionalKey(from: event) {
                let modifiers = kittyModifiers(from: event, includeOption: optionAsMetaKey)
                let isLegacyTextKey = (functionKey == .enter || functionKey == .tab || functionKey == .backspace)
                let funcEventType = (isLegacyTextKey && modifiers.isEmpty) ? textEventType : repeatEventType
                let kittyEvent = KittyKeyEvent(key: .functional(functionKey),
                                               modifiers: modifiers,
                                               eventType: funcEventType,
                                               text: kittyTextForFunctionalKey(functionKey, event: event),
                                               shiftedKey: nil,
                                               baseLayoutKey: nil,
                                               composing: kittyIsComposing)
                if sendKittyEvent(kittyEvent) {
                    return
                }
            }

            if eventFlags.contains(.control) || (optionAsMetaKey && eventFlags.contains(.option)) {
                if let kittyEvent = kittyTextEvent(from: event, eventType: repeatEventType),
                   sendKittyEvent(kittyEvent) {
                    return
                }
            }

            pendingKittyKeyEvent = PendingKittyKeyEvent(event: event, eventType: textEventType)
            interpretKeyEvents([event])
            return
        }
        
        let hasShift = eventFlags.contains(.shift)
        let hasCtrl = eventFlags.contains(.control)
        let hasMeta = optionAsMetaKey && eventFlags.contains(.option)
        let hasCmd = eventFlags.contains(.command)

        if !hasCmd {
            let modParam = 1 + (hasShift ? 1 : 0) + (hasMeta ? 2 : 0) + (hasCtrl ? 4 : 0)
            let functionKeyScalar = Self.specialFunctionKeyScalar(from: event)

            if hasShift && !hasCtrl && !hasMeta {
                if functionKeyScalar == NSPageUpFunctionKey {
                    if canScroll || (!terminal.isDisplayBufferAlternate && terminal.displayBuffer.hasScrollback) {
                        scrollUp(lines: max(1, terminal.rows - 1))
                    } else {
                        send(txt: "\u{1b}[5;2~")
                    }
                    return
                }
                if functionKeyScalar == NSPageDownFunctionKey {
                    if canScroll || (!terminal.isDisplayBufferAlternate && terminal.displayBuffer.hasScrollback) {
                        scrollDown(lines: max(1, terminal.rows - 1))
                    } else {
                        send(txt: "\u{1b}[6;2~")
                    }
                    return
                }
            }

            if modParam > 1, let functionKeyScalar,
               let modifiedSeq = Self.xtermModifiedFunctionSequence(scalar: functionKeyScalar, modParam: modParam) {
                send(txt: modifiedSeq)
                return
            }

            if event.keyCode == 48 && modParam > 1 {
                if terminal.modifyOtherKeys >= 2 || (terminal.modifyOtherKeys == 1 && (hasCtrl || hasMeta)) {
                    if hasShift && !hasCtrl && !hasMeta && terminal.modifyOtherKeys == 1 {
                        send(EscapeSequences.cmdBackTab)
                    } else {
                        send(txt: "\u{1b}[27;\(modParam);9~")
                    }
                    return
                }
                if hasShift {
                    if hasMeta {
                        send(EscapeSequences.cmdEsc + EscapeSequences.cmdBackTab)
                    } else {
                        send(EscapeSequences.cmdBackTab)
                    }
                    return
                }
                if hasMeta {
                    send(EscapeSequences.cmdEsc + EscapeSequences.cmdTab)
                    return
                }
                if hasCtrl {
                    send(EscapeSequences.cmdTab)
                    return
                }
            }

            if terminal.modifyOtherKeys > 0 && modParam > 1 {
                if event.keyCode == 36 || event.keyCode == 76 {
                    send(txt: "\u{1b}[27;\(modParam);13~")
                    return
                }
                if event.keyCode == 53 && (terminal.modifyOtherKeys >= 2 || hasShift || hasCtrl) {
                    send(txt: "\u{1b}[27;\(modParam);27~")
                    return
                }
                if event.keyCode == 51 && (terminal.modifyOtherKeys >= 2 || (hasShift && (hasCtrl || hasMeta))) {
                    send(txt: "\u{1b}[27;\(modParam);127~")
                    return
                }
                if terminal.modifyOtherKeys >= 2 && (hasCtrl || hasMeta) && hasShift,
                   let codepoint = modifyOtherKeysPrintableCodepoint(from: event, hasShift: hasShift) {
                    send(txt: "\u{1b}[27;\(modParam);\(codepoint)~")
                    return
                }
            }
        }

        // Handle Option-letter to send the ESC sequence plus the letter as expected by terminals
        if eventFlags.contains ([.option, .command]) {
            if event.charactersIgnoringModifiers == "o" {
                optionAsMetaKey.toggle()
            }
        } else if !hasCmd && optionAsMetaKey && eventFlags.contains (.option) {
            if let rawCharacter = event.charactersIgnoringModifiers, !rawCharacter.isEmpty {
                if let fs = rawCharacter.unicodeScalars.first {
                    switch Int (fs.value) {
                    case NSLeftArrowFunctionKey:
                        send (EscapeSequences.emacsBack)
                        return
                    case NSRightArrowFunctionKey:
                        send (EscapeSequences.emacsForward)
                        return
                    default: break
                    }
                    if rawCharacter.unicodeScalars.contains(where: { (0xF700...0xF8FF).contains($0.value) }) {
                        return
                    }
                }
                let metaText: String
                if hasShift, rawCharacter.count == 1,
                   let ascii = rawCharacter.utf8.first, ascii >= 0x61 && ascii <= 0x7A {
                    metaText = rawCharacter.uppercased()
                } else {
                    metaText = rawCharacter
                }
                if hasCtrl, let ctrlByte = applyControlToEventCharacters(metaText).first {
                    send (EscapeSequences.cmdEsc + [ctrlByte])
                    return
                }
                send (EscapeSequences.cmdEsc)
                send (txt: metaText)
            }
            return
        } else if !hasCmd && eventFlags.contains (.control) {
            // Sends the control sequence
            if event.keyCode == 51 {
                send ([backspaceSendsControlH ? 0x7f : 0x08])
                return
            }
            if let ch = event.charactersIgnoringModifiers {
                if let fs = ch.unicodeScalars.first {
                    switch Int (fs.value) {
                    case NSLeftArrowFunctionKey:
                        send (EscapeSequences.controlLeft)
                        return
                    case NSRightArrowFunctionKey:
                        send (EscapeSequences.controlRight)
                        return
                    default:
                        break
                    }
                    if ch.unicodeScalars.contains(where: { (0xF700...0xF8FF).contains($0.value) }) {
                        return
                    }
                }
                let ctrlBytes = applyControlToEventCharacters (ch)
                if !ctrlBytes.isEmpty {
                    send (ctrlBytes)
                }
                return
            }
        } else if !hasCmd && eventFlags.contains (.function) {
            if let str = event.charactersIgnoringModifiers {
                if let fs = str.unicodeScalars.first {
                    let c = Int (fs.value)
                    switch c {
                    case NSF1FunctionKey:
                        send (EscapeSequences.cmdF [0])
                    case NSF2FunctionKey:
                        send (EscapeSequences.cmdF [1])
                    case NSF3FunctionKey:
                        send (EscapeSequences.cmdF [2])
                    case NSF4FunctionKey:
                        send (EscapeSequences.cmdF [3])
                    case NSF5FunctionKey:
                        send (EscapeSequences.cmdF [4])
                    case NSF6FunctionKey:
                        send (EscapeSequences.cmdF [5])
                    case NSF7FunctionKey:
                        send (EscapeSequences.cmdF [6])
                    case NSF8FunctionKey:
                        send (EscapeSequences.cmdF [7])
                    case NSF9FunctionKey:
                        send (EscapeSequences.cmdF [8])
                    case NSF10FunctionKey:
                        send (EscapeSequences.cmdF [9])
                    case NSF11FunctionKey:
                        send (EscapeSequences.cmdF [10])
                    case NSF12FunctionKey:
                        send (EscapeSequences.cmdF [11])
                    case NSInsertFunctionKey, NSHelpFunctionKey:
                        send (EscapeSequences.cmdInsert)
                    case NSDeleteFunctionKey:
                        send (EscapeSequences.cmdDelKey)
                    case NSPageUpFunctionKey:
                        pageUp ()
                    case NSPageDownFunctionKey:
                        pageDown()
                    default:
                        interpretKeyEvents([event])
                    }
                }
            }
            return
        }
        
        interpretKeyEvents([event])
    }

    public override func keyUp(with event: NSEvent) {
        let flags = terminal.keyboardEnhancementFlags
        if flags.contains(.reportEvents) {
            let hasAltOrCtrl = event.modifierFlags.contains(.control) || (optionAsMetaKey && event.modifierFlags.contains(.option))
            let shouldHandle = flags.contains(.reportAllKeys) || hasAltOrCtrl || kittyFunctionalKey(from: event) != nil
            if shouldHandle, let kittyEvent = kittyKeyEvent(from: event, eventType: .release, text: nil) {
                if !flags.contains(.reportAllKeys),
                   case .unicode(let codepoint) = kittyEvent.key,
                   codepoint == 9 || codepoint == 13 || codepoint == 127 {
                    // Enter/Tab/Backspace only report release events in report-all-keys mode.
                } else {
                    _ = sendKittyEvent(kittyEvent)
                }
            }
        }
        super.keyUp(with: event)
    }
    
    public override func doCommand(by selector: Selector) {
        if !terminal.keyboardEnhancementFlags.isEmpty {
            let pending = pendingKittyKeyEvent
            pendingKittyKeyEvent = nil
            let fallbackEvent: NSEvent? = (NSApp?.currentEvent?.type == NSEvent.EventType.keyDown) ? NSApp?.currentEvent : nil
            let sourceEvent = pending?.event ?? fallbackEvent
            let resolvedModifiers = sourceEvent.map { kittyModifiers(from: $0, includeOption: optionAsMetaKey) } ?? []
            let resolvedEventType: KittyKeyboardEventType
            if let pending {
                resolvedEventType = pending.eventType
            } else if let sourceEvent, sourceEvent.isARepeat, terminal.keyboardEnhancementFlags.contains(.reportEvents) {
                resolvedEventType = .repeatPress
            } else {
                resolvedEventType = .press
            }
            switch selector {
            case #selector(insertNewline(_:)),
                 #selector(insertNewlineIgnoringFieldEditor(_:)),
                 #selector(insertLineBreak(_:)):
                if sendKittyFunctionalKey(.enter, modifiers: resolvedModifiers, eventType: resolvedEventType) { return }
            case #selector(cancelOperation(_:)):
                if sendKittyFunctionalKey(.escape, modifiers: resolvedModifiers, eventType: resolvedEventType) { return }
            case #selector(deleteBackward(_:)),
                 #selector(deleteBackwardByDecomposingPreviousCharacter(_:)):
                if sendKittyFunctionalKey(.backspace, modifiers: resolvedModifiers, eventType: resolvedEventType) { return }
            case #selector(deleteForward(_:)):
                if sendKittyFunctionalKey(.delete, modifiers: resolvedModifiers, eventType: resolvedEventType) { return }
            case #selector(moveUp(_:)):
                if sendKittyFunctionalKey(.up, modifiers: resolvedModifiers, eventType: resolvedEventType) { return }
            case #selector(moveUpAndModifySelection(_:)):
                if sendKittyFunctionalKey(.up, modifiers: resolvedModifiers.union([.shift]), eventType: resolvedEventType) { return }
            case #selector(moveDown(_:)):
                if sendKittyFunctionalKey(.down, modifiers: resolvedModifiers, eventType: resolvedEventType) { return }
            case #selector(moveDownAndModifySelection(_:)):
                if sendKittyFunctionalKey(.down, modifiers: resolvedModifiers.union([.shift]), eventType: resolvedEventType) { return }
            case #selector(moveLeft(_:)):
                if sendKittyFunctionalKey(.left, modifiers: resolvedModifiers, eventType: resolvedEventType) { return }
            case #selector(moveLeftAndModifySelection(_:)):
                if sendKittyFunctionalKey(.left, modifiers: resolvedModifiers.union([.shift]), eventType: resolvedEventType) { return }
            case #selector(moveRight(_:)):
                if sendKittyFunctionalKey(.right, modifiers: resolvedModifiers, eventType: resolvedEventType) { return }
            case #selector(moveRightAndModifySelection(_:)):
                if sendKittyFunctionalKey(.right, modifiers: resolvedModifiers.union([.shift]), eventType: resolvedEventType) { return }
            case #selector(insertTab(_:)):
                if sendKittyFunctionalKey(.tab, modifiers: resolvedModifiers, eventType: resolvedEventType) { return }
            case #selector(insertBacktab(_:)):
                if sendKittyFunctionalKey(.tab, modifiers: resolvedModifiers.union([.shift]), eventType: resolvedEventType) { return }
            case #selector(moveToBeginningOfLine(_:)),
                 #selector(scrollToBeginningOfDocument(_:)):
                if sendKittyFunctionalKey(.home, modifiers: resolvedModifiers, eventType: resolvedEventType) { return }
            case #selector(moveToBeginningOfLineAndModifySelection(_:)),
                 #selector(moveToBeginningOfDocumentAndModifySelection(_:)):
                if sendKittyFunctionalKey(.home, modifiers: resolvedModifiers.union([.shift]), eventType: resolvedEventType) { return }
            case #selector(moveToEndOfLine(_:)),
                 #selector(scrollToEndOfDocument(_:)):
                if sendKittyFunctionalKey(.end, modifiers: resolvedModifiers, eventType: resolvedEventType) { return }
            case #selector(moveToEndOfLineAndModifySelection(_:)),
                 #selector(moveToEndOfDocumentAndModifySelection(_:)):
                if sendKittyFunctionalKey(.end, modifiers: resolvedModifiers.union([.shift]), eventType: resolvedEventType) { return }
            case #selector(scrollPageUp(_:)):
                fallthrough
            case #selector(pageUp(_:)):
                if terminal.applicationCursor {
                    if sendKittyFunctionalKey(.pageUp, modifiers: resolvedModifiers, eventType: resolvedEventType) { return }
                } else {
                    pageUp()
                    return
                }
            case #selector(scrollPageDown(_:)):
                fallthrough
            case #selector(pageDown(_:)):
                if terminal.applicationCursor {
                    if sendKittyFunctionalKey(.pageDown, modifiers: resolvedModifiers, eventType: resolvedEventType) { return }
                } else {
                    pageDown()
                    return
                }
            default:
                break
            }
        }
        switch selector {
        case #selector(insertNewline(_:)),
             #selector(insertNewlineIgnoringFieldEditor(_:)),
             #selector(insertLineBreak(_:)):
            send (EscapeSequences.cmdRet)
        case #selector(cancelOperation(_:)):
            send (EscapeSequences.cmdEsc)
        case #selector(deleteBackward(_:)),
             #selector(deleteBackwardByDecomposingPreviousCharacter(_:)):
            send ([backspaceSendsControlH ? 8 : 0x7f])
        case #selector(deleteForward(_:)):
            send (EscapeSequences.cmdDelKey)
        case #selector(moveUp(_:)):
            sendKeyUp()
        case #selector(moveDown(_:)):
            sendKeyDown()
        case #selector(moveLeft(_:)):
            sendKeyLeft()
        case #selector(moveRight(_:)):
            sendKeyRight()
        case #selector(moveUpAndModifySelection(_:)):
            send(txt: "\u{1b}[1;2A")
        case #selector(moveDownAndModifySelection(_:)):
            send(txt: "\u{1b}[1;2B")
        case #selector(moveRightAndModifySelection(_:)):
            send(txt: "\u{1b}[1;2C")
        case #selector(moveLeftAndModifySelection(_:)):
            send(txt: "\u{1b}[1;2D")
        case #selector(insertTab(_:)):
            send (EscapeSequences.cmdTab)
        case #selector(insertBacktab(_:)):
            send (EscapeSequences.cmdBackTab)
        case #selector(moveToBeginningOfLine(_:)):
            send (terminal.applicationCursor ? EscapeSequences.moveHomeApp : EscapeSequences.moveHomeNormal)
        case #selector(scrollToBeginningOfDocument(_:)):
            send (terminal.applicationCursor ? EscapeSequences.moveHomeApp : EscapeSequences.moveHomeNormal)
        case #selector(moveToBeginningOfLineAndModifySelection(_:)),
             #selector(moveToBeginningOfDocumentAndModifySelection(_:)):
            send(txt: "\u{1b}[1;2H")
        case #selector(moveToEndOfLine(_:)):
            send (terminal.applicationCursor ? EscapeSequences.moveEndApp : EscapeSequences.moveEndNormal)
        case #selector(scrollToEndOfDocument(_:)):
            send (terminal.applicationCursor ? EscapeSequences.moveEndApp : EscapeSequences.moveEndNormal)
        case #selector(moveToEndOfLineAndModifySelection(_:)),
             #selector(moveToEndOfDocumentAndModifySelection(_:)):
            send(txt: "\u{1b}[1;2F")
        case #selector(scrollPageUp(_:)):
            fallthrough
        case #selector(pageUp(_:)):
            if terminal.applicationCursor {
                send (EscapeSequences.cmdPageUp)
            } else {
                pageUp()
            }
        case #selector(scrollPageDown(_:)):
            fallthrough
        case #selector(pageDown(_:)):
            if terminal.applicationCursor {
                send (EscapeSequences.cmdPageDown)
            } else {
                pageDown()
            }
        case #selector(pageUpAndModifySelection(_:)):
            if terminal.isDisplayBufferAlternate {
                send(txt: "\u{1b}[5;2~")
            } else {
                scrollUp(lines: max(1, terminal.rows - 1))
            }
        case #selector(pageDownAndModifySelection(_:)):
            if terminal.isDisplayBufferAlternate {
                send(txt: "\u{1b}[6;2~")
            } else {
                scrollDown(lines: max(1, terminal.rows - 1))
            }
        case #selector(moveToLeftEndOfLine(_:)),
             #selector(moveWordLeft(_:)),
             #selector(moveWordBackward(_:)):
            // Apple sends the Emacs back-word commands
            send (EscapeSequences.emacsBack)
        case #selector(moveToRightEndOfLine(_:)),
             #selector(moveWordRight(_:)),
             #selector(moveWordForward(_:)):
            send (EscapeSequences.emacsForward)
        case #selector(moveWordLeftAndModifySelection(_:)),
             #selector(moveWordBackwardAndModifySelection(_:)):
            send(txt: "\u{1b}[1;4D")
        case #selector(moveWordRightAndModifySelection(_:)),
             #selector(moveWordForwardAndModifySelection(_:)):
            send(txt: "\u{1b}[1;4C")
        default:
            print ("Unhandle selector \(selector)")
        }
    }
    
    /// Strips bracketed-paste framing sequences and raw ESC / C1 CSI / NUL bytes from pasted text
    /// so clipboard content can never break out of bracketed paste mode or inject control sequences.
    nonisolated public static func sanitizePastedText(_ raw: String) -> String {
        guard !raw.isEmpty else { return "" }
        var cleaned = raw
        let forbiddenMarkers = ["\u{1b}[200~", "\u{1b}[201~", "\u{009b}200~", "\u{009b}201~"]
        var strippedMarker = true
        while strippedMarker {
            strippedMarker = false
            for marker in forbiddenMarkers where cleaned.contains(marker) {
                cleaned = cleaned.replacingOccurrences(of: marker, with: "")
                strippedMarker = true
            }
        }
        var scalars = String.UnicodeScalarView()
        scalars.reserveCapacity(cleaned.unicodeScalars.count)
        for scalar in cleaned.unicodeScalars {
            switch scalar.value {
            case 0x00, 0x1B, 0x9B:
                continue
            default:
                scalars.append(scalar)
            }
        }
        return String(scalars)
    }

    // NSTextInputClient protocol implementation
    open func insertText(_ string: Any, replacementRange: NSRange) {
        insertText(string, replacementRange: replacementRange, isPaste: false)
    }
    
    func insertText(_ string: Any, replacementRange: NSRange, isPaste: Bool) {
        let resolvedText: String?
        if let attr = string as? NSAttributedString {
            resolvedText = attr.string
        } else if let str = string as? String {
            resolvedText = str
        } else if let nsStr = string as? NSString {
            resolvedText = nsStr as String
        } else {
            resolvedText = nil
        }
        let hadMarked = hasMarkedText()
        markedTextStorage = nil
        markedSelectedRange = NSRange(location: NSNotFound, length: 0)
        kittyIsComposing = false
        if hadMarked {
            #if canImport(MetalKit)
            if useMetalRenderer {
                requestMetalDisplay()
            } else {
                needsDisplay = true
            }
            #else
            needsDisplay = true
            #endif
        }
        if let rawText = resolvedText {
            let text = isPaste ? Self.sanitizePastedText(rawText) : rawText
            if isPaste && text.isEmpty {
                return
            }
            if !terminal.keyboardEnhancementFlags.isEmpty {
                if isPaste, terminal.bracketedPasteMode {
                    pendingKittyKeyEvent = nil
                    var framed: [UInt8] = []
                    framed.reserveCapacity(EscapeSequences.bracketedPasteStart.count + text.utf8.count + EscapeSequences.bracketedPasteEnd.count)
                    framed.append(contentsOf: EscapeSequences.bracketedPasteStart)
                    framed.append(contentsOf: text.utf8)
                    framed.append(contentsOf: EscapeSequences.bracketedPasteEnd)
                    send(data: framed[...])
                    return
                }
                let pendingEvent = pendingKittyKeyEvent
                pendingKittyKeyEvent = nil
                let kittyEvent: KittyKeyEvent
                if !isPaste,
                   let scalar = text.unicodeScalars.first,
                   text.unicodeScalars.count == 1,
                   let pendingEvent,
                   scalar.value <= 0x7F || pendingEvent.event.characters == text,
                   let event = kittyTextEvent(from: pendingEvent.event, eventType: pendingEvent.eventType, text: text) {
                    kittyEvent = event
                } else {
                    kittyEvent = kittyTextEventFromText(text)
                }
                _ = sendKittyEvent(kittyEvent)
                return
            }
            if isPaste, terminal.bracketedPasteMode {
                var framed: [UInt8] = []
                framed.reserveCapacity(EscapeSequences.bracketedPasteStart.count + text.utf8.count + EscapeSequences.bracketedPasteEnd.count)
                framed.append(contentsOf: EscapeSequences.bracketedPasteStart)
                framed.append(contentsOf: text.utf8)
                framed.append(contentsOf: EscapeSequences.bracketedPasteEnd)
                send(data: framed[...])
                return
            }
            send (txt: text)
        }
    }
    
    // NSTextInputClient protocol implementation
    open func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        let attr: NSAttributedString
        if let attributed = string as? NSAttributedString {
            attr = attributed
        } else if let plain = string as? String {
            attr = NSAttributedString(string: plain)
        } else if let nsPlain = string as? NSString {
            attr = NSAttributedString(string: nsPlain as String)
        } else {
            attr = NSAttributedString()
        }
        if attr.length > 0 {
            markedTextStorage = attr
            markedSelectedRange = selectedRange
            kittyIsComposing = true
        } else {
            markedTextStorage = nil
            markedSelectedRange = NSRange(location: NSNotFound, length: 0)
            kittyIsComposing = false
        }
        #if canImport(MetalKit)
        if useMetalRenderer {
            requestMetalDisplay()
        } else {
            needsDisplay = true
        }
        #else
        needsDisplay = true
        #endif
    }

    private func kittyEncoder() -> KittyKeyboardEncoder {
        KittyKeyboardEncoder(flags: terminal.keyboardEnhancementFlags,
                             applicationCursor: terminal.applicationCursor,
                             backspaceSendsControlH: backspaceSendsControlH)
    }

    private func kittyModifiers(from event: NSEvent, includeOption: Bool) -> KittyKeyboardModifiers {
        var modifiers: KittyKeyboardModifiers = []
        if event.modifierFlags.contains(.shift) { modifiers.insert(.shift) }
        if event.modifierFlags.contains(.control) { modifiers.insert(.ctrl) }
        if includeOption, event.modifierFlags.contains(.option) { modifiers.insert(.alt) }
        if event.modifierFlags.contains(.command) { modifiers.insert(.super) }
        if event.modifierFlags.contains(.capsLock) { modifiers.insert(.capsLock) }
        return modifiers
    }

    private static func specialFunctionKeyScalar(from event: NSEvent) -> Int? {
        if let chars = event.charactersIgnoringModifiers,
           let scalar = chars.unicodeScalars.first {
            let v = Int(scalar.value)
            switch v {
            case NSUpArrowFunctionKey,
                 NSDownArrowFunctionKey,
                 NSRightArrowFunctionKey,
                 NSLeftArrowFunctionKey,
                 NSHomeFunctionKey,
                 NSEndFunctionKey,
                 NSInsertFunctionKey,
                 NSHelpFunctionKey,
                 NSDeleteFunctionKey,
                 NSPageUpFunctionKey,
                 NSPageDownFunctionKey,
                 NSF1FunctionKey...NSF12FunctionKey:
                return v
            default:
                break
            }
        }
        if (event.charactersIgnoringModifiers ?? "").isEmpty {
            switch Int(event.keyCode) {
            case kVK_UpArrow: return NSUpArrowFunctionKey
            case kVK_DownArrow: return NSDownArrowFunctionKey
            case kVK_RightArrow: return NSRightArrowFunctionKey
            case kVK_LeftArrow: return NSLeftArrowFunctionKey
            case kVK_Home: return NSHomeFunctionKey
            case kVK_End: return NSEndFunctionKey
            case kVK_Help: return NSInsertFunctionKey
            case kVK_ForwardDelete: return NSDeleteFunctionKey
            case kVK_PageUp: return NSPageUpFunctionKey
            case kVK_PageDown: return NSPageDownFunctionKey
            case kVK_F1: return NSF1FunctionKey
            case kVK_F2: return NSF2FunctionKey
            case kVK_F3: return NSF3FunctionKey
            case kVK_F4: return NSF4FunctionKey
            case kVK_F5: return NSF5FunctionKey
            case kVK_F6: return NSF6FunctionKey
            case kVK_F7: return NSF7FunctionKey
            case kVK_F8: return NSF8FunctionKey
            case kVK_F9: return NSF9FunctionKey
            case kVK_F10: return NSF10FunctionKey
            case kVK_F11: return NSF11FunctionKey
            case kVK_F12: return NSF12FunctionKey
            default: break
            }
        }
        return nil
    }

    private static func xtermModifiedFunctionSequence(scalar: Int, modParam: Int) -> String? {
        switch scalar {
        case NSUpArrowFunctionKey:
            return "\u{1b}[1;\(modParam)A"
        case NSDownArrowFunctionKey:
            return "\u{1b}[1;\(modParam)B"
        case NSRightArrowFunctionKey:
            return "\u{1b}[1;\(modParam)C"
        case NSLeftArrowFunctionKey:
            return "\u{1b}[1;\(modParam)D"
        case NSHomeFunctionKey:
            return "\u{1b}[1;\(modParam)H"
        case NSEndFunctionKey:
            return "\u{1b}[1;\(modParam)F"
        case NSInsertFunctionKey, NSHelpFunctionKey:
            return "\u{1b}[2;\(modParam)~"
        case NSDeleteFunctionKey:
            return "\u{1b}[3;\(modParam)~"
        case NSPageUpFunctionKey:
            return "\u{1b}[5;\(modParam)~"
        case NSPageDownFunctionKey:
            return "\u{1b}[6;\(modParam)~"
        case NSF1FunctionKey:
            return "\u{1b}[1;\(modParam)P"
        case NSF2FunctionKey:
            return "\u{1b}[1;\(modParam)Q"
        case NSF3FunctionKey:
            return "\u{1b}[1;\(modParam)R"
        case NSF4FunctionKey:
            return "\u{1b}[1;\(modParam)S"
        case NSF5FunctionKey:
            return "\u{1b}[15;\(modParam)~"
        case NSF6FunctionKey:
            return "\u{1b}[17;\(modParam)~"
        case NSF7FunctionKey:
            return "\u{1b}[18;\(modParam)~"
        case NSF8FunctionKey:
            return "\u{1b}[19;\(modParam)~"
        case NSF9FunctionKey:
            return "\u{1b}[20;\(modParam)~"
        case NSF10FunctionKey:
            return "\u{1b}[21;\(modParam)~"
        case NSF11FunctionKey:
            return "\u{1b}[23;\(modParam)~"
        case NSF12FunctionKey:
            return "\u{1b}[24;\(modParam)~"
        default:
            return nil
        }
    }

    private func modifyOtherKeysPrintableCodepoint(from event: NSEvent, hasShift: Bool) -> UInt32? {
        switch event.keyCode {
        case 36, 48, 51, 53, 76:
            return nil
        default:
            break
        }
        if Self.specialFunctionKeyScalar(from: event) != nil {
            return nil
        }
        if let raw = event.charactersIgnoringModifiers?.unicodeScalars.first,
           raw.value >= 0x20 && raw.value <= 0x7E {
            if hasShift, raw.value >= 0x61 && raw.value <= 0x7A {
                return raw.value - 0x20
            }
            return raw.value
        }
        if let shifted = event.characters(byApplyingModifiers: hasShift ? [.shift] : [])?.unicodeScalars.first,
           shifted.value >= 0x20 && shifted.value <= 0x7E {
            return shifted.value
        }
        if let base = kittyBaseLayoutKey(from: event),
           base.value >= 0x20 && base.value <= 0x7E {
            if hasShift, base.value >= 0x61 && base.value <= 0x7A {
                return base.value - 0x20
            }
            return base.value
        }
        return nil
    }

    private func kittyFunctionalKey(from event: NSEvent) -> KittyFunctionalKey? {
        if !kittyIsComposing {
            switch Int(event.keyCode) {
            case kVK_Return:
                return .enter
            case kVK_Tab:
                return .tab
            case kVK_Delete:
                return .backspace
            case kVK_Escape:
                return .escape
            default:
                break
            }
        }
        switch Int(event.keyCode) {
        case kVK_ANSI_Keypad0:
            return .keypad0
        case kVK_ANSI_Keypad1:
            return .keypad1
        case kVK_ANSI_Keypad2:
            return .keypad2
        case kVK_ANSI_Keypad3:
            return .keypad3
        case kVK_ANSI_Keypad4:
            return .keypad4
        case kVK_ANSI_Keypad5:
            return .keypad5
        case kVK_ANSI_Keypad6:
            return .keypad6
        case kVK_ANSI_Keypad7:
            return .keypad7
        case kVK_ANSI_Keypad8:
            return .keypad8
        case kVK_ANSI_Keypad9:
            return .keypad9
        case kVK_ANSI_KeypadDecimal:
            return .keypadDecimal
        case kVK_ANSI_KeypadDivide:
            return .keypadDivide
        case kVK_ANSI_KeypadMultiply:
            return .keypadMultiply
        case kVK_ANSI_KeypadMinus:
            return .keypadSubtract
        case kVK_ANSI_KeypadPlus:
            return .keypadAdd
        case kVK_ANSI_KeypadEnter:
            return .keypadEnter
        case kVK_ANSI_KeypadEquals:
            return .keypadEqual
        case kVK_ANSI_KeypadClear:
            return .keypadBegin
        default:
            break
        }
        let scalarValue: Int
        if let chars = event.charactersIgnoringModifiers,
           let scalar = chars.unicodeScalars.first {
            scalarValue = Int(scalar.value)
        } else if let fallbackScalar = Self.specialFunctionKeyScalar(from: event) {
            scalarValue = fallbackScalar
        } else {
            return nil
        }
        if event.modifierFlags.contains(.numericPad),
           !Self.regularArrowKeyCodes.contains(event.keyCode) {
            switch scalarValue {
            case NSUpArrowFunctionKey:
                return .keypadUp
            case NSDownArrowFunctionKey:
                return .keypadDown
            case NSLeftArrowFunctionKey:
                return .keypadLeft
            case NSRightArrowFunctionKey:
                return .keypadRight
            case NSHomeFunctionKey:
                return .keypadHome
            case NSEndFunctionKey:
                return .keypadEnd
            case NSPageUpFunctionKey:
                return .keypadPageUp
            case NSPageDownFunctionKey:
                return .keypadPageDown
            case NSInsertFunctionKey:
                return .keypadInsert
            case NSDeleteFunctionKey:
                return .keypadDelete
            default:
                break
            }
        }
        switch scalarValue {
        case NSUpArrowFunctionKey:
            return .up
        case NSDownArrowFunctionKey:
            return .down
        case NSLeftArrowFunctionKey:
            return .left
        case NSRightArrowFunctionKey:
            return .right
        case NSHomeFunctionKey:
            return .home
        case NSEndFunctionKey:
            return .end
        case NSPageUpFunctionKey:
            return .pageUp
        case NSPageDownFunctionKey:
            return .pageDown
        case NSInsertFunctionKey:
            return .insert
        case NSDeleteFunctionKey:
            return .delete
        case NSPrintScreenFunctionKey:
            return .printScreen
        case NSScrollLockFunctionKey:
            return .scrollLock
        case NSPauseFunctionKey:
            return .pause
        case NSMenuFunctionKey:
            return .menu
        case NSF1FunctionKey:
            return .f1
        case NSF2FunctionKey:
            return .f2
        case NSF3FunctionKey:
            return .f3
        case NSF4FunctionKey:
            return .f4
        case NSF5FunctionKey:
            return .f5
        case NSF6FunctionKey:
            return .f6
        case NSF7FunctionKey:
            return .f7
        case NSF8FunctionKey:
            return .f8
        case NSF9FunctionKey:
            return .f9
        case NSF10FunctionKey:
            return .f10
        case NSF11FunctionKey:
            return .f11
        case NSF12FunctionKey:
            return .f12
        case NSF13FunctionKey:
            return .f13
        case NSF14FunctionKey:
            return .f14
        case NSF15FunctionKey:
            return .f15
        case NSF16FunctionKey:
            return .f16
        case NSF17FunctionKey:
            return .f17
        case NSF18FunctionKey:
            return .f18
        case NSF19FunctionKey:
            return .f19
        case NSF20FunctionKey:
            return .f20
        case NSF21FunctionKey:
            return .f21
        case NSF22FunctionKey:
            return .f22
        case NSF23FunctionKey:
            return .f23
        case NSF24FunctionKey:
            return .f24
        case NSF25FunctionKey:
            return .f25
        case NSF26FunctionKey:
            return .f26
        case NSF27FunctionKey:
            return .f27
        case NSF28FunctionKey:
            return .f28
        case NSF29FunctionKey:
            return .f29
        case NSF30FunctionKey:
            return .f30
        case NSF31FunctionKey:
            return .f31
        case NSF32FunctionKey:
            return .f32
        case NSF33FunctionKey:
            return .f33
        case NSF34FunctionKey:
            return .f34
        case NSF35FunctionKey:
            return .f35
        default:
            return nil
        }
    }

    private func kittyTextForFunctionalKey(_ key: KittyFunctionalKey, event: NSEvent) -> String? {
        switch key {
        case .keypad0, .keypad1, .keypad2, .keypad3, .keypad4,
             .keypad5, .keypad6, .keypad7, .keypad8, .keypad9,
             .keypadDecimal, .keypadDivide, .keypadMultiply, .keypadSubtract,
             .keypadAdd, .keypadEqual, .keypadSeparator:
            let text = event.characters ?? event.charactersIgnoringModifiers
            return text?.isEmpty == false ? text : nil
        default:
            return nil
        }
    }

    private func kittyModifierKey(from keyCode: UInt16) -> KittyFunctionalKey? {
        switch keyCode {
        case 54:
            return .rightSuper
        case 55:
            return .leftSuper
        case 56:
            return .leftShift
        case 57:
            return .capsLock
        case 58:
            return .leftAlt
        case 59:
            return .leftControl
        case 60:
            return .rightShift
        case 61:
            return .rightAlt
        case 62:
            return .rightControl
        default:
            return nil
        }
    }

    private func modifierFlag(for key: KittyFunctionalKey) -> NSEvent.ModifierFlags? {
        switch key {
        case .leftShift, .rightShift:
            return .shift
        case .leftControl, .rightControl:
            return .control
        case .leftAlt, .rightAlt:
            return .option
        case .leftSuper, .rightSuper:
            return .command
        case .capsLock:
            return .capsLock
        default:
            return nil
        }
    }

    private static let kittyBaseLayoutKeyMap: [UInt16: UnicodeScalar] = {
        func scalar(_ char: Character) -> UnicodeScalar {
            char.unicodeScalars.first!
        }
        return [
            0: scalar("a"),
            1: scalar("s"),
            2: scalar("d"),
            3: scalar("f"),
            4: scalar("h"),
            5: scalar("g"),
            6: scalar("z"),
            7: scalar("x"),
            8: scalar("c"),
            9: scalar("v"),
            11: scalar("b"),
            12: scalar("q"),
            13: scalar("w"),
            14: scalar("e"),
            15: scalar("r"),
            16: scalar("y"),
            17: scalar("t"),
            18: scalar("1"),
            19: scalar("2"),
            20: scalar("3"),
            21: scalar("4"),
            22: scalar("6"),
            23: scalar("5"),
            24: scalar("="),
            25: scalar("9"),
            26: scalar("7"),
            27: scalar("-"),
            28: scalar("8"),
            29: scalar("0"),
            30: scalar("]"),
            31: scalar("o"),
            32: scalar("u"),
            33: scalar("["),
            34: scalar("i"),
            35: scalar("p"),
            37: scalar("l"),
            38: scalar("j"),
            39: scalar("'"),
            40: scalar("k"),
            41: scalar(";"),
            42: scalar("\\"),
            43: scalar(","),
            44: scalar("/"),
            45: scalar("n"),
            46: scalar("m"),
            47: scalar("."),
            49: scalar(" "),
            50: scalar("`")
        ]
    }()

    private func kittyBaseLayoutKey(from event: NSEvent) -> UnicodeScalar? {
        Self.kittyBaseLayoutKeyMap[event.keyCode]
    }

    private func kittyUnshiftedScalar(from event: NSEvent) -> UnicodeScalar? {
        let ignoringScalar = event.charactersIgnoringModifiers?.unicodeScalars.first
        guard event.modifierFlags.contains(.shift) else {
            return ignoringScalar
        }
        let shiftedScalar = event.characters?.unicodeScalars.first
        let baseLayout = kittyBaseLayoutKey(from: event)
        if let unshifted = event.characters(byApplyingModifiers: [])?.unicodeScalars.first,
           !(unshifted == shiftedScalar && baseLayout != nil && baseLayout != unshifted) {
            return unshifted
        }
        if let baseLayout {
            return baseLayout
        }
        return ignoringScalar
    }

    private func kittyShiftedScalar(from event: NSEvent, baseScalar: UnicodeScalar) -> UnicodeScalar? {
        guard event.modifierFlags.contains(.shift) else {
            return nil
        }
        let candidates: [UnicodeScalar?] = [
            event.characters?.unicodeScalars.first,
            event.characters(byApplyingModifiers: [.shift])?.unicodeScalars.first,
            event.charactersIgnoringModifiers?.unicodeScalars.first
        ]
        for candidate in candidates {
            if let scalar = candidate,
               scalar.value >= 0x20,
               !(0x7f...0x9f).contains(scalar.value),
               !(0xF700...0xF8FF).contains(scalar.value),
               scalar != baseScalar {
                return scalar
            }
        }
        return nil
    }

    private func kittyTextEvent(from event: NSEvent, eventType: KittyKeyboardEventType, text: String? = nil) -> KittyKeyEvent? {
        guard let scalar = kittyUnshiftedScalar(from: event),
              !(0xF700...0xF8FF).contains(scalar.value) else {
            return nil
        }
        let baseScalar = String(scalar).lowercased().unicodeScalars.first ?? scalar
        let shiftedScalar = kittyShiftedScalar(from: event, baseScalar: baseScalar)
        let baseLayout = kittyBaseLayoutKey(from: event)
        let baseLayoutKey = baseLayout == baseScalar ? nil : baseLayout
        let modifiers = kittyModifiers(from: event, includeOption: optionAsMetaKey)
        return KittyKeyEvent(key: .unicode(baseScalar.value),
                             modifiers: modifiers,
                             eventType: eventType,
                             text: text,
                             shiftedKey: shiftedScalar,
                             baseLayoutKey: baseLayoutKey,
                             composing: kittyIsComposing)
    }

    private func kittyKeyEvent(from event: NSEvent, eventType: KittyKeyboardEventType, text: String? = nil) -> KittyKeyEvent? {
        if let functionKey = kittyFunctionalKey(from: event) {
            let modifiers = kittyModifiers(from: event, includeOption: optionAsMetaKey)
            return KittyKeyEvent(key: .functional(functionKey),
                                 modifiers: modifiers,
                                 eventType: eventType,
                                 text: text,
                                 shiftedKey: nil,
                                 baseLayoutKey: nil,
                                 composing: kittyIsComposing)
        }
        return kittyTextEvent(from: event, eventType: eventType, text: text)
    }

    private func kittyTextEventFromText(_ text: String) -> KittyKeyEvent {
        return KittyKeyEvent(key: .none,
                             modifiers: [],
                             eventType: .press,
                             text: text,
                             shiftedKey: nil,
                             baseLayoutKey: nil,
                             composing: kittyIsComposing)
    }

    @discardableResult
    private func sendKittyEvent(_ event: KittyKeyEvent) -> Bool {
        guard let bytes = kittyEncoder().encode(event) else { return false }
        send(bytes)
        return true
    }

    @discardableResult
    private func sendKittyFunctionalKey(_ key: KittyFunctionalKey, modifiers: KittyKeyboardModifiers = [], eventType: KittyKeyboardEventType = .press) -> Bool {
        let event = KittyKeyEvent(key: .functional(key),
                                  modifiers: modifiers,
                                  eventType: eventType,
                                  text: nil,
                                  shiftedKey: nil,
                                  baseLayoutKey: nil,
                                  composing: kittyIsComposing)
        return sendKittyEvent(event)
    }
    
    // NSTextInputClient protocol implementation
    open func unmarkText() {
        let hadMarked = hasMarkedText()
        markedTextStorage = nil
        markedSelectedRange = NSRange(location: NSNotFound, length: 0)
        kittyIsComposing = false
        if hadMarked {
            #if canImport(MetalKit)
            if useMetalRenderer {
                requestMetalDisplay()
            } else {
                needsDisplay = true
            }
            #else
            needsDisplay = true
            #endif
        }
    }
    
    // NSTextInputClient protocol implementation
    open func selectedRange() -> NSRange {
        guard let selection = self.selection, selection.active else {
            // This means "no selection":
            return NSRange.empty
        }
        
        let displayBuffer = terminal.displayBuffer
        var startLocation = (selection.start.row * displayBuffer.rows) + selection.start.col
        var endLocation = (selection.end.row * displayBuffer.rows) + selection.end.col
        if startLocation > endLocation {
            swap(&startLocation, &endLocation)
        }
        let length = endLocation - startLocation
        if length == 0 {
            return NSRange.empty
        }
        return NSRange(location: startLocation, length: endLocation - startLocation)
    }
    
    // NSTextInputClient protocol implementation
    open func markedRange() -> NSRange {
        if let len = markedTextStorage?.length, len > 0 {
            return NSRange(location: 0, length: len)
        }
        return NSRange.empty
    }
    
    // NSTextInputClient protocol implementation
    open func hasMarkedText() -> Bool {
        return (markedTextStorage?.length ?? 0) > 0
    }
    
    // NSTextInputClient protocol implementation
    open func attributedSubstring(forProposedRange range: NSRange, actualRange: NSRangePointer?) -> NSAttributedString? {
        print ("Attribuetd string")
        return nil
    }
    
    // NSTextInputClient Protocol implementation
    open func validAttributesForMarkedText() -> [NSAttributedString.Key] {
        // TODO print ("validAttributesForMarkedText: This should return the actual range from the selection")
        return []
    }
    
    // NSTextInputClient protocol implementation
    open func firstRect(forCharacterRange range: NSRange, actualRange: NSRangePointer?) -> NSRect {
        actualRange?.pointee = range
        
        if let r = window?.convertToScreen(convert(caretView!.frame, to: nil)) {
            return r
        }
        
        return .zero
    }
    
    // NSTextInputClient protocol implementation
    open func characterIndex(for point: NSPoint) -> Int {
        print ("characterIndex:for point: This should return the actual range from the selection")
        return NSNotFound
    }
    
    open func validateUserInterfaceItem(_ item: NSValidatedUserInterfaceItem) -> Bool {
        //print ("Validating selector: \(item.action)")
        switch item.action {
        case #selector(performFindPanelAction(_:)):
            switch item.tag {
            case Int(NSFindPanelAction.showFindPanel.rawValue):
                return true
            case Int(NSFindPanelAction.next.rawValue):
                return true
            case Int(NSFindPanelAction.previous.rawValue):
                return true
            case Int(NSFindPanelAction.setFindString.rawValue):
                return selection.active
            default:
                return false
            }
        case #selector(performTextFinderAction(_:)):
            if let fa = NSTextFinder.Action (rawValue: item.tag) {
                switch fa {
                case .showFindInterface:
                    return true
                case .showReplaceInterface:
                    return true
                case .hideReplaceInterface:
                    return true
                case .hideFindInterface:
                    return true
                case .nextMatch:
                    return true
                case .previousMatch:
                    return true
                case .setSearchString:
                    return selection.active
                default:
                    return false
                }
            }
            return false
        case #selector(paste(_:)):
            return true
        case #selector(selectAll(_:)):
            return true
        case #selector(copy(_:)):
            return selection.active
        default:
            print ("Validating User Interface Item: \(item)")
            return false
        }
    }

    @objc open func performFindPanelAction(_ sender: Any?) {
        guard let menuItem = sender as? NSMenuItem else {
            return
        }
        switch menuItem.tag {
        case Int(NSFindPanelAction.showFindPanel.rawValue):
            showFindBar(prefillSelection: true)
        case Int(NSFindPanelAction.next.rawValue):
            performFind(next: true)
        case Int(NSFindPanelAction.previous.rawValue):
            performFind(next: false)
        case Int(NSFindPanelAction.setFindString.rawValue):
            setFindPasteboardFromSelection()
            showFindBar(prefillSelection: true)
        default:
            break
        }
    }

    open override func performTextFinderAction(_ sender: Any?) {
        guard let menuItem = sender as? NSMenuItem,
              let action = NSTextFinder.Action(rawValue: menuItem.tag) else {
            return
        }

        switch action {
        case .nextMatch:
            performFind(next: true)
        case .previousMatch:
            performFind(next: false)
        case .setSearchString:
            setFindPasteboardFromSelection()
            showFindBar(prefillSelection: true)
        case .showFindInterface:
            showFindBar(prefillSelection: true)
        case .hideFindInterface:
            hideFindBar()
        default:
            break
        }
    }

    private func performFind(next: Bool) {
        let termFromBar = (findBar?.isHidden == false) ? findBar?.searchText : nil
        guard let term = termFromBar ?? findPasteboardString(), !term.isEmpty else {
            return
        }
        updateFindPasteboard(term)
        let options = findBar?.options ?? SearchOptions()
        if next {
            _ = findNext(term, options: options)
        } else {
            _ = findPrevious(term, options: options)
        }
    }

    private func setFindPasteboardFromSelection() {
        let selected = selection.getSelectedText()
        guard !selected.isEmpty else {
            return
        }
        let pasteboard = NSPasteboard(name: .find)
        pasteboard.clearContents()
        pasteboard.setString(selected, forType: .string)
    }

    private func findPasteboardString() -> String? {
        let pasteboard = NSPasteboard(name: .find)
        return pasteboard.string(forType: .string)
    }

    private func updateFindPasteboard(_ term: String) {
        let pasteboard = NSPasteboard(name: .find)
        pasteboard.clearContents()
        pasteboard.setString(term, forType: .string)
    }

    private func ensureFindBar() -> TerminalFindBarView {
        if let findBar {
            return findBar
        }
        let bar = TerminalFindBarView()
        bar.translatesAutoresizingMaskIntoConstraints = false
        bar.isHidden = true
        bar.onSearchChanged = { [weak self] term in
            self?.handleFindBarSearchChanged(term)
        }
        bar.onFindNext = { [weak self] in
            self?.performFind(next: true)
        }
        bar.onFindPrevious = { [weak self] in
            self?.performFind(next: false)
        }
        bar.onClose = { [weak self] in
            self?.hideFindBar()
        }
        bar.onOptionsChanged = { [weak self] options in
            self?.handleFindBarOptionsChanged(options)
        }

        addSubview(bar)
        NSLayoutConstraint.activate([
            bar.topAnchor.constraint(equalTo: topAnchor, constant: 8),
            bar.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            bar.leadingAnchor.constraint(greaterThanOrEqualTo: leadingAnchor, constant: 8),
            bar.widthAnchor.constraint(lessThanOrEqualToConstant: 520)
        ])
        findBar = bar
        return bar
    }

    private func ensureSearchTickBar() -> TerminalSearchTickBarView {
        if let searchTickBar {
            return searchTickBar
        }
        let bar = TerminalSearchTickBarView(frame: .zero)
        bar.translatesAutoresizingMaskIntoConstraints = false
        if let findBar {
            addSubview(bar, positioned: .below, relativeTo: findBar)
        } else {
            addSubview(bar)
        }
        NSLayoutConstraint.activate([
            bar.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -1),
            bar.topAnchor.constraint(equalTo: topAnchor, constant: 2),
            bar.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -2),
            bar.widthAnchor.constraint(equalToConstant: 7)
        ])
        searchTickBar = bar
        return bar
    }

    func updateSearchTickBar(snapshot: SearchMatchSnapshot) {
        if snapshot.matches.isEmpty {
            searchTickBar?.update(snapshot: snapshot, totalLines: 0)
            return
        }
        let bar = ensureSearchTickBar()
        bar.update(snapshot: snapshot, totalLines: terminal.displayBuffer.lines.count)
    }

    func refreshSearchPresentation() {
        let snap = searchSnapshot
        findBar?.updateMatchStatus(snapshot: snap)
        updateSearchTickBar(snapshot: snap)
        #if canImport(MetalKit)
        if metalView != nil {
            markMetalDirtyRange(nil)
            requestMetalDisplay()
            return
        }
        #endif
        setNeedsDisplay(bounds)
    }

    private func showFindBar(prefillSelection: Bool) {
        let bar = ensureFindBar()
        bar.isHidden = false
        let selectedText = prefillSelection ? selection.getSelectedText() : nil
        let initial = (selectedText?.isEmpty == false) ? selectedText : findPasteboardString()
        if let initial, !initial.isEmpty {
            bar.searchText = initial
            handleFindBarSearchChanged(initial)
        } else {
            bar.updateMatchStatus(snapshot: searchSnapshot)
        }
        bar.focus()
    }

    private func hideFindBar() {
        findBar?.isHidden = true
        clearSearch()
        window?.makeFirstResponder(self)
    }

    private func handleFindBarSearchChanged(_ term: String) {
        findBarTerm = term
        if term.isEmpty {
            clearSearch()
            return
        }
        updateFindPasteboard(term)
        _ = findNext(term, options: findBarOptions)
    }

    private func handleFindBarOptionsChanged(_ options: SearchOptions) {
        findBarOptions = options
        if !findBarTerm.isEmpty {
            _ = findNext(findBarTerm, options: options)
        }
    }
    
    open func selectionChanged(source: Terminal) {
        #if canImport(MetalKit)
        if metalView != nil {
            let buffer = terminal.displayBuffer
            if buffer.lines.count == 0 {
                markMetalDirtyRange(nil)
            } else {
                let extraSubRow = subRowPixelOffset > 0.01 ? 1 : 0
                let startRow = buffer.yDisp
                let endRow = min(buffer.lines.count - 1, buffer.yDisp + buffer.rows - 1 + extraSubRow)
                if startRow <= endRow {
                    markMetalDirtyRange(startRow...endRow)
                } else {
                    markMetalDirtyRange(nil)
                }
            }
            queueMetalDisplay()
            return
        }
        #endif
        needsDisplay = true
    }
    
    func cut (sender: Any?) {}
    
    @objc
    open func paste(_ sender: Any)
    {
        let clipboard = NSPasteboard.general
        let text = clipboard.string(forType: .string)
        insertText(text ?? "", replacementRange: NSRange(location: 0, length: 0), isPaste: true)
    }
    
    @objc
    open func copy(_ sender: Any)
    {
        // find the selected range of text in the buffer and put in the clipboard
        let str = selection.getSelectedText()
        guard !str.isEmpty else { return }
        
        let clipboard = NSPasteboard.general
        clipboard.clearContents()
        clipboard.setString(str, forType: .string)
    }
    
    public override func selectAll(_ sender: Any?)
    {
        selectAll ()
    }
    
    //func undo (sender: Any) {}
    //func redo (sender: Any) {}
    func zoomIn (sender: Any) {}
    func zoomOut (sender: Any) {}
    func zoomReset (sender: Any) {}
    
    // Returns the vt100 mouseflags
    func encodeMouseEvent (with event: NSEvent, overwriteRelease: Bool = false) -> Int
    {
        let flags = event.modifierFlags
        let isReleaseEvent = overwriteRelease || [NSEvent.EventType.leftMouseUp, .otherMouseUp, .rightMouseUp].contains(event.type)
        
        return terminal.encodeButton(button: event.buttonNumber, release: isReleaseEvent, shift: flags.contains(.shift), meta: flags.contains(.option), control: flags.contains(.control))
    }
    
    func calculateMouseHit (with event: NSEvent) -> (grid: Position, pixels: Position)
    {
        let point = convert(event.locationInWindow, from: nil)
        return calculateMouseHit(at: point)
    }

    func calculateMouseHit (at point: CGPoint) -> (grid: Position, pixels: Position)
    {
        func toInt (_ p: NSPoint) -> Position {

            let x = min (max (p.x, 0), bounds.width)
            let y = min (max (p.y, 0), bounds.height)
            return Position (col: Int (x), row: Int (bounds.height-y))
        }
        let displayBuffer = terminal.displayBuffer
        let col = Int (point.x / cellDimension.width)
        let subOffset = terminal.isDisplayBufferAlternate ? 0 : subRowPixelOffset
        let row = Int (floor(((bounds.height - point.y) + subOffset) / cellDimension.height))
        let colValue = min (max (0, col), terminal.cols-1)
        let bufferRow = row + displayBuffer.yDisp
        let maxRow = max (0, displayBuffer.lines.count - 1)
        let rowValue = min (max (0, bufferRow), maxRow)
        return (Position(col: colValue, row: rowValue), toInt (point))
    }
    
    private func sharedMouseEvent (with event: NSEvent)
    {
        let displayBuffer = terminal.displayBuffer
        let hit = calculateMouseHit(with: event)
        let buttonFlags = encodeMouseEvent(with: event)
        let screenRow = max (0, min (displayBuffer.rows - 1, hit.grid.row - displayBuffer.yDisp))
        terminal.sendEvent(buttonFlags: buttonFlags, x: hit.grid.col, y: screenRow, pixelX: hit.pixels.col, pixelY: hit.pixels.row)
    }
    
    private var autoScrollDelta = 0
    // Callback from when the mouseDown autoscrolling timer goes off
    private func scrollingTimerElapsed (source: Timer)
    {
        if autoScrollDelta == 0 {
            return
        }
        if autoScrollDelta < 0 {
            scrollUp(lines: autoScrollDelta * -1)
        } else {
            scrollUp(lines: autoScrollDelta)
        }
    }
    
    /// Called on mouseUp after the user finishes dragging or multi-clicking to select non-empty text.
    public var selectionCompleted: (() -> Void)?

    /// Controls whether right-click is forwarded to remote mouse-reporting TUIs in alternate screen.
    /// Defaults to `false` so right-click reliably opens the native context menu unless opted in.
    public var allowRightClickMouseReporting: Bool = false

    private var mouseDownAnchor: Position?
    private var didSelectOnMouseDown = false
    private var bypassingMouseReportingForDrag = false
    private var forwardedRightMouseDown = false

    private func shouldForwardMouseToTerminal(with event: NSEvent) -> Bool {
        guard allowMouseReporting, terminal.mouseMode != .off else { return false }
        if event.modifierFlags.contains(.option) { return false }
        // On normal screen, allow local text selection even if an interactive CLI left mouseMode enabled.
        // Inside alternate-screen TUIs (vim, tmux, htop), forward mouse events unless Option is held.
        return isAlternateScreen
    }

    /// Resolves explicit (OSC 8) or implicit URL text under the given mouse event.
    public func linkText(at event: NSEvent) -> String? {
        guard cellDimension != nil, terminal != nil, terminal.cols > 0, terminal.rows > 0 else {
            return nil
        }
        let hit = calculateMouseHit(with: event).grid
        return terminal.link(at: .buffer(hit), mode: .explicitAndImplicit)
    }

    /// Classifies an explicit (OSC 8) or implicit link under `event` into a structured `SemanticLinkHit`.
    public func semanticLinkHit(
        at event: NSEvent,
        mode: Terminal.LinkLookupMode = .explicitAndImplicit,
        currentDirectory: String? = nil
    ) -> SemanticLinkHit? {
        let point = convert(event.locationInWindow, from: nil)
        return semanticLinkHit(atPoint: point, mode: mode, currentDirectory: currentDirectory)
    }

    /// Classifies an explicit (OSC 8) or implicit link at view-space `point` into a structured `SemanticLinkHit`.
    public func semanticLinkHit(
        atPoint point: CGPoint,
        mode: Terminal.LinkLookupMode = .explicitAndImplicit,
        currentDirectory: String? = nil
    ) -> SemanticLinkHit? {
        guard cellDimension != nil, terminal != nil, terminal.cols > 0, terminal.rows > 0,
              bounds.contains(point) else {
            return nil
        }
        let hit = calculateMouseHit(at: point).grid
        return terminal.semanticLinkHit(at: .buffer(hit), mode: mode, currentDirectory: currentDirectory)
    }

    // MARK: - OSC 133 Semantic Shell Integration Helpers

    public var semanticCommandBlocks: [SemanticCommandBlock] {
        terminal.semanticCommandBlocks
    }

    public func semanticCommandBlock(atBufferRow row: Int) -> SemanticCommandBlock? {
        terminal.semanticCommandBlock(atBufferRow: row)
    }

    public func previousCommandPromptRow(from bufferRow: Int? = nil) -> Int? {
        terminal.previousCommandPromptRow(from: bufferRow)
    }

    public func nextCommandPromptRow(from bufferRow: Int? = nil) -> Int? {
        terminal.nextCommandPromptRow(from: bufferRow)
    }

    @discardableResult
    public func scrollToPreviousCommandPrompt() -> Bool {
        guard terminal != nil, !terminal.isDisplayBufferAlternate else { return false }
        let displayBuffer = terminal.displayBuffer
        let anchor: Int
        if let navRow = activePromptNavigationRow {
            anchor = navRow
        } else if displayBuffer.yDisp > 0, terminal.previousCommandPromptRow(from: displayBuffer.yDisp) != nil {
            anchor = displayBuffer.yDisp
        } else {
            anchor = displayBuffer.yBase + displayBuffer.y
        }
        guard let targetRow = terminal.previousCommandPromptRow(from: anchor) else {
            return false
        }
        activePromptNavigationRow = targetRow
        scrollTo(row: targetRow)
        return true
    }

    @discardableResult
    public func scrollToNextCommandPrompt() -> Bool {
        guard terminal != nil, !terminal.isDisplayBufferAlternate else { return false }
        let displayBuffer = terminal.displayBuffer
        let anchor = activePromptNavigationRow ?? displayBuffer.yDisp
        guard let targetRow = terminal.nextCommandPromptRow(from: anchor) else {
            if displayBuffer.yDisp < displayBuffer.yBase {
                activePromptNavigationRow = nil
                scrollToBottom()
                return true
            }
            return false
        }
        if targetRow >= displayBuffer.yBase {
            activePromptNavigationRow = targetRow
            scrollTo(row: targetRow)
            if targetRow >= (terminal.semanticCommandBlocks.last?.promptStartRow ?? targetRow) {
                activePromptNavigationRow = nil
            }
        } else {
            activePromptNavigationRow = targetRow
            scrollTo(row: targetRow)
        }
        return true
    }

    public func extractCommandOutput(for block: SemanticCommandBlock, includeCommand: Bool = false) -> String {
        terminal.extractCommandOutput(for: block, includeCommand: includeCommand)
    }

    /// Extracts only the first output row of `block` respecting exact `outputStartCol` and
    /// `outputEndColExclusive` anchors without materializing the remaining output rows.
    public func extractFirstOutputLine(for block: SemanticCommandBlock) -> String {
        guard let outRange = block.outputRowRange else { return "" }
        let targetBuffer = terminal.isDisplayBufferAlternate ? terminal.normalBuffer : terminal.displayBuffer
        guard outRange.lowerBound >= 0, outRange.lowerBound < targetBuffer.lines.count else { return "" }
        let line = targetBuffer.lines[outRange.lowerBound]
        let startCol = max(0, block.outputStartCol ?? 0)
        guard startCol < line.count else { return "" }
        let endCol: Int
        if outRange.lowerBound == outRange.upperBound, let exclusive = block.outputEndColExclusive {
            endCol = max(startCol, min(exclusive, line.count))
        } else {
            endCol = -1
        }
        return line.translateToString(
            trimRight: true,
            startCol: startCol,
            endCol: endCol,
            skipNullCellsFollowingWide: true,
            characterProvider: { self.terminal.getCharacter(for: $0) }
        )
    }

    public func extractLastCommandOutput(includeCommand: Bool = false) -> String? {
        guard let block = terminal.lastCompletedCommandBlock ?? terminal.activeRunningCommandBlock else {
            return nil
        }
        return terminal.extractCommandOutput(for: block, includeCommand: includeCommand)
    }

    open override func rightMouseDown(with event: NSEvent) {
        forwardedRightMouseDown = false
        if allowRightClickMouseReporting && shouldForwardMouseToTerminal(with: event) && !event.modifierFlags.contains(.shift) {
            if terminal.mouseMode.sendButtonPress() {
                forwardedRightMouseDown = true
                sharedMouseEvent(with: event)
                return
            }
        }
        super.rightMouseDown(with: event)
    }

    open override func rightMouseUp(with event: NSEvent) {
        if forwardedRightMouseDown {
            forwardedRightMouseDown = false
            if terminal.mouseMode.sendButtonRelease() {
                sharedMouseEvent(with: event)
                return
            }
        }
        super.rightMouseUp(with: event)
    }

    open override func mouseDown(with event: NSEvent) {
        if window?.firstResponder !== self {
            window?.makeFirstResponder(self)
        }
        mouseDownAnchor = nil
        didSelectOnMouseDown = false
        bypassingMouseReportingForDrag = event.modifierFlags.contains(.option) || !isAlternateScreen

        if shouldForwardMouseToTerminal(with: event) && terminal.mouseMode.sendButtonPress() {
            sharedMouseEvent(with: event)
            return
        }
        
        let hit = calculateMouseHit(with: event).grid
        mouseDownAnchor = hit
        
        switch event.clickCount {
        case 1:
            if selection.active == true {
                if event.modifierFlags.contains(.shift) {
                    selection.shiftExtend(bufferPosition: Position(col: hit.col, row: hit.row))
                    didSelectOnMouseDown = true
                } else {
                    selection.active = false
                }
            }
        case 2:
            let displayBuffer = terminal.displayBuffer
            selection.selectWordOrExpression(at: Position(col: hit.col, row: hit.row), in: displayBuffer)
            didSelectOnMouseDown = true
            
        default:
            // 3 and higher
            
            selection.select(row: hit.row)
            didSelectOnMouseDown = true
        }
        setNeedsDisplay(bounds)
    }
    
    func getPayload (for event: NSEvent) -> Any?
    {
        let hit = calculateMouseHit(with: event).grid
        let displayBuffer = terminal.displayBuffer
        let cd = displayBuffer.lines [hit.row][hit.col]
        return cd.getPayload()
    }
    
    public internal(set) var didSelectionDrag: Bool = false
    
    public override func mouseUp(with event: NSEvent) {
        let hit = calculateMouseHit(with: event).grid
        let wasSelecting = didSelectionDrag || didSelectOnMouseDown
        let bypassed = bypassingMouseReportingForDrag
        didSelectionDrag = false
        didSelectOnMouseDown = false
        mouseDownAnchor = nil
        bypassingMouseReportingForDrag = false

        updateHoverLink(at: hit, commandOverride: commandActive || event.modifierFlags.contains(.command))
        if !wasSelecting, let result = linkForClick(at: hit, hasCommandModifier: event.modifierFlags.contains(.command)) {
            if let semanticHit = SemanticLinkHit.classify(result.link, currentDirectory: terminal.hostCurrentDirectory) {
                terminalDelegate?.requestOpenSemanticLink(source: self, hit: semanticHit, rawLink: result.link, params: result.params)
            } else {
                terminalDelegate?.requestOpenLink(source: self, link: result.link, params: result.params)
            }
            return
        }
        if !bypassed && shouldForwardMouseToTerminal(with: event) && terminal.mouseMode.sendButtonRelease() {
            sharedMouseEvent(with: event)
            return
        }
        if wasSelecting && selection.active && !selection.getSelectedText().isEmpty {
            selectionCompleted?()
        }
    }
    
    public override func mouseDragged(with event: NSEvent) {
        let displayBuffer = terminal.displayBuffer
        let mouseHit = calculateMouseHit(with: event)
        let hit = mouseHit.grid
        if !bypassingMouseReportingForDrag && shouldForwardMouseToTerminal(with: event) {
            if terminal.mouseMode.sendMotionEvent() {
                let flags = encodeMouseEvent(with: event)
                let screenRow = max (0, min (displayBuffer.rows - 1, hit.row - displayBuffer.yDisp))
                terminal.sendMotion(buttonFlags: flags, x: hit.col, y: screenRow, pixelX: mouseHit.pixels.col, pixelY: mouseHit.pixels.row)
            
                return
            }
            if terminal.mouseMode != .off {
                return
            }
        }
                
        if selection.active {
            selection.dragExtend(bufferPosition: Position(col: hit.col, row: hit.row))
        } else {
            let startPos = mouseDownAnchor ?? Position(col: hit.col, row: hit.row)
            selection.setSoftStart(bufferPosition: startPos)
            selection.startSelection()
            if startPos != Position(col: hit.col, row: hit.row) {
                selection.dragExtend(bufferPosition: Position(col: hit.col, row: hit.row))
            }
        }
        didSelectionDrag = true
        autoScrollDelta = 0
        let screenRow = hit.row - displayBuffer.yDisp
        if selection.active {
            if screenRow <= 0 {
                autoScrollDelta = calcScrollingVelocity(delta: screenRow * -1) * -1
            } else if screenRow >= displayBuffer.rows {
                autoScrollDelta = calcScrollingVelocity(delta: screenRow - displayBuffer.rows)
            }
        }
        setNeedsDisplay(bounds)
    }
    
    func tryUrlFont () -> NSFont
    {
        for x in ["Optima", "Helvetica", "Helvetica Neue"] {
            if let font = NSFont (name: x, size: 12) {
                return font
            }
        }
        return NSFont.systemFont(ofSize: 12)
    }
    
    var urlPreview: NSTextField?
    private var lastReportedLink: String?
    func previewUrl (payload: String)
    {
        if let (url, _) = urlAndParamsFrom(payload: payload) {
            if let up = urlPreview {
                up.stringValue = url
                up.sizeToFit()
            } else {
                let nup: NSTextField
                if #available(macOS 10.12, *) {
                    nup = NSTextField (string: url)
                } else {
                    nup = NSTextField ()
                }
                nup.isBezeled = false
                nup.font = tryUrlFont ()
                nup.backgroundColor = nativeForegroundColor
                nup.textColor = nativeBackgroundColor
                nup.sizeToFit()
                nup.frame = CGRect (x: 0, y: 0, width: nup.frame.width, height: nup.frame.height)
                addSubview(nup)
                urlPreview = nup
            }
        }
    }
    
    func removePreviewUrl ()
    {
        if let urlPreview = self.urlPreview {
            urlPreview.removeFromSuperview()
            self.urlPreview = nil
        }
    }

    func reportLink(at position: Position)
    {
        guard linkReporting != .none else {
            lastReportedLink = nil
            return
        }
        let mode: Terminal.LinkLookupMode = linkReporting == .explicit ? .explicitOnly : .explicitAndImplicit
        let link = terminal.link(at: .buffer(position), mode: mode)
        if link != lastReportedLink {
            lastReportedLink = link
        }
    }

    func updateHoverLink(at position: Position, commandOverride: Bool? = nil)
    {
        let hoverModes: [LinkHighlightMode] = [.hover, .hoverWithModifier]
        guard hoverModes.contains(linkHighlightMode) else {
            if linkHighlightRange != nil {
                let oldRange = linkHighlightRange
                linkHighlightRange = nil
                invalidateLinkHighlight(oldRange: oldRange, newRange: nil)
                queuePendingDisplay()
            }
            return
        }
        let effectiveCommandActive = commandOverride ?? commandActive
        if linkHighlightMode == .hoverWithModifier && !effectiveCommandActive {
            if linkHighlightRange != nil {
                let oldRange = linkHighlightRange
                linkHighlightRange = nil
                invalidateLinkHighlight(oldRange: oldRange, newRange: nil)
                queuePendingDisplay()
            }
            return
        }
        let match = terminal.linkMatch(at: .buffer(position), mode: .explicitAndImplicit)
        let newRange = match?.rowRanges
        if newRange != linkHighlightRange {
            let oldRange = linkHighlightRange
            linkHighlightRange = newRange
            invalidateLinkHighlight(oldRange: oldRange, newRange: newRange)
            queuePendingDisplay()
        }
    }

    func currentMouseHit() -> Position?
    {
        guard let window else {
            return nil
        }
        let point = convert(window.mouseLocationOutsideOfEventStream, from: nil)
        return calculateMouseHit(at: point).grid
    }
    
    public override func mouseMoved(with event: NSEvent) {
        let hit = calculateMouseHit(with: event)
        if commandActive {
            if let payload = getPayload(for: event) as? String {
                previewUrl (payload: payload)
            }
            reportLink(at: hit.grid)
        }
        updateHoverLink(at: hit.grid)
        
        if terminal.mouseMode.sendMotionEvent() {
            let flags = encodeMouseEvent(with: event, overwriteRelease: true)
            terminal.sendMotion(buttonFlags: flags, x: hit.grid.col, y: hit.grid.row, pixelX: hit.pixels.col, pixelY: hit.pixels.row)
        }
    }
    
    public func sendMouseWheel(lines: Int, with event: NSEvent) -> Bool {
        guard lines != 0,
              allowMouseReporting,
              terminal.mouseMode != .off,
              !event.modifierFlags.contains(.option) else {
            return false
        }
        let hit = calculateMouseHit(with: event)
        let displayBuffer = terminal.displayBuffer
        let screenRow = max(0, min(displayBuffer.rows - 1, hit.grid.row - displayBuffer.yDisp))
        let flags = event.modifierFlags
        let button = lines > 0 ? 4 : 5
        let encoded = terminal.encodeButton(
            button: button,
            release: false,
            shift: flags.contains(.shift),
            meta: flags.contains(.option),
            control: flags.contains(.control)
        )
        let steps = min(abs(lines), 8)
        for _ in 0..<steps {
            terminal.sendEvent(
                buttonFlags: encoded,
                x: hit.grid.col,
                y: screenRow,
                pixelX: hit.pixels.col,
                pixelY: hit.pixels.row
            )
        }
        return true
    }

    open override func scrollWheel(with event: NSEvent) {
        if event.hasPreciseScrollingDeltas,
           !terminal.isDisplayBufferAlternate,
           !(allowMouseReporting && terminal.mouseMode != .off && !event.modifierFlags.contains(.option)) {
            let began = event.phase == .began || event.momentumPhase == .began
            let ended = event.phase == .ended || event.phase == .cancelled || event.momentumPhase == .ended || event.momentumPhase == .cancelled
            smoothScroll(pixelDeltaY: event.scrollingDeltaY, began: began, ended: ended)
            return
        }
        if event.deltaY == 0 {
            return
        }
        let velocity = calcScrollingVelocity(delta: Int (abs (event.deltaY)))
        let signedLines = event.deltaY > 0 ? velocity : -velocity
        if sendMouseWheel(lines: signedLines, with: event) {
            return
        }
        if event.deltaY > 0 {
            scrollUp (lines: velocity)
        } else {
            scrollDown(lines: velocity)
        }
    }
    
    private func calcScrollingVelocity (delta: Int) -> Int
    {
        if delta > 9 {
            return max (terminal.rows, 20)
        }
        if delta > 5 {
            return 10
        }
        if delta > 1 {
            return 3
        }
        return 1
    }
    
    public override func resetCursorRects() {
        addCursorRect(bounds, cursor: .iBeam)
    }
    
    public func resetFontSize ()
    {
        fontSet = FontSet (font: FontSet.defaultFont)
    }
    
    func getImageScale () -> CGFloat {
        self.window?.backingScaleFactor ?? 1
    }
    
    func scale (image: NSImage, size: CGSize) -> NSImage {
        
        let scaledImg = TTImage (size: CGSize (width: size.width, height: size.height))
        let srcRatio = image.size.height/image.size.width
        let scaledRatio = size.width/size.height
        scaledImg.lockFocus()
        let srcRect = CGRect(origin: CGPoint.zero, size: image.size)
        let dstRect: CGRect
        
        if srcRatio < scaledRatio {
            let nw = (size.height * image.size.width) / image.size.height
            dstRect = CGRect (x: (size.width-nw)/2, y: 0, width: nw, height: size.height)
        } else {
            let nh = (size.width * image.size.height) / image.size.width
            dstRect = CGRect (x: 0, y: (size.height-nh)/2, width: size.width, height: nh)
        }
        image.draw(in: dstRect, from: srcRect, operation: .copy, fraction: 1)
        
        scaledImg.unlockFocus()
        return scaledImg
    }
    
    func drawImageInStripe (image: TTImage, srcY: CGFloat, width: CGFloat, srcHeight: CGFloat, dstHeight: CGFloat, size: CGSize) -> TTImage? {
        guard let bitmapImage = NSBitmapImageRep (
                bitmapDataPlanes: nil,
                pixelsWide: Int(size.width), pixelsHigh: Int(size.height),
                bitsPerSample: 8, samplesPerPixel: 4,
                hasAlpha: true, isPlanar: false,
                colorSpaceName: NSColorSpaceName.calibratedRGB, bytesPerRow: 0, bitsPerPixel: 0) else {
            return nil
        }
        let stripe = NSImage (size: size)
        stripe.addRepresentation (bitmapImage)

        stripe.lockFocus()
        let srcRect = CGRect(x: 0, y: CGFloat(srcY), width: image.size.width, height: srcHeight)
        let destRect = CGRect(x: 0, y: 0, width: width, height: dstHeight)
        image.draw(in: destRect, from: srcRect, operation: .copy, fraction: 1.0)
        stripe.unlockFocus()
        return stripe
    }
    
    open func showCursor(source: Terminal) {
        guard !terminal.isSynchronizedOutputActive else {
            return
        }
        resetCursorBlink()
        #if canImport(MetalKit)
        if useMetalRenderer {
            metalRenderer?.handleCursorStateChanged(resetBlink: true)
            queueMetalDisplay()
            return
        }
        #endif
        queuePendingDisplay()
    }

    open func hideCursor(source: Terminal) {
        guard !terminal.isSynchronizedOutputActive else {
            return
        }
        #if canImport(MetalKit)
        if useMetalRenderer {
            metalRenderer?.handleCursorStateChanged(resetBlink: false)
            queueMetalDisplay()
            return
        }
        #endif
        queuePendingDisplay()
    }
    
    open func cursorStyleChanged (source: Terminal, newStyle: CursorStyle) {
        caretView.style = newStyle
        updateCaretView()
        #if canImport(MetalKit)
        if useMetalRenderer {
            metalRenderer?.handleCursorStateChanged(resetBlink: true)
            queueMetalDisplay()
        }
        #endif
    }

    open func bell(source: Terminal) {
        terminalDelegate?.bell (source: self)
    }

    open func progressReport(source: Terminal, report: Terminal.ProgressReport) {
        if Thread.isMainThread {
            handleProgressReport(report)
        } else {
            DispatchQueue.main.async { [weak self] in
                self?.handleProgressReport(report)
            }
        }
    }

    public func isProcessTrusted(source: Terminal) -> Bool {
        true
    }

    public func cellSizeInPixels(source: Terminal) -> (width: Int, height: Int)? {
        let scale = getImageScale()
        let width = Int(round(cellDimension.width * scale))
        let height = Int(round(cellDimension.height * scale))
        return (width, height)
    }
    
    public func mouseModeChanged(source: Terminal) {
        if source.mouseMode == .anyEvent {
            startTracking()
        } else {
            if terminal != nil {
                deregisterTrackingInterest()
            }
        }
    }
    
    public func setTerminalTitle(source: Terminal, title: String) {
        terminalDelegate?.setTerminalTitle(source: self, title: title)
    }
    
    public func sizeChanged(source: Terminal) {
        terminalDelegate?.sizeChanged(source: self, newCols: source.cols, newRows: source.rows)
        updateScroller ()
    }
    
    func ensureCaretIsVisible ()
    {
        let displayBuffer = terminal.displayBuffer
        if terminal.isUserScrolling || displayBuffer.yDisp < displayBuffer.yBase || subRowPixelOffset > 0.01 {
            scrollToBottom()
            return
        }
        let realCaret = displayBuffer.y + displayBuffer.yBase
        let viewportEnd = displayBuffer.yDisp + displayBuffer.rows
        if realCaret >= viewportEnd || realCaret < displayBuffer.yDisp {
            scrollToBottom()
        }
    }
    
    public func setTerminalIconTitle(source: Terminal, title: String) {
        //
    }
    
    // Terminal.Delegate method implementation
    public func windowCommand(source: Terminal, command: Terminal.WindowManipulationCommand) -> [UInt8]? {
        switch command {
        case .bringToFront:
            return nil
        case .deiconifyWindow:
            return nil
        case .iconifyWindow:
            return nil
        case .maximizeWindow:
            return nil
        case .maximizeWindowHorizontally:
            return nil
        case .maximizeWindowVertically:
            return nil
        case .moveWindowTo(_, _):
            return nil
        case .refreshWindow:
            return nil
        case .reportCellSizeInPixels:
            if let cellDimension {
                let h = Int(cellDimension.height * self.backingScaleFactor())
                let w = Int(cellDimension.width * self.backingScaleFactor())
                return terminal.cc.CSI + "6;\(h);\(w)t".utf8
            }
            return nil
        case .reportIconLabel:
            return nil
        case .reportScreenSizeCharacters:
            return nil
        case .resizeWindowTo(width: let width, height: let height):
            print("Request to resize to \(width)x\(height)")
            return nil
        case .sendToBack:
            return nil
        case .resizeTo(_):
            return nil
        case .resizeTerminal:
            return nil
        case .restoreMaximizedWindow:
            return nil
        case .undoFullScreen:
            return nil
        case .switchToFullScreen:
            return nil
        case .toggleFullScreen:
            return nil
        case .reportTerminalState:
            return nil
        case .reportTerminalPosition:
            return nil
        case .reportTextAreaPosition:
            return nil
        case .reportTextAreaPixelDimension:
            guard let cellDimension else { return nil }
            let factor = self.backingScaleFactor()
            let h = Int(round(cellDimension.height * factor * CGFloat(terminal.rows)))
            let w = Int(round(cellDimension.width * factor * CGFloat(terminal.cols)))
            return terminal.cc.CSI + "4;\(h);\(w)t".utf8
        case .reportSizeOfScreenInPixels:
            return nil
        case .reportTextAreaCharacters:
            // The base implementation is good enough
            return nil
        case .reportWindowTitle:
            return nil
        case .reportTerminalWindowPixelDimension:
            return nil
        }
    }
    
    public func iTermContent (source: Terminal, content: ArraySlice<UInt8>) {
        terminalDelegate?.iTermContent(source: self, content: content)
    }

    public func clipboardCopy(source: Terminal, content: Data) {
        terminalDelegate?.clipboardCopy(source: self, content: content)
    }

    open func notify(source: Terminal, title: String, body: String) {
        terminalDelegate?.terminalNotification(source: self, title: title, body: body)
    }

    open func semanticCommandStateChanged(source: Terminal) {
        activePromptNavigationRow = nil
        terminalDelegate?.semanticCommandStateChanged(source: self)
    }
}


// Default implementations for TerminalViewDelegate

extension TerminalViewDelegate {
    public func requestOpenLink (source: TerminalView, link: String, params: [String:String])
    {
        if let url = URL(string: link) {
            NSWorkspace.shared.open(url)
        }
    }

    public func requestOpenSemanticLink (source: TerminalView, hit: SemanticLinkHit, rawLink: String, params: [String: String]) {
        requestOpenLink(source: source, link: rawLink, params: params)
    }
    
    public func bell (source: TerminalView)
    {
        NSSound.beep()
    }
    
    public func iTermContent (source: TerminalView, content: ArraySlice<UInt8>) {
    }

    public func terminalNotification (source: TerminalView, title: String, body: String) {
    }

    public func semanticCommandStateChanged (source: TerminalView) {
    }
}
#endif

