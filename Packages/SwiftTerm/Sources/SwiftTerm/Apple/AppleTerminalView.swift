//
//  AppleTerminalView.swift
//
// Shared code for UIKit and Appkit for the terminal view
//
//  Created by Miguel de Icaza on 4/21/20.
//
#if os(macOS)
import Foundation
import CoreGraphics
import CoreText
#if canImport(MetalKit)
import MetalKit
#endif
#if canImport(ImageIO)
import ImageIO
#endif
import SwiftUI

let SwiftTermUnderlineStyleKey = NSAttributedString.Key("SwiftTermUnderlineStyle")

#if os(iOS) || os(visionOS)
import UIKit
typealias TTColor = UIColor
typealias TTFont = UIFont
typealias TTRect = CGRect
typealias TTBezierPath = UIBezierPath
public typealias TTImage = UIImage
#endif

#if os(macOS)
import AppKit
import QuartzCore
typealias TTColor = NSColor
typealias TTFont = NSFont
typealias TTRect = CGRect
typealias TTBezierPath = NSBezierPath
public typealias TTImage = NSImage
#endif

/// Controls how links are discovered during pointer/hover tracking in terminal views.
public enum LinkReporting {
    /// Disable link tracking.
    case none
    /// Track only explicit hyperlinks (OSC 8 payloads).
    case explicit
    /// Track explicit hyperlinks first, then fall back to implicit URL detection.
    case implicit
}

/// Controls how links are highlighted and whether click/tap activation is allowed.
public enum LinkHighlightMode {
    /// Underline only when hovering the matched link.
    case hover
    /// Underline only when hovering and the modifier key is pressed.
    case hoverWithModifier
    /// Always underline explicit links.
    case always
    /// Underline explicit links only while the modifier is pressed.
    case alwaysWithModifier
}

/// A rendered fragment that starts at a specific column and contains a run of
/// characters that all occupy the same number of columns.
struct ViewLineSegment {
    let column: Int
    let columnWidth: Int
    let characterCount: Int
    let attributedString: NSAttributedString
    let isIsolatedCell: Bool

    init(column: Int, columnWidth: Int, characterCount: Int, attributedString: NSAttributedString, isIsolatedCell: Bool = false) {
        self.column = column
        self.columnWidth = columnWidth
        self.characterCount = characterCount
        self.attributedString = attributedString
        self.isIsolatedCell = isIsolatedCell
    }
    
    var columnSpan: Int {
        return max(0, characterCount * columnWidth)
    }
}

// Holds the information used to render a line
struct ViewLineInfo {
    // Contains the generated segments for this line
    var segments: [ViewLineSegment]
    // contains an array of (image, column where the image was found)
    var images: [TerminalImage]?
    var kittyPlaceholders: [KittyPlaceholderCell]
    var blockElements: [BlockElementRenderItem]
    var boxDrawings: [BoxDrawingRenderItem]
    var proceduralGlyphs: [ProceduralRenderItem] = []
    var searchSpans: [RowSearchHighlightSpan] = []
}

struct CachedPreparedRun {
    let glyphCount: Int
    let attributes: [NSAttributedString.Key: Any]
    let font: TTFont
    let glyphs: [CGGlyph]
    let coreTextPositions: [CGPoint]
    let columnStart: Int
    let columnSpan: Int
    let glyphColumns: [Int]
    let foregroundColor: CGColor
    let backgroundColor: CGColor?
    let selectionBackgroundColor: CGColor?
    let hasDecorations: Bool
}

struct CachedPreparedSegment {
    let segment: ViewLineSegment
    let runs: [CachedPreparedRun]
}

struct RowRenderCacheKey: Equatable {
    let lineID: UInt64
    let renderVersion: UInt64
    let renderMode: BufferLine.RenderLineMode
    let cols: Int
    let selectionColumns: Range<Int>?
    let searchSpans: [RowSearchHighlightSpan]
    let ligatureSuppressedColumns: Range<Int>?
    let fontLigaturesEnabled: Bool
    let linkHighlightMode: LinkHighlightMode
    let commandModifierRelevant: Bool
    let hoveredLinkColumns: Range<Int>?
    let customBlockGlyphs: Bool
}

final class CachedRowRenderEntry {
    let key: RowRenderCacheKey
    let builtAtRow: Int
    let lineInfo: ViewLineInfo
    let preparedSegments: [CachedPreparedSegment]
    let hasBackgroundFills: Bool
    var lastUsedTick: UInt64

    init(
        key: RowRenderCacheKey,
        builtAtRow: Int,
        lineInfo: ViewLineInfo,
        preparedSegments: [CachedPreparedSegment],
        hasBackgroundFills: Bool,
        lastUsedTick: UInt64
    ) {
        self.key = key
        self.builtAtRow = builtAtRow
        self.lineInfo = lineInfo
        self.preparedSegments = preparedSegments
        self.hasBackgroundFills = hasBackgroundFills
        self.lastUsedTick = lastUsedTick
    }
}

extension TerminalView {
    typealias CellDimension = CGSize
    
    func resetCaches ()
    {
        self.attributes = [:]
        self.urlAttributes = [:]
        self.colors = Array(repeating: nil, count: 256)
        self.trueColors = [:]
        #if os(macOS)
        self.rowRenderCache.removeAll(keepingCapacity: true)
        #endif
    }
    
    // This is invoked when the font changes to recompute state
    func resetFont()
    {
        resetCaches()
        self.cellDimension = computeFontDimensions ()
        #if os(macOS)
        subRowPixelOffset = 0
        // Font/spacing changes are a resize, not a soft reset of the remote TUI.
        _ = processSizeChange(newSize: bounds.size)
        updateCursorPosition()
        #else
        let newCols = Int(frame.width / cellDimension.width)
        let newRows = Int(frame.height / cellDimension.height)
        resize(cols: newCols, rows: newRows)
        #endif
        updateCaretView()
        
        #if os(macOS)
        #if canImport(MetalKit)
        if metalView != nil {
            markMetalDirtyRange(nil)
            requestMetalDisplay()
        } else {
            needsDisplay = true
        }
        #else
        needsDisplay = true
        #endif
        #else
        setNeedsDisplay(frame)
        #endif
    }
    
    func updateCaretView ()
    {
        guard let caretView else { return }
        caretView.frame.size = CGSize(width: cellDimension.width, height: cellDimension.height)
        #if os(macOS)
        caretView.invalidateCachedText()
        #endif
        caretView.updateCursorStyle()
    }
    
    /// The frame used by the caretView
    public var caretFrame: CGRect {
        return caretView?.frame ?? CGRect.zero
    }
    
    func setupOptions(width: CGFloat, height: CGFloat)
    {
        resetCaches ()
        // Calculation assume that all glyphs in the font have the same advancement.
        // Get the ascent + descent + leading from the font, already scaled for the font's size
        self.cellDimension = computeFontDimensions ()
        
        let terminalOptions = TerminalOptions(cols: Int(width / cellDimension.width),
                                              rows: Int(height / cellDimension.height))
        
        if terminal == nil {
            terminal = Terminal(delegate: self, options: terminalOptions)
        } else {
            terminal.options = terminalOptions
            terminal.setup(isReset: false)
        }
        terminal.backgroundColor = Color.defaultBackground
        terminal.foregroundColor = Color.defaultForeground

        selection = SelectionService(terminal: terminal)
        
        // Install carret view
        if caretView == nil {
            let v = CaretView(frame: CGRect(origin: .zero, size: CGSize(width: cellDimension.width, height: cellDimension.height)), cursorStyle: terminal.options.cursorStyle, terminal: self)
            addSubview(v)
            caretView = v
        } else {
            if caretView.superview !== self {
                addSubview(caretView)
            }
            updateCaretView ()
        }
        
        search = SearchService (terminal: terminal)
        
        #if os(macOS)
        captureCommittedViewport()
        updateCursorPosition()
        needsDisplay = true
        #else
        setNeedsDisplay(frame)
        #endif
    }

    /// Returns the underlying terminal emulator that the `TerminalView` is a view for
    public func getTerminal () -> Terminal
    {
        return terminal
    }
    
    /// This function computes the new columns and rows for the terminal when a pixel-size changes
    /// Returns true if this changed the number of columns/rows, false otherwise
    @discardableResult
    func processSizeChange (newSize: CGSize) -> Bool {
        guard cellDimension != nil, cellDimension.width > 0, cellDimension.height > 0 else {
            return false
        }
        let effectiveWidth = getEffectiveWidth(size: newSize)
        guard newSize.width > 0,
              newSize.height > 0,
              effectiveWidth >= cellDimension.width * CGFloat(terminal.MINIMUM_COLS),
              newSize.height >= cellDimension.height * CGFloat(terminal.MINIMUM_ROWS) else {
            return false
        }
        let newRows = max(terminal.MINIMUM_ROWS, Int(newSize.height / cellDimension.height))
        let newCols = max(terminal.MINIMUM_COLS, Int(effectiveWidth / cellDimension.width))
        
        if newCols != terminal.cols || newRows != terminal.rows {
            selection.active = false
            terminal.resize (cols: newCols, rows: newRows)
            if terminal.displayBuffer.yDisp >= terminal.displayBuffer.yBase {
                terminal.userScrolling = false
            }
            #if os(macOS)
            subRowPixelOffset = 0
            pendingFrameHasErase = false
            captureCommittedViewport()
            #endif
            
            // These used to be outside
            accessibility.invalidate ()
            search.invalidate ()
            
            terminalDelegate?.sizeChanged (source: self, newCols: terminal.cols, newRows: terminal.rows)
           
            updateScroller()
            return true
        }
        return false
    }
    
    // Computes the font dimensions once font.normal has been set
    func computeFontDimensions () -> CellDimension
    {
        let lineAscent = CTFontGetAscent (fontSet.normal)
        let lineDescent = CTFontGetDescent (fontSet.normal)
        let lineLeading = CTFontGetLeading (fontSet.normal)
        #if os(macOS)
        let cellHeight = ceil((lineAscent + lineDescent + lineLeading) * lineHeightMultiplier)
        #else
        let cellHeight = ceil(lineAscent + lineDescent + lineLeading)
        #endif
        #if os(macOS)
        // The following is a more robust way of getting the largest ascii character width, but comes with a performance hit.
        // See: https://github.com/migueldeicaza/SwiftTerm/issues/286
        // var sizes = UnsafeMutablePointer<NSSize>.allocate(capacity: 95)
        // let ctFont = (font as CTFont)
        // var glyphs = (32..<127).map { CTFontGetGlyphWithName(ctFont, String(Unicode.Scalar($0)) as CFString) }
        // withUnsafePointer(to: glyphs[0]) { glyphsPtr in
        //     fontSet.normal.getAdvancements(NSSizeArray(sizes), forCGGlyphs: glyphsPtr, count: 95)
        // }
        // let cellWidth = (0..<95).reduce(into: 0) { partialResult, idx in
        //     partialResult = max(partialResult, sizes[idx].width)
        // }
        let ctFont = fontSet.normal as CTFont
        var wChar: UniChar = 0x0057 // 'W'
        var wGlyph: CGGlyph = 0
        let cellWidth: CGFloat
        if CTFontGetGlyphsForCharacters(ctFont, &wChar, &wGlyph, 1), wGlyph != 0 {
            var advance = CGSize.zero
            CTFontGetAdvancesForGlyphs(ctFont, .horizontal, &wGlyph, &advance, 1)
            cellWidth = advance.width
        } else {
            cellWidth = "W".size(withAttributes: [.font: fontSet.normal]).width
        }
        #else
        let fontAttributes = [NSAttributedString.Key.font: fontSet.normal]
        let cellWidth = "W".size(withAttributes: fontAttributes).width
        #endif
        // Snap to pixel grid to avoid sub-pixel seams between adjacent cells
        let scale = backingScaleFactor()
        let snappedWidth = ceil(cellWidth * scale) / scale
        let snappedHeight = ceil(cellHeight * scale) / scale
        return CellDimension(width: max(1, snappedWidth), height: max(min(snappedHeight, 8192), 1))
    }
    
    func mapColor (color: Attribute.Color, isFg: Bool, isBold: Bool, useBrightColors: Bool = true) -> TTColor
    {
        switch color {
        case .defaultColor:
            if isFg {
                return nativeForegroundColor
            } else {
                #if os(macOS)
                if clearsDefaultBackground {
                    return TTColor.transparent()
                }
                #endif
                return nativeBackgroundColor
            }
        case .defaultInvertedColor:
            #if os(macOS)
            if clearsDefaultBackground {
                return isFg ? nativeBackgroundColor : nativeForegroundColor
            }
            #endif
            if isFg {
                return nativeForegroundColor.inverseColor()
            } else {
                return nativeBackgroundColor.inverseColor()
            }
        case .ansi256(let ansi):
            var midx: Int
            // if high - bright colors are enabled we will represent bold text by using more intense colors
            // otherwise we will reduce colors but use bold fonts
            if useBrightColors {
                midx = ansi < 7 ? (Int (ansi) + (isBold ? 8 : 0)) : Int (ansi)
            } else {
                midx = ansi > 7 ? (Int (ansi) - 8) : Int(ansi)
            }
            if let c = colors [midx] {
                return c
            }
            let tcolor = terminal.ansiColors [midx]
            let newColor = TTColor.make (color: tcolor)
            colors [midx] = newColor
            return newColor
        case .trueColor(let r, let g, let b):
            if let tc = trueColors [color] {
                return tc
            }
            let newColor = TTColor.make(red: CGFloat (r) / 255.0,
                                        green: CGFloat (g) / 255.0,
                                        blue: CGFloat (b) / 255.0,
                                        alpha: 1.0)
            
            trueColors [color] = newColor
            return newColor
        }
    }

    func nsUnderlineStyle(_ style: UnderlineStyle) -> NSUnderlineStyle {
        switch style {
        case .none:
            return []
        case .single:
            return .single
        case .double:
            return .double
        case .curly:
            return .single
        case .dotted:
            return [.single, .patternDot]
        case .dashed:
            return [.single, .patternDash]
        }
    }

    // Clears the cached state for colors and triggers a full display
    func colorsChanged ()
    {
        urlAttributes = [:]
        attributes = [:]
        #if os(macOS)
        rowRenderCache.removeAll(keepingCapacity: true)
        renderPaletteVersion &+= 1
        #if canImport(MetalKit)
        if isUsingMetalRenderer {
            metalRenderer?.invalidateRowCaches()
        }
        #endif
        #endif
        
        terminal.updateFullScreen ()
        queuePendingDisplay()
    }
    
    public func hostCurrentDirectoryUpdated (source: Terminal)
    {
        terminalDelegate?.hostCurrentDirectoryUpdate(source: self, directory: terminal.hostCurrentDirectory)
    }

    
    /// Installs the new colors as the default colors and recomputes the
    /// current and ansi palette.   This installs both the colors into the terminal
    /// engine and updates the UI accordingly.
    /// 
    /// - Parameter colors: this should be an array of 16 values that correspond to the 16 ANSI colors,
    /// if the array does not contain 16 elements, it will not do anything
    public func installColors (_ colors: [Color])
    {
        terminal.installPalette(colors: colors)
        self.colors = Array(repeating: nil, count: 256)
        self.colorsChanged()
    }
    
    public func colorChanged (source: Terminal, idx: Int?)
    {
        if let index = idx {
            colors [index] = nil
        } else {
            colors = Array(repeating: nil, count: 256)
        }
        colorsChanged ()
    }

    #if !os(macOS)
    public func synchronizedOutputChanged (source: Terminal, active: Bool)
    {
        guard !active else { TerminalViewDeadline.arm(source); return }
        updateScroller()
        updateDisplay(notifyAccessibility: true)
    }
    #endif

    public func setBackgroundColor(source: Terminal, color: Color) {
        // Can not implement this until I change the color to not be this struct
        nativeBackgroundColor = TTColor.make (color: color)
        colorsChanged()
    }
    
    public func setForegroundColor(source: Terminal, color: Color) {
        nativeForegroundColor = TTColor.make (color: color)
        colorsChanged()
    }
    
    /// Sets the color for the cursor block, and the text when it is under that cursor in block mode
    public func setCursorColor(source: Terminal, color: Color?, textColor: Color?) {
        if let setColor = color {
            caretColor = TTColor.make (color: setColor)
        } else {
            if let caretView {
                caretColor = caretView.defaultCaretColor
            }
        }
        if let setColor = textColor {
            caretTextColor = TTColor.make (color: setColor)
        } else {
            if let caretView {
                caretTextColor = caretView.defaultCaretTextColor
            }
        }
#if canImport(MetalKit) && os(macOS)
        queueMetalDisplay()
#endif
    }
    
    func getAttributedValue (_ attribute: Attribute, usingFg: TTColor, andBg: TTColor) -> [NSAttributedString.Key:Any]?
    {
        let flags = attribute.style
        var bg = andBg
        var fg = usingFg
        
        if flags.contains (.inverse) {
            swap (&bg, &fg)
        }
        
        var tf: TTFont
        let isBold = flags.contains(.bold)
        if isBold {
            if flags.contains (.italic) {
                tf = fontSet.boldItalic
            } else {
                tf = fontSet.bold
            }
        } else if flags.contains (.italic) {
            tf = fontSet.italic
        } else {
            tf = fontSet.normal
        }
        
        var nsattr: [NSAttributedString.Key:Any] = [
            .font: tf,
            .foregroundColor: fg,
            .backgroundColor: bg,
            .ligature: 0
        ]
        if flags.contains (.underline) {
            let underlineColor = attribute.underlineColor.map {
                mapColor(color: $0, isFg: true, isBold: flags.contains(.bold), useBrightColors: useBrightColors)
            } ?? fg
            let underlineVariant = attribute.underlineStyle == .none ? .single : attribute.underlineStyle
            nsattr [.underlineColor] = underlineColor
            nsattr [.underlineStyle] = nsUnderlineStyle(underlineVariant).rawValue
            nsattr [SwiftTermUnderlineStyleKey] = Int(underlineVariant.rawValue)
        }
        if flags.contains (.crossedOut) {
            nsattr [.strikethroughColor] = fg
            nsattr [.strikethroughStyle] = NSUnderlineStyle.single.rawValue
        }
        return nsattr
    }
    
    //
    // Given a vt100 attribute, return the NSAttributedString attributes used to render it
    //
    func getAttributes (_ attribute: Attribute, withUrl: Bool) -> [NSAttributedString.Key:Any]?
    {
        if let result = withUrl ? urlAttributes [attribute] : attributes [attribute] {
            return result
        }

        let flags = attribute.style
        var bg = attribute.bg
        var fg = attribute.fg

        if flags.contains (.inverse) {
            swap (&bg, &fg)

            if fg == .defaultColor {
                fg = .defaultInvertedColor
            }
            if bg == .defaultColor {
                bg = .defaultInvertedColor
            }
        }
        
        var useBoldForBrightColor: Bool = false
        // if high - bright colors are disabled in settings we will use bold font instead
        if case .ansi256(let code) = fg, code > 7, !useBrightColors {
            useBoldForBrightColor = true
        }
        var tf: TTFont
        let isBold = flags.contains(.bold)
        
        if isBold || useBoldForBrightColor {
            if flags.contains (.italic) {
                tf = fontSet.boldItalic
            } else {
                tf = fontSet.bold
            }
        } else if flags.contains (.italic) {
            tf = fontSet.italic
        } else {
            tf = fontSet.normal
        }
        
        var fgColor = mapColor (color: fg, isFg: true, isBold: isBold, useBrightColors: useBrightColors)
        let bgColor = mapColor (color: bg, isFg: false, isBold: false)
        // Apply dim/faint attribute (SGR 2)
        if flags.contains (.dim) {
            #if os(macOS)
            let dimTarget = (bg == .defaultColor && clearsDefaultBackground) ? nativeBackgroundColor : bgColor
            fgColor = fgColor.dimmedColor (towards: dimTarget)
            #else
            fgColor = fgColor.dimmedColor (towards: bgColor)
            #endif
        }
        #if os(macOS)
        let ligatureSetting = fontLigaturesEnabled ? 1 : 0
        #else
        let ligatureSetting = 0
        #endif
        var nsattr: [NSAttributedString.Key:Any] = [
            .font: tf,
            .foregroundColor: fgColor,
            .backgroundColor: bgColor,
            .ligature: ligatureSetting
        ]
        if flags.contains (.underline) {
            let underlineColor = attribute.underlineColor.map {
                mapColor(color: $0, isFg: true, isBold: isBold, useBrightColors: useBrightColors)
            } ?? fgColor
            let underlineVariant = attribute.underlineStyle == .none ? .single : attribute.underlineStyle
            nsattr [.underlineColor] = underlineColor
            nsattr [.underlineStyle] = nsUnderlineStyle(underlineVariant).rawValue
            nsattr [SwiftTermUnderlineStyleKey] = Int(underlineVariant.rawValue)
        }
        if flags.contains (.crossedOut) {
            nsattr [.strikethroughColor] = fgColor
            nsattr [.strikethroughStyle] = NSUnderlineStyle.single.rawValue
        }

        if withUrl {
            nsattr [.underlineStyle] = NSUnderlineStyle.single.rawValue
            nsattr [.underlineColor] = fgColor
            nsattr [SwiftTermUnderlineStyleKey] = Int(UnderlineStyle.dashed.rawValue)
            
            // Add to cache
            urlAttributes [attribute] = nsattr
        } else {
            // Just add to cache
            attributes [attribute] = nsattr
        }
        return nsattr
    }

    private func kittyImageFromRgba(bytes: [UInt8], width: Int, height: Int) -> TTImage? {
        let rgbColorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue)
        let data = Data(bytes)
        guard let providerRef = CGDataProvider(data: data as CFData) else {
            return nil
        }
        guard let cgimage = CGImage(width: width,
                                    height: height,
                                    bitsPerComponent: 8,
                                    bitsPerPixel: 32,
                                    bytesPerRow: width * 4,
                                    space: rgbColorSpace,
                                    bitmapInfo: bitmapInfo,
                                    provider: providerRef,
                                    decode: nil,
                                    shouldInterpolate: true,
                                    intent: .defaultIntent) else {
            return nil
        }
        return TTImage(cgImage: cgimage, size: CGSize(width: width, height: height))
    }

    private func kittyPlaceholderImage(imageId: UInt32, cache: inout [UInt32: TTImage]) -> TTImage? {
        if let cached = cache[imageId] {
            return cached
        }
        guard let kittyImage = terminal.kittyGraphicsState.imagesById[imageId] else {
            return nil
        }
        let image: TTImage?
        switch kittyImage.payload {
        case .png(let data):
            image = TTImage(data: data)
        case .rgba(let bytes, let width, let height):
            image = kittyImageFromRgba(bytes: bytes, width: width, height: height)
        }
        if let image {
            cache[imageId] = image
        }
        return image
    }

    private func kittyAspectFitRect(imageSize: CGSize, in rect: CGRect) -> CGRect {
        guard imageSize.width > 0, imageSize.height > 0, rect.width > 0, rect.height > 0 else {
            return rect
        }
        let scale = min(rect.width / imageSize.width, rect.height / imageSize.height)
        let width = imageSize.width * scale
        let height = imageSize.height * scale
        return CGRect(x: rect.origin.x + (rect.width - width) / 2,
                      y: rect.origin.y + (rect.height - height) / 2,
                      width: width,
                      height: height)
    }
    
    //
    // Helper used by buildAttributedString to construct segments.
    //
    fileprivate struct ViewLineSegmentBuilder {
        let column: Int
        let columnWidth: Int
        private var attributedString = NSMutableAttributedString()
        private var characterCount: Int = 0
        
        init(column: Int, columnWidth: Int) {
            self.column = column
            self.columnWidth = columnWidth
        }
        
        var isEmpty: Bool {
            characterCount == 0
        }
        
        mutating func append(text: String, attributes: [NSAttributedString.Key: Any]) {
            attributedString.append(NSAttributedString(string: text, attributes: attributes))
            characterCount += text.count
        }
        
        func buildIfNeeded() -> ViewLineSegment? {
            guard !isEmpty else {
                return nil
            }
            return ViewLineSegment(column: column, columnWidth: columnWidth, characterCount: characterCount, attributedString: attributedString)
        }
    }
    
    //
    // Given a line of text with attributes, returns column-aware segments that can be drawn later.
    //
    func buildAttributedString (row: Int, line: BufferLine, cols: Int) -> ViewLineInfo
    {
        var segments: [ViewLineSegment] = []
        let selectionColumns = selectedColumnsRange(row: row, cols: cols)
        let ligatureSuppressedCols = ligatureSuppressedColumnsForCursor(row: row, line: line, cols: cols)
        var col = 0
        var builder: ViewLineSegmentBuilder?
        var kittyPlaceholders: [KittyPlaceholderCell] = []
        var previousPlaceholder: KittyPlaceholderCell?
        var previousPlaceholderAttribute: Attribute?
        var blockElements: [BlockElementRenderItem] = []
        var boxDrawings: [BoxDrawingRenderItem] = []
        var proceduralGlyphs: [ProceduralRenderItem] = []
        
        // Batching state: accumulate consecutive characters with the same attributes
        var pendingText = ""
        var pendingAttrs: [NSAttributedString.Key: Any]? = nil
        var lastAttr: Attribute? = nil
        var lastHasUrl = false
        var lastIsSelected = false
        var lastSuppressLigature = false

        func flushPending() {
            if !pendingText.isEmpty, let attrs = pendingAttrs {
                builder?.append(text: pendingText, attributes: attrs)
                pendingText = ""
            }
        }

        while col < cols {
            let ch: CharData = line[col]
            let width = max(1, Int(ch.width))
            let attr = ch.attribute
            let hasUrl = shouldUnderlineLink(row: row, column: col, width: width, cell: ch)
            guard let attributes = getAttributes(attr, withUrl: hasUrl) else {
                flushPending()
                if let finished = builder?.buildIfNeeded() {
                    segments.append(finished)
                }
                builder = nil
                previousPlaceholder = nil
                previousPlaceholderAttribute = nil
                col += width
                continue
            }

            if builder == nil || builder!.columnWidth != width {
                flushPending()
                if let finished = builder?.buildIfNeeded() {
                    segments.append(finished)
                }
                builder = ViewLineSegmentBuilder(column: col, columnWidth: width)
            }

            let isSelected = isColumnSelected(selectionColumns, column: col, width: width)
            let suppressLigature = ligatureSuppressedCols?.contains(col) == true

            // Flush batch when attributes change
            if attr != lastAttr || hasUrl != lastHasUrl || isSelected != lastIsSelected || suppressLigature != lastSuppressLigature {
                flushPending()
                lastAttr = attr
                lastHasUrl = hasUrl
                lastIsSelected = isSelected
                lastSuppressLigature = suppressLigature
            }

            let currentAttributes: [NSAttributedString.Key: Any]
            if isSelected || suppressLigature {
                var mutable = attributes
                if isSelected {
                    mutable[.selectionBackgroundColor] = selectedTextBackgroundColor
                }
                if suppressLigature {
                    mutable[.ligature] = 0
                }
                currentAttributes = mutable
            } else {
                currentAttributes = attributes
            }
            pendingAttrs = currentAttributes

            let character = ch.code == 0 ? " " : terminal.getCharacter(for: ch)
            let singleScalarValue: UInt32? = (ch.code != 0 && character.unicodeScalars.count == 1)
                ? character.unicodeScalars.first?.value
                : nil

            // Renders box drawing characters independently of the font
            // U+2500...U+257F
            if customBlockGlyphs,
               let cp = singleScalarValue,
               cp >= UInt32(BoxDrawingRenderer.lowerBoundary),
               cp <= UInt32(BoxDrawingRenderer.upperBoundary) {
                flushPending()
                let fgColor = (currentAttributes[.foregroundColor] as? TTColor) ?? nativeForegroundColor
                boxDrawings.append(BoxDrawingRenderItem(column: col,
                                                        columnWidth: width,
                                                        codePoint: cp,
                                                        foregroundColor: fgColor))
                builder?.append(text: " ", attributes: currentAttributes)
                previousPlaceholder = nil
                previousPlaceholderAttribute = nil
            // Renders block elements independently of the font
            // U+2580...U+259F
            } else if customBlockGlyphs,
                      let cp = singleScalarValue,
                      (cp >= UInt32(BlockElementMapping.lowerBoundary) && cp <= UInt32(BlockElementMapping.upperBoundary)),
                      let rects = BlockElementMapping.rects(for: cp) {
                flushPending()
                let fgColor = (currentAttributes[.foregroundColor] as? TTColor) ?? nativeForegroundColor
                blockElements.append(BlockElementRenderItem(column: col,
                                                            columnWidth: width,
                                                            codePoint: cp,
                                                            rects: rects,
                                                            foregroundColor: fgColor))
                builder?.append(text: " ", attributes: currentAttributes)
                previousPlaceholder = nil
                previousPlaceholderAttribute = nil
            // Procedurally renders Powerline (U+E0A0...U+E0D7), Braille (U+2800...U+28FF),
            // Geometric Shapes (U+25A0...U+25FF), and Legacy Computing Sextants (U+1FB00...U+1FBFF)
            } else if customBlockGlyphs,
                      let cp = singleScalarValue,
                      ProceduralGlyphRenderer.supports(codePoint: cp) {
                flushPending()
                let fgColor = (currentAttributes[.foregroundColor] as? TTColor) ?? nativeForegroundColor
                proceduralGlyphs.append(ProceduralRenderItem(column: col,
                                                             columnWidth: width,
                                                             codePoint: cp,
                                                             foregroundColor: fgColor))
                builder?.append(text: " ", attributes: currentAttributes)
                previousPlaceholder = nil
                previousPlaceholderAttribute = nil
            } else if let placeholder = KittyPlaceholderDecoder.decode(character: character,
                                                                       attribute: attr,
                                                                       row: row,
                                                                       col: col,
                                                                       previous: previousPlaceholder,
                                                                       previousAttribute: previousPlaceholderAttribute) {
                flushPending()
                kittyPlaceholders.append(placeholder)
                builder?.append(text: " ", attributes: currentAttributes)
                previousPlaceholder = placeholder
                previousPlaceholderAttribute = attr
            } else if character.utf16.count != 1 || character.unicodeScalars.count != 1 {
                // Isolate multi-scalar graphemes (variation selectors, combining marks, SMP icons/emoji)
                // into their own 1-cell segment so CoreText glyph counts never shift subsequent columns.
                flushPending()
                if let finished = builder?.buildIfNeeded() {
                    segments.append(finished)
                }
                builder = nil
                let singleAttrString = NSAttributedString(string: String(character), attributes: currentAttributes)
                segments.append(ViewLineSegment(column: col, columnWidth: width, characterCount: 1, attributedString: singleAttrString, isIsolatedCell: true))
                previousPlaceholder = nil
                previousPlaceholderAttribute = nil
            } else {
                // Common path: just accumulate into the batch
                pendingText.append(character)
                previousPlaceholder = nil
                previousPlaceholderAttribute = nil
            }

            col += width
        }
        flushPending()
        
        if let finished = builder?.buildIfNeeded() {
            segments.append(finished)
        }
        
        let rowSearchSpans = search?.rowSpans(forRow: row) ?? []
        return ViewLineInfo(segments: segments,
                            images: line.images,
                            kittyPlaceholders: kittyPlaceholders,
                            blockElements: blockElements,
                            boxDrawings: boxDrawings,
                            proceduralGlyphs: proceduralGlyphs,
                            searchSpans: rowSearchSpans)
    }

    func shouldUnderlineLink(row: Int, column: Int, width: Int, cell: CharData) -> Bool
    {
        switch linkHighlightMode {
        case .always:
            return cell.hasPayload
        case .alwaysWithModifier:
            return commandActive && cell.hasPayload
        case .hover:
            guard let highlights = linkHighlightRange,
                  let highlight = highlights.first(where: { $0.row == row })
            else {
                return false
            }
            let cellRange = column..<(column + width)
            return highlight.range.overlaps(cellRange)
        case .hoverWithModifier:
            guard commandActive,
                  let highlights = linkHighlightRange,
                  let highlight = highlights.first(where: { $0.row == row })
            else {
                return false
            }
            let cellRange = column..<(column + width)
            return highlight.range.overlaps(cellRange)
        }
    }

    // The payload contains terminal data expected to be in the form:
    // "k=v:k2=v2;URL"
    func urlAndParamsFrom(payload: String) -> (String, [String:String])?
    {
        let split = payload.split(separator: ";", maxSplits: 1, omittingEmptySubsequences: false)
        if split.count > 1 {
            let pairs = split[0].split(separator: ":")
            var params: [String:String] = [:]
            for p in pairs {
                let kv = p.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
                if kv.count == 2 {
                    params[String(kv[0])] = String(kv[1])
                }
            }
            return (String(split[1]), params)
        }
        return nil
    }

    func payloadString(at position: Position) -> String?
    {
        let buffer = terminal.displayBuffer
        guard position.row >= 0 && position.row < buffer.lines.count else {
            return nil
        }
        let line = buffer.lines[position.row]
        let maxCol = max(0, min(terminal.cols - 1, line.count - 1))
        let col = max(0, min(position.col, maxCol))
        let cell = line[col]
        if let payload = cell.getPayload() as? String {
            return payload
        }
        if cell.code == 0 && col > 0 && line[col - 1].width == 2 {
            let base = line[col - 1]
            if let payload = base.getPayload() as? String {
                return payload
            }
        }
        return nil
    }

    func invalidateLinkHighlight(oldRange: [Terminal.LinkMatch.RowRange]?, newRange: [Terminal.LinkMatch.RowRange]?)
    {
        let oldRows = Set(oldRange?.map(\.row) ?? [])
        let newRows = Set(newRange?.map(\.row) ?? [])
        for row in oldRows.union(newRows) {
            invalidateLinkHighlightRow(row)
        }
    }

    func invalidateLinkHighlightRow(_ bufferRow: Int)
    {
        let displayBuffer = terminal.displayBuffer
        let screenRow = bufferRow - displayBuffer.yDisp
        guard screenRow >= 0 && screenRow < terminal.rows else {
            return
        }
        terminal.updateRange(borrowing: displayBuffer, screenRow)
    }

    func linkVisibleForClick(match: Terminal.LinkMatch, hasCommandModifier: Bool) -> Bool
    {
        switch linkHighlightMode {
        case .always:
            return match.isExplicit
        case .alwaysWithModifier:
            return match.isExplicit && hasCommandModifier
        case .hover:
            return linkHighlightRange == match.rowRanges
        case .hoverWithModifier:
            return hasCommandModifier && linkHighlightRange == match.rowRanges
        }
    }

    func linkForClick(at position: Position, hasCommandModifier: Bool) -> (link: String, params: [String:String])?
    {
        guard let match = terminal.linkMatch(at: .buffer(position), mode: .explicitAndImplicit) else {
            return nil
        }
        guard linkVisibleForClick(match: match, hasCommandModifier: hasCommandModifier) else {
            return nil
        }
        if match.isExplicit,
           let payload = payloadString(at: position),
           let (url, params) = urlAndParamsFrom(payload: payload) {
            return (url, params)
        }
        return (match.text, [:])
    }
    
    static func isLigatureOperatorScalar(_ code: Int32) -> Bool {
        switch code {
        case 0x21, 0x23, 0x24, 0x25, 0x26, 0x2A, 0x2B, 0x2D, 0x2E, 0x2F,
             0x3A, 0x3B, 0x3C, 0x3D, 0x3E, 0x3F, 0x40, 0x5C, 0x5E, 0x7C, 0x7E:
            return true
        default:
            return false
        }
    }

    @inline(__always)
    private static func isPlainNonLigatureASCII(_ code: Int32) -> Bool {
        code == 0
            || code == 0x20
            || code == 0x09
            || (code >= 0x30 && code <= 0x39)
            || (code >= 0x41 && code <= 0x5A)
            || (code >= 0x61 && code <= 0x7A)
    }

    func ligatureSuppressedColumnsForCursor(row: Int, line: BufferLine, cols: Int) -> Range<Int>? {
        #if os(macOS)
        guard fontLigaturesEnabled, !terminal.displayCursorHidden else { return nil }
        let buffer = terminal.displayBuffer
        let cursorRow = buffer.yBase + buffer.y
        guard row == cursorRow, cols > 0 else { return nil }
        let limit = min(cols, line.count)
        guard limit > 0 else { return nil }
        let cursorCol = max(0, min(buffer.x, cols - 1))
        guard cursorCol < limit else { return nil }
        let ch = line[cursorCol]
        if ch.isSimpleRune {
            if Self.isLigatureOperatorScalar(ch.code) {
                var start = cursorCol
                while start > 0 && line[start - 1].isSimpleRune && Self.isLigatureOperatorScalar(line[start - 1].code) {
                    start -= 1
                }
                var end = cursorCol + 1
                while end < limit && line[end].isSimpleRune && Self.isLigatureOperatorScalar(line[end].code) {
                    end += 1
                }
                return start..<end
            }
            if Self.isPlainNonLigatureASCII(ch.code) {
                return nil
            }
        }
        // Only suppress non-alphanumeric punctuation/symbols (e.g. `[` in `[|`, `{` in `{|`) when
        // immediately adjacent to a ligature operator so plain text never splits runs or busts caches.
        let leftIsOp = cursorCol > 0 && line[cursorCol - 1].isSimpleRune && Self.isLigatureOperatorScalar(line[cursorCol - 1].code)
        let rightIsOp = cursorCol + 1 < limit && line[cursorCol + 1].isSimpleRune && Self.isLigatureOperatorScalar(line[cursorCol + 1].code)
        if leftIsOp || rightIsOp {
            return cursorCol..<(cursorCol + 1)
        }
        return nil
        #else
        return nil
        #endif
    }

    /// Returns the selection range for the specified row, if any.
    func selectedColumnsRange(row: Int, cols: Int) -> Range<Int>? {
        guard let selection = self.selection, selection.active else {
            return nil
        }

        let startRow = selection.start.row
        let endRow = selection.end.row
        let startCol = selection.start.col
        let endCol = selection.end.col

        var selectionRange: NSRange = .empty

        // single row
        if endRow == startRow && startRow == row {
            if startCol < endCol {
                let extra = endCol == terminal.cols-1 ? 1 : 0
                selectionRange = NSRange(location: startCol, length: endCol - startCol + extra)
            } else if startCol > endCol {
                selectionRange = NSRange(location: endCol, length: startCol - endCol)
            }
        } else if endRow > startRow {
            // first row
            if startRow == row && endRow > row {
                selectionRange = NSRange(location: startCol, length: cols - startCol)
            }

            // in between
            if startRow < row && endRow > row {
                selectionRange = NSRange(location: 0, length: cols)
            }

            // last row
            if startRow < row && endRow == row {
                let extra = endCol == terminal.cols-1 ? 1 : 0
                selectionRange = NSRange(location: 0, length: endCol + extra)
            }
        } else if endRow < startRow {
            // first row
            if endRow == row && startRow > row {
                selectionRange = NSRange(location: endCol, length: cols - endCol)
            }

            // in between
            if startRow > row && endRow < row {
                selectionRange = NSRange(location: 0, length: cols)
            }

            // last row
            if endRow < row && startRow == row {
                let extra = startCol == terminal.cols-1 ? 1 : 0
                selectionRange = NSRange(location: 0, length: startCol + extra)
            }
        }

        if selectionRange == .empty || selectionRange.length == 0 {
            return nil
        }

        let lowerBound = max(0, min(selectionRange.location, cols))
        let upperBound = max(lowerBound, min(cols, selectionRange.location + selectionRange.length))
        if lowerBound == upperBound {
            return nil
        }
        return lowerBound..<upperBound
    }
    
    func isColumnSelected(_ selectionRange: Range<Int>?, column: Int, width: Int) -> Bool {
        guard let selectionRange else {
            return false
        }
        let endColumn = column + width
        return selectionRange.lowerBound < endColumn && column < selectionRange.upperBound
    }

    func drawRunAttributes(_ attributes: [NSAttributedString.Key : Any], glyphPositions positions: [CGPoint], in currentContext: CGContext) {
        currentContext.saveGState()

        let scale = backingScaleFactor()

        if attributes.keys.contains(.underlineStyle) {
            // draw underline at font.normal.underlinePosition baseline
            let underlineColor = attributes[.underlineColor] as? TTColor ?? nativeForegroundColor
            let underlinePosition = fontSet.underlinePosition ()
            let underlineThickness = max(round(scale * fontSet.underlineThickness ()) / scale, 0.5)
            let dashLength = max(underlineThickness * 2, 2)
            let dotLength = max(underlineThickness, 1)

            func resolveUnderlineStyle(_ attributes: [NSAttributedString.Key: Any]) -> UnderlineStyle {
                if let raw = attributes[SwiftTermUnderlineStyleKey] as? Int,
                   let style = UnderlineStyle(rawValue: UInt8(raw)) {
                    return style
                }
                let rawStyle = attributes[.underlineStyle] as? NSUnderlineStyle.RawValue ?? 0
                let underlineStyle = NSUnderlineStyle(rawValue: rawStyle)
                if underlineStyle.contains(.double) {
                    return .double
                }
                if underlineStyle.contains(.patternDot) {
                    return .dotted
                }
                if underlineStyle.contains(.patternDash) || underlineStyle.contains(.patternDashDot) || underlineStyle.contains(.patternDashDotDot) {
                    return .dashed
                }
                return underlineStyle.isEmpty ? .none : .single
            }

            func strokePatternedLine(from start: CGPoint, to end: CGPoint, thickness: CGFloat, style: UnderlineStyle) {
                let path = TTBezierPath()
                path.move(to: start)
                path.addLine(to: end)
                path.lineWidth = thickness
                switch style {
                case .dashed:
                    let pattern: [CGFloat] = [dashLength]
                    path.setLineDash(pattern, count: pattern.count, phase: 0)
                case .dotted:
                    let pattern: [CGFloat] = [dotLength, dotLength * 2]
                    path.lineCapStyle = .round
                    path.setLineDash(pattern, count: pattern.count, phase: 0)
                default:
                    break
                }
                path.stroke()
            }

            func strokeWavyLine(from start: CGPoint, to end: CGPoint, thickness: CGFloat) {
                let amplitude = max(thickness, 1)
                let wavelength = max(thickness * 4, 4)
                let step = max(thickness, 1)
                let path = TTBezierPath()
                path.lineWidth = thickness
                var x = start.x
                path.move(to: CGPoint(x: start.x, y: start.y))
                while x <= end.x {
                    let phase = Double((x - start.x) / wavelength * (CGFloat.pi * 2))
                    let y = start.y + amplitude * CGFloat(sin(phase))
                    path.addLine(to: CGPoint(x: x, y: y))
                    x += step
                }
                path.stroke()
            }

            let underlineStyle = resolveUnderlineStyle(attributes)

            currentContext.setShouldAntialias(false)
            currentContext.setStrokeColor(underlineColor.cgColor)

            for p in positions {
                let start = p.applying(.init(translationX: 0, y: underlinePosition))
                let end = p.applying(.init(translationX: ceil(cellDimension.width), y: underlinePosition))
                switch underlineStyle {
                case .none:
                    break
                case .double:
                    strokePatternedLine(from: start, to: end, thickness: underlineThickness, style: .single)
                    let offset = underlineThickness + 1
                    let start2 = p.applying(.init(translationX: 0, y: underlinePosition - offset))
                    let end2 = p.applying(.init(translationX: ceil(cellDimension.width), y: underlinePosition - offset))
                    strokePatternedLine(from: start2, to: end2, thickness: underlineThickness, style: .single)
                case .curly:
                    strokeWavyLine(from: start, to: end, thickness: underlineThickness)
                case .dotted, .dashed, .single:
                    strokePatternedLine(from: start, to: end, thickness: underlineThickness, style: underlineStyle)
                }
            }
        }

        if attributes.keys.contains(.strikethroughStyle) {
            let strikeStyle = NSUnderlineStyle(rawValue: attributes[.strikethroughStyle] as? NSUnderlineStyle.RawValue ?? 0)
            let strikeColor = attributes[.strikethroughColor] as? TTColor ?? nativeForegroundColor
            let font = (attributes[.font] as? TTFont) ?? fontSet.normal
            let ctFont = font as CTFont
            let strikeThickness = max(round(scale * CTFontGetUnderlineThickness(ctFont)) / scale, 0.5)
            let strikePosition = (CTFontGetXHeight(ctFont) + strikeThickness) * 0.5

            currentContext.setShouldAntialias(false)
            currentContext.setStrokeColor(strikeColor.cgColor)

            for p in positions {
                let path = TTBezierPath()
                path.move(to: p.applying(.init(translationX: 0, y: strikePosition)))
                path.addLine(to: p.applying(.init(translationX: ceil(cellDimension.width), y: strikePosition)))
                path.lineWidth = strikeThickness

                if strikeStyle.contains(.patternDash) {
                    let pattern: [CGFloat] = [2.0]
                    path.setLineDash(pattern, count: pattern.count, phase: 0)
                }
                path.stroke()

                if strikeStyle.contains(.double) {
                    let path2 = TTBezierPath()
                    let offset = strikeThickness + 1
                    path2.move(to: p.applying(.init(translationX: 0, y: strikePosition - offset)))
                    path2.addLine(to: p.applying(.init(translationX: ceil(cellDimension.width), y: strikePosition - offset)))
                    path2.lineWidth = strikeThickness
                    if strikeStyle.contains(.patternDash) {
                        let pattern: [CGFloat] = [2.0]
                        path2.setLineDash(pattern, count: pattern.count, phase: 0)
                    }
                    path2.stroke()
                }
            }
        }
        currentContext.restoreGState()
    }

    private func alignToPixel(_ value: CGFloat, scale: CGFloat, rule: FloatingPointRoundingRule) -> CGFloat {
        guard scale > 0 else {
            return value
        }
        return (value * scale).rounded(rule) / scale
    }

    private func pixelAlignedRect(_ rect: CGRect, scale: CGFloat) -> CGRect {
        let minX = alignToPixel(rect.minX, scale: scale, rule: .down)
        let maxX = alignToPixel(rect.maxX, scale: scale, rule: .up)
        let minY = alignToPixel(rect.minY, scale: scale, rule: .down)
        let maxY = alignToPixel(rect.maxY, scale: scale, rule: .up)
        return CGRect(x: minX,
                      y: minY,
                      width: max(0, maxX - minX),
                      height: max(0, maxY - minY))
    }

    func searchHighlightColors() -> (inactiveFill: TTColor, activeFill: TTColor, activeBorder: TTColor) {
        #if os(macOS)
        let srgb = nativeBackgroundColor.usingColorSpace(.sRGB) ?? nativeBackgroundColor
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 1
        srgb.getRed(&r, green: &g, blue: &b, alpha: &a)
        let isDarkSurface = (0.2126 * r + 0.7152 * g + 0.0722 * b) < 0.5
        if isDarkSurface {
            return (
                inactiveFill: NSColor(srgbRed: 0.96, green: 0.76, blue: 0.18, alpha: 0.25),
                activeFill: NSColor(srgbRed: 1.00, green: 0.65, blue: 0.10, alpha: 0.52),
                activeBorder: NSColor(srgbRed: 1.00, green: 0.84, blue: 0.30, alpha: 0.96)
            )
        } else {
            return (
                inactiveFill: NSColor(srgbRed: 0.95, green: 0.72, blue: 0.10, alpha: 0.30),
                activeFill: NSColor(srgbRed: 0.98, green: 0.60, blue: 0.06, alpha: 0.46),
                activeBorder: NSColor(srgbRed: 0.82, green: 0.42, blue: 0.02, alpha: 0.92)
            )
        }
        #else
        return (
            inactiveFill: TTColor(red: 0.96, green: 0.76, blue: 0.18, alpha: 0.26),
            activeFill: TTColor(red: 1.00, green: 0.65, blue: 0.10, alpha: 0.50),
            activeBorder: TTColor(red: 1.00, green: 0.84, blue: 0.30, alpha: 0.95)
        )
        #endif
    }

    private func drawSearchHighlights(
        _ spans: [RowSearchHighlightSpan],
        lineOrigin: CGPoint,
        cellWidth: CGFloat,
        cellHeight: CGFloat,
        in context: CGContext
    ) {
        guard !spans.isEmpty else { return }
        let palette = searchHighlightColors()
        let cornerRadius = min(3.0, cellHeight * 0.2)
        context.saveGState()
        context.setAllowsAntialiasing(true)
        context.setShouldAntialias(true)
        for span in spans {
            let x = lineOrigin.x + CGFloat(span.columnRange.lowerBound) * cellWidth
            let w = CGFloat(span.columnRange.count) * cellWidth
            guard w > 0 else { continue }
            let rect = CGRect(x: x, y: lineOrigin.y + 0.5, width: w, height: max(1, cellHeight - 1.0))
            let path = CGPath(roundedRect: rect, cornerWidth: cornerRadius, cornerHeight: cornerRadius, transform: nil)
            if span.isActive {
                context.setFillColor(palette.activeFill.cgColor)
                context.addPath(path)
                context.fillPath()
                context.setStrokeColor(palette.activeBorder.cgColor)
                context.setLineWidth(1.5)
                context.addPath(path)
                context.strokePath()
            } else {
                context.setFillColor(palette.inactiveFill.cgColor)
                context.addPath(path)
                context.fillPath()
            }
        }
        context.restoreGState()
    }

    private func snappedCellGeometry(
        column: Int,
        columnWidth: Int,
        lineOrigin: CGPoint,
        scale: CGFloat
    ) -> (origin: CGPoint, size: CGSize, widthPx: Int, heightPx: Int) {
        let safeScale = max(1, scale)
        let pxX0 = Int(round((lineOrigin.x + CGFloat(column) * cellDimension.width) * safeScale))
        let pxX1 = Int(round((lineOrigin.x + CGFloat(column + columnWidth) * cellDimension.width) * safeScale))
        let pxY0 = Int(round(lineOrigin.y * safeScale))
        let pxY1 = Int(round((lineOrigin.y + cellDimension.height) * safeScale))
        let widthPx = max(1, pxX1 - pxX0)
        let heightPx = max(1, pxY1 - pxY0)
        return (
            origin: CGPoint(x: CGFloat(pxX0) / safeScale, y: CGFloat(pxY0) / safeScale),
            size: CGSize(width: CGFloat(widthPx) / safeScale, height: CGFloat(heightPx) / safeScale),
            widthPx: widthPx,
            heightPx: heightPx
        )
    }

    private func drawBlockElements(_ elements: [BlockElementRenderItem], lineOrigin: CGPoint, in context: CGContext) {
        guard !elements.isEmpty else {
            return
        }
        context.saveGState()
        context.setShouldAntialias(false)
        context.setAllowsAntialiasing(false)

        let scale = max(1, backingScaleFactor())

        for element in elements {
            let geom = snappedCellGeometry(
                column: element.column,
                columnWidth: element.columnWidth,
                lineOrigin: lineOrigin,
                scale: scale
            )
            let baseAlpha = element.foregroundColor.cgColor.alpha

            for rect in element.rects {
                let rx0 = ProceduralGlyphRenderer.gridEdgePx(Int(rect.x0), divisions: 8, totalPx: geom.widthPx)
                let rx1 = ProceduralGlyphRenderer.gridEdgePx(Int(rect.x1), divisions: 8, totalPx: geom.widthPx)
                let ry0 = ProceduralGlyphRenderer.gridEdgePx(Int(rect.y0), divisions: 8, totalPx: geom.heightPx)
                let ry1 = ProceduralGlyphRenderer.gridEdgePx(Int(rect.y1), divisions: 8, totalPx: geom.heightPx)
                guard rx1 > rx0, ry1 > ry0 else { continue }
                let drawRect = CGRect(
                    x: geom.origin.x + CGFloat(rx0) / scale,
                    y: geom.origin.y + geom.size.height - CGFloat(ry1) / scale,
                    width: CGFloat(rx1 - rx0) / scale,
                    height: CGFloat(ry1 - ry0) / scale
                )
                let resolvedAlpha = max(0, min(1, baseAlpha * rect.alpha.rawValue))
                let fillColor = element.foregroundColor.withAlphaComponent(resolvedAlpha)
                context.setFillColor(fillColor.cgColor)
                context.fill(drawRect)
            }
        }
        context.restoreGState()
    }

    private func drawBoxDrawings(_ items: [BoxDrawingRenderItem], lineOrigin: CGPoint, in context: CGContext) {
        guard !items.isEmpty else {
            return
        }
        context.saveGState()
        context.setShouldAntialias(false)
        context.setAllowsAntialiasing(false)

        let scale = max(1, backingScaleFactor())
        let boxThicknessScale: CGFloat = 1.35
        let minThicknessPx = max(1, Int(round(scale)))
        let baseThicknessPx = max(minThicknessPx,
                                  Int(round(scale * fontSet.underlineThickness() * boxThicknessScale)))

        for item in items {
            let geom = snappedCellGeometry(
                column: item.column,
                columnWidth: item.columnWidth,
                lineOrigin: lineOrigin,
                scale: scale
            )
            let resolvedAlpha = max(0, min(1, item.foregroundColor.cgColor.alpha))
            let color = item.foregroundColor.withAlphaComponent(resolvedAlpha)
            BoxDrawingRenderer.draw(codePoint: item.codePoint,
                                    in: context,
                                    cellOrigin: geom.origin,
                                    cellSize: geom.size,
                                    scale: scale,
                                    color: color,
                                    baseThicknessPx: baseThicknessPx)
        }

        context.restoreGState()
    }

    private func drawProceduralGlyphs(_ items: [ProceduralRenderItem], lineOrigin: CGPoint, in context: CGContext) {
        guard !items.isEmpty else {
            return
        }
        context.saveGState()
        let scale = max(1, backingScaleFactor())
        let minThicknessPx = max(1, Int(round(scale)))
        let baseThicknessPx = max(minThicknessPx, Int(round(scale * fontSet.underlineThickness() * 1.35)))

        for item in items {
            let geom = snappedCellGeometry(
                column: item.column,
                columnWidth: item.columnWidth,
                lineOrigin: lineOrigin,
                scale: scale
            )
            let resolvedAlpha = max(0, min(1, item.foregroundColor.cgColor.alpha))
            let color = item.foregroundColor.withAlphaComponent(resolvedAlpha)
            ProceduralGlyphRenderer.draw(
                codePoint: item.codePoint,
                in: context,
                cellOrigin: geom.origin,
                cellSize: geom.size,
                scale: scale,
                color: color,
                baseThicknessPx: baseThicknessPx
            )
        }
        context.restoreGState()
    }

    
    #if os(macOS)
    func captureCommittedViewport(dirtyRowStart: Int? = nil, dirtyRowEnd: Int? = nil) {
        #if canImport(MetalKit)
        // `committedViewport` is only consulted by CoreGraphics `drawTerminalContents`; skip
        // deep `BufferLine(snapshotOf:)` copies while Metal rendering is active.
        if isUsingMetalRenderer || metalView != nil {
            return
        }
        #endif
        guard let terminal else { return }
        let displayBuffer = terminal.displayBuffer
        let startRow = max(0, displayBuffer.yDisp)
        let endRow = max(startRow, min(displayBuffer.lines.count, startRow + displayBuffer.rows))
        let count = endRow - startRow

        // Fast path: incremental dirty-row update when viewport scroll/geometry didn't move.
        if let dirtyRowStart, let dirtyRowEnd,
           displayBuffer.yDisp == displayBuffer.yBase,
           let prev = committedViewport,
           prev.yDisp == startRow,
           prev.yBase == displayBuffer.yBase,
           prev.linesTop == displayBuffer.linesTop,
           prev.cols == displayBuffer.cols,
           prev.rows == displayBuffer.rows,
           prev.totalLines == displayBuffer.lines.count,
           prev.lines.count == count,
           dirtyRowStart >= 0,
           dirtyRowEnd >= dirtyRowStart,
           dirtyRowEnd < count {
            var snapshotLines = prev.lines
            for localIdx in dirtyRowStart...dirtyRowEnd {
                let srcLine = displayBuffer.lines[startRow + localIdx]
                let prevLine = snapshotLines[localIdx]
                if prevLine.cacheIdentity != srcLine.cacheIdentity || prevLine.renderVersion != srcLine.renderVersion {
                    snapshotLines[localIdx] = BufferLine(snapshotOf: srcLine)
                }
            }
            committedViewport = CommittedViewportSnapshot(
                lines: snapshotLines,
                yDisp: startRow,
                yBase: displayBuffer.yBase,
                linesTop: displayBuffer.linesTop,
                cols: displayBuffer.cols,
                rows: displayBuffer.rows,
                totalLines: displayBuffer.lines.count
            )
            return
        }

        var snapshotLines: [BufferLine] = []
        snapshotLines.reserveCapacity(count)

        if let prev = committedViewport, prev.cols == displayBuffer.cols, !prev.lines.isEmpty {
            let prevLines = prev.lines
            let prevCount = prevLines.count
            let prevYDisp = prev.yDisp
            var prevByIdentity: [UInt64: BufferLine]? = nil

            for idx in startRow..<endRow {
                let srcLine = displayBuffer.lines[idx]
                let srcId = srcLine.cacheIdentity
                let srcVer = srcLine.renderVersion

                let shiftedIdx = idx - prevYDisp
                if shiftedIdx >= 0 && shiftedIdx < prevCount {
                    let candidate = prevLines[shiftedIdx]
                    if candidate.cacheIdentity == srcId {
                        if candidate.renderVersion == srcVer {
                            snapshotLines.append(candidate)
                        } else {
                            snapshotLines.append(BufferLine(snapshotOf: srcLine))
                        }
                        continue
                    }
                }

                let localIdx = idx - startRow
                if localIdx != shiftedIdx && localIdx >= 0 && localIdx < prevCount {
                    let candidate = prevLines[localIdx]
                    if candidate.cacheIdentity == srcId {
                        if candidate.renderVersion == srcVer {
                            snapshotLines.append(candidate)
                        } else {
                            snapshotLines.append(BufferLine(snapshotOf: srcLine))
                        }
                        continue
                    }
                }

                if prevByIdentity == nil {
                    var map = [UInt64: BufferLine](minimumCapacity: prevCount)
                    for prevLine in prevLines {
                        map[prevLine.cacheIdentity] = prevLine
                    }
                    prevByIdentity = map
                }

                if let matched = prevByIdentity?[srcId], matched.renderVersion == srcVer {
                    snapshotLines.append(matched)
                } else {
                    snapshotLines.append(BufferLine(snapshotOf: srcLine))
                }
            }
        } else {
            for idx in startRow..<endRow {
                snapshotLines.append(BufferLine(snapshotOf: displayBuffer.lines[idx]))
            }
        }

        committedViewport = CommittedViewportSnapshot(
            lines: snapshotLines,
            yDisp: startRow,
            yBase: displayBuffer.yBase,
            linesTop: displayBuffer.linesTop,
            cols: displayBuffer.cols,
            rows: displayBuffer.rows,
            totalLines: displayBuffer.lines.count
        )
    }

    private func pruneRowRenderCacheIfNeeded() {
        let maxEntries = 1024
        guard rowRenderCache.count >= maxEntries else { return }
        var minTick = UInt64.max
        var maxTick: UInt64 = 0
        for entry in rowRenderCache.values {
            let tick = entry.lastUsedTick
            if tick < minTick { minTick = tick }
            if tick > maxTick { maxTick = tick }
        }
        let cutoff = minTick + ((maxTick &- minTick) / 2)
        var staleKeys: [UInt64] = []
        staleKeys.reserveCapacity(maxEntries / 2)
        for (key, entry) in rowRenderCache where entry.lastUsedTick <= cutoff {
            staleKeys.append(key)
        }
        if staleKeys.isEmpty || staleKeys.count >= rowRenderCache.count {
            rowRenderCache.removeAll(keepingCapacity: true)
            return
        }
        for key in staleKeys {
            rowRenderCache.removeValue(forKey: key)
        }
    }

    private func cachedOrBuildRowRenderEntry(row: Int, line: BufferLine, cols: Int) -> CachedRowRenderEntry {
        rowRenderCacheTick &+= 1
        let currentTick = rowRenderCacheTick
        let lineID = line.cacheIdentity
        let selectionCols = selectedColumnsRange(row: row, cols: cols)
        let cmdRelevant = (linkHighlightMode == .alwaysWithModifier) ? commandActive : false
        let hoveredLinkCols: Range<Int>?
        switch linkHighlightMode {
        case .hover:
            hoveredLinkCols = linkHighlightRange?.first(where: { $0.row == row })?.range
        case .hoverWithModifier:
            hoveredLinkCols = commandActive ? linkHighlightRange?.first(where: { $0.row == row })?.range : nil
        case .always, .alwaysWithModifier:
            hoveredLinkCols = nil
        }

        let key = RowRenderCacheKey(
            lineID: lineID,
            renderVersion: line.renderVersion,
            renderMode: line.renderMode,
            cols: cols,
            selectionColumns: selectionCols,
            searchSpans: search?.rowSpans(forRow: row) ?? [],
            ligatureSuppressedColumns: ligatureSuppressedColumnsForCursor(row: row, line: line, cols: cols),
            fontLigaturesEnabled: fontLigaturesEnabled,
            linkHighlightMode: linkHighlightMode,
            commandModifierRelevant: cmdRelevant,
            hoveredLinkColumns: hoveredLinkCols,
            customBlockGlyphs: customBlockGlyphs
        )

        if let existing = rowRenderCache[lineID],
           existing.key == key,
           (existing.lineInfo.kittyPlaceholders.isEmpty || existing.builtAtRow == row) {
            existing.lastUsedTick = currentTick
            return existing
        }

        let builtInfo = buildAttributedString(row: row, line: line, cols: cols)
        let fallbackFont = fontSet.normal
        let defaultFgColor = nativeForegroundColor.cgColor
        var anyBackgroundFill = false
        let shapedSegments: [CachedPreparedSegment] = builtInfo.segments.compactMap { segment in
            guard segment.attributedString.length > 0 else { return nil }
            let ctLine = CTLineCreateWithAttributedString(segment.attributedString)
            guard let ctRuns = CTLineGetGlyphRuns(ctLine) as? [CTRun], !ctRuns.isEmpty else { return nil }
            let isIsolated = segment.isIsolatedCell
            let segCol = segment.column
            let segColWidth = segment.columnWidth
            let cachedRuns: [CachedPreparedRun] = ctRuns.compactMap { run in
                let count = CTRunGetGlyphCount(run)
                guard count > 0 else { return nil }
                let attrs = CTRunGetAttributes(run) as? [NSAttributedString.Key: Any] ?? [:]
                let runFont = (attrs[.font] as? TTFont) ?? fallbackFont
                let glyphs = [CGGlyph](unsafeUninitializedCapacity: count) { bufferPointer, initializedCount in
                    CTRunGetGlyphs(run, CFRange(), bufferPointer.baseAddress!)
                    initializedCount = count
                }
                var ctPositions = [CGPoint](repeating: .zero, count: count)
                CTRunGetPositions(run, CFRange(), &ctPositions)

                // Derive exact cell column mapping from CoreText UTF-16 string indices/range.
                // Every non-isolated character in `segment` is guaranteed single-UTF16-unit, so
                // string indices remain exact even if a font splits/merges glyphs or reorders BiDi runs.
                let colStart: Int
                let colSpan: Int
                let glyphCols: [Int]
                if isIsolated {
                    colStart = segCol
                    colSpan = segColWidth
                    glyphCols = []
                } else {
                    let strRange = CTRunGetStringRange(run)
                    colStart = segCol + max(0, strRange.location) * segColWidth
                    colSpan = max(0, strRange.length) * segColWidth
                    var strIndices = [CFIndex](repeating: 0, count: count)
                    CTRunGetStringIndices(run, CFRange(), &strIndices)
                    glyphCols = strIndices.map { segCol + max(0, $0) * segColWidth }
                }

                let fgColor = (attrs[.foregroundColor] as? TTColor)?.cgColor ?? defaultFgColor
                let rawBgColor = attrs[.backgroundColor] as? TTColor
                let bgColor: CGColor? = if clearsDefaultBackground {
                    (rawBgColor != nil && rawBgColor!.cgColor.alpha > 0) ? rawBgColor!.cgColor : nil
                } else if rawBgColor === nativeBackgroundColor {
                    // `draw(_:)` already paints `dirtyRect` with `nativeBackgroundColor`,
                    // so default-background cells do not need redundant per-run fills.
                    nil
                } else {
                    rawBgColor?.cgColor
                }
                let rawSelBg = (attrs[.selectionBackgroundColor] as? TTColor)?.cgColor
                let selBgColor: CGColor? = (rawSelBg != nil && rawSelBg!.alpha > 0) ? rawSelBg : nil
                if bgColor != nil || selBgColor != nil {
                    anyBackgroundFill = true
                }
                let hasDecorations = attrs.keys.contains(.underlineStyle) || attrs.keys.contains(.strikethroughStyle)

                return CachedPreparedRun(
                    glyphCount: count,
                    attributes: hasDecorations ? attrs : [:],
                    font: runFont,
                    glyphs: glyphs,
                    coreTextPositions: ctPositions,
                    columnStart: colStart,
                    columnSpan: colSpan,
                    glyphColumns: glyphCols,
                    foregroundColor: fgColor,
                    backgroundColor: bgColor,
                    selectionBackgroundColor: selBgColor,
                    hasDecorations: hasDecorations
                )
            }
            guard !cachedRuns.isEmpty else { return nil }
            return CachedPreparedSegment(segment: segment, runs: cachedRuns)
        }

        let entry = CachedRowRenderEntry(
            key: key,
            builtAtRow: row,
            lineInfo: builtInfo,
            preparedSegments: shapedSegments,
            hasBackgroundFills: anyBackgroundFill,
            lastUsedTick: currentTick
        )
        pruneRowRenderCacheIfNeeded()
        rowRenderCache[lineID] = entry
        return entry
    }
    #endif

    func drawTerminalContents (dirtyRect: TTRect, context: CGContext, bufferOffset: Int)
    {
        guard cellDimension != nil, cellDimension.height > 0, !dirtyRect.isNull, !dirtyRect.isEmpty else {
            return
        }
        // `CGContext.saveGState()` does not preserve `textMatrix`; ensure prior CTLineDraw calls
        // (such as IME marked-text overlays) can never shift CTFontDrawGlyphs positions.
        context.textMatrix = .identity

        let lineDescent = CTFontGetDescent(fontSet.normal)
        let lineLeading = CTFontGetLeading(fontSet.normal)
        let yOffset = ceil(lineDescent+lineLeading)
        let displayBuffer = terminal.displayBuffer

        #if os(macOS)
        let activeCommitted: CommittedViewportSnapshot?
        if displayScheduler.shouldHoldCommittedViewport(terminal: terminal, subRowPixelOffset: subRowPixelOffset),
           let snap = committedViewport,
           snap.yDisp == bufferOffset,
           snap.linesTop == displayBuffer.linesTop,
           bufferOffset + displayBuffer.rows > displayBuffer.yBase,
           snap.cols == displayBuffer.cols,
           snap.rows == displayBuffer.rows {
            activeCommitted = snap
        } else {
            activeCommitted = nil
        }
        let effectiveBufferOffset = activeCommitted?.yDisp ?? bufferOffset
        let effectiveCols = activeCommitted?.cols ?? displayBuffer.cols
        let effectiveRows = activeCommitted?.rows ?? displayBuffer.rows
        let effectiveTotalLines = activeCommitted?.totalLines ?? displayBuffer.lines.count
        let subRowOffset: CGFloat = terminal.isDisplayBufferAlternate ? 0 : subRowPixelOffset
        #else
        let effectiveBufferOffset = bufferOffset
        let effectiveCols = displayBuffer.cols
        let effectiveRows = displayBuffer.rows
        let effectiveTotalLines = displayBuffer.lines.count
        let subRowOffset: CGFloat = 0
        #endif

        func calcLineOffset (forRow: Int) -> CGFloat {
            cellDimension.height * CGFloat (forRow - effectiveBufferOffset + 1) - subRowOffset
        }
        // draw lines
        #if os(iOS) || os(visionOS)
        // On iOS, use contentOffset.y to determine the first visible row rather than
        // dirtyRect.minY. UIKit coalesces dirty rects across scroll and data updates and
        // can deliver a rect with minY=0 even when the scroll position (contentOffset.y)
        // is non-zero. This causes SwiftTerm to draw scrollback-buffer rows at viewport
        // positions, producing garbled output. contentOffset.y is always correct because
        // the scroll view is kept in sync with yDisp (contentOffset.y == yDisp * cellHeight).
        let cellHeight = cellDimension.height
        let firstRow = Int(contentOffset.y / cellHeight)
        let lastRow = firstRow + Int(ceil(bounds.height / cellHeight))
        #else
        // On Mac, include ±1 neighboring row inside the active viewport so cross-row CJK/NerdFont
        // ascenders & descenders redraw cleanly within partial dirtyRects, while strictly clamping
        // to the visible viewport `[effectiveBufferOffset, effectiveBufferOffset + effectiveRows + extraSubRow)`
        // so scrolled-up history never draws half-clipped out-of-viewport rows at the top/bottom edges.
        let cellHeight = cellDimension.height
        let boundsHeight = bounds.height
        let extraSubRow = subRowOffset > 0.01 ? 1 : 0
        let viewportStart = max(0, effectiveBufferOffset)
        let viewportEnd = min(max(0, effectiveTotalLines - 1), effectiveBufferOffset + max(1, effectiveRows) - 1 + extraSubRow)
        let firstRow = max(viewportStart, effectiveBufferOffset + Int(floor((boundsHeight - dirtyRect.maxY + subRowOffset) / cellHeight)) - 1)
        let lastRow = min(viewportEnd, effectiveBufferOffset + Int(ceil((boundsHeight - dirtyRect.minY + subRowOffset) / cellHeight)) + 1)
        #endif

        let isAltBuffer = terminal.isDisplayBufferAlternate
        var virtualPlacementsByImageId: [UInt32: [KittyPlacementRecord]] = [:]
        if !terminal.kittyGraphicsState.placementsByKey.isEmpty {
            for record in terminal.kittyGraphicsState.placementsByKey.values where record.isVirtual && record.isAlternateBuffer == isAltBuffer {
                virtualPlacementsByImageId[record.imageId, default: []].append(record)
            }
        }
        var placeholderImageCache: [UInt32: TTImage] = [:]
        var scratchPositions: [CGPoint] = []
        scratchPositions.reserveCapacity(max(64, effectiveCols))

        if effectiveTotalLines > 0 && firstRow <= lastRow {
        for row in firstRow...lastRow {
            if row < 0 || row >= effectiveTotalLines {
                continue
            }
            #if os(macOS)
            let line: BufferLine
            if let snap = activeCommitted {
                let localIdx = row - snap.yDisp
                guard localIdx >= 0 && localIdx < snap.lines.count else {
                    continue
                }
                line = snap.lines[localIdx]
            } else {
                guard row < displayBuffer.lines.count else {
                    continue
                }
                line = displayBuffer.lines[row]
            }
            #else
            let line = displayBuffer.lines[row]
            #endif
            let renderMode = line.renderMode
            let lineOffset = calcLineOffset(forRow: row)
            #if os(macOS)
            let lineOrigin = CGPoint(x: 0, y: boundsHeight - lineOffset)
            let overhangBand = CGRect(
                x: 0,
                y: lineOrigin.y - cellHeight * 0.5,
                width: bounds.width,
                height: cellHeight * 2.0
            )
            if !overhangBand.intersects(dirtyRect) {
                continue
            }
            #else
            let lineOrigin = CGPoint(x: 0, y: frame.height - lineOffset)
            #endif
            
            switch renderMode {
            case .single:
                break
            case .doubledDown:
                context.saveGState()
                let pivot = lineOrigin.y
                #if os(macOS)
                let lineWidth = bounds.width
                #else
                let lineWidth = dirtyRect.width
                #endif
                let lineRect = CGRect (origin: CGPoint (x: 0, y: lineOrigin.y), size: CGSize (width: lineWidth, height: cellDimension.height))
                context.clip(to: [lineRect])

                context.translateBy(x: 0, y: pivot)
                context.scaleBy (x: 2, y: 2)
                context.translateBy(x: 0, y: -pivot)

            case .doubledTop:
                context.saveGState()
                let pivot = lineOrigin.y + cellDimension.height
                #if os(macOS)
                let lineWidth = bounds.width
                #else
                let lineWidth = dirtyRect.width
                #endif
                let lineRect = CGRect (origin: CGPoint (x: 0, y: lineOrigin.y), size: CGSize (width: lineWidth, height: cellDimension.height))

                context.clip(to: [lineRect])

                context.translateBy(x: 0, y: pivot)
                context.scaleBy (x: 2, y: 2)
                context.translateBy(x: 0, y: -pivot)
                
            case .doubleWidth:
                context.saveGState()
                context.scaleBy (x: 2, y: 1)
            }
            let rowEntry = cachedOrBuildRowRenderEntry(row: row, line: line, cols: effectiveCols)
            let lineInfo = rowEntry.lineInfo
            let rowBase = lineOrigin.y + cellDimension.height
            var underTextImages: [AppleImage] = []
            var overTextKittyImages: [AppleImage] = []
            var otherImages: [AppleImage] = []
            if let images = lineInfo.images {
                for basicImage in images {
                    guard let image = basicImage as? AppleImage else {
                        continue
                    }
                    if image.kittyIsKitty {
                        if image.kittyZIndex < 0 {
                            underTextImages.append(image)
                        } else {
                            overTextKittyImages.append(image)
                        }
                    } else {
                        otherImages.append(image)
                    }
                }
                let sortKitty: (AppleImage, AppleImage) -> Bool = { lhs, rhs in
                    if lhs.kittyZIndex != rhs.kittyZIndex {
                        return lhs.kittyZIndex < rhs.kittyZIndex
                    }
                    let leftId = lhs.kittyImageId ?? 0
                    let rightId = rhs.kittyImageId ?? 0
                    return leftId < rightId
                }
                underTextImages.sort(by: sortKitty)
                overTextKittyImages.sort(by: sortKitty)
            }

            let preparedSegments = rowEntry.preparedSegments
            let cellWidth = cellDimension.width

            // Background fill loop — skipped entirely for rows with transparent default backgrounds.
            if rowEntry.hasBackgroundFills {
                context.saveGState()
                context.setShouldAntialias(false)
                context.setLineCap(.square)
                context.setLineWidth(0)
                var lastBgFill: CGColor? = nil

                for prepared in preparedSegments {
                    let isSingleCellSegment = prepared.segment.isIsolatedCell
                    var drewSingleCellBackground = false
                    for run in prepared.runs {
                        if run.glyphCount == 0 {
                            continue
                        }
                        if isSingleCellSegment && drewSingleCellBackground {
                            continue
                        }
                        let startColumn = run.columnStart
                        let columnSpan = run.columnSpan
                        if columnSpan > 0 && (run.backgroundColor != nil || run.selectionBackgroundColor != nil) {
                            let endColumn = startColumn + columnSpan
                            var rect = CGRect(
                                x: lineOrigin.x + (CGFloat(startColumn) * cellWidth),
                                y: lineOrigin.y,
                                width: CGFloat(columnSpan) * cellWidth,
                                height: cellHeight)

                            if endColumn >= effectiveCols {
                                #if os(macOS)
                                rect.size.width = bounds.width - rect.origin.x
                                #else
                                rect.size.width = frame.width - rect.origin.x
                                #endif
                            }

                            if let cellBg = run.backgroundColor {
                                if lastBgFill !== cellBg {
                                    context.setFillColor(cellBg)
                                    lastBgFill = cellBg
                                }
                                context.fill(rect)
                            }
                            if let selBg = run.selectionBackgroundColor {
                                if lastBgFill !== selBg {
                                    context.setFillColor(selBg)
                                    lastBgFill = selBg
                                }
                                context.fill(rect)
                            }
                        }
                        drewSingleCellBackground = true
                    }
                }

                context.restoreGState()
            }

            if !lineInfo.searchSpans.isEmpty {
                drawSearchHighlights(
                    lineInfo.searchSpans,
                    lineOrigin: lineOrigin,
                    cellWidth: cellWidth,
                    cellHeight: cellHeight,
                    in: context
                )
            }

            if !underTextImages.isEmpty {
                let offsetScale = getImageScale()
                for image in underTextImages {
                    let col = image.col
                    let offsetX = CGFloat(image.kittyPixelOffsetX) / offsetScale
                    let offsetY = CGFloat(image.kittyPixelOffsetY) / offsetScale
                    let rect = CGRect(x: CGFloat (col)*cellWidth + offsetX,
                                      y: rowBase - CGFloat (image.pixelHeight) + offsetY,
                                      width: CGFloat (image.pixelWidth),
                                      height: CGFloat (image.pixelHeight))
                    image.image.draw (in: rect)
                }
            }

            if !lineInfo.boxDrawings.isEmpty {
                drawBoxDrawings(lineInfo.boxDrawings, lineOrigin: lineOrigin, in: context)
            }

            if !lineInfo.blockElements.isEmpty {
                drawBlockElements(lineInfo.blockElements, lineOrigin: lineOrigin, in: context)
            }

            if !lineInfo.proceduralGlyphs.isEmpty {
                drawProceduralGlyphs(lineInfo.proceduralGlyphs, lineOrigin: lineOrigin, in: context)
            }

            context.setShouldAntialias(true)
            context.setAllowsAntialiasing(true)
            #if os(macOS)
            context.setShouldSmoothFonts(true)
            context.setAllowsFontSmoothing(true)
            #endif

            // Glyph drawing loop — uses precomputed CoreText string-index columns and a single reused position buffer.
            var lastFgColor: CGColor? = nil
            let baselineY = lineOrigin.y + yOffset
            for prepared in preparedSegments {
                let isSingleCellSegment = prepared.segment.isIsolatedCell
                let segOriginX = lineOrigin.x + CGFloat(prepared.segment.column) * cellWidth
                for run in prepared.runs {
                    let runGlyphsCount = run.glyphCount
                    if runGlyphsCount == 0 {
                        continue
                    }

                    scratchPositions.removeAll(keepingCapacity: true)
                    let coreTextPositions = run.coreTextPositions
                    if isSingleCellSegment {
                        for i in 0..<runGlyphsCount {
                            let ctPos = coreTextPositions[i]
                            scratchPositions.append(CGPoint(
                                x: segOriginX + (i == 0 ? 0 : ctPos.x),
                                y: baselineY + ctPos.y))
                        }
                    } else {
                        let glyphCols = run.glyphColumns
                        for i in 0..<runGlyphsCount {
                            scratchPositions.append(CGPoint(
                                x: lineOrigin.x + CGFloat(glyphCols[i]) * cellWidth,
                                y: baselineY + coreTextPositions[i].y))
                        }
                    }

                    let fgColor = run.foregroundColor
                    if lastFgColor !== fgColor {
                        context.setFillColor(fgColor)
                        lastFgColor = fgColor
                    }

                    CTFontDrawGlyphs(run.font, run.glyphs, &scratchPositions, runGlyphsCount, context)

                    if run.hasDecorations {
                        drawRunAttributes(run.attributes, glyphPositions: scratchPositions, in: context)
                        lastFgColor = nil
                    }
                }
            }

            if !lineInfo.kittyPlaceholders.isEmpty {
                for placeholder in lineInfo.kittyPlaceholders {
                    guard let records = virtualPlacementsByImageId[placeholder.imageId] else {
                        continue
                    }
                    guard let record = records.first(where: { record in
                        if placeholder.placementId != 0 && record.placementId != placeholder.placementId {
                            return false
                        }
                        return record.cols > placeholder.placeholderCol &&
                            record.rows > placeholder.placeholderRow &&
                            record.cols > 0 &&
                            record.rows > 0
                    }) else {
                        continue
                    }
                    guard let image = kittyPlaceholderImage(imageId: placeholder.imageId, cache: &placeholderImageCache) else {
                        continue
                    }

                    let offsetScale = getImageScale()
                    let offsetX = CGFloat(record.pixelOffsetX) / offsetScale
                    let offsetY = CGFloat(record.pixelOffsetY) / offsetScale
                    let placementOriginX = lineOrigin.x + CGFloat(placeholder.col - placeholder.placeholderCol) * cellDimension.width + offsetX
                    let placementTopY = lineOrigin.y + CGFloat(placeholder.placeholderRow) * cellDimension.height
                    let placementOriginY = placementTopY - CGFloat(record.rows - 1) * cellDimension.height + offsetY
                    let placementRect = CGRect(x: placementOriginX,
                                               y: placementOriginY,
                                               width: CGFloat(record.cols) * cellDimension.width,
                                               height: CGFloat(record.rows) * cellDimension.height)
                    if placementRect.width <= 0 || placementRect.height <= 0 {
                        continue
                    }
                    let imageRect = kittyAspectFitRect(imageSize: image.size, in: placementRect)
                    let cellRect = CGRect(x: lineOrigin.x + CGFloat(placeholder.col) * cellDimension.width,
                                          y: lineOrigin.y,
                                          width: cellDimension.width,
                                          height: cellDimension.height)
                    context.saveGState()
                    context.clip(to: cellRect)
                    image.draw(in: imageRect)
                    context.restoreGState()
                }
            }

            if !overTextKittyImages.isEmpty {
                let offsetScale = getImageScale()
                for image in overTextKittyImages {
                    let col = image.col
                    let offsetX = CGFloat(image.kittyPixelOffsetX) / offsetScale
                    let offsetY = CGFloat(image.kittyPixelOffsetY) / offsetScale
                    let rect = CGRect(x: CGFloat (col)*cellDimension.width + offsetX,
                                      y: rowBase - CGFloat (image.pixelHeight) + offsetY,
                                      width: CGFloat (image.pixelWidth),
                                      height: CGFloat (image.pixelHeight))
                    image.image.draw (in: rect)
                }
            }
            if !otherImages.isEmpty {
                for image in otherImages {
                    let col = image.col
                    let rect = CGRect(x: CGFloat (col)*cellDimension.width,
                                      y: rowBase - CGFloat (image.pixelHeight),
                                      width: CGFloat (image.pixelWidth),
                                      height: CGFloat (image.pixelHeight))
                    image.image.draw (in: rect)
                }
            }
            switch renderMode {
            case .single:
                break
            case .doubledDown:
                context.restoreGState()
            case .doubledTop:
                context.restoreGState()
            case .doubleWidth:
                context.restoreGState()
            }
        }
        }
        
#if os(macOS)
        // Fills gaps below the last drawn row with the default terminal background without painting over sub-row peeking text
        let gapHeight: CGFloat
        if subRowOffset <= 0.01 {
            gapHeight = bounds.height.truncatingRemainder(dividingBy: cellHeight)
        } else if effectiveTotalLines > 0 {
            gapHeight = max(0, boundsHeight - calcLineOffset(forRow: viewportEnd))
        } else {
            gapHeight = bounds.height
        }
        if gapHeight > 0 {
            let box = CGRect(x: 0, y: 0, width: bounds.width, height: gapHeight)
            if !clearsDefaultBackground && dirtyRect.intersects(box) {
                nativeBackgroundColor.setFill()
                context.fill([box])
            }
        }
#elseif false
        // Currently the caller on iOS is clearing the entire dirty region due to the ordering of
        // font change sizes, but once we fix that, we should remove the clearing of the dirty
        // region in the calling code, and enable this code instead.
        let lineOffset = calcLineOffset(forRow: lastRow)
        let lineOrigin = CGPoint(x: 0, y: frame.height - lineOffset)

        let inter = dirtyRect.intersection(CGRect (x: 0, y: lineOrigin.y, width: bounds.width, height: cellHeight))
        if !inter.isEmpty {
            nativeBackgroundColor.setFill()
            context.fill ([inter])
        }
#endif
        
#if os(iOS) || os(visionOS)
        if selection.active {
            let start, end: Position

            func drawSelectionHandle (drawStart: Bool, row: Int) {
                let lineOffset = calcLineOffset(forRow: row)
                let lineOrigin = frame.height - lineOffset
                
                context.saveGState ()
                let start = CGPoint (
                    x: CGFloat (drawStart ? start.col : end.col) * cellDimension.width,
                    y: lineOrigin)
                let end = CGPoint(x: start.x, y: start.y + cellDimension.height)
                
                context.move(to: end)
                context.addLine(to: start)
                let size = 12.0
                let location = drawStart ? end : start
                
                let rect = CGRect (origin:
                                    CGPoint (x: location.x-(size/2.0),
                                             y: location.y - (drawStart ? 0.0 : size)),
                                   size: CGSize (width: size, height: size))
                context.addEllipse(in: rect)
                context.closePath()
                context.setLineWidth(2)
                selectionHandleColor.set ()
                //TTColor.systemBlue.set ()
                context.drawPath(using: .fillStroke)
                context.restoreGState()
            }
            
            // Normalize the selection start/end, regardless of where it started
            let sstart = selection.start
            let send = selection.end
            if Position.compare (sstart, send) == .before {
                start = sstart
                end = send
            } else {
                start = send
                end = sstart
            }
            
            drawSelectionHandle (drawStart: true, row: start.row)
            drawSelectionHandle (drawStart: false, row: end.row)
        }
#endif
    }
    
    /// Update visible area
    func updateDisplay (notifyAccessibility: Bool)
    {
        updateDisplay(notifyAccessibility: notifyAccessibility, onActiveVSync: false, vsyncTimestamp: nil)
    }

    private func updateDisplay (
        notifyAccessibility: Bool,
        onActiveVSync: Bool,
        vsyncTimestamp: CFTimeInterval?
    )
    {
        if terminal.isSynchronizedOutputActive {
            #if os(macOS)
            displayScheduler.cancelPendingWork(clearEraseGuard: false)
            #endif
            pendingDisplay = false
            return
        }
        defer { pendingDisplay = false }
        #if os(macOS)
        displayScheduler.didBeginFlush()
        if !terminal.userScrolling && terminal.displayBuffer.yDisp == terminal.displayBuffer.yBase {
            subRowPixelOffset = 0
        }
        let previousCursorSnapshot = displayScheduler.lastCursorSnapshot
        let cursorSnapshot = displayScheduler.makeCursorSnapshot(for: self)
        let cursorChanged = cursorSnapshot != previousCursorSnapshot
        displayScheduler.lastCursorSnapshot = cursorSnapshot
        #endif
        updateCursorPosition()
        guard let (rowStart, rowEnd) = terminal.getUpdateRange () else {
            #if os(macOS)
            #if canImport(MetalKit)
            if metalView != nil && cursorChanged {
                if !cursorSnapshot.hidden {
                    metalRenderer?.handleCursorStateChanged(resetBlink: true)
                }
                requestMetalDisplay(onActiveVSync: onActiveVSync, vsyncTimestamp: vsyncTimestamp)
            } else if metalView == nil && cursorChanged && fontLigaturesEnabled {
                invalidateCursorLigatureRows(previous: previousCursorSnapshot, current: cursorSnapshot)
            }
            #else
            if cursorChanged && fontLigaturesEnabled {
                invalidateCursorLigatureRows(previous: previousCursorSnapshot, current: cursorSnapshot)
            }
            #endif
            #endif
            if notifyUpdateChanges {
                let buffer = terminal.displayBuffer
                let y = buffer.yDisp+buffer.y
                terminalDelegate?.rangeChanged (source: self, startY: y, endY: y)
            }
            return
        }
        #if os(macOS)
        lastDisplayNanoseconds = DispatchTime.now().uptimeNanoseconds
        let captureBuffer = terminal.displayBuffer
        if captureBuffer.yDisp + captureBuffer.rows > captureBuffer.yBase {
            captureCommittedViewport(dirtyRowStart: rowStart, dirtyRowEnd: rowEnd)
        }
        #endif
        if notifyUpdateChanges {
            terminalDelegate?.rangeChanged (source: self, startY: rowStart, endY: rowEnd)
        }

        terminal.clearUpdateRange ()
        #if os(macOS)
        if let search, !search.activeTerm.isEmpty {
            let snap = search.currentSnapshot
            findBarViewForTesting?.updateMatchStatus(snapshot: snap)
            updateSearchTickBar(snapshot: snap)
        }
        #endif
                
        #if os(macOS)
        let displayBuffer = terminal.displayBuffer
        let region: CGRect
        if displayBuffer.yDisp == displayBuffer.yBase,
           subRowPixelOffset <= 0.01,
           cellDimension != nil,
           cellDimension.height > 0,
           rowStart >= 0,
           rowEnd >= rowStart,
           rowEnd < terminal.rows,
           !(rowStart == 0 && rowEnd >= terminal.rows - 1) {
            let cellHeight = cellDimension.height
            let baseLine = bounds.height
            var dirty = CGRect(
                x: 0,
                y: baseLine - (cellHeight + CGFloat(rowEnd) * cellHeight),
                width: bounds.width,
                height: CGFloat(rowEnd - rowStart + 1) * cellHeight
            ).insetBy(dx: 0, dy: -cellHeight)
            if rowEnd >= terminal.rows - 1 {
                let topY = dirty.maxY
                dirty = CGRect(x: 0, y: 0, width: bounds.width, height: max(0, topY))
            }
            if hasMarkedText(), let caretView {
                let markedBand = CGRect(
                    x: 0,
                    y: caretView.frame.minY,
                    width: bounds.width,
                    height: max(cellHeight, caretView.frame.height)
                ).insetBy(dx: 0, dy: -cellHeight)
                dirty = dirty.union(markedBand)
            }
            let aligned = pixelAlignedRect(dirty, scale: backingScaleFactor()).intersection(bounds)
            region = (aligned.isNull || aligned.isEmpty) ? bounds : aligned
        } else {
            region = bounds
        }
#if canImport(MetalKit)
        if metalView != nil {
            let buffer = terminal.displayBuffer
            if buffer.lines.count == 0 {
                markMetalDirtyRange(nil)
            } else {
                let maxRow = buffer.lines.count - 1
                let extraSubRow = subRowPixelOffset > 0.01 ? 1 : 0
                let visibleStart = buffer.yDisp
                let visibleEnd = min(maxRow, buffer.yDisp + buffer.rows - 1 + extraSubRow)
                if buffer.yDisp == buffer.yBase,
                   subRowPixelOffset <= 0.01,
                   rowStart >= 0 && rowEnd >= rowStart && rowEnd < terminal.rows {
                    let absStart = buffer.yBase + rowStart
                    let absEnd = buffer.yBase + rowEnd
                    let clampedStart = max(0, min(absStart, maxRow))
                    let clampedEnd = max(0, min(absEnd, maxRow))
                    if clampedStart <= clampedEnd {
                        markMetalDirtyRange(clampedStart...clampedEnd)
                    } else if visibleStart <= visibleEnd {
                        markMetalDirtyRange(visibleStart...visibleEnd)
                    }
                } else if visibleStart <= visibleEnd {
                    markMetalDirtyRange(visibleStart...visibleEnd)
                }
            }
            requestMetalDisplay(onActiveVSync: onActiveVSync, vsyncTimestamp: vsyncTimestamp)
        } else {
            setNeedsDisplay(region)
        }
#else
        setNeedsDisplay(region)
#endif
        #else
        // TODO iOS: need to update the code above, but will do that when I get some real
        // life data being fed into it.
        #if canImport(MetalKit)
        if metalView != nil {
            metalDirtyRange = metalVisibleRange()
            requestMetalDisplay()
        } else {
            setNeedsDisplay(bounds)
        }
        #else
        setNeedsDisplay(bounds)
        #endif
        #endif

        updateDebugDisplay ()
        
        if (notifyAccessibility) {
            accessibility.invalidate ()
            #if os(macOS)
            if NSWorkspace.shared.isVoiceOverEnabled {
                let nowNs = DispatchTime.now().uptimeNanoseconds
                if nowNs >= lastAccessibilityNotificationNs + 200_000_000 {
                    lastAccessibilityNotificationNs = nowNs
                    NSAccessibility.post (element: self, notification: .valueChanged)
                }
            }
            #endif
        }
    }
    
    #if os(macOS)
    private func invalidateCursorLigatureRows(previous: CursorRenderSnapshot?, current: CursorRenderSnapshot) {
        guard cellDimension != nil, cellDimension.height > 0 else {
            setNeedsDisplay(bounds)
            return
        }
        let buffer = terminal.displayBuffer
        let cellH = cellDimension.height
        let subRow = terminal.isDisplayBufferAlternate ? 0 : subRowPixelOffset
        var dirty: CGRect = .null
        for candidateRow in [previous?.bufferRow, Optional(current.bufferRow)].compactMap({ $0 }) {
            let screenRow = candidateRow - buffer.yDisp
            guard screenRow >= -1 && screenRow <= buffer.rows else { continue }
            let offset = cellH * CGFloat(screenRow + 1) - subRow
            let band = CGRect(x: 0, y: bounds.height - offset, width: bounds.width, height: cellH).insetBy(dx: 0, dy: -cellH * 0.5)
            dirty = dirty.isNull ? band : dirty.union(band)
        }
        let clipped = dirty.isNull ? bounds : pixelAlignedRect(dirty, scale: backingScaleFactor()).intersection(bounds)
        setNeedsDisplay((clipped.isNull || clipped.isEmpty) ? bounds : clipped)
    }
    #endif

    func updateCursorPosition()
    {
        guard let caretView else { return }
        if caretView.superview !== self {
            addSubview(caretView)
        }
        let buffer = terminal.displayBuffer
        let vy = buffer.yBase + buffer.y

        #if os(macOS)
        #if canImport(MetalKit)
        let metalActive = isUsingMetalRenderer
        #else
        let metalActive = false
        #endif
        let subRowOffset: CGFloat = terminal.isDisplayBufferAlternate ? 0 : subRowPixelOffset
        let inViewport = vy >= buffer.yDisp && (subRowOffset > 0.01 ? vy <= buffer.yDisp + buffer.rows : vy < buffer.yDisp + buffer.rows)
        let validLine = vy >= 0 && vy < buffer.lines.count
        let shouldHide = metalActive || terminal.displayCursorHidden || !inViewport || !validLine
        let lineRenderMode: BufferLine.RenderLineMode = validLine ? buffer.lines[vy].renderMode : .single
        let doublePosition: CGFloat = lineRenderMode == .single ? 1.0 : 2.0
        let clampedX = max(0, min(buffer.x, max(0, buffer.cols - 1)))
        let offset = cellDimension.height * CGFloat(buffer.y - (buffer.yDisp - buffer.yBase) + 1) - subRowOffset
        let lineOrigin = CGPoint(x: 0, y: bounds.height - offset)
        let newOrigin = CGPoint(x: lineOrigin.x + (cellDimension.width * doublePosition * CGFloat(clampedX)), y: lineOrigin.y)

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let originChanged = inViewport && caretView.frame.origin != newOrigin
        if originChanged {
            caretView.frame.origin = newOrigin
        }
        let visibilityChanged = caretView.isHidden != shouldHide
        if visibilityChanged {
            caretView.isHidden = shouldHide
            if shouldHide {
                caretView.disableAnimations()
            } else {
                caretView.updateCursorStyle()
                caretView.resetBlinkPhase()
            }
        } else if !shouldHide && originChanged {
            caretView.resetBlinkPhase()
        }
        CATransaction.commit()

        if !shouldHide && validLine {
            let line = buffer.lines[vy]
            let ch = clampedX < line.count ? line[clampedX] : CharData.Null
            caretView.setText(ch: ch)
        }
        #else
        let validLine = vy >= 0 && vy < buffer.lines.count
        let shouldHide = terminal.displayCursorHidden || vy < buffer.yDisp || vy >= buffer.yDisp + buffer.rows || !validLine
        if caretView.isHidden != shouldHide {
            caretView.isHidden = shouldHide
        }
        guard !shouldHide else {
            return
        }
        let doublePosition = buffer.lines[vy].renderMode == .single ? 1.0 : 2.0
        let clampedX = max(0, min(buffer.x, max(0, buffer.cols - 1)))
        let offset = (cellDimension.height * (CGFloat(buffer.y + (buffer.yBase))))
        let lineOrigin = CGPoint(x: 0, y: offset)
        caretView.frame.origin = CGPoint(x: lineOrigin.x + (cellDimension.width * doublePosition * CGFloat(clampedX)), y: lineOrigin.y)
        let line = buffer.lines[vy]
        caretView.setText(ch: clampedX < line.count ? line[clampedX] : CharData.Null)
        #endif
    }
    
    // Does not use a default argument and merge, because it is called back
    func updateDisplay ()
    {
        updateDisplay (notifyAccessibility: true, onActiveVSync: false, vsyncTimestamp: nil)
        updateDebugDisplay()
        pendingDisplay = false
    }

    #if os(macOS)
    /// Flushes a deferred update directly on the scheduler's active `CADisplayLink` VSync tick,
    /// allowing Metal to present on the same VSync via `MTKView.draw()` without a second hop.
    func updateDisplayFromVSync (vsyncTimestamp: CFTimeInterval? = nil)
    {
        updateDisplay(notifyAccessibility: true, onActiveVSync: true, vsyncTimestamp: vsyncTimestamp)
        updateDebugDisplay()
        pendingDisplay = false
    }
    #endif
    
    //
    // The code below is intended to not repaint too often, which can produce flicker, for example
    // when the user refreshes the display, and this repains the screen, as dispatch delivers data
    // in blocks of 1024 bytes, which is not enough to cover the whole screen, so this delays
    // the update for a 1/600th of a second.
    //
    // It is also cheap, so should be called when new data has been posted or received.
    func queuePendingDisplay ()
    {
        #if os(macOS)
        displayScheduler.scheduleDisplay(in: self)
        #else
        if terminal.isSynchronizedOutputActive {
            return
        }
        if !pendingDisplay {
            pendingDisplay = true
            let minIntervalNs: UInt64 = 8_000_000
            let now = DispatchTime.now().uptimeNanoseconds
            let elapsed = now >= lastDisplayNanoseconds ? (now - lastDisplayNanoseconds) : minIntervalNs
            if elapsed >= minIntervalNs {
                DispatchQueue.main.async(execute: updateDisplay)
            } else {
                DispatchQueue.main.asyncAfter(
                    deadline: DispatchTime(uptimeNanoseconds: now + (minIntervalNs - elapsed)),
                    execute: updateDisplay)
            }
        }
        #endif
    }

#if canImport(MetalKit)
    func requestMetalDisplay(onActiveVSync: Bool = false, vsyncTimestamp: CFTimeInterval? = nil) {
        guard let metalView = metalView else {
            return
        }
        lastMetalDisplayNanoseconds = DispatchTime.now().uptimeNanoseconds
        if isInteractiveLiveResizeActive {
            metalView.setNeedsDisplay(metalView.bounds)
        } else if let metalRenderer {
            #if os(macOS)
            if onActiveVSync {
                metalRenderer.drawNowOnActiveVSync(vsyncTimestamp: vsyncTimestamp)
            } else {
                metalRenderer.requestVSyncFrame()
            }
            #else
            metalRenderer.requestVSyncFrame()
            #endif
        } else {
            metalView.setNeedsDisplay(metalView.bounds)
        }
    }

    func queueMetalDisplay() {
        guard let metalView else {
            return
        }
        if let metalRenderer, !isInteractiveLiveResizeActive, metalView.window != nil {
            lastMetalDisplayNanoseconds = DispatchTime.now().uptimeNanoseconds
            metalRenderer.requestVSyncFrame()
            return
        }
        if !pendingMetalDisplay {
            pendingMetalDisplay = true
            let minIntervalNs: UInt64 = 7_500_000
            let now = DispatchTime.now().uptimeNanoseconds
            let elapsed = now >= lastMetalDisplayNanoseconds ? (now - lastMetalDisplayNanoseconds) : minIntervalNs
            let flush: () -> Void = { [weak self] in
                guard let self else { return }
                self.pendingMetalDisplay = false
                self.lastMetalDisplayNanoseconds = DispatchTime.now().uptimeNanoseconds
                self.metalView?.setNeedsDisplay(self.metalView?.bounds ?? .zero)
            }
            if elapsed >= minIntervalNs {
                DispatchQueue.main.async(execute: flush)
            } else {
                DispatchQueue.main.asyncAfter(
                    deadline: DispatchTime(uptimeNanoseconds: now + (minIntervalNs - elapsed)),
                    execute: flush)
            }
        }
    }
#endif
    
    ///
    /// This takes a string returned by events (NSEvent or UIKey) as the 'charactersIngoringModifiers'
    /// and returns the control-version of that, and only applies to a handful of characters
    ///
    func applyControlToEventCharacters (_ ch: String) -> [UInt8]
    {
        let arr = [UInt8](ch.utf8)
        if arr.count == 1 {
            let ch = Character (UnicodeScalar (arr [0]))
            var value: UInt8
            switch ch {
            case "A"..."Z":
                value = (ch.asciiValue! - 0x40 /* - 'A' + 1 */)
            case "a"..."z":
                value = (ch.asciiValue! - 0x60 /* - 'a' + 1 */)
            case "\\":
                value = 0x1c
            case "_":
                value = 0x1f
            case "]":
                value = 0x1d
            case "[":
                value = 0x1b
            case "^", "6":
                value = 0x1e
            case " ", "@":
                value = 0
            case "?":
                value = 0x7f
            default:
                return []
            }
            return [value]
        }
        return []
    }
    /**
     * Returns the thumb size in proportion to the visible content of the entire content, alternate buffers are not scrollable, so this returns 0
     */
    public var scrollThumbsize: CGFloat {
        get {
            let displayBuffer = terminal.displayBuffer
            if terminal.isDisplayBufferAlternate {
                return 0
            }
            
            // the thumb size is the proportion of the visible content of the
            // entire content but don't make it too small
            return max (CGFloat (displayBuffer.rows) / CGFloat (displayBuffer.lines.count), 0.01)
        }
    }
    
    /**
     * Gets a value indicating the relative position of the terminal viewport
     */
    public var scrollPosition: Double {
        get {
            let displayBuffer = terminal.displayBuffer
            if terminal.isDisplayBufferAlternate {
                return 0
            }
            let maxScrollback = max(0, displayBuffer.yBase)
            if maxScrollback <= 0 {
                return 0
            }
            #if os(macOS)
            if cellDimension != nil && cellDimension.height > 0 {
                let H = Double(cellDimension.height)
                let totalPx = Double(displayBuffer.yDisp) * H + Double(subRowPixelOffset)
                let maxPx = Double(maxScrollback) * H
                return min(1.0, max(0.0, totalPx / maxPx))
            }
            #endif
            if displayBuffer.yDisp <= 0 {
                return 0
            }
            if displayBuffer.yDisp >= maxScrollback {
                return 1
            }
            
            return Double (displayBuffer.yDisp) / Double (maxScrollback)
        }
    }
    
    /// <summary>
    /// Gets a value indicating whether or not the user can scroll the terminal contents
    /// </summary>
    public var canScroll: Bool {
        get {
            let displayBuffer = terminal.displayBuffer
            return !terminal.isDisplayBufferAlternate &&
                displayBuffer.hasScrollback &&
                displayBuffer.yBase > 0
        }
    }
    
    public func scroll (toPosition: Double)
    {
        userScrolling = true
        defer { userScrolling = false }
        let displayBuffer = terminal.displayBuffer
        let maxScrollback = max(0, displayBuffer.yBase)
        if toPosition >= 0.999999 {
            scrollToBottom()
            return
        }
        var newScrollPosition = Int (Double (maxScrollback) * toPosition)
        if newScrollPosition < 0 {
            newScrollPosition = 0
        }
        if newScrollPosition > maxScrollback {
            newScrollPosition = maxScrollback
        }
        scrollTo(row: newScrollPosition)
    }

    /// Atomically snaps the viewport to the live bottom, clears history scroll-lock and any
    /// sub-row pixel offset, updates cursor/scroller state, and triggers a redraw (safe even
    /// while DEC 2026 synchronized output is active).
    public func scrollToBottom ()
    {
        guard terminal != nil else { return }
        #if os(macOS)
        subRowPixelOffset = 0
        displayScheduler.cancelPendingWork(clearEraseGuard: true)
        #endif
        terminal.scrollToBottom()
        terminal.clearUpdateRange()
        #if os(macOS)
        captureCommittedViewport()
        #endif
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
        terminalDelegate?.scrolled(source: self, position: scrollPosition)
        updateScroller()
        accessibility.invalidate()
    }

    /// Re-syncs backing scale/cell metrics if changed, clears Metal occlusion or pending-redraw
    /// stalls, marks the viewport dirty, redraws Metal/CoreGraphics, updates cursor geometry,
    /// and restores cursor blink & focus presentation.
    public func refreshDisplayForSurfaceActivation (forceFullRedraw: Bool = true)
    {
        guard terminal != nil else { return }
        #if os(macOS)
        syncBackingScaleIfNeeded()
        if !terminal.isUserScrolling && terminal.displayBuffer.yDisp == terminal.displayBuffer.yBase {
            subRowPixelOffset = 0
        }
        updateCursorPosition()
        caretView?.updateCursorStyle()
        #if canImport(MetalKit)
        if isUsingMetalRenderer, let mtkView = metalView {
            syncMetalViewAppearance()
            if mtkView.frame != bounds {
                mtkView.frame = bounds
            }
            let needsRecovery = metalRenderer?.needsSurfaceRecovery ?? false
            let shouldDraw = forceFullRedraw || needsRecovery || metalDirtyRange != nil
            if forceFullRedraw || needsRecovery {
                markMetalDirtyRange(nil)
            }
            metalRenderer?.handleSurfaceActivated(forceRedraw: shouldDraw)
            if shouldDraw {
                requestMetalDisplay()
            }
        } else if forceFullRedraw {
            setNeedsDisplay(bounds)
        }
        #else
        if forceFullRedraw {
            setNeedsDisplay(bounds)
        }
        #endif
        updateScroller()
        #else
        updateCursorPosition()
        if forceFullRedraw {
            setNeedsDisplay(bounds)
        }
        #endif
    }

    /// Resets the cursor blink phase to solid-visible immediately across CoreGraphics and Metal.
    public func resetCursorBlink ()
    {
        #if os(macOS)
        #if canImport(MetalKit)
        if isUsingMetalRenderer {
            metalRenderer?.resetCursorBlink()
            return
        }
        #endif
        caretView?.resetBlinkPhase()
        #endif
    }

    /// Resets transient VT/DEC/Kitty modes (DEC 2026, hidden cursor, alt-screen, scroll margins,
    /// origin mode, Kitty keyboard stack, modifyOtherKeys, mouse/focus/bracketed paste, parser)
    /// and snaps cleanly to the live bottom without wiping scrollback history.
    public func resetModesPreservingHistory ()
    {
        guard terminal != nil else { return }
        #if os(macOS)
        displayScheduler.cancelPendingWork(clearEraseGuard: true)
        subRowPixelOffset = 0
        committedViewport = nil
        #endif
        terminal.resetTransientModes()
        #if os(macOS)
        captureCommittedViewport()
        #endif
        updateCursorPosition()
        resetCursorBlink()
        refreshDisplayForSurfaceActivation(forceFullRedraw: true)
    }
    
    public func scrollTo (row: Int, notifyAccessibility: Bool = true)
    {
        let displayBuffer = terminal.displayBuffer
        let clampedRow = max(0, min(row, max(0, displayBuffer.yBase)))
        #if os(macOS)
        let hadSubRowOffset = subRowPixelOffset != 0
        subRowPixelOffset = 0
        #else
        let hadSubRowOffset = false
        #endif
        let atBottomReleasingLock = clampedRow >= displayBuffer.yBase && terminal.isUserScrolling
        if clampedRow != displayBuffer.yDisp || hadSubRowOffset || atBottomReleasingLock {
            if clampedRow >= displayBuffer.yBase {
                terminal.scrollToBottom()
            } else {
                terminal.setViewYDisp (clampedRow)
            }
            terminal.clearUpdateRange ()
        #if os(macOS)
        if let search, !search.activeTerm.isEmpty {
            let snap = search.currentSnapshot
            findBarViewForTesting?.updateMatchStatus(snapshot: snap)
            updateSearchTickBar(snapshot: snap)
        }
        #endif
            #if os(macOS)
            displayScheduler.cancelPendingWork(clearEraseGuard: true)
            if clampedRow + displayBuffer.rows > displayBuffer.yBase {
                captureCommittedViewport()
            }
            #endif
            updateCursorPosition()
            #if canImport(MetalKit)
            if metalView != nil {
                if displayBuffer.lines.isEmpty {
                    markMetalDirtyRange(nil)
                } else {
                    let maxRow = max(0, displayBuffer.lines.count - 1)
                    let start = max(0, min(displayBuffer.yDisp, maxRow))
                    let end = max(start, min(displayBuffer.yDisp + displayBuffer.rows - 1, maxRow))
                    markMetalDirtyRange(start...end)
                }
                requestMetalDisplay()
            } else {
                setNeedsDisplay(bounds)
            }
            #else
            setNeedsDisplay(bounds)
            #endif
            terminalDelegate?.scrolled (source: self, position: scrollPosition)
            updateScroller()
            if notifyAccessibility {
                accessibility.invalidate()
            }
        }
    }
    
    /// Scrolls the content of the terminal one page up
    public func pageUp()
    {
        if terminal.isDisplayBufferAlternate {
            send (EscapeSequences.cmdPageUp)
        } else {
            scrollUp (lines: terminal.rows)
        }
    }
    
    /// Scrolls the content of the terminal one page down
    public func pageDown ()
    {
        if terminal.isDisplayBufferAlternate {
            send (EscapeSequences.cmdPageDown)
        } else {
            scrollDown (lines: terminal.rows)
        }
    }

    /// Scrolls up the content of the terminal the specified number of lines
    public func scrollUp (lines: Int)
    {
        let newPosition = max (terminal.displayBuffer.yDisp - lines, 0)
        scrollTo (row: newPosition)
    }
    
    /// Scrolls down the content of the terminal the specified number of lines
    public func scrollDown (lines: Int)
    {
        let displayBuffer = terminal.displayBuffer
        let newPosition = max (0, min (displayBuffer.yDisp + lines, max(0, displayBuffer.yBase)))
        scrollTo (row: newPosition)
    }
      
    func feedPrepare()
    {
        #if os(macOS)
        isFeeding = true
        #endif
        search.invalidate()
        startDisplayUpdates()
    }
    
    func feedFinish ()
    {
        #if os(macOS)
        isFeeding = false
        #endif
        suspendDisplayUpdates ()
        if !terminal.isSynchronizedOutputActive {
            queuePendingDisplay()
        }
    }
    
    /// Sends data to the terminal emulator for interpretation, this can be invoked from a background thread
    public func feed (byteArray: ArraySlice<UInt8>)
    {
        feedPrepare()
        terminal.feed (buffer: byteArray)
        feedFinish()
    }
    
    /// Sends data to the terminal emulator for interpretation, this can be invoked from a background thread
    public func feed (text: String)
    {
        feedPrepare()
        terminal.feed (text: text)
        feedFinish()
    }
         
    /**
     * Triggers a resize of the underlying terminal to the desired columsn and rows
     */
    public func resize (cols: Int, rows: Int)
    {
        terminal.resize (cols: cols, rows: rows)
        sizeChanged (source: terminal)
        terminal.softReset()
        #if os(macOS)
        subRowPixelOffset = 0
        pendingFrameHasErase = false
        captureCommittedViewport()
        #endif
    }

    /**
     * Changes the scrollback size at runtime.
     *
     * - Parameter newScrollback: The new scrollback size in lines. Pass `nil` to disable scrollback.
     */
    public func changeScrollback (_ newScrollback: Int?)
    {
        terminal.changeScrollback(newScrollback)
        #if os(macOS)
        subRowPixelOffset = 0
        pendingFrameHasErase = false
        captureCommittedViewport()
        #endif
        updateScroller()
        terminalDelegate?.scrolled(source: self, position: scrollPosition)
        queuePendingDisplay()
    }
    
    /**
     * Sends the specified slice of byte arrays to the program running under the terminal emulator
     * - Parameter data: the slice of an array to send to the client
     */
    public func send(data: ArraySlice<UInt8>)
    {
        ensureCaretIsVisible ()
        #if os(iOS) || os(visionOS)
        if TerminalView.textInputDebugEnabled {
            let previewBytes = data.prefix(32).map { String(format: "%02X", $0) }.joined(separator: " ")
            print("UITextInput[\(TerminalView.textInputLogCounter + 1)]: send bytes=\(data.count) [\(previewBytes)]")
            TerminalView.textInputLogCounter += 1
        }
        #endif
        terminal.recordUserInput()
        resetCursorBlink()
        terminalDelegate?.send (source: self, data: data)
    }
    
    /**
     * Sends the specified string encoded at utf8 to the program running under the terminal emulator
     * - Parameter txt: the string to send to the client
     */
    public func send (txt: String) {
        #if os(iOS) || os(visionOS)
        if TerminalView.textInputDebugEnabled {
            print("UITextInput[\(TerminalView.textInputLogCounter + 1)]: send txt=\(txt.debugDescription)")
            TerminalView.textInputLogCounter += 1
        }
        #endif
        let array = [UInt8] (txt.utf8)
        send (data: array[...])
    }
    
    /**
     * Sends the specified array of bytes to the program running under the terminal emulator
     * - Parameter bytes: the bytes to send to the client
     */
    public func send (_ bytes: [UInt8]) {
        send (data: (bytes)[...])
    }
    
    func sendKeyUp ()
    {
        send (terminal.applicationCursor ? EscapeSequences.moveUpApp : EscapeSequences.moveUpNormal)
    }
    
    func sendKeyDown ()
    {
        send (terminal.applicationCursor ? EscapeSequences.moveDownApp : EscapeSequences.moveDownNormal)
    }
    
    func sendKeyLeft()
    {
        send (terminal.applicationCursor ? EscapeSequences.moveLeftApp : EscapeSequences.moveLeftNormal)
    }
    
    func sendKeyRight ()
    {
        send (terminal.applicationCursor ? EscapeSequences.moveRightApp : EscapeSequences.moveRightNormal)
    }
    
    class AppleImage: TerminalImage, KittyPlacementImage {
        var image: TTImage
        var pixelWidth: Int
        var pixelHeight: Int
        var col: Int
        var kittyIsKitty: Bool = false
        var kittyImageId: UInt32?
        var kittyImageNumber: UInt32?
        var kittyPlacementId: UInt32?
        var kittyZIndex: Int = 0
        var kittyCol: Int = 0
        var kittyRow: Int = 0
        var kittyCols: Int = 0
        var kittyRows: Int = 0
        var kittyPixelOffsetX: Int = 0
        var kittyPixelOffsetY: Int = 0
        
        init (image: TTImage, width: Int, height: Int, onCol: Int) {
            self.image = image
            self.pixelWidth = width
            self.pixelHeight = height
            self.col = onCol
        }
    }
    // Computes the number of columns and rows used by the image
    func computeCellRows (_ size: CGSize) -> (cols: Int, rows: Int) {
        return (cols: Int ((size.width+cellDimension.width-1)/cellDimension.width),
                rows: Int ((size.height+cellDimension.height-1)/cellDimension.height))
    }
    
    public func createImageFromBitmap(source: Terminal, bytes: inout [UInt8], width: Int, height: Int) {
        let rgbColorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo: CGBitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue)
        let pixelData = NSData(bytes: bytes, length: bytes.count)
        guard let providerRef: CGDataProvider = CGDataProvider(data: pixelData) else {
            return
        }
        guard let cgimage: CGImage = CGImage(
                width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                bytesPerRow: width * 4, space: rgbColorSpace, bitmapInfo: bitmapInfo,
                provider: providerRef, decode: nil, shouldInterpolate: true,
                intent: .defaultIntent) else {
            return
        }
        
        let image = TTImage (cgImage: cgimage, size: CGSize (width: width, height: height))
        if let context = terminal.kittyPlacementContext {
            insertImage (image, width: context.widthRequest, height: context.heightRequest, preserveAspectRatio: context.preserveAspectRatio)
        } else {
            insertImage (image, width: CGFloat (width) > frame.width ? .percent(100) : .auto, height: .auto, preserveAspectRatio: true)
        }
    }
   
    public func createImage (source: Terminal, data: Data, width widthRequest: ImageSizeRequest, height heightRequest: ImageSizeRequest, preserveAspectRatio: Bool)
    {
        guard let img = TTImage(data: data) else {
            return
        }
        insertImage (img, width: widthRequest, height: heightRequest, preserveAspectRatio: preserveAspectRatio)
    }
    
    // Inserts the specified image at the current buffer position (x, y) using the specified size requests
    // and aspect ratio request.   The insertion is done by adding slices of the image, one per line
    // to the buffer.
    func insertImage (_ image: TTImage, width widthRequest: ImageSizeRequest, height heightRequest: ImageSizeRequest, preserveAspectRatio: Bool)
    {
        let buffer = terminal.buffer
        var img = image
        let displayScale = getImageScale ()
        let placementContext = terminal.kittyPlacementContext
        
        // Converts a size request in a single dimension into an absolute pixel value, where
        // the `dim` is the request, `regionSize` is the available view space, and `imageSize` is
        // the size of the image along the dimension being requested
        func getPixels (fromDim dim: ImageSizeRequest, regionSize: CGFloat, imageSize: CGFloat, cellSize: CGFloat) -> CGFloat {
            switch dim {
            case .auto:
                return imageSize/displayScale
            case .cells(let n):
                return cellSize * CGFloat (n)
            case .pixels(let n):
                return CGFloat (n)
            case .percent(let pct):
                return CGFloat (pct) * 0.01 * regionSize
            }
        }

        func pixelSizeForImage (_ image: TTImage) -> CGSize? {
            #if os(macOS)
            for rep in image.representations {
                if rep.pixelsWide > 0 && rep.pixelsHigh > 0 {
                    return CGSize(width: rep.pixelsWide, height: rep.pixelsHigh)
                }
            }
            return nil
            #else
            if let cgImage = image.cgImage {
                return CGSize(width: cgImage.width, height: cgImage.height)
            }
            let scale = image.scale
            if scale > 0 {
                return CGSize(width: image.size.width * scale, height: image.size.height * scale)
            }
            return nil
            #endif
        }

        let pixelSize = placementContext == nil ? nil : pixelSizeForImage(img)
        let widthImageSize: CGFloat
        let heightImageSize: CGFloat
        switch widthRequest {
        case .auto:
            widthImageSize = pixelSize?.width ?? img.size.width
        default:
            widthImageSize = img.size.width
        }
        switch heightRequest {
        case .auto:
            heightImageSize = pixelSize?.height ?? img.size.height
        default:
            heightImageSize = img.size.height
        }

        var width = getPixels (fromDim: widthRequest, regionSize: frame.width, imageSize: widthImageSize, cellSize: cellDimension.width)
        var height = getPixels (fromDim: heightRequest, regionSize: frame.height, imageSize: heightImageSize, cellSize: cellDimension.height)
        
        if preserveAspectRatio {
            switch (widthRequest, heightRequest) {
            case (.auto, .auto):
                break
            case (_, .auto):
                height = (width * img.size.height) / img.size.width
            case (.auto, _):
                width = (height * img.size.width) / img.size.height
            case (_, _):
                img = scale (image: img, size: CGSize (width: width, height: height))
            }
        }
        
        let rows = Int (ceil (height/cellDimension.height))
        let cols = Int (ceil (width/cellDimension.width))
        let placementRow = buffer.y + buffer.yBase
        let placementCol = buffer.x
        if let context = placementContext,
           let imageId = context.imageId,
           let placementId = context.placementId {
            terminal.registerKittyPlacement(imageId: imageId,
                                            placementId: placementId,
                                            parentImageId: context.parentImageId,
                                            parentPlacementId: context.parentPlacementId,
                                            parentOffsetH: context.parentOffsetH,
                                            parentOffsetV: context.parentOffsetV,
                                            pixelOffsetX: context.pixelOffsetX,
                                            pixelOffsetY: context.pixelOffsetY,
                                            col: placementCol,
                                            row: placementRow,
                                            cols: cols,
                                            rows: rows,
                                            zIndex: context.zIndex,
                                            isVirtual: false)
        }
        
        let stripeSize = CGSize (width: width, height: cellDimension.height)
        var didScroll = false
        #if os(iOS) || os(visionOS)
        var srcY: CGFloat = 0
        #else
        var srcY: CGFloat = img.size.height
        #endif
        
        let heightRatio = img.size.height/height
        for _ in 0..<rows {
            #if os(macOS)
            srcY -= cellDimension.height * heightRatio
            #endif
            guard let stripe = drawImageInStripe (image: img, srcY: srcY, width: width, srcHeight: cellDimension.height * heightRatio, dstHeight: cellDimension.height, size: stripeSize) else {
                continue
            }
            #if os(iOS) || os(visionOS)
            srcY += cellDimension.height * heightRatio
            #endif
            
            let attachedImage = AppleImage (image: stripe, width: Int (stripeSize.width), height: Int (cellDimension.height), onCol: terminal.buffer.x)
            if let context = placementContext {
                attachedImage.kittyIsKitty = true
                attachedImage.kittyImageId = context.imageId
                attachedImage.kittyImageNumber = context.imageNumber
                attachedImage.kittyPlacementId = context.placementId
                attachedImage.kittyZIndex = context.zIndex
                attachedImage.kittyCol = placementCol
                attachedImage.kittyRow = placementRow
                attachedImage.kittyCols = cols
                attachedImage.kittyRows = rows
                attachedImage.kittyPixelOffsetX = context.pixelOffsetX
                attachedImage.kittyPixelOffsetY = context.pixelOffsetY
            }
            
            buffer.attachImage(attachedImage, toLineAt: buffer.y+buffer.yBase)

            terminal.updateRange (buffer.y)

            // The buffer.x position would have changed depending on the lineFeedMode (LNM)
            // for image rendering, we want the x to remain the same
            let savedX = buffer.x
            let previousYBase = buffer.yBase
            let previousLinesTop = buffer.linesTop
            terminal.cmdLineFeed()
            if buffer.yBase != previousYBase || buffer.linesTop != previousLinesTop {
                didScroll = true
            }
            buffer.x = savedX
        }
        if didScroll {
            terminal.updateFullScreen()
        }
        if let context = placementContext,
           context.cursorPolicy == 0,
           !context.isRelative {
            let moveCols = max(1, cols)
            let moveRows = max(1, rows)
            let targetCol = placementCol + moveCols
            let targetRow = placementRow + moveRows
            buffer.x = targetCol
            buffer.y = targetRow - buffer.yBase
            terminal.restrictCursor()
        }
    }
    
    /// Set to true if the selection is active, false otherwise
    public var selectionActive: Bool {
        get {
            selection.active
        }
    }
    
    
    /// Returns the contents of the selection, if active, or nil otherwise
    public func getSelection () -> String?
    {
        if selection.active {
            return selection.getSelectedText()
        }
        return nil
    }
    
    /// Selects the entire buffer
    public func selectAll () {
        selection.selectAll()
    }
    
    /// Clears the selection
    public func selectNone () {
        selection.selectNone()
    }
    
}

#if canImport(UIKit) && DEBUG
#Preview {
    SwiftUITerminalView { t in
        t.nativeBackgroundColor = UIColor.black
        t.selectedTextBackgroundColor = UIColor.red
        t.caretColor = UIColor.blue
        t.feed(text: "م اَلْفِرَاق\n\rbbفِaa\n\r123456\n\r🖐🏾 or 👩‍👩‍👦‍👦")
    }
}
#endif

#endif

