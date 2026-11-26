//
//  MacCaretView.swift
//  
// Implements the caret in the Mac caret view
// TODO: looks like I can kill sub now. unless it can be used to draw a border when out of focus
//
//  Created by Miguel de Icaza on 3/20/20.
//

#if os(macOS)
import Foundation
import AppKit
import CoreText
import CoreGraphics

// The CaretView is used to show the cursor
class CaretView: NSView, CALayerDelegate {
    weak var terminal: TerminalView?
    var ctline: CTLine?
    var bgColor: CGColor
    var tracksFocus = true
    private var lastCharData: CharData?
    private var lastRenderedCharacter: Character?
    private var lastRenderedAttribute: Attribute?
    private var lastRenderedCaretColor: NSColor?
    private var lastRenderedTextColor: NSColor?
    
    public init (frame: CGRect, cursorStyle: CursorStyle, terminal: TerminalView)
    {
        self.terminal = terminal
        style = cursorStyle
        bgColor = caretColor.cgColor
        ctline = CTLineCreateWithAttributedString(NSAttributedString(string: " "))
        super.init(frame: frame)
        wantsLayer = true

        updateView()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    // Enable transparency support for the cursor (matches iOS behavior)
    override func makeBackingLayer() -> CALayer {
        let layer = super.makeBackingLayer()
        layer.isOpaque = false
        layer.backgroundColor = NSColor.clear.cgColor
        return layer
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
    
    func setText (ch: CharData) {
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
        let res = NSAttributedString (
            string: String (character),
            attributes: terminal?.getAttributedValue(ch.attribute, usingFg: caretColor, andBg: resolvedTextColor))
        ctline = CTLineCreateWithAttributedString(res)

        setNeedsDisplay(bounds)
    }
    
    var style: CursorStyle {
        didSet {
            updateCursorStyle ()
        }
    }
    
    func updateCursorStyle () {
        if (style == .steadyBlock || style == .blinkBlock), let ch = lastCharData {
            rebuildBlockTextIfNeeded(ch: ch)
        }
        switch style {
        case .blinkUnderline, .blinkBlock, .blinkBar:
            if !isHidden {
                updateAnimation(to: true)
            } else {
                disableAnimations()
            }
        case .steadyBar, .steadyBlock, .steadyUnderline:
            updateAnimation(to: false)
        }
        updateView ()
    }
    
    func updateAnimation (to: Bool) {
        layer?.removeAllAnimations()
        self.layer?.opacity = 1
        if to {
            let anim = CABasicAnimation.init(keyPath: #keyPath (CALayer.opacity))
            anim.duration = 0.7
            anim.autoreverses = true
            anim.repeatCount = Float.infinity
            anim.fromValue = NSNumber (floatLiteral: 1)
            anim.toValue = NSNumber (floatLiteral: 0)
            anim.timingFunction = CAMediaTimingFunction (name: .easeIn)
            layer?.add(anim, forKey: #keyPath (CALayer.opacity))
        }
    }
    
    func disableAnimations () {
        layer?.removeAllAnimations()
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
            updateView()
        }
    }

    func updateView() {
        setNeedsDisplay(bounds)
    }
    
    func draw(_ layer: CALayer, in context: CGContext) {
        drawCursor (in: context, hasFocus: tracksFocus ? (terminal?.hasFocus ?? true) : true)
    }
    
    override func draw(_ dirtyRect: NSRect) {
    }
    
    override func hitTest(_ point: NSPoint) -> NSView? {
        // we do not want to steal hits, let the terminal view take them
        return nil
    }
}
#endif

