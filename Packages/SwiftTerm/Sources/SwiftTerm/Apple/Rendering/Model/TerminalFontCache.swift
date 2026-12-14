import Foundation
#if canImport(CoreText) && canImport(CoreGraphics)
import CoreGraphics
import CoreText

/// Render-thread-owned CoreText font resolver & identity cache (macOS + iOS, zero AppKit/UIKit).
///
/// Retains every cached `CTFont` alongside its `ObjectIdentifier` so freed pointers can never
/// ABA-collide across font or scale changes.
final class TerminalFontCache {
    static let maxVariantEntries = 64
    static let maxIdentityEntries = 256

    struct FontIdentity: Equatable, Sendable {
        let postScriptName: String
        let pointSize: Double
        let isColorHint: Bool
    }

    struct FontMetrics: Equatable, Sendable {
        let underlinePosition: Double
        let underlineThickness: Double
        let xHeight: Double
    }

    private struct VariantKey: Hashable {
        let description: TerminalFontDescription
        let isBold: Bool
        let isItalic: Bool
    }

    private struct IdentityEntry {
        let sourceFont: CTFont
        let identity: FontIdentity
    }

    private var variantCache: [VariantKey: CTFont] = [:]
    private var identityCache: [ObjectIdentifier: IdentityEntry] = [:]
    private var metricsCache: [ObjectIdentifier: (sourceFont: CTFont, metrics: FontMetrics)] = [:]

    func font(
        for description: TerminalFontDescription,
        isBold: Bool,
        isItalic: Bool
    ) -> CTFont {
        let key = VariantKey(description: description, isBold: isBold, isItalic: isItalic)
        if let cached = variantCache[key] {
            return cached
        }
        if variantCache.count >= Self.maxVariantEntries {
            variantCache.removeAll(keepingCapacity: true)
        }
        let built = buildFont(description: description, isBold: isBold, isItalic: isItalic)
        variantCache[key] = built
        return built
    }

    func identity(for font: CTFont) -> FontIdentity {
        let id = ObjectIdentifier(font)
        if let cached = identityCache[id], cached.sourceFont === font {
            return cached.identity
        }
        if identityCache.count >= Self.maxIdentityEntries {
            identityCache.removeAll(keepingCapacity: true)
        }
        let traits = CTFontGetSymbolicTraits(font)
        let info = FontIdentity(
            postScriptName: CTFontCopyPostScriptName(font) as String,
            pointSize: Double(CTFontGetSize(font)),
            isColorHint: traits.contains(.traitColorGlyphs)
        )
        identityCache[id] = IdentityEntry(sourceFont: font, identity: info)
        return info
    }

    func scaledPointSizeMilli(for font: CTFont, scale: Double) -> Int {
        let info = identity(for: font)
        return max(1, Int((info.pointSize * max(1.0, scale) * 1000.0).rounded()))
    }

    func metrics(for font: CTFont) -> FontMetrics {
        let id = ObjectIdentifier(font)
        if let cached = metricsCache[id], cached.sourceFont === font {
            return cached.metrics
        }
        if metricsCache.count >= Self.maxIdentityEntries {
            metricsCache.removeAll(keepingCapacity: true)
        }
        let result = FontMetrics(
            underlinePosition: Double(CTFontGetUnderlinePosition(font)),
            underlineThickness: max(0.5, Double(CTFontGetUnderlineThickness(font))),
            xHeight: max(1.0, Double(CTFontGetXHeight(font)))
        )
        metricsCache[id] = (sourceFont: font, metrics: result)
        return result
    }

    func reset() {
        variantCache.removeAll(keepingCapacity: true)
        identityCache.removeAll(keepingCapacity: true)
        metricsCache.removeAll(keepingCapacity: true)
    }

    // MARK: - CoreText Construction

    private func buildFont(
        description: TerminalFontDescription,
        isBold: Bool,
        isItalic: Bool
    ) -> CTFont {
        let size = CGFloat(description.pointSize)
        var base = resolveBaseFont(description: description, size: size)

        if !description.fallbackFamilies.isEmpty {
            let cascadeDescriptors: [CTFontDescriptor] = description.fallbackFamilies.compactMap { family in
                let trimmed = family.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { return nil }
                let attrs: [CFString: Any] = [
                    kCTFontFamilyNameAttribute: trimmed as CFString,
                    kCTFontSizeAttribute: size
                ]
                return CTFontDescriptorCreateWithAttributes(attrs as CFDictionary)
            }
            if !cascadeDescriptors.isEmpty {
                let cascadeAttrs: [CFString: Any] = [
                    kCTFontCascadeListAttribute: cascadeDescriptors as CFArray
                ]
                let cascadeDescriptor = CTFontDescriptorCreateWithAttributes(cascadeAttrs as CFDictionary)
                base = CTFontCreateCopyWithAttributes(base, 0.0, nil, cascadeDescriptor)
            }
        }

        var desiredTraits: CTFontSymbolicTraits = []
        if isBold { desiredTraits.insert(.traitBold) }
        if isItalic { desiredTraits.insert(.traitItalic) }
        guard !desiredTraits.isEmpty else { return base }

        if let styled = CTFontCreateCopyWithSymbolicTraits(base, 0.0, nil, desiredTraits, desiredTraits) {
            return styled
        }
        if isBold && isItalic {
            if let boldOnly = CTFontCreateCopyWithSymbolicTraits(base, 0.0, nil, .traitBold, .traitBold) {
                return boldOnly
            }
            if let italicOnly = CTFontCreateCopyWithSymbolicTraits(base, 0.0, nil, .traitItalic, .traitItalic) {
                return italicOnly
            }
        }
        return base
    }

    private func resolveBaseFont(description: TerminalFontDescription, size: CGFloat) -> CTFont {
        if let postScript = description.postScriptName?.trimmingCharacters(in: .whitespacesAndNewlines),
           !postScript.isEmpty {
            let descriptor = CTFontDescriptorCreateWithAttributes(
                [kCTFontNameAttribute: postScript as CFString, kCTFontSizeAttribute: size] as CFDictionary
            )
            if let matched = CTFontDescriptorCreateMatchingFontDescriptor(descriptor, nil) {
                return CTFontCreateWithFontDescriptor(matched, size, nil)
            }
        }

        let family = description.familyName.trimmingCharacters(in: .whitespacesAndNewlines)
        if !family.isEmpty {
            let descriptor = CTFontDescriptorCreateWithAttributes(
                [kCTFontFamilyNameAttribute: family as CFString, kCTFontSizeAttribute: size] as CFDictionary
            )
            if let matched = CTFontDescriptorCreateMatchingFontDescriptor(descriptor, nil) {
                return CTFontCreateWithFontDescriptor(matched, size, nil)
            }
        }

        if let fixedPitch = CTFontCreateUIFontForLanguage(.userFixedPitch, size, nil) {
            return fixedPitch
        }
        return CTFontCreateWithName("Menlo-Regular" as CFString, size, nil)
    }
}
#endif
