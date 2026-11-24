#if os(iOS) || os(visionOS)
import UIKit
import CoreText
import CoreGraphics

public typealias TTImage = UIImage
typealias TTColor = UIColor
typealias TTFont = UIFont
typealias TTRect = CGRect
typealias TTBezierPath = UIBezierPath

public protocol MobileTerminalViewDelegate: AnyObject {
    func mobileTerminalSend(source: MobileTerminalView, data: Data)
    func mobileTerminalSizeChanged(source: MobileTerminalView, cols: Int, rows: Int)
    func mobileTerminalSetTitle(source: MobileTerminalView, title: String)
    func mobileTerminalBell(source: MobileTerminalView)
    func mobileTerminalRequestMultilinePaste(source: MobileTerminalView, text: String, lineCount: Int)
    func mobileTerminalScrollStateChanged(source: MobileTerminalView, isScrollLocked: Bool, scrolledLinesFromBottom: Int)
    func mobileTerminalCtrlStateChanged(source: MobileTerminalView, isActive: Bool)
    func mobileTerminalFontSizeChanged(source: MobileTerminalView, fontSize: CGFloat)
}

public extension MobileTerminalViewDelegate {
    func mobileTerminalSetTitle(source: MobileTerminalView, title: String) {}
    func mobileTerminalBell(source: MobileTerminalView) {}
    func mobileTerminalScrollStateChanged(source: MobileTerminalView, isScrollLocked: Bool, scrolledLinesFromBottom: Int) {}
    func mobileTerminalCtrlStateChanged(source: MobileTerminalView, isActive: Bool) {}
    func mobileTerminalFontSizeChanged(source: MobileTerminalView, fontSize: CGFloat) {}
}

/// Crisp UIKit terminal emulator view backed by SwiftTerm's VT100/ANSI/xterm-256color engine.
open class MobileTerminalView: UIView, UIKeyInput, UITextInputTraits, TerminalDelegate {
    public weak var mobileDelegate: MobileTerminalViewDelegate?
    public private(set) var terminal: Terminal!

    // MARK: - UITextInputTraits
    public var autocapitalizationType: UITextAutocapitalizationType = .none
    public var autocorrectionType: UITextAutocorrectionType = .no
    public var spellCheckingType: UITextSpellCheckingType = .no
    public var smartQuotesType: UITextSmartQuotesType = .no
    public var smartDashesType: UITextSmartDashesType = .no
    public var smartInsertDeleteType: UITextSmartInsertDeleteType = .no
    public var keyboardType: UIKeyboardType = .asciiCapable
    public var keyboardAppearance: UIKeyboardAppearance = .dark
    public var returnKeyType: UIReturnKeyType = .default

    // MARK: - Appearance & Metrics
    private var isDarkAppearance: Bool = true
    public var defaultBackgroundColor = UIColor(red: 0.039, green: 0.047, blue: 0.055, alpha: 1.0) {
        didSet { backgroundColor = defaultBackgroundColor; setNeedsDisplay() }
    }
    public var defaultForegroundColor = UIColor(red: 0.93, green: 0.95, blue: 0.94, alpha: 1.0) {
        didSet { setNeedsDisplay() }
    }
    public var cursorTintColor = UIColor(red: 0.78, green: 0.94, blue: 0.42, alpha: 0.90) {
        didSet { setNeedsDisplay() }
    }
    public var selectionTintColor = UIColor(red: 0.35, green: 0.78, blue: 0.98, alpha: 0.30) {
        didSet { setNeedsDisplay() }
    }

    public func applyAppearance(isDark: Bool) {
        guard isDark != isDarkAppearance else { return }
        isDarkAppearance = isDark
        keyboardAppearance = isDark ? .dark : .light
        if isDark {
            defaultBackgroundColor = UIColor(red: 0.039, green: 0.047, blue: 0.055, alpha: 1.0)
            defaultForegroundColor = UIColor(red: 0.93, green: 0.95, blue: 0.94, alpha: 1.0)
            cursorTintColor = UIColor(red: 0.78, green: 0.94, blue: 0.42, alpha: 0.90)
            selectionTintColor = UIColor(red: 0.50, green: 0.81, blue: 0.86, alpha: 0.28)
        } else {
            defaultBackgroundColor = UIColor(red: 0.969, green: 0.973, blue: 0.980, alpha: 1.0)
            defaultForegroundColor = UIColor(red: 0.075, green: 0.098, blue: 0.125, alpha: 1.0)
            cursorTintColor = UIColor(red: 0.118, green: 0.478, blue: 0.220, alpha: 0.88)
            selectionTintColor = UIColor(red: 0.055, green: 0.459, blue: 0.569, alpha: 0.22)
        }
        if isFirstResponder {
            reloadInputViews()
        }
    }

    public private(set) var fontSize: CGFloat = 13.0
    public let minFontSize: CGFloat = 9.0
    public let maxFontSize: CGFloat = 24.0

    private var regularFont: UIFont = .monospacedSystemFont(ofSize: 13.0, weight: .regular)
    private var boldFont: UIFont = .monospacedSystemFont(ofSize: 13.0, weight: .bold)
    private var italicFont: UIFont = .italicSystemFont(ofSize: 13.0)
    public private(set) var cellWidth: CGFloat = 8.0
    public private(set) var cellHeight: CGFloat = 17.0
    private let horizontalInset: CGFloat = 6.0
    private let verticalInset: CGFloat = 6.0

    // Sticky Ctrl modifier for touch input
    public var isCtrlModifierActive: Bool = false {
        didSet {
            if oldValue != isCtrlModifierActive {
                accessoryToolbar?.setCtrlActive(isCtrlModifierActive)
                mobileDelegate?.mobileTerminalCtrlStateChanged(source: self, isActive: isCtrlModifierActive)
            }
        }
    }

    // Scrollback lock & pan state
    public var isScrollbackLocked: Bool = false {
        didSet {
            terminal.userScrolling = isScrollbackLocked || terminal.buffer.yDisp < terminal.buffer.yBase
            notifyScrollState()
            setNeedsDisplay()
        }
    }
    private var panResidualY: CGFloat = 0
    private var pinchBaseFontSize: CGFloat = 13.0
    private weak var scrollPanGesture: UIPanGestureRecognizer?

    // Touch text selection (buffer-invariant row + column)
    public struct GridPoint: Equatable {
        public var col: Int
        public var bufferRow: Int
    }
    public private(set) var selectionAnchor: GridPoint?
    public private(set) var selectionFocus: GridPoint?

    // Custom touch accessory toolbar
    public var accessoryToolbar: MobileTerminalAccessoryToolbar? {
        didSet { reloadInputViews() }
    }

    override open var inputAccessoryView: UIView? {
        accessoryToolbar
    }

    // Standard tuned 16-color ANSI palettes matching SSHMon dark obsidian & quartz light instrument themes
    private static let base16Palette: [(CGFloat, CGFloat, CGFloat)] = [
        (0.11, 0.13, 0.15), // 0 black
        (0.92, 0.36, 0.36), // 1 red
        (0.45, 0.86, 0.62), // 2 green
        (0.95, 0.72, 0.30), // 3 yellow
        (0.38, 0.68, 0.96), // 4 blue
        (0.76, 0.54, 0.96), // 5 magenta
        (0.35, 0.82, 0.90), // 6 cyan
        (0.85, 0.88, 0.87), // 7 white
        (0.42, 0.46, 0.49), // 8 bright black
        (1.00, 0.45, 0.45), // 9 bright red
        (0.78, 0.94, 0.42), // 10 bright green (#C7F06B)
        (1.00, 0.80, 0.38), // 11 bright yellow (#FFB340)
        (0.48, 0.76, 1.00), // 12 bright blue
        (0.85, 0.66, 1.00), // 13 bright magenta
        (0.50, 0.81, 0.86), // 14 bright cyan
        (0.97, 0.98, 0.97), // 15 bright white
    ]

    private static let light16Palette: [(CGFloat, CGFloat, CGFloat)] = [
        (0.08, 0.10, 0.13), // 0 black
        (0.78, 0.16, 0.19), // 1 red
        (0.09, 0.50, 0.25), // 2 green
        (0.68, 0.40, 0.02), // 3 yellow/amber
        (0.08, 0.38, 0.76), // 4 blue
        (0.54, 0.20, 0.74), // 5 magenta
        (0.04, 0.45, 0.56), // 6 cyan
        (0.34, 0.39, 0.45), // 7 white (muted slate on light bg)
        (0.44, 0.49, 0.55), // 8 bright black
        (0.84, 0.19, 0.22), // 9 bright red
        (0.12, 0.48, 0.22), // 10 bright green
        (0.76, 0.42, 0.02), // 11 bright yellow
        (0.10, 0.44, 0.85), // 12 bright blue
        (0.62, 0.24, 0.82), // 13 bright magenta
        (0.05, 0.48, 0.60), // 14 bright cyan
        (0.06, 0.08, 0.11), // 15 bright white (high-contrast ink on light bg)
    ]

    // MARK: - Initialization

    override public init(frame: CGRect) {
        super.init(frame: frame)
        commonInit()
    }

    required public init?(coder: NSCoder) {
        super.init(coder: coder)
        commonInit()
    }

    private func commonInit() {
        isOpaque = true
        backgroundColor = defaultBackgroundColor
        contentMode = .redraw
        isMultipleTouchEnabled = true

        recomputeFontMetrics()
        let cols = max(20, Int(( max(bounds.width, 320) - horizontalInset * 2 ) / cellWidth))
        let rows = max(6, Int(( max(bounds.height, 240) - verticalInset * 2 ) / cellHeight))
        let opts = TerminalOptions(cols: cols, rows: rows, termName: "xterm-256color", scrollback: 2_500)
        terminal = Terminal(delegate: self, options: opts)

        let toolbar = MobileTerminalAccessoryToolbar(frame: CGRect(x: 0, y: 0, width: 390, height: 46))
        toolbar.attach(to: self)
        accessoryToolbar = toolbar

        setupGestures()
    }

    private func setupGestures() {
        let tap = UITapGestureRecognizer(target: self, action: #selector(handleTap(_:)))
        addGestureRecognizer(tap)

        let pan = UIPanGestureRecognizer(target: self, action: #selector(handlePan(_:)))
        pan.maximumNumberOfTouches = 1
        addGestureRecognizer(pan)
        scrollPanGesture = pan

        let pinch = UIPinchGestureRecognizer(target: self, action: #selector(handlePinch(_:)))
        addGestureRecognizer(pinch)

        let longPress = UILongPressGestureRecognizer(target: self, action: #selector(handleLongPress(_:)))
        longPress.minimumPressDuration = 0.38
        addGestureRecognizer(longPress)
    }

    override open func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        if gestureRecognizer === scrollPanGesture, let pan = gestureRecognizer as? UIPanGestureRecognizer {
            let velocity = pan.velocity(in: self)
            return abs(velocity.y) >= abs(velocity.x)
        }
        return super.gestureRecognizerShouldBegin(gestureRecognizer)
    }

    override open var canBecomeFirstResponder: Bool { true }

    public var hasText: Bool { true }

    // MARK: - Font & Geometry

    public func setFontSize(_ newSize: CGFloat) {
        let clamped = min(maxFontSize, max(minFontSize, (newSize * 2).rounded() / 2))
        guard abs(clamped - fontSize) >= 0.25 else { return }
        fontSize = clamped
        recomputeFontMetrics()
        updateGridGeometry(forceNotify: true)
        mobileDelegate?.mobileTerminalFontSizeChanged(source: self, fontSize: clamped)
        setNeedsDisplay()
    }

    public func stepFontSize(delta: CGFloat) {
        setFontSize(fontSize + delta)
    }

    private func recomputeFontMetrics() {
        regularFont = UIFont.monospacedSystemFont(ofSize: fontSize, weight: .regular)
        boldFont = UIFont.monospacedSystemFont(ofSize: fontSize, weight: .bold)
        if let desc = regularFont.fontDescriptor.withSymbolicTraits(.traitItalic) {
            italicFont = UIFont(descriptor: desc, size: fontSize)
        } else {
            italicFont = regularFont
        }
        let sample = ("W" as NSString).size(withAttributes: [.font: regularFont])
        cellWidth = max(5.0, floor(sample.width * 100) / 100)
        cellHeight = max(10.0, ceil(regularFont.ascender - regularFont.descender + regularFont.leading + 2.0))
    }

    override open func layoutSubviews() {
        super.layoutSubviews()
        updateGridGeometry(forceNotify: false)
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
            if wasAtBottom && !isScrollbackLocked {
                terminal.buffer.yDisp = terminal.buffer.yBase
            }
            mobileDelegate?.mobileTerminalSizeChanged(source: self, cols: newCols, rows: newRows)
            notifyScrollState()
            setNeedsDisplay()
        } else if forceNotify {
            mobileDelegate?.mobileTerminalSizeChanged(source: self, cols: newCols, rows: newRows)
        }
    }

    // MARK: - Data Feed & Input

    public func feed(_ data: Data) {
        guard !data.isEmpty else { return }
        let savedDisp = terminal.buffer.yDisp
        let preserveScroll = isScrollbackLocked || (terminal.buffer.yDisp < terminal.buffer.yBase)
        terminal.userScrolling = preserveScroll
        let bytes = [UInt8](data)
        terminal.feed(byteArray: bytes)
        if preserveScroll {
            terminal.buffer.yDisp = min(terminal.buffer.yBase, max(0, savedDisp))
        } else {
            terminal.buffer.yDisp = terminal.buffer.yBase
        }
        notifyScrollState()
        setNeedsDisplay()
    }

    public func feedText(_ text: String) {
        feed(Data(text.utf8))
    }

    public func resetTerminal() {
        clearSelection()
        isScrollbackLocked = false
        terminal.resetToInitialState()
        setNeedsDisplay()
    }

    public func insertText(_ text: String) {
        guard !text.isEmpty else { return }
        clearSelection()

        if isCtrlModifierActive, text.count == 1, let scalar = text.unicodeScalars.first {
            isCtrlModifierActive = false
            let v = scalar.value
            if v >= 0x40 && v <= 0x7F {
                let ctrlByte = UInt8(v & 0x1F)
                sendBytes([ctrlByte])
                return
            } else if scalar == " " {
                sendBytes([0x00])
                return
            }
        }

        if text == "\n" || text == "\r" {
            sendBytes(EscapeSequences.cmdRet)
            return
        }

        if !isScrollbackLocked {
            scrollToBottom()
        }
        sendBytes([UInt8](text.utf8))
    }

    public func deleteBackward() {
        clearSelection()
        if isCtrlModifierActive {
            isCtrlModifierActive = false
            sendBytes([0x08])
            return
        }
        sendBytes(EscapeSequences.cmdDel)
    }

    public func sendBytes(_ bytes: [UInt8]) {
        guard !bytes.isEmpty else { return }
        mobileDelegate?.mobileTerminalSend(source: self, data: Data(bytes))
    }

    public func sendSpecialKey(_ key: SpecialKey) {
        clearSelection()
        let appCursor = terminal.applicationCursor
        switch key {
        case .esc:
            sendBytes(EscapeSequences.cmdEsc)
        case .tab:
            sendBytes(EscapeSequences.cmdTab)
        case .ctrlC:
            isCtrlModifierActive = false
            sendBytes([0x03])
        case .ctrlD:
            isCtrlModifierActive = false
            sendBytes([0x04])
        case .ctrlZ:
            isCtrlModifierActive = false
            sendBytes([0x1A])
        case .ctrlL:
            isCtrlModifierActive = false
            sendBytes([0x0C])
        case .up:
            sendBytes(appCursor ? EscapeSequences.moveUpApp : EscapeSequences.moveUpNormal)
        case .down:
            sendBytes(appCursor ? EscapeSequences.moveDownApp : EscapeSequences.moveDownNormal)
        case .left:
            sendBytes(appCursor ? EscapeSequences.moveLeftApp : EscapeSequences.moveLeftNormal)
        case .right:
            sendBytes(appCursor ? EscapeSequences.moveRightApp : EscapeSequences.moveRightNormal)
        case .home:
            sendBytes(appCursor ? EscapeSequences.moveHomeApp : EscapeSequences.moveHomeNormal)
        case .end:
            sendBytes(appCursor ? EscapeSequences.moveEndApp : EscapeSequences.moveEndNormal)
        case .pageUp:
            sendBytes(EscapeSequences.cmdPageUp)
        case .pageDown:
            sendBytes(EscapeSequences.cmdPageDown)
        case .literal(let s):
            sendBytes([UInt8](s.utf8))
        }
    }

    public enum SpecialKey {
        case esc, tab, ctrlC, ctrlD, ctrlZ, ctrlL
        case up, down, left, right, home, end, pageUp, pageDown
        case literal(String)
    }

    // MARK: - Paste (with Multi-line Confirmation) & Copy

    public func requestPasteFromClipboard() {
        guard let text = UIPasteboard.general.string, !text.isEmpty else { return }
        requestPaste(text)
    }

    public func requestPaste(_ text: String) {
        guard !text.isEmpty else { return }
        let normalized = text.replacingOccurrences(of: "\r\n", with: "\n")
        let lines = normalized.split(separator: "\n", omittingEmptySubsequences: false)
        if lines.count > 1 || normalized.contains("\n") || normalized.contains("\r") {
            let nonEmptyCount = max(1, lines.filter { !$0.isEmpty }.count)
            if let mobileDelegate {
                mobileDelegate.mobileTerminalRequestMultilinePaste(source: self, text: normalized, lineCount: nonEmptyCount)
                return
            }
        }
        confirmPaste(normalized)
    }

    public func confirmPaste(_ text: String) {
        guard !text.isEmpty else { return }
        let wireText = text.replacingOccurrences(of: "\r\n", with: "\r").replacingOccurrences(of: "\n", with: "\r")
        var payload: [UInt8] = []
        if terminal.bracketedPasteMode {
            payload.append(contentsOf: EscapeSequences.bracketedPasteStart)
        }
        payload.append(contentsOf: wireText.utf8)
        if terminal.bracketedPasteMode {
            payload.append(contentsOf: EscapeSequences.bracketedPasteEnd)
        }
        if !isScrollbackLocked {
            scrollToBottom()
        }
        sendBytes(payload)
    }

    public func copySelectionOrScreen() -> String {
        let text = selectedText() ?? visibleScreenText()
        if !text.isEmpty {
            UIPasteboard.general.string = text
        }
        return text
    }

    public func selectedText() -> String? {
        guard let range = orderedSelection() else { return nil }
        var linesOut: [String] = []
        for bRow in range.start.bufferRow...range.end.bufferRow {
            guard bRow >= 0, bRow < terminal.buffer.lines.count else { continue }
            let bufLine = terminal.buffer.lines[bRow]
            let cStart = (bRow == range.start.bufferRow) ? max(0, range.start.col) : 0
            let cEnd = (bRow == range.end.bufferRow) ? min(terminal.cols - 1, range.end.col) : (terminal.cols - 1)
            guard cStart <= cEnd else { continue }
            var rowStr = ""
            var col = cStart
            while col <= cEnd {
                let cd = bufLine[col]
                if cd.width == 0 {
                    col += 1
                    continue
                }
                let ch = terminal.getCharacter(for: cd)
                rowStr.append(ch == "\0" ? " " : ch)
                col += max(1, Int(cd.width))
            }
            linesOut.append(rowStr.replacingOccurrences(of: "\\s+$", with: "", options: .regularExpression))
        }
        let joined = linesOut.joined(separator: "\n").trimmingCharacters(in: .newlines)
        return joined.isEmpty ? nil : joined
    }

    public func visibleScreenText() -> String {
        var out: [String] = []
        for row in 0..<terminal.rows {
            guard let line = terminal.getLine(row: row) else { continue }
            var s = ""
            var col = 0
            while col < terminal.cols {
                let cd = line[col]
                if cd.width == 0 { col += 1; continue }
                let ch = terminal.getCharacter(for: cd)
                s.append(ch == "\0" ? " " : ch)
                col += max(1, Int(cd.width))
            }
            out.append(s.replacingOccurrences(of: "\\s+$", with: "", options: .regularExpression))
        }
        while let last = out.last, last.isEmpty { out.removeLast() }
        return out.joined(separator: "\n")
    }

    public func clearSelection() {
        if selectionAnchor != nil || selectionFocus != nil {
            selectionAnchor = nil
            selectionFocus = nil
            setNeedsDisplay()
        }
    }

    private func orderedSelection() -> (start: GridPoint, end: GridPoint)? {
        guard let a = selectionAnchor, let b = selectionFocus else { return nil }
        if a.bufferRow < b.bufferRow || (a.bufferRow == b.bufferRow && a.col <= b.col) {
            return (a, b)
        }
        return (b, a)
    }

    private func isCellSelected(col: Int, bufferRow: Int) -> Bool {
        guard let (s, e) = orderedSelection() else { return false }
        if bufferRow < s.bufferRow || bufferRow > e.bufferRow { return false }
        if s.bufferRow == e.bufferRow { return col >= s.col && col <= e.col }
        if bufferRow == s.bufferRow { return col >= s.col }
        if bufferRow == e.bufferRow { return col <= e.col }
        return true
    }

    // MARK: - Scrollback Navigation

    public func scrollToBottom() {
        isScrollbackLocked = false
        terminal.userScrolling = false
        terminal.buffer.yDisp = terminal.buffer.yBase
        notifyScrollState()
        setNeedsDisplay()
    }

    public func scrollLines(_ deltaLines: Int) {
        guard deltaLines != 0 else { return }
        let target = min(terminal.buffer.yBase, max(0, terminal.buffer.yDisp + deltaLines))
        if target != terminal.buffer.yDisp {
            terminal.buffer.yDisp = target
            terminal.userScrolling = isScrollbackLocked || (target < terminal.buffer.yBase)
            notifyScrollState()
            setNeedsDisplay()
        }
    }

    private func notifyScrollState() {
        let distance = max(0, terminal.buffer.yBase - terminal.buffer.yDisp)
        mobileDelegate?.mobileTerminalScrollStateChanged(
            source: self,
            isScrollLocked: isScrollbackLocked || distance > 0,
            scrolledLinesFromBottom: distance
        )
    }

    // MARK: - Hardware Keyboard Support

    override open var keyCommands: [UIKeyCommand]? {
        [
            UIKeyCommand(input: UIKeyCommand.inputUpArrow, modifierFlags: [], action: #selector(hwUp)),
            UIKeyCommand(input: UIKeyCommand.inputDownArrow, modifierFlags: [], action: #selector(hwDown)),
            UIKeyCommand(input: UIKeyCommand.inputLeftArrow, modifierFlags: [], action: #selector(hwLeft)),
            UIKeyCommand(input: UIKeyCommand.inputRightArrow, modifierFlags: [], action: #selector(hwRight)),
            UIKeyCommand(input: UIKeyCommand.inputEscape, modifierFlags: [], action: #selector(hwEsc)),
            UIKeyCommand(input: "\t", modifierFlags: [], action: #selector(hwTab)),
            UIKeyCommand(input: "c", modifierFlags: [.control], action: #selector(hwCtrlC)),
            UIKeyCommand(input: "d", modifierFlags: [.control], action: #selector(hwCtrlD)),
            UIKeyCommand(input: "l", modifierFlags: [.control], action: #selector(hwCtrlL)),
            UIKeyCommand(input: "z", modifierFlags: [.control], action: #selector(hwCtrlZ)),
            UIKeyCommand(input: "c", modifierFlags: [.command], action: #selector(hwCopy)),
            UIKeyCommand(input: "v", modifierFlags: [.command], action: #selector(hwPaste)),
            UIKeyCommand(input: "=", modifierFlags: [.command], action: #selector(hwZoomIn)),
            UIKeyCommand(input: "-", modifierFlags: [.command], action: #selector(hwZoomOut)),
        ]
    }

    @objc private func hwUp() { sendSpecialKey(.up) }
    @objc private func hwDown() { sendSpecialKey(.down) }
    @objc private func hwLeft() { sendSpecialKey(.left) }
    @objc private func hwRight() { sendSpecialKey(.right) }
    @objc private func hwEsc() { sendSpecialKey(.esc) }
    @objc private func hwTab() { sendSpecialKey(.tab) }
    @objc private func hwCtrlC() { sendSpecialKey(.ctrlC) }
    @objc private func hwCtrlD() { sendSpecialKey(.ctrlD) }
    @objc private func hwCtrlL() { sendSpecialKey(.ctrlL) }
    @objc private func hwCtrlZ() { sendSpecialKey(.ctrlZ) }
    @objc private func hwCopy() { _ = copySelectionOrScreen() }
    @objc private func hwPaste() { requestPasteFromClipboard() }
    @objc private func hwZoomIn() { stepFontSize(delta: 1.0) }
    @objc private func hwZoomOut() { stepFontSize(delta: -1.0) }

    // MARK: - Gesture Handlers

    private func gridPoint(at point: CGPoint) -> GridPoint {
        let col = min(max(0, Int((point.x - horizontalInset) / max(1, cellWidth))), max(0, terminal.cols - 1))
        let visRow = min(max(0, Int((point.y - verticalInset) / max(1, cellHeight))), max(0, terminal.rows - 1))
        let bufRow = min(max(0, terminal.buffer.yDisp + visRow), max(0, terminal.buffer.lines.count - 1))
        return GridPoint(col: col, bufferRow: bufRow)
    }

    @objc private func handleTap(_ gesture: UITapGestureRecognizer) {
        if selectionAnchor != nil {
            clearSelection()
        }
        if !isFirstResponder {
            _ = becomeFirstResponder()
        }
    }

    @objc private func handlePan(_ gesture: UIPanGestureRecognizer) {
        switch gesture.state {
        case .began:
            panResidualY = 0
        case .changed:
            let dy = gesture.translation(in: self).y
            gesture.setTranslation(.zero, in: self)
            panResidualY += dy
            let step = Int(panResidualY / max(8, cellHeight))
            if step != 0 {
                panResidualY -= CGFloat(step) * cellHeight
                // Dragging finger down scrolls back into earlier history (negative yDisp delta)
                scrollLines(-step)
            }
        default:
            panResidualY = 0
        }
    }

    @objc private func handlePinch(_ gesture: UIPinchGestureRecognizer) {
        switch gesture.state {
        case .began:
            pinchBaseFontSize = fontSize
        case .changed:
            let target = min(maxFontSize, max(minFontSize, pinchBaseFontSize * gesture.scale))
            let rawDelta = target - fontSize
            let stepped = (rawDelta * 2).rounded() / 2
            if abs(stepped) >= 0.5 {
                stepFontSize(delta: stepped)
            }
        default:
            break
        }
    }

    @objc private func handleLongPress(_ gesture: UILongPressGestureRecognizer) {
        let pt = gesture.location(in: self)
        let gp = gridPoint(at: pt)
        switch gesture.state {
        case .began:
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            // Expand initial anchor to full word boundaries on that line if non-space
            let (startCol, endCol) = wordBounds(at: gp)
            selectionAnchor = GridPoint(col: startCol, bufferRow: gp.bufferRow)
            selectionFocus = GridPoint(col: endCol, bufferRow: gp.bufferRow)
            setNeedsDisplay()
        case .changed:
            selectionFocus = gp
            setNeedsDisplay()
        case .ended:
            if selectedText() != nil {
                _ = copySelectionOrScreen()
                UINotificationFeedbackGenerator().notificationOccurred(.success)
            }
        default:
            break
        }
    }

    private func wordBounds(at gp: GridPoint) -> (Int, Int) {
        guard gp.bufferRow >= 0, gp.bufferRow < terminal.buffer.lines.count else {
            return (gp.col, gp.col)
        }
        let line = terminal.buffer.lines[gp.bufferRow]
        func isWordChar(_ col: Int) -> Bool {
            guard col >= 0, col < terminal.cols else { return false }
            let ch = terminal.getCharacter(for: line[col])
            return ch != "\0" && !ch.isWhitespace
        }
        guard isWordChar(gp.col) else { return (gp.col, gp.col) }
        var left = gp.col
        var right = gp.col
        while left > 0 && isWordChar(left - 1) { left -= 1 }
        while right + 1 < terminal.cols && isWordChar(right + 1) { right += 1 }
        return (left, right)
    }

    // MARK: - CoreGraphics / CoreText Cell Drawing

    override open func draw(_ rect: CGRect) {
        guard let ctx = UIGraphicsGetCurrentContext(), let terminal else { return }

        ctx.setFillColor(defaultBackgroundColor.cgColor)
        ctx.fill(bounds)

        let rows = terminal.rows
        let cols = terminal.cols
        let yDisp = terminal.buffer.yDisp

        for row in 0..<rows {
            let rowY = verticalInset + CGFloat(row) * cellHeight
            let rowRect = CGRect(x: 0, y: rowY, width: bounds.width, height: cellHeight)
            if !rowRect.intersects(rect) { continue }

            guard let line = terminal.getLine(row: row) else { continue }
            let bufferRow = yDisp + row

            // Pass 1: Cell backgrounds & selection highlights
            var col = 0
            while col < cols {
                let cd = line[col]
                let span = max(1, Int(cd.width == 0 ? 1 : cd.width))
                let cellX = horizontalInset + CGFloat(col) * cellWidth
                let cellRect = CGRect(x: cellX, y: rowY, width: cellWidth * CGFloat(span), height: cellHeight)

                let (_, resolvedBG) = resolveColors(for: cd.attribute)
                if let bg = resolvedBG {
                    ctx.setFillColor(bg.cgColor)
                    ctx.fill(cellRect)
                }
                if isCellSelected(col: col, bufferRow: bufferRow) {
                    ctx.setFillColor(selectionTintColor.cgColor)
                    ctx.fill(cellRect)
                }
                col += span
            }

            // Pass 2: Glyphs & underlines
            col = 0
            while col < cols {
                let cd = line[col]
                if cd.width == 0 {
                    col += 1
                    continue
                }
                let span = max(1, Int(cd.width))
                let ch = terminal.getCharacter(for: cd)
                if ch != "\0" && ch != " " && !cd.attribute.style.contains(.invisible) {
                    let (fg, _) = resolveColors(for: cd.attribute)
                    let font = pickFont(for: cd.attribute.style)
                    let cellX = horizontalInset + CGFloat(col) * cellWidth

                    var attrs: [NSAttributedString.Key: Any] = [
                        .font: font,
                        .foregroundColor: fg,
                    ]
                    if cd.attribute.style.contains(.underline) {
                        attrs[.underlineStyle] = NSUnderlineStyle.single.rawValue
                    }
                    if cd.attribute.style.contains(.crossedOut) {
                        attrs[.strikethroughStyle] = NSUnderlineStyle.single.rawValue
                    }
                    String(ch).draw(at: CGPoint(x: cellX, y: rowY + 1.0), withAttributes: attrs)
                } else if cd.attribute.style.contains(.underline) {
                    let (fg, _) = resolveColors(for: cd.attribute)
                    let cellX = horizontalInset + CGFloat(col) * cellWidth
                    ctx.setFillColor(fg.cgColor)
                    ctx.fill(CGRect(x: cellX, y: rowY + cellHeight - 2.0, width: cellWidth * CGFloat(span), height: 1.0))
                }
                col += span
            }
        }

        // Pass 3: Cursor rendering (when visible in viewport)
        let cursorBufferRow = terminal.buffer.yBase + terminal.buffer.y
        let visibleCursorRow = cursorBufferRow - yDisp
        if !terminal.cursorHidden && visibleCursorRow >= 0 && visibleCursorRow < rows {
            let curCol = min(max(0, terminal.buffer.x), max(0, cols - 1))
            let cx = horizontalInset + CGFloat(curCol) * cellWidth
            let cy = verticalInset + CGFloat(visibleCursorRow) * cellHeight
            let curRect = CGRect(x: cx, y: cy, width: cellWidth, height: cellHeight)

            ctx.setFillColor(cursorTintColor.cgColor)
            switch terminal.options.cursorStyle {
            case .blinkBar, .steadyBar:
                ctx.fill(CGRect(x: cx, y: cy, width: 2.0, height: cellHeight))
            case .blinkUnderline, .steadyUnderline:
                ctx.fill(CGRect(x: cx, y: cy + cellHeight - 2.5, width: cellWidth, height: 2.5))
            case .blinkBlock, .steadyBlock:
                if isFirstResponder {
                    ctx.fill(curRect)
                    if let cd = terminal.getCharData(col: curCol, row: visibleCursorRow) {
                        let ch = terminal.getCharacter(for: cd)
                        if ch != "\0" && ch != " " {
                            String(ch).draw(
                                at: CGPoint(x: cx, y: cy + 1.0),
                                withAttributes: [
                                    .font: pickFont(for: cd.attribute.style),
                                    .foregroundColor: defaultBackgroundColor,
                                ]
                            )
                        }
                    }
                } else {
                    ctx.setStrokeColor(cursorTintColor.cgColor)
                    ctx.setLineWidth(1.5)
                    ctx.stroke(curRect.insetBy(dx: 0.75, dy: 0.75))
                }
            }
        }
    }

    private func pickFont(for style: CharacterStyle) -> UIFont {
        if style.contains(.bold) { return boldFont }
        if style.contains(.italic) { return italicFont }
        return regularFont
    }

    private func resolveColors(for attr: Attribute) -> (fg: UIColor, bg: UIColor?) {
        var fg = uiColor(for: attr.fg, isForeground: true, bold: attr.style.contains(.bold)) ?? defaultForegroundColor
        var bg = uiColor(for: attr.bg, isForeground: false, bold: false)

        if attr.style.contains(.inverse) {
            let invFG = bg ?? defaultBackgroundColor
            let invBG = fg
            fg = invFG
            bg = invBG
        }
        if attr.style.contains(.dim) {
            fg = fg.withAlphaComponent(0.62)
        }
        return (fg, bg)
    }

    private func uiColor(for color: Attribute.Color, isForeground: Bool, bold: Bool) -> UIColor? {
        switch color {
        case .defaultColor:
            return isForeground ? defaultForegroundColor : nil
        case .defaultInvertedColor:
            return isForeground ? defaultBackgroundColor : nil
        case .trueColor(let r, let g, let b):
            return UIColor(red: CGFloat(r) / 255.0, green: CGFloat(g) / 255.0, blue: CGFloat(b) / 255.0, alpha: 1.0)
        case .ansi256(let code):
            var idx = Int(code)
            if bold && isForeground && idx < 8 {
                idx += 8
            }
            if idx < 16 {
                let c = isDarkAppearance ? Self.base16Palette[idx] : Self.light16Palette[idx]
                return UIColor(red: c.0, green: c.1, blue: c.2, alpha: 1.0)
            } else if idx < 232 {
                let cube = idx - 16
                let r = cube / 36
                let g = (cube % 36) / 6
                let b = cube % 6
                let levels: [CGFloat] = [0, 0.37, 0.53, 0.69, 0.84, 1.0]
                return UIColor(red: levels[r], green: levels[g], blue: levels[b], alpha: 1.0)
            } else {
                let gray = CGFloat(8 + (idx - 232) * 10) / 255.0
                return UIColor(white: gray, alpha: 1.0)
            }
        }
    }

    // MARK: - TerminalDelegate

    public func send(source: Terminal, data: ArraySlice<UInt8>) {
        mobileDelegate?.mobileTerminalSend(source: self, data: Data(data))
    }

    public func showCursor(source: Terminal) {
        DispatchQueue.main.async { [weak self] in self?.setNeedsDisplay() }
    }

    public func hideCursor(source: Terminal) {
        DispatchQueue.main.async { [weak self] in self?.setNeedsDisplay() }
    }

    public func setTerminalTitle(source: Terminal, title: String) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.mobileDelegate?.mobileTerminalSetTitle(source: self, title: title)
        }
    }

    public func bell(source: Terminal) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            UIImpactFeedbackGenerator(style: .rigid).impactOccurred()
            self.mobileDelegate?.mobileTerminalBell(source: self)
        }
    }

    public func scrolled(source: Terminal, yDisp: Int) {
        DispatchQueue.main.async { [weak self] in
            self?.notifyScrollState()
            self?.setNeedsDisplay()
        }
    }

    public func bufferActivated(source: Terminal) {
        DispatchQueue.main.async { [weak self] in self?.setNeedsDisplay() }
    }

    public func colorChanged(source: Terminal, idx: Int?) {
        DispatchQueue.main.async { [weak self] in self?.setNeedsDisplay() }
    }
}

/// Single-row precision touch toolbar attached to `MobileTerminalView.inputAccessoryView`:
/// Reclaims 34pt of terminal viewport height and moves diagnostic commands into a safe `>_` popup menu.
public final class MobileTerminalAccessoryToolbar: UIInputView {
    private weak var terminalView: MobileTerminalView?
    private var ctrlButton: UIButton?

    public static let diagnosticSnippets: [(title: String, command: String)] = [
        ("磁盘空间 (df -h)", "df -h\r"),
        ("容器状态 (docker stats)", "docker stats --no-stream\r"),
        ("实时进程 (top)", "top\r"),
        ("最近日志 (journalctl)", "journalctl -n 50 --no-pager\r"),
    ]

    private static let barBg = UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 0.082, green: 0.094, blue: 0.112, alpha: 0.98)
            : UIColor(red: 0.925, green: 0.933, blue: 0.949, alpha: 0.98)
    }

    private static let topHairline = UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(white: 1.0, alpha: 0.10)
            : UIColor(white: 0.0, alpha: 0.10)
    }

    private static let keyCapBg = UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 0.165, green: 0.188, blue: 0.220, alpha: 1.0)
            : UIColor.white
    }

    private static let keyCapFg = UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 0.95, green: 0.97, blue: 0.96, alpha: 1.0)
            : UIColor(red: 0.08, green: 0.10, blue: 0.13, alpha: 1.0)
    }

    private static let ctrlActiveBg = UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 0.78, green: 0.94, blue: 0.42, alpha: 1.0)
            : UIColor(red: 0.12, green: 0.48, blue: 0.22, alpha: 1.0)
    }

    private static let ctrlActiveFg = UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 0.05, green: 0.07, blue: 0.06, alpha: 1.0)
            : UIColor.white
    }

    private static let warnFg = UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 1.00, green: 0.72, blue: 0.26, alpha: 1.0)
            : UIColor(red: 0.78, green: 0.40, blue: 0.02, alpha: 1.0)
    }

    public init(frame: CGRect) {
        super.init(frame: frame, inputViewStyle: .keyboard)
        allowsSelfSizing = true
        setupViews()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        allowsSelfSizing = true
        setupViews()
    }

    public func attach(to view: MobileTerminalView) {
        self.terminalView = view
    }

    public func setCtrlActive(_ active: Bool) {
        guard let ctrlButton else { return }
        var cfg = ctrlButton.configuration
        cfg?.baseBackgroundColor = active ? Self.ctrlActiveBg : Self.keyCapBg
        cfg?.baseForegroundColor = active ? Self.ctrlActiveFg : Self.keyCapFg
        ctrlButton.configuration = cfg
    }

    private func setupViews() {
        backgroundColor = Self.barBg

        let topBorder = UIView()
        topBorder.translatesAutoresizingMaskIntoConstraints = false
        topBorder.backgroundColor = Self.topHairline
        addSubview(topBorder)

        let rowScroll = makeRowScroll()
        let trailingBar = makeHStack()
        trailingBar.spacing = 5

        addSubview(rowScroll)
        addSubview(trailingBar)

        let r1Stack = makeHStack()
        rowScroll.addSubview(r1Stack)
        pinScrollContent(r1Stack, in: rowScroll)

        // Scrollable tactile keys
        r1Stack.addArrangedSubview(makeKeyButton("Esc") { [weak self] in self?.terminalView?.sendSpecialKey(.esc) })
        r1Stack.addArrangedSubview(makeKeyButton("Tab") { [weak self] in self?.terminalView?.sendSpecialKey(.tab) })

        let ctrl = makeKeyButton("Ctrl") { [weak self] in
            guard let tv = self?.terminalView else { return }
            tv.isCtrlModifierActive.toggle()
        }
        self.ctrlButton = ctrl
        r1Stack.addArrangedSubview(ctrl)

        r1Stack.addArrangedSubview(makeKeyButton("^C", tint: Self.warnFg) { [weak self] in
            self?.terminalView?.sendSpecialKey(.ctrlC)
        })
        r1Stack.addArrangedSubview(makeKeyButton("^D") { [weak self] in self?.terminalView?.sendSpecialKey(.ctrlD) })
        r1Stack.addArrangedSubview(makeKeyButton("↑") { [weak self] in self?.terminalView?.sendSpecialKey(.up) })
        r1Stack.addArrangedSubview(makeKeyButton("↓") { [weak self] in self?.terminalView?.sendSpecialKey(.down) })
        r1Stack.addArrangedSubview(makeKeyButton("←") { [weak self] in self?.terminalView?.sendSpecialKey(.left) })
        r1Stack.addArrangedSubview(makeKeyButton("→") { [weak self] in self?.terminalView?.sendSpecialKey(.right) })
        for sym in ["|", "~", "/", "-"] {
            r1Stack.addArrangedSubview(makeKeyButton(sym) { [weak self] in
                self?.terminalView?.sendSpecialKey(.literal(sym))
            })
        }
        r1Stack.addArrangedSubview(makeKeyButton("粘贴") { [weak self] in
            self?.terminalView?.requestPasteFromClipboard()
        })

        // Trailing pinned tools: Quick Snippets Menu (`>_`) + Dismiss Keyboard
        trailingBar.addArrangedSubview(makeToolsMenuButton())
        trailingBar.addArrangedSubview(makeSymbolKeyButton("keyboard.chevron.compact.down") { [weak self] in
            self?.terminalView?.resignFirstResponder()
        })

        let bottomConstraint = rowScroll.bottomAnchor.constraint(equalTo: safeAreaLayoutGuide.bottomAnchor, constant: -5)
        bottomConstraint.priority = .defaultHigh

        NSLayoutConstraint.activate([
            topBorder.topAnchor.constraint(equalTo: topAnchor),
            topBorder.leadingAnchor.constraint(equalTo: leadingAnchor),
            topBorder.trailingAnchor.constraint(equalTo: trailingAnchor),
            topBorder.heightAnchor.constraint(equalToConstant: 0.5),

            rowScroll.topAnchor.constraint(equalTo: topAnchor, constant: 5),
            rowScroll.leadingAnchor.constraint(equalTo: safeAreaLayoutGuide.leadingAnchor, constant: 8),
            rowScroll.trailingAnchor.constraint(equalTo: trailingBar.leadingAnchor, constant: -6),
            bottomConstraint,
            rowScroll.heightAnchor.constraint(equalToConstant: 36),

            trailingBar.centerYAnchor.constraint(equalTo: rowScroll.centerYAnchor),
            trailingBar.trailingAnchor.constraint(equalTo: safeAreaLayoutGuide.trailingAnchor, constant: -8),
            trailingBar.heightAnchor.constraint(equalToConstant: 36),
        ])
    }

    override public var intrinsicContentSize: CGSize {
        CGSize(width: UIView.noIntrinsicMetric, height: 46)
    }

    private func makeRowScroll() -> UIScrollView {
        let sv = UIScrollView()
        sv.translatesAutoresizingMaskIntoConstraints = false
        sv.showsHorizontalScrollIndicator = false
        sv.alwaysBounceHorizontal = true
        return sv
    }

    private func makeHStack() -> UIStackView {
        let st = UIStackView()
        st.translatesAutoresizingMaskIntoConstraints = false
        st.axis = .horizontal
        st.spacing = 5
        st.alignment = .fill
        return st
    }

    private func pinScrollContent(_ content: UIView, in scroll: UIScrollView) {
        NSLayoutConstraint.activate([
            content.topAnchor.constraint(equalTo: scroll.contentLayoutGuide.topAnchor),
            content.bottomAnchor.constraint(equalTo: scroll.contentLayoutGuide.bottomAnchor),
            content.leadingAnchor.constraint(equalTo: scroll.contentLayoutGuide.leadingAnchor),
            content.trailingAnchor.constraint(equalTo: scroll.contentLayoutGuide.trailingAnchor),
            content.heightAnchor.constraint(equalTo: scroll.frameLayoutGuide.heightAnchor),
        ])
    }

    private func makeKeyButton(_ title: String, tint: UIColor? = nil, action: @escaping () -> Void) -> UIButton {
        var cfg = UIButton.Configuration.filled()
        cfg.title = title
        cfg.cornerStyle = .small
        cfg.contentInsets = NSDirectionalEdgeInsets(top: 4, leading: 9, bottom: 4, trailing: 9)
        cfg.baseBackgroundColor = Self.keyCapBg
        cfg.baseForegroundColor = tint ?? Self.keyCapFg
        cfg.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { incoming in
            var out = incoming
            out.font = UIFont.monospacedSystemFont(ofSize: 12.5, weight: .semibold)
            return out
        }
        let btn = UIButton(configuration: cfg, primaryAction: UIAction { _ in
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            action()
        })
        btn.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            btn.heightAnchor.constraint(greaterThanOrEqualToConstant: 36),
            btn.widthAnchor.constraint(greaterThanOrEqualToConstant: 36),
        ])
        return btn
    }

    private func makeSymbolKeyButton(_ symbol: String, action: @escaping () -> Void) -> UIButton {
        var cfg = UIButton.Configuration.filled()
        cfg.image = UIImage(systemName: symbol, withConfiguration: UIImage.SymbolConfiguration(pointSize: 12, weight: .semibold))
        cfg.cornerStyle = .small
        cfg.contentInsets = NSDirectionalEdgeInsets(top: 4, leading: 9, bottom: 4, trailing: 9)
        cfg.baseBackgroundColor = Self.keyCapBg
        cfg.baseForegroundColor = Self.keyCapFg
        let btn = UIButton(configuration: cfg, primaryAction: UIAction { _ in
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            action()
        })
        btn.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            btn.heightAnchor.constraint(greaterThanOrEqualToConstant: 36),
            btn.widthAnchor.constraint(greaterThanOrEqualToConstant: 36),
        ])
        return btn
    }

    private func makeToolsMenuButton() -> UIButton {
        var cfg = UIButton.Configuration.filled()
        cfg.image = UIImage(systemName: "apple.terminal", withConfiguration: UIImage.SymbolConfiguration(pointSize: 12, weight: .semibold))
        cfg.cornerStyle = .small
        cfg.contentInsets = NSDirectionalEdgeInsets(top: 4, leading: 9, bottom: 4, trailing: 9)
        cfg.baseBackgroundColor = Self.keyCapBg
        cfg.baseForegroundColor = Self.ctrlActiveBg

        let btn = UIButton(configuration: cfg)
        btn.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            btn.heightAnchor.constraint(greaterThanOrEqualToConstant: 36),
            btn.widthAnchor.constraint(greaterThanOrEqualToConstant: 36),
        ])
        btn.showsMenuAsPrimaryAction = true

        let clipMenu = UIMenu(title: "", options: .displayInline, children: [
            UIAction(title: "粘贴剪贴板", image: UIImage(systemName: "doc.on.clipboard")) { [weak self] _ in
                self?.terminalView?.requestPasteFromClipboard()
            },
            UIAction(title: "复制当前屏显", image: UIImage(systemName: "doc.on.doc")) { [weak self] _ in
                _ = self?.terminalView?.copySelectionOrScreen()
            },
        ])

        let diagActions = Self.diagnosticSnippets.map { item in
            UIAction(title: item.title, image: UIImage(systemName: "play.circle")) { [weak self] _ in
                self?.terminalView?.sendSpecialKey(.literal(item.command))
            }
        }
        let diagMenu = UIMenu(title: "诊断快捷指令", children: diagActions)
        btn.menu = UIMenu(title: "终端工具", children: [clipMenu, diagMenu])
        return btn
    }
}
#endif
