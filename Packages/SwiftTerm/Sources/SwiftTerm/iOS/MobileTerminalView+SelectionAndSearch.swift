#if os(iOS) || os(visionOS)
import UIKit
import CoreGraphics

// MARK: - Teardrop Selection Handle View

final class MobileSelectionHandleView: UIView {
    let isStart: Bool
    var handleTint: UIColor = UIColor(red: 0.50, green: 0.81, blue: 0.86, alpha: 1.0) {
        didSet { setNeedsDisplay() }
    }

    init(isStart: Bool) {
        self.isStart = isStart
        super.init(frame: CGRect(x: 0, y: 0, width: 32, height: 42))
        isOpaque = false
        backgroundColor = .clear
        isHidden = true
    }

    required init?(coder: NSCoder) {
        self.isStart = true
        super.init(coder: coder)
        isOpaque = false
        backgroundColor = .clear
        isHidden = true
    }

    override func draw(_ rect: CGRect) {
        guard let ctx = UIGraphicsGetCurrentContext() else { return }
        ctx.setFillColor(handleTint.cgColor)
        let knobRadius: CGFloat = 5.5
        let stemWidth: CGFloat = 2.2
        let midX = bounds.midX
        if isStart {
            // Knob above top of row, stem extending down along left edge of start cell
            let knobCenterY = knobRadius + 2.0
            ctx.fillEllipse(in: CGRect(x: midX - knobRadius, y: knobCenterY - knobRadius, width: knobRadius * 2, height: knobRadius * 2))
            ctx.fill(CGRect(x: midX - stemWidth * 0.5, y: knobCenterY, width: stemWidth, height: bounds.height - knobCenterY - 2.0))
        } else {
            // Stem along right edge of end cell, knob below bottom of row
            let knobCenterY = bounds.height - knobRadius - 2.0
            ctx.fill(CGRect(x: midX - stemWidth * 0.5, y: 2.0, width: stemWidth, height: knobCenterY - 2.0))
            ctx.fillEllipse(in: CGRect(x: midX - knobRadius, y: knobCenterY - knobRadius, width: knobRadius * 2, height: knobRadius * 2))
        }
    }
}

// MARK: - Gestures, TabView(.page) Decoupling, Selection Handles, Edit Menu & Search

extension MobileTerminalView: UIGestureRecognizerDelegate, UIEditMenuInteractionDelegate {
    func setupSelectionHandlesAndInteractions() {
        addSubview(startSelectionHandle)
        addSubview(endSelectionHandle)
        updateSelectionHandleColors()

        let startPan = UIPanGestureRecognizer(target: self, action: #selector(handleStartHandlePan(_:)))
        startPan.delegate = self
        startSelectionHandle.addGestureRecognizer(startPan)

        let endPan = UIPanGestureRecognizer(target: self, action: #selector(handleEndHandlePan(_:)))
        endPan.delegate = self
        endSelectionHandle.addGestureRecognizer(endPan)

        if #available(iOS 16.0, *) {
            let menuInteraction = UIEditMenuInteraction(delegate: self)
            addInteraction(menuInteraction)
            self.editMenuInteraction = menuInteraction
        }
    }

    func updateSelectionHandleColors() {
        let solid = colorPalette.isDark
            ? UIColor(red: 0.50, green: 0.81, blue: 0.86, alpha: 1.0)
            : UIColor(red: 0.055, green: 0.459, blue: 0.569, alpha: 1.0)
        startSelectionHandle.handleTint = solid
        endSelectionHandle.handleTint = solid
    }

    func setupGestures() {
        let tap = UITapGestureRecognizer(target: self, action: #selector(handleTap(_:)))
        tap.delegate = self
        addGestureRecognizer(tap)

        let doubleTap = UITapGestureRecognizer(target: self, action: #selector(handleDoubleTap(_:)))
        doubleTap.numberOfTapsRequired = 2
        doubleTap.delegate = self
        addGestureRecognizer(doubleTap)

        let pan = UIPanGestureRecognizer(target: self, action: #selector(handleCanvasPan(_:)))
        pan.maximumNumberOfTouches = 1
        pan.delegate = self
        addGestureRecognizer(pan)
        canvasPanGesture = pan

        let pinch = UIPinchGestureRecognizer(target: self, action: #selector(handlePinch(_:)))
        pinch.delegate = self
        addGestureRecognizer(pinch)

        let longPress = UILongPressGestureRecognizer(target: self, action: #selector(handleLongPress(_:)))
        longPress.minimumPressDuration = 0.34
        longPress.delegate = self
        addGestureRecognizer(longPress)
    }

    // MARK: - UIGestureRecognizerDelegate (Decouples Horizontal Drags from TabView(.page)!)

    override open func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        if gestureRecognizer === canvasPanGesture {
            // Own ALL 1-finger pans inside the terminal grid so horizontal drags never leak out to TabView(.page)!
            return true
        }
        return super.gestureRecognizerShouldBegin(gestureRecognizer)
    }

    public func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldBeRequiredToFailBy otherGestureRecognizer: UIGestureRecognizer
    ) -> Bool {
        // Require ancestor UIScrollView / UIPageViewController pan recognizers (backing SwiftUI TabView(.page))
        // to wait for our terminal canvas & selection handle recognizers to fail!
        let ownsTerminalTouch = (gestureRecognizer.view === self)
            || (gestureRecognizer.view === startSelectionHandle)
            || (gestureRecognizer.view === endSelectionHandle)
        guard ownsTerminalTouch else { return false }
        if let otherView = otherGestureRecognizer.view,
           otherView !== self,
           self.isDescendant(of: otherView),
           otherGestureRecognizer is UIPanGestureRecognizer {
            return true
        }
        return false
    }

    // MARK: - Coordinate Conversion & Word/URL Detection

    public func gridPoint(at point: CGPoint) -> GridPoint {
        let disp = terminal.displayBuffer
        let col = min(max(0, Int((point.x - horizontalInset) / max(1, cellWidth))), max(0, terminal.cols - 1))
        let adjustedY = point.y - verticalInset + ((disp.yDisp < disp.yBase) ? subRowPixelOffset : 0)
        let visRow = min(max(0, Int(adjustedY / max(1, cellHeight))), max(0, terminal.rows - 1))
        let bufRow = min(max(0, disp.yDisp + visRow), max(0, disp.lines.count - 1))
        return GridPoint(col: col, bufferRow: bufRow)
    }

    func screenPointForCell(col: Int, bufferRow: Int, bottomRight: Bool) -> CGPoint? {
        let disp = terminal.displayBuffer
        let visRow = bufferRow - disp.yDisp
        let sub = (disp.yDisp < disp.yBase) ? subRowPixelOffset : 0
        guard visRow >= -1, visRow <= terminal.rows else { return nil }
        let x = horizontalInset + CGFloat(col + (bottomRight ? 1 : 0)) * cellWidth
        let y = verticalInset + CGFloat(visRow + (bottomRight ? 1 : 0)) * cellHeight - sub
        return CGPoint(x: x, y: y)
    }

    // MARK: - Gesture Actions

    @objc private func handleTap(_ gesture: UITapGestureRecognizer) {
        stopKineticScroll()
        let pt = gesture.location(in: self)
        if selectionAnchor != nil {
            dismissEditMenu()
            clearSelection()
            return
        }
        // Forward tap to TUI mouse mode if active (e.g. tmux / htop / vim mouse=a)
        if terminal.mouseMode != .off {
            let gp = gridPoint(at: pt)
            let relRow = max(0, min(terminal.rows - 1, gp.bufferRow - terminal.displayBuffer.yDisp))
            let btnFlagsPress = terminal.encodeButton(button: 0, release: false, shift: false, meta: false, control: false)
            let btnFlagsRel = terminal.encodeButton(button: 0, release: true, shift: false, meta: false, control: false)
            terminal.sendEvent(buttonFlags: btnFlagsPress, x: gp.col, y: relRow)
            terminal.sendEvent(buttonFlags: btnFlagsRel, x: gp.col, y: relRow)
        }
        if !isFirstResponder {
            _ = becomeFirstResponder()
        }
    }

    @objc private func handleDoubleTap(_ gesture: UITapGestureRecognizer) {
        let pt = gesture.location(in: self)
        let gp = gridPoint(at: pt)
        let (startCol, endCol) = wordBounds(at: gp)
        selectionAnchor = GridPoint(col: startCol, bufferRow: gp.bufferRow)
        selectionFocus = GridPoint(col: endCol, bufferRow: gp.bufferRow)
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        layoutSelectionHandles()
        setNeedsDisplay()
        presentEditMenuForSelection()
    }

    @objc private func handleCanvasPan(_ gesture: UIPanGestureRecognizer) {
        let pt = gesture.location(in: self)
        switch gesture.state {
        case .began:
            stopKineticScroll()
            dismissEditMenu()
            canvasPanMode = .undecided
        case .changed:
            let translation = gesture.translation(in: self)
            if canvasPanMode == .undecided {
                if hypot(translation.x, translation.y) < 4.0 { return }
                if terminal.mouseMode != .off && terminal.isDisplayBufferAlternate && abs(translation.x) > abs(translation.y) {
                    canvasPanMode = .tuiMouseDrag
                } else if abs(translation.y) >= abs(translation.x) * 0.85 {
                    canvasPanMode = .verticalScroll
                } else {
                    canvasPanMode = .horizontalSelection
                    let startPt = CGPoint(x: pt.x - translation.x, y: pt.y - translation.y)
                    let gp = gridPoint(at: startPt)
                    selectionAnchor = gp
                    selectionFocus = gp
                    UIImpactFeedbackGenerator(style: .soft).impactOccurred()
                }
            }

            switch canvasPanMode {
            case .verticalScroll:
                let dy = translation.y
                gesture.setTranslation(.zero, in: self)
                if terminal.isDisplayBufferAlternate && terminal.buffer.yBase == 0 {
                    // Alternate screen (vim, less, htop, tmux): translate vertical drag into wheel or arrow steps!
                    subRowPixelOffset += dy
                    let step = Int(subRowPixelOffset / max(10, cellHeight))
                    if step != 0 {
                        subRowPixelOffset -= CGFloat(step) * cellHeight
                        sendAlternateScrollSteps(step)
                    }
                } else {
                    _ = scrollByPixelDelta(dy)
                }
            case .horizontalSelection:
                selectionFocus = gridPoint(at: pt)
                layoutSelectionHandles()
                setNeedsDisplay()
            case .tuiMouseDrag:
                let gp = gridPoint(at: pt)
                let relRow = max(0, min(terminal.rows - 1, gp.bufferRow - terminal.displayBuffer.yDisp))
                let motionFlags = terminal.encodeButton(button: 32, release: false, shift: false, meta: false, control: false)
                terminal.sendEvent(buttonFlags: motionFlags, x: gp.col, y: relRow)
            case .undecided:
                break
            }
        case .ended:
            if canvasPanMode == .verticalScroll, !(terminal.isDisplayBufferAlternate && terminal.buffer.yBase == 0) {
                let vy = gesture.velocity(in: self).y
                if abs(vy) > 45.0 {
                    startKineticScroll(initialVelocityPointsPerSec: vy)
                }
            } else if canvasPanMode == .horizontalSelection, selectedText() != nil {
                layoutSelectionHandles()
                presentEditMenuForSelection()
            }
            canvasPanMode = .undecided
        default:
            canvasPanMode = .undecided
        }
    }

    private func sendAlternateScrollSteps(_ step: Int) {
        let count = min(8, abs(step))
        // Dragging finger down (`step > 0`) scrolls content down = wheel up (button 64) or Up arrow
        if terminal.mouseMode != .off {
            let button = step > 0 ? 64 : 65
            let flags = terminal.encodeButton(button: button, release: false, shift: false, meta: false, control: false)
            let midCol = max(0, terminal.cols / 2)
            let midRow = max(0, terminal.rows / 2)
            for _ in 0..<count {
                terminal.sendEvent(buttonFlags: flags, x: midCol, y: midRow)
            }
        } else {
            let key: SpecialKey = step > 0 ? .up : .down
            for _ in 0..<count {
                sendSpecialKey(key)
            }
        }
    }

    @objc private func handlePinch(_ gesture: UIPinchGestureRecognizer) {
        switch gesture.state {
        case .began:
            pinchBaseFontSize = fontSize
        case .changed:
            let target = min(maxFontSize, max(minFontSize, pinchBaseFontSize * gesture.scale))
            let stepped = ((target - fontSize) * 2).rounded() / 2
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
            stopKineticScroll()
            dismissEditMenu()
            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
            let (startCol, endCol) = wordBounds(at: gp)
            selectionAnchor = GridPoint(col: startCol, bufferRow: gp.bufferRow)
            selectionFocus = GridPoint(col: endCol, bufferRow: gp.bufferRow)
            layoutSelectionHandles()
            setNeedsDisplay()
        case .changed:
            selectionFocus = gp
            updateEdgeAutoScrollForFingerY(pt.y)
            layoutSelectionHandles()
            setNeedsDisplay()
        case .ended, .cancelled:
            updateSelectionEdgeAutoScroll(velocityPointsPerSec: 0)
            layoutSelectionHandles()
            if selectedText() != nil {
                presentEditMenuForSelection()
            }
        default:
            break
        }
    }

    // MARK: - Draggable Selection Handles

    @objc private func handleStartHandlePan(_ gesture: UIPanGestureRecognizer) {
        handleSelectionHandleDrag(gesture, isStartHandle: true)
    }

    @objc private func handleEndHandlePan(_ gesture: UIPanGestureRecognizer) {
        handleSelectionHandleDrag(gesture, isStartHandle: false)
    }

    private func handleSelectionHandleDrag(_ gesture: UIPanGestureRecognizer, isStartHandle: Bool) {
        guard let ordered = orderedSelection() else { return }
        let pt = gesture.location(in: self)
        switch gesture.state {
        case .began:
            dismissEditMenu()
            selectionAnchor = isStartHandle ? ordered.end : ordered.start
            selectionFocus = isStartHandle ? ordered.start : ordered.end
            draggingHandleIsStart = isStartHandle
            UISelectionFeedbackGenerator().selectionChanged()
        case .changed:
            let gp = gridPoint(at: pt)
            if gp != selectionFocus {
                selectionFocus = gp
                layoutSelectionHandles()
                setNeedsDisplay()
            }
            updateEdgeAutoScrollForFingerY(pt.y)
        default:
            draggingHandleIsStart = nil
            updateSelectionEdgeAutoScroll(velocityPointsPerSec: 0)
            layoutSelectionHandles()
            presentEditMenuForSelection()
        }
    }

    private func updateEdgeAutoScrollForFingerY(_ y: CGFloat) {
        let edgeZone: CGFloat = 34.0
        if y < edgeZone {
            let ratio = min(1.0, (edgeZone - y) / edgeZone)
            updateSelectionEdgeAutoScroll(velocityPointsPerSec: 280.0 * ratio)
        } else if y > bounds.height - edgeZone {
            let ratio = min(1.0, (y - (bounds.height - edgeZone)) / edgeZone)
            updateSelectionEdgeAutoScroll(velocityPointsPerSec: -280.0 * ratio)
        } else {
            updateSelectionEdgeAutoScroll(velocityPointsPerSec: 0)
        }
    }

    func extendSelectionAtCurrentHandlePosition() {
        guard let isStart = draggingHandleIsStart else { return }
        let handle = isStart ? startSelectionHandle : endSelectionHandle
        selectionFocus = gridPoint(at: handle.center)
        layoutSelectionHandles()
        setNeedsDisplay()
    }

    func layoutSelectionHandles() {
        guard let (s, e) = orderedSelection() else {
            startSelectionHandle.isHidden = true
            endSelectionHandle.isHidden = true
            return
        }
        let hHeight = max(32.0, cellHeight + 16.0)
        if let topPt = screenPointForCell(col: s.col, bufferRow: s.bufferRow, bottomRight: false) {
            startSelectionHandle.frame = CGRect(x: topPt.x - 16.0, y: topPt.y - 14.0, width: 32.0, height: hHeight)
            startSelectionHandle.isHidden = false
            startSelectionHandle.setNeedsDisplay()
        } else {
            startSelectionHandle.isHidden = true
        }

        if let botPt = screenPointForCell(col: e.col, bufferRow: e.bufferRow, bottomRight: true) {
            endSelectionHandle.frame = CGRect(x: botPt.x - 16.0, y: botPt.y - cellHeight - 2.0, width: 32.0, height: hHeight)
            endSelectionHandle.isHidden = false
            endSelectionHandle.setNeedsDisplay()
        } else {
            endSelectionHandle.isHidden = true
        }
    }

    // MARK: - UIEditMenuInteraction (Copy / Paste / Open URL / Text Snapshot)

    func presentEditMenuForSelection() {
        guard let (s, e) = orderedSelection(),
              let editMenu = editMenuInteraction else { return }
        let midRow = max(terminal.displayBuffer.yDisp, min(terminal.displayBuffer.yDisp + terminal.rows - 1, (s.bufferRow + e.bufferRow) / 2))
        let midCol = (s.bufferRow == e.bufferRow) ? ((s.col + e.col) / 2) : (terminal.cols / 2)
        let pt = screenPointForCell(col: midCol, bufferRow: midRow, bottomRight: false)
            ?? CGPoint(x: bounds.midX, y: bounds.midY)
        let cfg = UIEditMenuConfiguration(identifier: "terminal.selection", sourcePoint: pt)
        editMenu.presentEditMenu(with: cfg)
    }

    func dismissEditMenu() {
        editMenuInteraction?.dismissMenu()
    }

    public func editMenuInteraction(
        _ interaction: UIEditMenuInteraction,
        menuFor configuration: UIEditMenuConfiguration,
        suggestedActions: [UIMenuElement]
    ) -> UIMenu? {
        var items: [UIMenuElement] = []
        if let sel = selectedText(), !sel.isEmpty {
            items.append(UIAction(title: "复制", image: UIImage(systemName: "doc.on.doc")) { [weak self] _ in
                guard let self else { return }
                _ = self.copySelectionOrScreen()
                UINotificationFeedbackGenerator().notificationOccurred(.success)
                self.clearSelection()
            })
            if let detectedURL = Self.extractFirstURL(from: sel) {
                items.append(UIAction(title: "打开链接", image: UIImage(systemName: "safari")) { [weak self] _ in
                    guard let self else { return }
                    self.mobileDelegate?.mobileTerminalOpenLink(source: self, url: detectedURL)
                })
            }
        }
        if UIPasteboard.general.hasStrings {
            items.append(UIAction(title: "粘贴", image: UIImage(systemName: "doc.on.clipboard")) { [weak self] _ in
                self?.requestPasteFromClipboard()
            })
        }
        items.append(UIAction(title: "文本快照", image: UIImage(systemName: "text.viewfinder")) { [weak self] _ in
            guard let self else { return }
            self.mobileDelegate?.mobileTerminalRequestSnapshotSheet(source: self)
        })
        return UIMenu(children: items)
    }

    public static func extractFirstURL(from text: String) -> URL? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: "\"'<>()[]{},;")))
        if let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue) {
            let ns = trimmed as NSString
            if let match = detector.firstMatch(in: trimmed, options: [], range: NSRange(location: 0, length: ns.length)),
               let url = match.url,
               let scheme = url.scheme?.lowercased(),
               scheme == "http" || scheme == "https" {
                return url
            }
        }
        // Also catch bare `localhost:3000` / `127.0.0.1:5173`
        let pattern = #"(?:https?://)?((?:localhost|127\.0\.0\.1|0\.0\.0\.0):\d{2,5}(?:/[^\s"'<>)]*)?)"#
        if let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]),
           let m = regex.firstMatch(in: trimmed, range: NSRange(location: 0, length: (trimmed as NSString).length)) {
            let matched = (trimmed as NSString).substring(with: m.range)
            let urlStr = matched.lowercased().hasPrefix("http") ? matched : "http://\(matched)"
            return URL(string: urlStr)
        }
        return nil
    }
}
#endif
