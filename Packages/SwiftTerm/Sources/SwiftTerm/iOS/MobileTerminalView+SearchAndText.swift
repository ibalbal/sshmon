#if os(iOS) || os(visionOS)
import CoreGraphics
import Foundation
import UIKit

// MARK: - Teardrop Selection Handle View (Zero Animation, >= 44x44 pt Touch Target)

final class MobileSelectionHandleView: UIView {
    let isStart: Bool
    private var handleTint: UIColor = .tintColor
    private(set) var handleLayout: MobileTerminalViewportGeometry.SelectionHandleLayout?

    init(isStart: Bool) {
        self.isStart = isStart
        super.init(frame: CGRect(x: 0, y: 0, width: 44, height: 44))
        isOpaque = false
        backgroundColor = .clear
        isHidden = true
        isAccessibilityElement = true
        accessibilityLabel = isStart ? "选择起点手柄" : "选择终点手柄"
        accessibilityTraits = [.adjustable]
    }

    required init?(coder: NSCoder) {
        self.isStart = true
        super.init(coder: coder)
        isOpaque = false
        backgroundColor = .clear
        isHidden = true
    }

    func setHandleTint(_ color: UIColor) {
        guard !handleTint.isEqual(color) else { return }
        handleTint = color
        setNeedsDisplay()
    }

    func applyHandleLayout(_ layout: MobileTerminalViewportGeometry.SelectionHandleLayout) {
        handleLayout = layout
        frame = CGRect(
            x: CGFloat(layout.touchFrame.x),
            y: CGFloat(layout.touchFrame.y),
            width: CGFloat(layout.touchFrame.width),
            height: CGFloat(layout.touchFrame.height)
        )
        isHidden = false
        setNeedsDisplay()
    }

    override func draw(_ rect: CGRect) {
        guard let ctx = UIGraphicsGetCurrentContext() else { return }
        ctx.setFillColor(handleTint.cgColor)
        if let layout = handleLayout {
            let localStem = layout.localStemRect
            let localKnob = layout.localKnobCenter
            let r = CGFloat(layout.knobRadius)
            ctx.fill(CGRect(
                x: CGFloat(localStem.x), y: CGFloat(localStem.y),
                width: CGFloat(localStem.width), height: CGFloat(localStem.height)
            ))
            ctx.fillEllipse(in: CGRect(x: CGFloat(localKnob.x) - r, y: CGFloat(localKnob.y) - r, width: r * 2, height: r * 2))
            return
        }
        let knobRadius: CGFloat = 5.0
        let stemWidth: CGFloat = 2.2
        let midX = bounds.midX
        let knobCenterY = isStart ? (knobRadius + 4.0) : (bounds.height - knobRadius - 4.0)
        ctx.fillEllipse(in: CGRect(x: midX - knobRadius, y: knobCenterY - knobRadius, width: knobRadius * 2, height: knobRadius * 2))
        ctx.fill(CGRect(x: midX - stemWidth * 0.5, y: isStart ? knobCenterY : 4.0, width: stemWidth, height: max(8.0, bounds.height - knobRadius - 8.0)))
    }
}

// MARK: - Selection Handle Dragging, Edit Menu & Link Detection (Strictly from TerminalPresentedSnapshot)

extension MobileTerminalView: UIEditMenuInteractionDelegate {
    func setupSelectionHandlesAndInteractions() {
        addSubview(startSelectionHandle)
        addSubview(endSelectionHandle)

        let startPan = UIPanGestureRecognizer(target: self, action: #selector(handleStartHandlePan(_:)))
        startPan.delegate = self
        startSelectionHandle.addGestureRecognizer(startPan)

        let endPan = UIPanGestureRecognizer(target: self, action: #selector(handleEndHandlePan(_:)))
        endPan.delegate = self
        endSelectionHandle.addGestureRecognizer(endPan)

        let menuInteraction = UIEditMenuInteraction(delegate: self)
        addInteraction(menuInteraction)
        editMenuInteraction = menuInteraction
    }

    @objc private func handleStartHandlePan(_ gesture: UIPanGestureRecognizer) {
        handleSelectionHandleDrag(gesture, isStartHandle: true)
    }

    @objc private func handleEndHandlePan(_ gesture: UIPanGestureRecognizer) {
        handleSelectionHandleDrag(gesture, isStartHandle: false)
    }

    private func handleSelectionHandleDrag(_ gesture: UIPanGestureRecognizer, isStartHandle: Bool) {
        let pt = gesture.location(in: self)
        switch gesture.state {
        case .began:
            stopKineticScroll()
            dismissEditMenu()
            isTouchGestureActive = true
            syncInteractiveGestureActiveState()
            draggingHandleIsStart = isStartHandle
            draggingHandleFixedHit = oppositeHandleHit(draggingStart: isStartHandle)
            UISelectionFeedbackGenerator().selectionChanged()

        case .changed:
            guard let fixedAnchor = draggingHandleFixedHit else { return }
            if let extent = hitTestPresentedSnapshot(at: pt) {
                _ = submitAnchoredSelection(from: fixedAnchor, to: extent)
            }
            updateEdgeAutoScrollForFinger(at: pt)

        default:
            draggingHandleIsStart = nil
            draggingHandleFixedHit = nil
            updateSelectionEdgeAutoScroll(velocityPointsPerSec: 0, fingerPoint: nil)
            isTouchGestureActive = false
            syncInteractiveGestureActiveState()
            layoutSelectionHandles()
            if presentedSnapshot?.selection != nil { presentEditMenuForSelection() }
        }
    }

    private func oppositeHandleHit(draggingStart: Bool) -> TerminalHitTestResult? {
        guard let snapshot = presentedSnapshot, let sel = snapshot.selection else { return nil }
        let (sRow, sCol, eRow, eCol) = (sel.startRow, sel.startCol) <= (sel.endRow, sel.endCol)
            ? (sel.startRow, sel.startCol, sel.endRow, sel.endCol)
            : (sel.endRow, sel.endCol, sel.startRow, sel.startCol)
        let targetRow = draggingStart ? eRow : sRow
        let targetCol = draggingStart ? max(0, eCol - 1) : max(0, sCol)
        guard let line = snapshot.line(forAbsoluteRow: targetRow) else { return nil }
        let rect = line.cellRectPoints(column: targetCol, columnSpan: 1, layout: snapshot.layout)
        return snapshot.hitTest(point: TerminalPoint(x: rect.minX + rect.width * 0.5, y: rect.minY + rect.height * 0.5))
    }

    func layoutSelectionHandles() {
        guard let snapshot = presentedSnapshot,
              let rects = snapshot.selectionHandleRects() else {
            startSelectionHandle.isHidden = true
            endSelectionHandle.isHidden = true
            return
        }

        let layouts = MobileTerminalViewportGeometry.selectionHandleLayouts(
            startRect: rects.start,
            endRect: rects.end
        )

        if let startLayout = layouts.start {
            startSelectionHandle.applyHandleLayout(startLayout)
        } else {
            startSelectionHandle.isHidden = true
        }

        if let endLayout = layouts.end {
            endSelectionHandle.applyHandleLayout(endLayout)
        } else {
            endSelectionHandle.isHidden = true
        }
    }

    func presentEditMenuForSelection() {
        guard let snapshot = presentedSnapshot,
              let rects = snapshot.selectionHandleRects() else { return }
        let midX = CGFloat((rects.start.minX + rects.end.maxX) * 0.5)
        let topY = CGFloat(min(rects.start.minY, rects.end.minY))
        presentEditMenu(near: CGPoint(x: midX, y: topY))
    }

    func presentEditMenu(near point: CGPoint) {
        guard let editMenu = editMenuInteraction else { return }
        let clampedX = min(max(12.0, point.x), max(12.0, bounds.width - 12.0))
        let clampedY = min(max(12.0, point.y), max(12.0, bounds.height - 12.0))
        let cfg = UIEditMenuConfiguration(
            identifier: "terminal.selection",
            sourcePoint: CGPoint(x: clampedX, y: clampedY)
        )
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
        _ = (interaction, configuration, suggestedActions)
        var items: [UIMenuElement] = []

        if let snapshot = presentedSnapshot, snapshot.selection != nil {
            items.append(
                UIAction(title: "复制", image: UIImage(systemName: "doc.on.doc")) { [weak self] _ in
                    guard let self else { return }
                    self.eventReceiver?.hostViewDidRequestCopySelection(self)
                    UINotificationFeedbackGenerator().notificationOccurred(.success)
                    self.eventReceiver?.hostView(self, didRequestSelection: .clear)
                }
            )
            if let detectedURL = detectedLinkInCurrentSelection(snapshot: snapshot) {
                items.append(
                    UIAction(title: "打开链接", image: UIImage(systemName: "safari")) { [weak self] _ in
                        guard let self else { return }
                        self.eventReceiver?.hostView(self, didActivateLink: detectedURL)
                    }
                )
            }
        }

        if !interactionContext.isHistoryOnly, UIPasteboard.general.hasStrings {
            items.append(
                UIAction(title: "粘贴", image: UIImage(systemName: "doc.on.clipboard")) { [weak self] _ in
                    self?.requestPasteFromClipboard()
                }
            )
        }

        items.append(
            UIAction(title: "全选", image: UIImage(systemName: "selection.pin.in.out")) { [weak self] _ in
                guard let self else { return }
                self.eventReceiver?.hostView(self, didRequestSelection: .all)
            }
        )

        items.append(
            UIAction(title: "文本快照", image: UIImage(systemName: "text.viewfinder")) { [weak self] _ in
                guard let self else { return }
                self.triggerShortcut(.openTextSnapshot)
            }
        )
        return UIMenu(children: items)
    }

    private func detectedLinkInCurrentSelection(snapshot: TerminalPresentedSnapshot) -> URL? {
        if let sel = snapshot.selection {
            for line in snapshot.visibleLines where line.absoluteRow >= sel.startRow && line.absoluteRow <= sel.endRow {
                let lo = line.absoluteRow == sel.startRow ? sel.startCol : 0
                let hi = line.absoluteRow == sel.endRow ? sel.endCol : snapshot.layout.columns
                for (col, rawURL) in line.hyperlinks where col >= lo && col < hi {
                    if let url = URL(string: rawURL),
                       let scheme = url.scheme?.lowercased(),
                       scheme == "http" || scheme == "https" {
                        return url
                    }
                }
            }
        }
        if let visibleSelection = snapshot.selectedTextInVisibleLines(), !visibleSelection.isEmpty {
            return Self.extractFirstURL(from: visibleSelection)
        }
        return nil
    }

    public static func extractFirstURL(from text: String) -> URL? {
        let trimSet = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "\"'<>()[]{},;"))
        let trimmed = text.trimmingCharacters(in: trimSet)
        guard !trimmed.isEmpty else { return nil }

        do {
            let detector = try NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)
            let ns = trimmed as NSString
            if let match = detector.firstMatch(in: trimmed, options: [], range: NSRange(location: 0, length: ns.length)),
               let url = match.url,
               let scheme = url.scheme?.lowercased(),
               scheme == "http" || scheme == "https" {
                return url
            }
        } catch {
            assertionFailure("NSDataDetector link creation failed unexpectedly: \(error)")
        }

        let pattern = #"(?:https?://)?((?:localhost|127\.0\.0\.1|0\.0\.0\.0):\d{2,5}(?:/[^\s"'<>)]*)?)"#
        do {
            let regex = try NSRegularExpression(pattern: pattern, options: [.caseInsensitive])
            let ns = trimmed as NSString
            if let m = regex.firstMatch(in: trimmed, range: NSRange(location: 0, length: ns.length)) {
                let matched = ns.substring(with: m.range)
                let urlStr = matched.lowercased().hasPrefix("http") ? matched : "http://\(matched)"
                return URL(string: urlStr)
            }
        } catch {
            assertionFailure("Localhost URL regex failed unexpectedly: \(error)")
        }
        return nil
    }
}
#endif
