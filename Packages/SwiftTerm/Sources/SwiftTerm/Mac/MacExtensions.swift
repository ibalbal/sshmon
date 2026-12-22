//
//  MacExtensions.swift
//
//  Created by Miguel de Icaza on 6/29/21.
//

#if os(macOS)
import Foundation
import AppKit

public typealias TTImage = NSImage
typealias TTColor = NSColor
typealias TTFont = NSFont
typealias TTRect = CGRect
typealias TTBezierPath = NSBezierPath

extension NSColor {
    static func make(red: CGFloat, green: CGFloat, blue: CGFloat, alpha: CGFloat) -> NSColor {
        NSColor(deviceRed: red, green: green, blue: blue, alpha: alpha)
    }

    static func make(hue: CGFloat, saturation: CGFloat, brightness: CGFloat, alpha: CGFloat) -> TTColor {
        NSColor(
            calibratedHue: hue,
            saturation: saturation,
            brightness: brightness,
            alpha: alpha
        )
    }

    static func make(color: Color) -> NSColor {
        NSColor(
            deviceRed: CGFloat(color.red) / 65535.0,
            green: CGFloat(color.green) / 65535.0,
            blue: CGFloat(color.blue) / 65535.0,
            alpha: 1.0
        )
    }

    static func transparent() -> NSColor {
        NSColor(calibratedWhite: 0, alpha: 0)
    }
}

extension NSBezierPath {
    func addLine(to: CGPoint) {
        self.line(to: to)
    }
}
#endif
