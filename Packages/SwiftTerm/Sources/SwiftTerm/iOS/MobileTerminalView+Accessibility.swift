#if os(iOS) || os(visionOS)
import CoreGraphics
import UIKit

struct MobileTerminalAccessibilityCacheKey: Equatable {
    let sessionID: UInt64
    let bindingGeneration: UInt64
    let textContentRevision: UInt64
    let isHistoryOnly: Bool
    let viewportTransform: TerminalViewportTransform
}

// MARK: - VoiceOver Accessibility Projection (Strictly from TerminalPresentedSnapshot)

extension MobileTerminalView {
    override open var accessibilityElements: [Any]? {
        get {
            rebuildAccessibilityElementsIfNeeded()
            return cachedAccessibilityLineElements
        }
        set {
            _ = newValue
        }
    }

    func invalidateAccessibilityElements() {
        accessibilityCacheKey = nil
        cachedAccessibilityLineElements.removeAll(keepingCapacity: true)
    }

    private func rebuildAccessibilityElementsIfNeeded() {
        guard let snapshot = presentedSnapshot else {
            invalidateAccessibilityElements()
            return
        }

        let nextKey = MobileTerminalAccessibilityCacheKey(
            sessionID: snapshot.sessionID,
            bindingGeneration: snapshot.bindingGeneration,
            textContentRevision: snapshot.textContentRevision,
            isHistoryOnly: interactionContext.isHistoryOnly,
            viewportTransform: snapshot.layout.viewportTransform
        )
        if nextKey == accessibilityCacheKey {
            // Cursor blink and pure theme/color changes keep `textContentRevision` unchanged,
            // avoiding redundant VoiceOver tree rebuilds and noisy re-announcements (§5.2.1).
            return
        }
        accessibilityCacheKey = nextKey

        let selection = snapshot.selection
        let hint = interactionContext.isHistoryOnly
            ? "只读历史画面，可浏览与拷贝"
            : "终端输出内容，轻点即可输入"

        var elements: [UIAccessibilityElement] = []
        elements.reserveCapacity(snapshot.layout.rows)

        for line in snapshot.visibleLines where line.viewportRow >= 0 && line.viewportRow < snapshot.layout.rows {
            let trimmed = line.text.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty else { continue }
            guard let rect = snapshot.accessibilityLineFrame(forAbsoluteRow: line.absoluteRow),
                  !rect.isEmpty else { continue }

            let element = UIAccessibilityElement(accessibilityContainer: self)
            element.accessibilityLabel = trimmed
            element.accessibilityHint = hint
            element.accessibilityFrameInContainerSpace = CGRect(
                x: CGFloat(rect.x),
                y: CGFloat(rect.y),
                width: CGFloat(rect.width),
                height: CGFloat(rect.height)
            )
            var traits: UIAccessibilityTraits = [.staticText]
            if let sel = selection,
               line.absoluteRow >= sel.startRow && line.absoluteRow <= sel.endRow {
                traits.insert(.selected)
            }
            if !line.hyperlinks.isEmpty {
                traits.insert(.link)
            }
            element.accessibilityTraits = traits
            elements.append(element)
        }

        if elements.isEmpty {
            let fallback = UIAccessibilityElement(accessibilityContainer: self)
            fallback.accessibilityLabel = interactionContext.isHistoryOnly ? "空终端历史画面" : "终端画面"
            fallback.accessibilityHint = hint
            fallback.accessibilityFrameInContainerSpace = bounds
            fallback.accessibilityTraits = [.staticText]
            elements.append(fallback)
        }

        cachedAccessibilityLineElements = elements
    }
}
#endif
