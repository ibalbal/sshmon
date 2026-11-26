#!/usr/bin/env swift
import AppKit
import CoreGraphics
import Foundation
import ImageIO

let root = URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
let macAppIconSet = root.appendingPathComponent("App/macOS/Resources/Assets.xcassets/AppIcon.appiconset", isDirectory: true)
let iosAppIconSet = root.appendingPathComponent("App/iOS/Resources/Assets.xcassets/AppIcon.appiconset", isDirectory: true)
let watchAssetsRoot = root.appendingPathComponent("App/watchOS/Resources/Assets.xcassets", isDirectory: true)
let watchAccentColorSet = watchAssetsRoot.appendingPathComponent("AccentColor.colorset", isDirectory: true)
let watchAppIconSet = watchAssetsRoot.appendingPathComponent("AppIcon.appiconset", isDirectory: true)
let previewPNG = root.appendingPathComponent(".build/app-icon-preview.png")

for dir in [macAppIconSet, iosAppIconSet, watchAccentColorSet, watchAppIconSet, previewPNG.deletingLastPathComponent()] {
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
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

/// Encodes `cgImage` as PNG; when `opaque` is true, strips the alpha channel via an RGB
/// `noneSkipLast` bitmap context so App Store Connect (`ITMS-90717`) accepts iOS & watchOS icons.
func encodePNG(_ cgImage: CGImage, pixelSize: Int, opaque: Bool) -> Data {
    let imageToEncode: CGImage
    if opaque {
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
        let rgbCtx = CGContext(
            data: nil,
            width: pixelSize,
            height: pixelSize,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        )!
        rgbCtx.draw(cgImage, in: CGRect(x: 0, y: 0, width: pixelSize, height: pixelSize))
        imageToEncode = rgbCtx.makeImage()!
    } else {
        imageToEncode = cgImage
    }
    let data = NSMutableData()
    let dest = CGImageDestinationCreateWithData(data, "public.png" as CFString, 1, nil)!
    let props: [CFString: Any] = opaque ? [kCGImagePropertyHasAlpha: false] : [:]
    CGImageDestinationAddImage(dest, imageToEncode, props as CFDictionary)
    precondition(CGImageDestinationFinalize(dest), "Failed to finalize PNG icon")
    return data as Data
}

func renderIcon(pixelSize: Int, fullBleed: Bool) -> Data {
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
    let chassisRect = fullBleed ? CGRect(x: 0, y: 0, width: 1024, height: 1024) : CGRect(x: 100, y: 100, width: 824, height: 824)
    let cornerRadius: CGFloat = fullBleed ? 0 : 185
    let chassisPath = NSBezierPath(roundedRect: chassisRect, xRadius: cornerRadius, yRadius: cornerRadius)

    if !fullBleed {
        ctx.saveGState()
        ctx.setShadow(offset: CGSize(width: 0, height: -18), blur: 36,
                      color: CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.42))
        NSColor(srgbRed: 0.08, green: 0.09, blue: 0.11, alpha: 1).setFill()
        chassisPath.fill()
        ctx.restoreGState()
    }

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
    ctx.drawLinearGradient(chassisGrad, start: CGPoint(x: 512, y: chassisRect.minY), end: CGPoint(x: 512, y: chassisRect.maxY), options: [])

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

    if !fullBleed {
        let innerRimRect = chassisRect.insetBy(dx: 3, dy: 3)
        let innerRimPath = NSBezierPath(roundedRect: innerRimRect, xRadius: 182, yRadius: 182)
        NSColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.14).setStroke()
        innerRimPath.lineWidth = 4
        innerRimPath.stroke()
    }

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

    ctx.saveGState()
    ctx.setLineCap(.round)
    ctx.setLineJoin(.round)
    ctx.setStrokeColor(CGColor(srgbRed: 0.57, green: 0.91, blue: 0.72, alpha: 0.92))
    ctx.setLineWidth(18)
    ctx.move(to: CGPoint(x: 244, y: 762))
    ctx.addLine(to: CGPoint(x: 276, y: 736))
    ctx.addLine(to: CGPoint(x: 244, y: 710))
    ctx.move(to: CGPoint(x: 298, y: 710))
    ctx.addLine(to: CGPoint(x: 342, y: 710))
    ctx.strokePath()
    ctx.restoreGState()

    ctx.setFillColor(CGColor(srgbRed: 0.57, green: 0.91, blue: 0.72, alpha: 0.95))
    ctx.fillEllipse(in: CGRect(x: 742, y: 724, width: 24, height: 24))
    ctx.setFillColor(CGColor(srgbRed: 0.46, green: 0.71, blue: 0.94, alpha: 0.65))
    ctx.fillEllipse(in: CGRect(x: 698, y: 724, width: 24, height: 24))

    let wavePoints: [CGPoint] = [
        CGPoint(x: 212, y: 416), CGPoint(x: 326, y: 416), CGPoint(x: 376, y: 468),
        CGPoint(x: 422, y: 340), CGPoint(x: 486, y: 632), CGPoint(x: 548, y: 298),
        CGPoint(x: 604, y: 506), CGPoint(x: 656, y: 438), CGPoint(x: 804, y: 438)
    ]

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

    let endPt = wavePoints.last!
    ctx.saveGState()
    ctx.setFillColor(CGColor(srgbRed: 0.58, green: 0.94, blue: 0.74, alpha: 0.26))
    ctx.fillEllipse(in: CGRect(x: endPt.x - 28, y: endPt.y - 28, width: 56, height: 56))
    ctx.setFillColor(CGColor(srgbRed: 0.85, green: 1.0, blue: 0.92, alpha: 1))
    ctx.fillEllipse(in: CGRect(x: endPt.x - 13, y: endPt.y - 13, width: 26, height: 26))
    ctx.restoreGState()

    ctx.restoreGState()
    NSColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.09).setStroke()
    screenPath.lineWidth = 3
    screenPath.stroke()

    NSGraphicsContext.restoreGraphicsState()
    return encodePNG(rep.cgImage!, pixelSize: pixelSize, opaque: fullBleed)
}

func writeJSON(_ object: [String: Any], to url: URL) throws {
    let data = try JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys])
    try data.write(to: url, options: .atomic)
}

let macSpecs: [(pt: Int, scale: Int, name: String)] = [
    (16, 1, "icon_16x16.png"),
    (16, 2, "icon_16x16@2x.png"),
    (32, 1, "icon_32x32.png"),
    (32, 2, "icon_32x32@2x.png"),
    (128, 1, "icon_128x128.png"),
    (128, 2, "icon_128x128@2x.png"),
    (256, 1, "icon_256x256.png"),
    (256, 2, "icon_256x256@2x.png"),
    (512, 1, "icon_512x512.png"),
    (512, 2, "icon_512x512@2x.png"),
]

var cache: [Int: Data] = [:]
for spec in macSpecs {
    let px = spec.pt * spec.scale
    let png = cache[px] ?? { let d = renderIcon(pixelSize: px, fullBleed: false); cache[px] = d; return d }()
    try png.write(to: macAppIconSet.appendingPathComponent(spec.name), options: .atomic)
}
try cache[1024]?.write(to: previewPNG, options: .atomic)

try writeJSON([
    "images": macSpecs.map { spec in
        [
            "filename": spec.name,
            "idiom": "mac",
            "scale": "\(spec.scale)x",
            "size": "\(spec.pt)x\(spec.pt)"
        ]
    },
    "info": ["author": "xcode", "version": 1]
], to: macAppIconSet.appendingPathComponent("Contents.json"))

let fullBleed1024 = renderIcon(pixelSize: 1024, fullBleed: true)

for (platform, iconSet) in [("ios", iosAppIconSet), ("watchos", watchAppIconSet)] {
    try fullBleed1024.write(to: iconSet.appendingPathComponent("AppIcon-1024.png"), options: .atomic)
    try writeJSON([
        "images": [
            [
                "filename": "AppIcon-1024.png",
                "idiom": "universal",
                "platform": platform,
                "size": "1024x1024"
            ]
        ],
        "info": ["author": "xcode", "version": 1]
    ], to: iconSet.appendingPathComponent("Contents.json"))
}

try writeJSON(["info": ["author": "xcode", "version": 1]], to: watchAssetsRoot.appendingPathComponent("Contents.json"))
try writeJSON([
    "colors": [
        [
            "color": [
                "color-space": "srgb",
                "components": ["alpha": "1.000", "blue": "0.620", "green": "0.851", "red": "0.220"]
            ],
            "idiom": "universal"
        ]
    ],
    "info": ["author": "xcode", "version": 1]
], to: watchAccentColorSet.appendingPathComponent("Contents.json"))

print("Generated Assets.xcassets AppIcon sets for macOS, iOS, and watchOS.")
