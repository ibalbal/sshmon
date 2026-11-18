#!/usr/bin/env swift
import AppKit
import CoreGraphics
import Foundation

let root = URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
let iconsetDir = root.appendingPathComponent(".build/AppIcon.iconset", isDirectory: true)
let outputICNS = root.appendingPathComponent("Xcode/AppIcon.icns")
let previewPNG = root.appendingPathComponent(".build/app-icon-preview.png")

try? FileManager.default.removeItem(at: iconsetDir)
try FileManager.default.createDirectory(at: iconsetDir, withIntermediateDirectories: true)

func renderIcon(pixelSize: Int) -> Data {
    let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil,
        pixelsWide: pixelSize,
        pixelsHigh: pixelSize,
        bitsPerSample: 8,
        samplesPerPixel: 4,
        hasAlpha: true,
        isPlanar: false,
        colorSpaceName: .deviceRGB,
        bytesPerRow: 0,
        bitsPerPixel: 0
    )!
    NSGraphicsContext.saveGraphicsState()
    let nsContext = NSGraphicsContext(bitmapImageRep: rep)!
    NSGraphicsContext.current = nsContext
    let ctx = nsContext.cgContext
    let s = CGFloat(pixelSize) / 1024.0
    ctx.scaleBy(x: s, y: s)

    let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!

    // 1. macOS Sequoia standard squircle chassis (824x824 centered in 1024x1024)
    let chassisRect = CGRect(x: 100, y: 100, width: 824, height: 824)
    let chassisPath = NSBezierPath(roundedRect: chassisRect, xRadius: 185, yRadius: 185)

    // Drop shadow for macOS Dock depth
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -18), blur: 36,
                  color: CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.42))
    NSColor(srgbRed: 0.08, green: 0.09, blue: 0.11, alpha: 1).setFill()
    chassisPath.fill()
    ctx.restoreGState()

    // Metallic dark titanium gradient fill
    ctx.saveGState()
    addBezierClip(chassisPath, to: ctx)
    let chassisGrad = CGGradient(
        colorsSpace: colorSpace,
        colors: [
            CGColor(srgbRed: 0.085, green: 0.095, blue: 0.112, alpha: 1),
            CGColor(srgbRed: 0.165, green: 0.182, blue: 0.208, alpha: 1)
        ] as CFArray,
        locations: [0.0, 1.0]
    )!
    ctx.drawLinearGradient(chassisGrad, start: CGPoint(x: 512, y: 100), end: CGPoint(x: 512, y: 924), options: [])

    // Subtle top ambient mint-blue sheen inside chassis
    let sheenGrad = CGGradient(
        colorsSpace: colorSpace,
        colors: [
            CGColor(srgbRed: 0.42, green: 0.88, blue: 0.66, alpha: 0.14),
            CGColor(srgbRed: 0.42, green: 0.88, blue: 0.66, alpha: 0.0)
        ] as CFArray,
        locations: [0.0, 1.0]
    )!
    ctx.drawRadialGradient(
        sheenGrad,
        startCenter: CGPoint(x: 512, y: 900), startRadius: 0,
        endCenter: CGPoint(x: 512, y: 820), endRadius: 520,
        options: [.drawsBeforeStartLocation, .drawsAfterEndLocation]
    )
    ctx.restoreGState()

    // Outer specular rim
    let innerRimRect = chassisRect.insetBy(dx: 3, dy: 3)
    let innerRimPath = NSBezierPath(roundedRect: innerRimRect, xRadius: 182, yRadius: 182)
    NSColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.14).setStroke()
    innerRimPath.lineWidth = 4
    innerRimPath.stroke()

    // 2. Recessed Precision Instrument Screen
    let screenRect = CGRect(x: 168, y: 176, width: 688, height: 672)
    let screenPath = NSBezierPath(roundedRect: screenRect, xRadius: 126, yRadius: 126)
    ctx.saveGState()
    addBezierClip(screenPath, to: ctx)
    let screenGrad = CGGradient(
        colorsSpace: colorSpace,
        colors: [
            CGColor(srgbRed: 0.048, green: 0.056, blue: 0.068, alpha: 1),
            CGColor(srgbRed: 0.078, green: 0.090, blue: 0.106, alpha: 1)
        ] as CFArray,
        locations: [0.0, 1.0]
    )!
    ctx.drawLinearGradient(screenGrad, start: CGPoint(x: 512, y: 176), end: CGPoint(x: 512, y: 848), options: [])

    // Subtle precision telemetry grid lines
    ctx.setStrokeColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.045))
    ctx.setLineWidth(2.5)
    for y in stride(from: 290.0, through: 730.0, by: 110.0) {
        ctx.move(to: CGPoint(x: 200, y: y))
        ctx.addLine(to: CGPoint(x: 824, y: y))
    }
    for x in stride(from: 312.0, through: 712.0, by: 133.3) {
        ctx.move(to: CGPoint(x: x, y: 210))
        ctx.addLine(to: CGPoint(x: x, y: 780))
    }
    ctx.strokePath()

    // Top instrument status bar: SSH prompt ">_" on left, 2 status pills on right
    ctx.saveGState()
    ctx.setLineCap(.round)
    ctx.setLineJoin(.round)
    ctx.setStrokeColor(CGColor(srgbRed: 0.57, green: 0.91, blue: 0.72, alpha: 0.92))
    ctx.setLineWidth(18)
    // '>' chevron
    ctx.move(to: CGPoint(x: 244, y: 762))
    ctx.addLine(to: CGPoint(x: 276, y: 736))
    ctx.addLine(to: CGPoint(x: 244, y: 710))
    // '_' cursor
    ctx.move(to: CGPoint(x: 298, y: 710))
    ctx.addLine(to: CGPoint(x: 342, y: 710))
    ctx.strokePath()
    ctx.restoreGState()

    // Status indicator pill dots on top-right
    let mintDot = CGRect(x: 742, y: 724, width: 24, height: 24)
    ctx.setFillColor(CGColor(srgbRed: 0.57, green: 0.91, blue: 0.72, alpha: 0.95))
    ctx.fillEllipse(in: mintDot)
    let blueDot = CGRect(x: 698, y: 724, width: 24, height: 24)
    ctx.setFillColor(CGColor(srgbRed: 0.46, green: 0.71, blue: 0.94, alpha: 0.65))
    ctx.fillEllipse(in: blueDot)

    // 3. Glowing Mint-Emerald Server Telemetry Waveform + Area Fill
    let wavePoints: [CGPoint] = [
        CGPoint(x: 212, y: 416),
        CGPoint(x: 326, y: 416),
        CGPoint(x: 376, y: 468),
        CGPoint(x: 422, y: 340),
        CGPoint(x: 486, y: 632),
        CGPoint(x: 548, y: 298),
        CGPoint(x: 604, y: 506),
        CGPoint(x: 656, y: 438),
        CGPoint(x: 804, y: 438)
    ]

    // Area under waveform
    ctx.saveGState()
    let areaPath = CGMutablePath()
    areaPath.move(to: CGPoint(x: wavePoints.first!.x, y: 200))
    for pt in wavePoints { areaPath.addLine(to: pt) }
    areaPath.addLine(to: CGPoint(x: wavePoints.last!.x, y: 200))
    areaPath.closeSubpath()
    ctx.addPath(areaPath)
    ctx.clip()
    let areaGrad = CGGradient(
        colorsSpace: colorSpace,
        colors: [
            CGColor(srgbRed: 0.45, green: 0.92, blue: 0.68, alpha: 0.0),
            CGColor(srgbRed: 0.45, green: 0.92, blue: 0.68, alpha: 0.28)
        ] as CFArray,
        locations: [0.0, 1.0]
    )!
    ctx.drawLinearGradient(areaGrad, start: CGPoint(x: 512, y: 210), end: CGPoint(x: 512, y: 640), options: [])
    ctx.restoreGState()

    // Crisp glowing waveform stroke
    let linePath = CGMutablePath()
    linePath.move(to: wavePoints[0])
    for pt in wavePoints.dropFirst() { linePath.addLine(to: pt) }

    ctx.saveGState()
    ctx.setShadow(offset: .zero, blur: 28, color: CGColor(srgbRed: 0.45, green: 0.95, blue: 0.70, alpha: 0.65))
    ctx.setLineCap(.round)
    ctx.setLineJoin(.round)
    ctx.setLineWidth(28)
    ctx.setStrokeColor(CGColor(srgbRed: 0.58, green: 0.94, blue: 0.74, alpha: 1))
    ctx.addPath(linePath)
    ctx.strokePath()
    ctx.restoreGState()

    // Terminal live endpoint pulse dot at right end of waveform
    let endPt = wavePoints.last!
    ctx.saveGState()
    ctx.setFillColor(CGColor(srgbRed: 0.58, green: 0.94, blue: 0.74, alpha: 0.26))
    ctx.fillEllipse(in: CGRect(x: endPt.x - 28, y: endPt.y - 28, width: 56, height: 56))
    ctx.setFillColor(CGColor(srgbRed: 0.85, green: 1.0, blue: 0.92, alpha: 1))
    ctx.fillEllipse(in: CGRect(x: endPt.x - 13, y: endPt.y - 13, width: 26, height: 26))
    ctx.restoreGState()

    ctx.restoreGState() // end screen clip

    // Screen subtle border
    NSColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.09).setStroke()
    screenPath.lineWidth = 3
    screenPath.stroke()

    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])!
}

func addBezierClip(_ path: NSBezierPath, to ctx: CGContext) {
    let cgPath = CGMutablePath()
    var points = [NSPoint](repeating: .zero, count: 3)
    for i in 0..<path.elementCount {
        let type = path.element(at: i, associatedPoints: &points)
        switch type {
        case .moveTo: cgPath.move(to: points[0])
        case .lineTo: cgPath.addLine(to: points[0])
        case .curveTo, .cubicCurveTo: cgPath.addCurve(to: points[2], control1: points[0], control2: points[1])
        case .quadraticCurveTo: cgPath.addQuadCurve(to: points[1], control: points[0])
        case .closePath: cgPath.closeSubpath()
        @unknown default: break
        }
    }
    ctx.addPath(cgPath)
    ctx.clip()
}

// Official Apple ICNS PNG chunk types (16px through 1024px @2x Retina).
let icnsChunks: [(String, Int)] = [
    ("icp4", 16),
    ("icp5", 32),
    ("ic11", 32),   // 16x16@2x
    ("icp6", 64),
    ("ic12", 64),   // 32x32@2x
    ("ic07", 128),
    ("ic08", 256),
    ("ic13", 256),  // 128x128@2x
    ("ic09", 512),
    ("ic14", 512),  // 256x256@2x
    ("ic10", 1024)  // 512x512@2x
]

var pngCache: [Int: Data] = [:]
func png(for size: Int) -> Data {
    if let existing = pngCache[size] { return existing }
    let generated = renderIcon(pixelSize: size)
    pngCache[size] = generated
    return generated
}

var body = Data()
for (fourCC, pixels) in icnsChunks {
    let payload = png(for: pixels)
    let typeBytes = Array(fourCC.utf8)
    precondition(typeBytes.count == 4)
    body.append(contentsOf: typeBytes)
    var chunkLength = UInt32(8 + payload.count).bigEndian
    withUnsafeBytes(of: &chunkLength) { body.append(contentsOf: $0) }
    body.append(payload)
}

var icnsData = Data("icns".utf8)
var totalLength = UInt32(8 + body.count).bigEndian
withUnsafeBytes(of: &totalLength) { icnsData.append(contentsOf: $0) }
icnsData.append(body)

try png(for: 1024).write(to: previewPNG)
try icnsData.write(to: outputICNS, options: .atomic)
try? FileManager.default.removeItem(at: iconsetDir)

guard let loaded = NSImage(contentsOf: outputICNS), loaded.representations.count >= 6 else {
    fputs("Failed to verify generated AppIcon.icns\n", stderr)
    exit(1)
}
print("Generated \(outputICNS.path) (\(loaded.representations.count) representations)")
