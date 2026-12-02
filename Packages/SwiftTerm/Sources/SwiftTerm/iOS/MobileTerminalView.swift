#if os(iOS) || os(visionOS)
import UIKit
import CoreText
import CoreGraphics
import QuartzCore

/// High-frequency UIKit terminal emulator backed by SwiftTerm's VT100/ANSI/xterm-256color engine,
/// CoreText `CTLine` row-cached shaping, `DECSET 2026` synchronized output frame gating,
/// 120Hz ProMotion kinetic scroll physics, and full `UITextInput` CJK IME preedit.
open class MobileTerminalView: UIView, TerminalDelegate {
    public weak var mobileDelegate: MobileTerminalViewDelegate?
    public private(set) var terminal: Terminal!

    // MARK: - UITextInputTraits & IME Backing Storage
    public var autocapitalizationType: UITextAutocapitalizationType = .none
    public var autocorrectionType: UITextAutocorrectionType = .no
    public var spellCheckingType: UITextSpellCheckingType = .no
    public var smartQuotesType: UITextSmartQuotesType = .no
    public var smartDashesType: UITextSmartDashesType = .no
    public var smartInsertDeleteType: UITextSmartInsertDeleteType = .no
    // `.default` enables native CJK Pinyin, Dictation, and Scribble while keeping autocorrect disabled
    public var keyboardType: UIKeyboardType = .default
    public var keyboardAppearance: UIKeyboardAppearance = .dark
    public var returnKeyType: UIReturnKeyType = .default

    public weak var inputDelegate: UITextInputDelegate?
    lazy var textInputTokenizer = UITextInputStringTokenizer(textInput: self)
    public internal(set) var markedTextBuffer: String?
    public internal(set) var markedSelectedNSRange = NSRange(location: 0, length: 0)

    /// Hardware keyboard `Option` acts as Meta (`ESC` prefix) by default.
    public var optionAsMeta: Bool = true

    // MARK: - Renderer, Palette & Geometry
    let colorPalette = MobileTerminalColorPalette()
    public private(set) var rowShaper: MobileTerminalRowShaper!

    public var defaultBackgroundColor: UIColor {
        get { colorPalette.defaultBackground }
        set {
            colorPalette.defaultBackground = newValue
            colorPalette.invalidate()
            backgroundColor = newValue
            setNeedsDisplay()
        }
    }
    public var defaultForegroundColor: UIColor {
        get { colorPalette.defaultForeground }
        set { colorPalette.defaultForeground = newValue; colorPalette.invalidate(); setNeedsDisplay() }
    }
    public var cursorTintColor: UIColor {
        get { colorPalette.cursorTint }
        set { colorPalette.cursorTint = newValue; setNeedsDisplay() }
    }
    public var selectionTintColor: UIColor {
        get { colorPalette.selectionTint }
        set { colorPalette.selectionTint = newValue; setNeedsDisplay() }
    }

    public func applyAppearance(isDark: Bool) {
        guard colorPalette.applyTheme(isDark: isDark) else { return }
        keyboardAppearance = isDark ? .dark : .light
        backgroundColor = colorPalette.defaultBackground
        updateSelectionHandleColors()
        setNeedsDisplay()
        if isFirstResponder {
            reloadInputViews()
        }
    }

    public private(set) var fontSize: CGFloat = 13.0
    public let minFontSize: CGFloat = 9.0
    public let maxFontSize: CGFloat = 24.0
    public var cellWidth: CGFloat { rowShaper.cellWidth }
    public var cellHeight: CGFloat { rowShaper.cellHeight }
    let horizontalInset: CGFloat = 6.0
    let verticalInset: CGFloat = 6.0

    // MARK: - Sticky Touch Modifiers (Ctrl / Alt / Cmd)
    public var ctrlModifierState: MobileStickyModifierState = .inactive {
        didSet {
            if oldValue != ctrlModifierState {
                accessoryToolbar?.syncModifierStates()
                mobileDelegate?.mobileTerminalCtrlStateChanged(source: self, isActive: ctrlModifierState.isActive)
            }
        }
    }
    public var altModifierState: MobileStickyModifierState = .inactive {
        didSet {
            if oldValue != altModifierState { accessoryToolbar?.syncModifierStates() }
        }
    }
    public var cmdModifierState: MobileStickyModifierState = .inactive {
        didSet {
            if oldValue != cmdModifierState { accessoryToolbar?.syncModifierStates() }
        }
    }

    public var isCtrlModifierActive: Bool {
        get { ctrlModifierState.isActive }
        set { ctrlModifierState = newValue ? .latched : .inactive }
    }

    // MARK: - DECSET 2026 Frame Gating & 120Hz Kinetic Scroll State
    public var isScrollbackLocked: Bool = false {
        didSet {
            terminal.userScrolling = isScrollbackLocked || terminal.displayBuffer.yDisp < terminal.displayBuffer.yBase
            notifyScrollState()
            setNeedsDisplay()
        }
    }

    /// True while DECSET 2026 (`CSI ? 2026 h`) has buffered mutations awaiting atomic commit (`CSI ? 2026 l`).
    public internal(set) var pendingSynchronizedFrameCommit: Bool = false
    /// Diagnostic count of suppressed torn frames during DECSET 2026 synchronized output batches.
    public private(set) var suppressedTornFramesCount: Int = 0

    /// Smooth sub-row vertical pixel offset (`0 ..< cellHeight`) during 120Hz touch drag & momentum deceleration.
    public internal(set) var subRowPixelOffset: CGFloat = 0
    var scrollVelocityPointsPerSec: CGFloat = 0
    var displayLink: CADisplayLink?
    var lastDisplayLinkTimestamp: CFTimeInterval = 0
    var selectionEdgeAutoScrollVelocity: CGFloat = 0

    var pinchBaseFontSize: CGFloat = 13.0
    weak var canvasPanGesture: UIPanGestureRecognizer?
    var canvasPanMode: CanvasPanMode = .undecided
    var lastNotifiedScrollLocked: Bool?
    var lastNotifiedScrollDistance: Int?

    enum CanvasPanMode {
        case undecided
        case verticalScroll
        case horizontalSelection
        case tuiMouseDrag
    }

    // MARK: - Touch Selection, Handles, Edit Menu & Search
    public struct GridPoint: Equatable, Sendable {
        public var col: Int
        public var bufferRow: Int
        public init(col: Int, bufferRow: Int) {
            self.col = col
            self.bufferRow = bufferRow
        }
    }

    public struct SearchMatch: Equatable, Sendable {
        public let bufferRow: Int
        public let col: Int
        public let length: Int
    }

    public internal(set) var selectionAnchor: GridPoint?
    public internal(set) var selectionFocus: GridPoint?
    let startSelectionHandle = MobileSelectionHandleView(isStart: true)
    let endSelectionHandle = MobileSelectionHandleView(isStart: false)
    var draggingHandleIsStart: Bool?
    var editMenuInteraction: UIEditMenuInteraction?

    lazy var searchService = SearchService(terminal: terminal)
    public internal(set) var activeSearchQuery: String = ""
    public internal(set) var searchMatches: [SearchMatch] = []
    public internal(set) var activeSearchMatchIndex: Int?

    public var accessoryToolbar: MobileTerminalAccessoryToolbar? {
        didSet { reloadInputViews() }
    }

    override open var inputAccessoryView: UIView? {
        accessoryToolbar
    }

    // MARK: - Initialization & Lifecycle

    override public init(frame: CGRect) {
        super.init(frame: frame)
        commonInit()
    }

    required public init?(coder: NSCoder) {
        super.init(coder: coder)
        commonInit()
    }

    deinit {
        displayLink?.invalidate()
    }

    private func commonInit() {
        isOpaque = true
        backgroundColor = colorPalette.defaultBackground
        contentMode = .redraw
        isMultipleTouchEnabled = true
        clipsToBounds = true

        let initialScale = UIScreen.main.scale
        rowShaper = MobileTerminalRowShaper(fontSize: fontSize, scale: initialScale)

        let cols = max(20, Int((max(bounds.width, 320) - horizontalInset * 2) / cellWidth))
        let rows = max(6, Int((max(bounds.height, 240) - verticalInset * 2) / cellHeight))
        let opts = TerminalOptions(cols: cols, rows: rows, termName: "xterm-256color", scrollback: 5_000)
        terminal = Terminal(delegate: self, options: opts)

        let toolbar = MobileTerminalAccessoryToolbar(frame: CGRect(x: 0, y: 0, width: 390, height: 48))
        toolbar.attach(to: self)
        accessoryToolbar = toolbar

        setupSelectionHandlesAndInteractions()
        setupGestures()
    }

    override open func didMoveToWindow() {
        super.didMoveToWindow()
        if let winScale = window?.screen.scale, abs(winScale - rowShaper.backingScale) > 0.01 {
            rowShaper.configureFonts(fontSize: fontSize, scale: winScale)
            updateGridGeometry(forceNotify: false)
            setNeedsDisplay()
        }
        if window == nil {
            stopKineticScroll()
        }
    }

    override open var canBecomeFirstResponder: Bool { true }

    override open func becomeFirstResponder() -> Bool {
        let ok = super.becomeFirstResponder()
        if ok { setNeedsDisplay() }
        return ok
    }

    override open func resignFirstResponder() -> Bool {
        let ok = super.resignFirstResponder()
        if ok { setNeedsDisplay() }
        return ok
    }

    // MARK: - Font & Grid Geometry

    public func setFontSize(_ newSize: CGFloat) {
        let clamped = min(maxFontSize, max(minFontSize, (newSize * 2).rounded() / 2))
        guard abs(clamped - fontSize) >= 0.25 else { return }
        fontSize = clamped
        let scale = window?.screen.scale ?? UIScreen.main.scale
        rowShaper.configureFonts(fontSize: clamped, scale: scale)
        subRowPixelOffset = 0
        updateGridGeometry(forceNotify: true)
        layoutSelectionHandles()
        mobileDelegate?.mobileTerminalFontSizeChanged(source: self, fontSize: clamped)
        setNeedsDisplay()
    }

    public func stepFontSize(delta: CGFloat) {
        setFontSize(fontSize + delta)
    }

    override open func layoutSubviews() {
        super.layoutSubviews()
        let scale = window?.screen.scale ?? UIScreen.main.scale
        if abs(scale - rowShaper.backingScale) > 0.01 {
            rowShaper.configureFonts(fontSize: fontSize, scale: scale)
        }
        updateGridGeometry(forceNotify: false)
        layoutSelectionHandles()
    }

    private func updateGridGeometry(forceNotify: Bool) {
        guard bounds.width > 40, bounds.height > 40, cellWidth > 0, cellHeight > 0 else { return }
        let usableW = max(cellWidth * 10, bounds.width - horizontalInset * 2)
        let usableH = max(cellHeight * 3, bounds.height - verticalInset * 2)
        let newCols = max(10, Int(floor(usableW / cellWidth)))
        let newRows = max(3, Int(floor(usableH / cellHeight)))

        if newCols != terminal.cols || newRows != terminal.rows {
            let wasAtBottom = terminal.buffer.yDisp >= terminal.buffer.yBase
            terminal.resize(cols: newCols, rows: newRows)
            rowShaper.invalidateAll()
            if !activeSearchQuery.isEmpty {
                refreshSearchMatches(keepCurrentIndex: true)
            }
            if wasAtBottom && !isScrollbackLocked {
                terminal.buffer.yDisp = terminal.buffer.yBase
                subRowPixelOffset = 0
            }
            mobileDelegate?.mobileTerminalSizeChanged(source: self, cols: newCols, rows: newRows)
            notifyScrollState()
            setNeedsDisplay()
        } else if forceNotify {
            mobileDelegate?.mobileTerminalSizeChanged(source: self, cols: newCols, rows: newRows)
        }
    }

    // MARK: - Data Feed & DECSET 2026 Synchronized Output Gating

    public func feed(_ data: Data) {
        guard !data.isEmpty else { return }
        let savedDisp = terminal.buffer.yDisp
        let preserveScroll = isScrollbackLocked || (terminal.buffer.yDisp < terminal.buffer.yBase)
        terminal.userScrolling = preserveScroll
        terminal.feed(byteArray: [UInt8](data))
        if preserveScroll {
            terminal.buffer.yDisp = min(terminal.buffer.yBase, max(0, savedDisp))
        } else {
            terminal.buffer.yDisp = terminal.buffer.yBase
            subRowPixelOffset = 0
        }

        if !activeSearchQuery.isEmpty {
            searchService.invalidate()
        }

        // DECSET 2026 (`CSI ? 2026 h`): hold committed displayBuffer snapshot without tearing mid-frame!
        if terminal.isSynchronizedOutputActive {
            pendingSynchronizedFrameCommit = true
            suppressedTornFramesCount += 1
            return
        }

        pendingSynchronizedFrameCommit = false
        notifyScrollState()
        mobileDelegate?.mobileTerminalViewportDidUpdate(source: self)
        setNeedsDisplay()
    }

    public func feedText(_ text: String) {
        feed(Data(text.utf8))
    }

    public func resetTerminal() {
        stopKineticScroll()
        clearSelection()
        clearSearch()
        unmarkText()
        isScrollbackLocked = false
        subRowPixelOffset = 0
        rowShaper.invalidateAll()
        terminal.resetToInitialState()
        setNeedsDisplay()
    }

    public func resetModesPreservingHistory() {
        stopKineticScroll()
        clearSelection()
        unmarkText()
        isScrollbackLocked = false
        subRowPixelOffset = 0
        terminal.resetTransientModes()
        notifyScrollState()
        setNeedsDisplay()
    }

    // MARK: - Paste (Sanitized against Bracketed-Paste Breakout)

    public func requestPasteFromClipboard() {
        guard let text = UIPasteboard.general.string, !text.isEmpty else { return }
        requestPaste(text)
    }

    public func requestPaste(_ text: String) {
        let inspection = MobileTerminalPasteSanitizer.inspect(text)
        guard !inspection.sanitizedText.isEmpty else { return }
        if inspection.isMultiline, let mobileDelegate {
            mobileDelegate.mobileTerminalRequestMultilinePaste(
                source: self,
                text: inspection.sanitizedText,
                lineCount: inspection.lineCount
            )
            return
        }
        confirmPaste(inspection.sanitizedText)
    }

    public func confirmPaste(_ text: String) {
        let payload = MobileTerminalPasteSanitizer.makeWirePayload(
            for: text,
            bracketedPasteMode: terminal.bracketedPasteMode
        )
        guard !payload.isEmpty else { return }
        if !isScrollbackLocked {
            scrollToBottom()
        }
        sendBytes(payload)
    }

    // MARK: - CoreText Row-Cached Viewport Rendering

    override open func draw(_ rect: CGRect) {
        guard let ctx = UIGraphicsGetCurrentContext(), let terminal else { return }

        ctx.setFillColor(colorPalette.defaultBackground.cgColor)
        ctx.fill(bounds)

        let displayBuffer = terminal.displayBuffer
        let rows = terminal.rows
        let cols = terminal.cols
        let yDisp = displayBuffer.yDisp
        let subOffset = (yDisp < displayBuffer.yBase) ? subRowPixelOffset : 0
        let extraRow = subOffset > 0.1 ? 1 : 0

        let viewportClip = CGRect(
            x: 0,
            y: verticalInset,
            width: bounds.width,
            height: CGFloat(rows) * cellHeight
        )
        ctx.saveGState()
        ctx.clip(to: viewportClip)

        for row in 0..<(rows + extraRow) {
            let rowY = verticalInset + CGFloat(row) * cellHeight - subOffset
            let rowRect = CGRect(x: 0, y: rowY, width: bounds.width, height: cellHeight)
            if !rowRect.intersects(rect) || !rowRect.intersects(viewportClip) { continue }

            let bufferRow = yDisp + row
            guard bufferRow >= 0, bufferRow < displayBuffer.lines.count else { continue }
            let line = displayBuffer.lines[bufferRow]

            let layout = rowShaper.resolveRow(
                line: line,
                cols: cols,
                terminal: terminal,
                palette: colorPalette
            )

            // Pass 1: Coalesced cell backgrounds
            rowShaper.drawRowBackgrounds(layout, in: ctx, originX: horizontalInset, rowY: rowY)

            // Pass 2: Search match & touch selection highlights
            drawSearchAndSelectionHighlights(forBufferRow: bufferRow, rowY: rowY, cols: cols, in: ctx)

            // Pass 3: Cached CoreText glyphs, procedural vector glyphs & underlines
            rowShaper.drawRowForeground(layout, in: ctx, originX: horizontalInset, rowY: rowY)
        }

        // Pass 4: Cursor + Inline CJK IME Marked-Text Preedit
        let cursorBufferRow = displayBuffer.yBase + displayBuffer.y
        let visibleCursorRow = cursorBufferRow - yDisp
        if visibleCursorRow >= 0 && visibleCursorRow < (rows + extraRow) {
            let curCol = min(max(0, displayBuffer.x), max(0, cols - 1))
            let cx = horizontalInset + CGFloat(curCol) * cellWidth
            let cy = verticalInset + CGFloat(visibleCursorRow) * cellHeight - subOffset
            if let marked = markedTextBuffer, !marked.isEmpty {
                drawMarkedTextPreedit(marked, at: CGPoint(x: cx, y: cy), in: ctx)
            } else if !terminal.isCursorHidden {
                drawCursor(atCol: curCol, bufferRow: cursorBufferRow, origin: CGPoint(x: cx, y: cy), in: ctx, displayBuffer: displayBuffer)
            }
        }

        ctx.restoreGState()

        // Pass 5: Right-edge scrollback search match tick marks & scroll indicator
        drawScrollbarOverlays(in: ctx, displayBuffer: displayBuffer)
    }

    private func drawCursor(atCol curCol: Int, bufferRow: Int, origin: CGPoint, in ctx: CGContext, displayBuffer: Buffer) {
        var spanCols = 1
        var cursorChar: Character = " "
        var cursorStyle: CharacterStyle = []
        if bufferRow >= 0, bufferRow < displayBuffer.lines.count {
            let cd = displayBuffer.lines[bufferRow][curCol]
            spanCols = max(1, Int(cd.width == 0 ? 1 : cd.width))
            cursorChar = terminal.getCharacter(for: cd)
            cursorStyle = cd.attribute.style
        }
        let curRect = CGRect(x: origin.x, y: origin.y, width: cellWidth * CGFloat(spanCols), height: cellHeight)
        ctx.setFillColor(colorPalette.cursorTint.cgColor)

        switch terminal.options.cursorStyle {
        case .blinkBar, .steadyBar:
            ctx.fill(CGRect(x: origin.x, y: origin.y, width: 2.0, height: cellHeight))
        case .blinkUnderline, .steadyUnderline:
            ctx.fill(CGRect(x: origin.x, y: origin.y + cellHeight - 2.5, width: curRect.width, height: 2.5))
        case .blinkBlock, .steadyBlock:
            if isFirstResponder {
                ctx.fill(curRect)
                if cursorChar != "\0" && cursorChar != " " {
                    rowShaper.drawSingleCursorCharacter(
                        cursorChar,
                        style: cursorStyle,
                        spanCols: spanCols,
                        color: colorPalette.defaultBackground,
                        in: ctx,
                        cellOrigin: origin
                    )
                }
            } else {
                ctx.setStrokeColor(colorPalette.cursorTint.cgColor)
                ctx.setLineWidth(1.5)
                ctx.stroke(curRect.insetBy(dx: 0.75, dy: 0.75))
            }
        }
    }
}
#endif
