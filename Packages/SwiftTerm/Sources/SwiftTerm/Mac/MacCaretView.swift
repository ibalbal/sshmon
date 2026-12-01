//
//  MacCaretView.swift
//
//  Implements the cursor view for CoreGraphics rendering on macOS.
//
//  Created by Miguel de Icaza on 3/20/20.
//

#if os(macOS)
import Foundation
import AppKit
import CoreText
import CoreGraphics

/// Renders the terminal cursor in CoreGraphics mode.
/// Kept permanently mounted as a subview of `TerminalView`; visibility is controlled via `isHidden`.
class CaretView: NSView {
    weak var terminal: TerminalView?
    var ctline: CTLine?
    var bgColor: CGColor
    var tracksFocus = true

    private var lastCharData: CharData?
    private var lastRenderedCharacter: Character?
    private var lastRenderedAttribute: Attribute?
    private var lastRenderedCaretColor: NSColor?
    private var lastRenderedTextColor: NSColor?

    private static let blinkAnimationKey = #keyPath(CALayer.opacity)

    public init(frame: CGRect, cursorStyle: CursorStyle, terminal: TerminalView) {
        self.terminal = terminal
        style = cursorStyle
        bgColor = caretColor.cgColor
        ctline = CTLineCreateWithAttributedString(NSAttributedString(string: " "))
        super.init(frame: frame)
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
        updateView()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var isOpaque: Bool { false }

    override func makeBackingLayer() -> CALayer {
        let layer = super.makeBackingLayer()
        layer.isOpaque = false
        layer.backgroundColor = NSColor.clear.cgColor
        layer.actions = [
            "bounds": NSNull(),
            "position": NSNull(),
            "contents": NSNull(),
            "hidden": NSNull(),
            "opacity": NSNull()
        ]
        return layer
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        if let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor {
            layer?.contentsScale = scale
        }
        setNeedsDisplay(bounds)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        bgColor = caretColor.cgColor
        invalidateCachedText()
        setNeedsDisplay(bounds)
    }

    private var resolvedHasFocus: Bool {
        tracksFocus ? (terminal?.hasFocus ?? true) : true
    }

    private var isBlinkStyle: Bool {
        switch style {
        case .blinkUnderline, .blinkBlock, .blinkBar:
            return true
        case .steadyBar, .steadyBlock, .steadyUnderline:
            return false
        }
    }

    private var shouldBlinkNow: Bool {
        guard isBlinkStyle, !isHidden, resolvedHasFocus else {
            return false
        }
        if let window {
            return window.occlusionState.contains(.visible)
        }
        return false
    }

    func invalidateCachedText() {
        lastRenderedCharacter = nil
        lastRenderedAttribute = nil
        lastRenderedCaretColor = nil
        lastRenderedTextColor = nil
        if (style == .steadyBlock || style == .blinkBlock), let ch = lastCharData {
            rebuildBlockTextIfNeeded(ch: ch)
        }
    }

    func setText(ch: CharData) {
        lastCharData = ch
        if ctline == nil {
            ctline = CTLineCreateWithAttributedString(NSAttributedString(string: " "))
        }
        guard style == .steadyBlock || style == .blinkBlock else {
            return
        }
        rebuildBlockTextIfNeeded(ch: ch)
    }

    private func rebuildBlockTextIfNeeded(ch: CharData) {
        let character: Character = ch.code == 0 ? " " : (terminal?.terminal.getCharacter(for: ch) ?? " ")
        let resolvedTextColor = caretTextColor ?? terminal?.nativeForegroundColor ?? NSColor.black
        if ctline != nil,
           lastRenderedCharacter == character,
           lastRenderedAttribute == ch.attribute,
           lastRenderedCaretColor == caretColor,
           lastRenderedTextColor == resolvedTextColor {
            return
        }
        lastRenderedCharacter = character
        lastRenderedAttribute = ch.attribute
        lastRenderedCaretColor = caretColor
        lastRenderedTextColor = resolvedTextColor
        let res = NSAttributedString(
            string: String(character),
            attributes: terminal?.getAttributedValue(ch.attribute, usingFg: caretColor, andBg: resolvedTextColor))
        ctline = CTLineCreateWithAttributedString(res)
        setNeedsDisplay(bounds)
    }

    var style: CursorStyle {
        didSet {
            if style != oldValue {
                updateCursorStyle()
            }
        }
    }

    func updateCursorStyle() {
        if (style == .steadyBlock || style == .blinkBlock), let ch = lastCharData {
            rebuildBlockTextIfNeeded(ch: ch)
        }
        if shouldBlinkNow {
            if layer?.animation(forKey: Self.blinkAnimationKey) == nil {
                updateAnimation(to: true)
            }
        } else {
            disableAnimations()
        }
        updateView()
    }

    /// Resets the cursor blink phase to solid-visible immediately (e.g. on typing or cursor move).
    func resetBlinkPhase() {
        if shouldBlinkNow {
            updateAnimation(to: true)
        } else {
            disableAnimations()
        }
    }

    func updateAnimation(to enabled: Bool) {
        layer?.removeAnimation(forKey: Self.blinkAnimationKey)
        layer?.opacity = 1
        if enabled {
            let anim = CAKeyframeAnimation(keyPath: Self.blinkAnimationKey)
            anim.values = [1.0, 1.0, 0.0, 0.0, 1.0]
            anim.keyTimes = [0.0, 0.45, 0.55, 0.90, 1.0]
            anim.duration = 1.2
            anim.repeatCount = .infinity
            anim.isRemovedOnCompletion = false
            layer?.add(anim, forKey: Self.blinkAnimationKey)
        }
    }

    func disableAnimations() {
        layer?.removeAnimation(forKey: Self.blinkAnimationKey)
        layer?.opacity = 1
    }

    public var defaultCaretColor = NSColor.selectedControlColor

    public var caretColor: NSColor = NSColor.selectedControlColor {
        didSet {
            bgColor = caretColor.cgColor
            lastRenderedCaretColor = nil
            if (style == .steadyBlock || style == .blinkBlock), let ch = lastCharData {
                rebuildBlockTextIfNeeded(ch: ch)
            }
            updateView()
        }
    }

    public var defaultCaretTextColor: NSColor? = nil
    public var caretTextColor: NSColor? = nil {
        didSet {
            lastRenderedTextColor = nil
            if (style == .steadyBlock || style == .blinkBlock), let ch = lastCharData {
                rebuildBlockTextIfNeeded(ch: ch)
            }
            updateView()
        }
    }

    public var focused: Bool = false {
        didSet {
            updateCursorStyle()
        }
    }

    func updateView() {
        setNeedsDisplay(bounds)
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext else {
            return
        }
        drawCursor(in: context, hasFocus: resolvedHasFocus)
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        // Never steal pointer events from the parent terminal view.
        return nil
    }
}
#endif
