import Foundation

extension PixelSpriteDefinition {
    /// Builds the effective character -> RGBA palette for `appearance` and contrast setting.
    public func resolvedPalette(
        for appearance: PixelSpriteAppearance,
        increasedContrast: Bool = false
    ) -> [Character: PixelRGBA] {
        var merged = palette
        let overrides = appearance == .dark ? darkPaletteOverrides : lightPaletteOverrides
        for (k, v) in overrides {
            merged[k] = v
        }

        var result: [Character: PixelRGBA] = [:]
        result.reserveCapacity(merged.count)
        for (key, hex) in merged {
            guard key.count == 1, let ch = key.first, let rgba = PixelRGBA(hex: hex) else { continue }
            result[ch] = increasedContrast ? Self.boostedContrast(rgba, appearance: appearance) : rgba
        }
        return result
    }

    /// Rasterizes a frame into premultiplied-ready straight RGBA bytes (`width * height * 4`).
    ///
    /// When `adaptiveRim` is enabled, transparent pixels orthogonally adjacent to low-contrast
    /// silhouette edge pixels receive a subtle translucent contrast rim so dark outlines never
    /// disappear on `#1B1E22` and bright cream/white edges stay crisp on `#EEF0F4`.
    public func rasterizeRGBA(
        pose: PixelSpritePose,
        frameIndex: Int,
        appearance: PixelSpriteAppearance,
        increasedContrast: Bool = false,
        adaptiveRim: Bool = true
    ) -> [UInt8] {
        let width = gridSize.width
        let height = gridSize.height
        let pixelCount = width * height
        var pixels = Array(repeating: PixelRGBA.clear, count: pixelCount)

        if let frames = poses[pose] ?? poses[.idle], !frames.isEmpty {
            let safeIndex = min(max(0, frameIndex), frames.count - 1)
            let frame = frames[safeIndex]
            let lut = resolvedPalette(for: appearance, increasedContrast: increasedContrast)
            for (y, row) in frame.rows.prefix(height).enumerated() {
                for (x, ch) in row.prefix(width).enumerated() {
                    guard ch != "." && ch != " " else { continue }
                    if let color = lut[ch] {
                        pixels[y * width + x] = color
                    }
                }
            }
        }

        if adaptiveRim {
            let backdrop = appearance.referenceBackdrop
            let minContrast: Double = increasedContrast ? 2.8 : 1.95
            let rimColor: PixelRGBA = {
                switch (appearance, increasedContrast, pose == .offline) {
                case (.dark, true, _):
                    return PixelRGBA(r: 0xDC, g: 0xE6, b: 0xF5, a: 0x7A)
                case (.dark, false, true):
                    return PixelRGBA(r: 0xB8, g: 0xCA, b: 0xE0, a: 0x3C)
                case (.dark, false, false):
                    return PixelRGBA(r: 0xC6, g: 0xD8, b: 0xEE, a: 0x2C)
                case (.light, true, _):
                    return PixelRGBA(r: 0x14, g: 0x1C, b: 0x2A, a: 0x6A)
                case (.light, false, true):
                    return PixelRGBA(r: 0x2C, g: 0x36, b: 0x46, a: 0x2A)
                case (.light, false, false):
                    return PixelRGBA(r: 0x1A, g: 0x24, b: 0x36, a: 0x28)
                }
            }()

            let source = pixels
            let neighbors = [(-1, 0), (1, 0), (0, -1), (0, 1)]
            for y in 0..<height {
                for x in 0..<width {
                    let idx = y * width + x
                    guard source[idx].a == 0 else { continue }
                    var needsRim = false
                    for (dx, dy) in neighbors {
                        let nx = x + dx
                        let ny = y + dy
                        guard nx >= 0, nx < width, ny >= 0, ny < height else { continue }
                        let neighbor = source[ny * width + nx]
                        guard neighbor.a >= 200 else { continue }
                        if neighbor.contrastRatio(against: backdrop) < minContrast {
                            needsRim = true
                            break
                        }
                    }
                    if needsRim {
                        pixels[idx] = rimColor
                    }
                }
            }
        }

        var bytes = [UInt8](repeating: 0, count: pixelCount * 4)
        for i in 0..<pixelCount {
            let p = pixels[i]
            let base = i * 4
            // Premultiplied RGBA8888 matches CGImageAlphaInfo.premultipliedLast.
            if p.a == 255 {
                bytes[base] = p.r
                bytes[base + 1] = p.g
                bytes[base + 2] = p.b
                bytes[base + 3] = 255
            } else if p.a > 0 {
                let alpha = UInt16(p.a)
                bytes[base] = UInt8((UInt16(p.r) * alpha + 127) / 255)
                bytes[base + 1] = UInt8((UInt16(p.g) * alpha + 127) / 255)
                bytes[base + 2] = UInt8((UInt16(p.b) * alpha + 127) / 255)
                bytes[base + 3] = p.a
            }
        }
        return bytes
    }

    private static func boostedContrast(_ c: PixelRGBA, appearance: PixelSpriteAppearance) -> PixelRGBA {
        guard c.a > 0 else { return c }
        let lum = c.relativeLuminance
        switch appearance {
        case .dark:
            // Keep very dark ink dark, gently brighten mid/light pixels against #1B1E22.
            if lum < 0.04 { return c }
            let lift: Double = 1.12
            return PixelRGBA(
                r: UInt8(min(255, Int((Double(c.r) * lift).rounded()))),
                g: UInt8(min(255, Int((Double(c.g) * lift).rounded()))),
                b: UInt8(min(255, Int((Double(c.b) * lift).rounded()))),
                a: c.a
            )
        case .light:
            // Keep pure white speculars bright, gently deepen mid/dark tones against #EEF0F4.
            if lum > 0.88 { return c }
            let factor: Double = 0.88
            return PixelRGBA(
                r: UInt8(max(0, Int((Double(c.r) * factor).rounded()))),
                g: UInt8(max(0, Int((Double(c.g) * factor).rounded()))),
                b: UInt8(max(0, Int((Double(c.b) * factor).rounded()))),
                a: c.a
            )
        }
    }
}
