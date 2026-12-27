import Foundation
#if canImport(CoreText) && canImport(CoreGraphics)
import CoreGraphics
import CoreText

/// Render-thread-owned CoreText font resolver & interned wrapper cache (macOS + iOS, zero AppKit/UIKit).
///
/// Retains every cached `CTFont` alongside its `ObjectIdentifier` so freed pointers can never
/// ABA-collide across font or scale changes.
final class TerminalFontCache {
    static let maxVariantEntries = 64
    static let maxIdentityEntries = 256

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

    private var variantCache: [VariantKey: CTFont] = [:]
    private var glyphFontCache: [ObjectIdentifier: TerminalGlyphFont] = [:]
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

    func glyphFont(for font: CTFont) -> TerminalGlyphFont {
        let id = ObjectIdentifier(font)
        if let cached = glyphFontCache[id], cached.ctFont === font {
            return cached
        }
        if glyphFontCache.count >= Self.maxIdentityEntries {
            glyphFontCache.removeAll(keepingCapacity: true)
        }
        let wrapped = TerminalGlyphFont(ctFont: font)
        glyphFontCache[id] = wrapped
        return wrapped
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
        glyphFontCache.removeAll(keepingCapacity: true)
        metricsCache.removeAll(keepingCapacity: true)
    }

    // MARK: - CoreText Construction

    private func buildFont(
        description: TerminalFontDescription,
        isBold: Bool,
        isItalic: Bool
    ) -> CTFont {
        let size = CGFloat(description.pointSize)
        let base = Self.resolveBaseFont(description: description, size: size)
        let styled = resolveStyledVariant(of: base, isBold: isBold, isItalic: isItalic)
        return attachCascade(
            to: styled,
            fallbackFamilies: description.fallbackFamilies,
            size: size,
            isBold: isBold,
            isItalic: isItalic
        )
    }

    private func resolveStyledVariant(of base: CTFont, isBold: Bool, isItalic: Bool) -> CTFont {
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

    private func attachCascade(
        to font: CTFont,
        fallbackFamilies: [String],
        size: CGFloat,
        isBold: Bool,
        isItalic: Bool
    ) -> CTFont {
        guard !fallbackFamilies.isEmpty else { return font }

        var desiredTraits = CTFontGetSymbolicTraits(font).intersection([.traitBold, .traitItalic])
        if isBold { desiredTraits.insert(.traitBold) }
        if isItalic { desiredTraits.insert(.traitItalic) }

        let cascadeDescriptors: [CTFontDescriptor] = fallbackFamilies.compactMap { family in
            let trimmed = family.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return nil }
            return resolveFallbackDescriptor(family: trimmed, size: size, desiredTraits: desiredTraits)
        }
        guard !cascadeDescriptors.isEmpty else { return font }

        let cascadeAttrs: [CFString: Any] = [
            kCTFontCascadeListAttribute: cascadeDescriptors as CFArray
        ]
        let cascadeDescriptor = CTFontDescriptorCreateWithAttributes(cascadeAttrs as CFDictionary)
        return CTFontCreateCopyWithAttributes(font, 0.0, nil, cascadeDescriptor)
    }

    private func resolveFallbackDescriptor(
        family: String,
        size: CGFloat,
        desiredTraits: CTFontSymbolicTraits
    ) -> CTFontDescriptor {
        let baseDescriptor = CTFontDescriptorCreateWithAttributes([
            kCTFontFamilyNameAttribute: family as CFString,
            kCTFontSizeAttribute: size
        ] as CFDictionary)
        guard !desiredTraits.isEmpty else { return baseDescriptor }

        if let matched = matchFallbackDescriptor(baseDescriptor, traits: desiredTraits) {
            return matched
        }
        if desiredTraits.contains(.traitBold) && desiredTraits.contains(.traitItalic) {
            if let boldOnly = matchFallbackDescriptor(baseDescriptor, traits: .traitBold) {
                return boldOnly
            }
            if let italicOnly = matchFallbackDescriptor(baseDescriptor, traits: .traitItalic) {
                return italicOnly
            }
        }
        return baseDescriptor
    }

    private func matchFallbackDescriptor(
        _ baseDescriptor: CTFontDescriptor,
        traits: CTFontSymbolicTraits
    ) -> CTFontDescriptor? {
        guard let styled = CTFontDescriptorCreateCopyWithSymbolicTraits(baseDescriptor, traits, traits) else {
            return nil
        }
        let mandatoryAttributes = Set([kCTFontFamilyNameAttribute, kCTFontTraitsAttribute]) as CFSet
        return CTFontDescriptorCreateMatchingFontDescriptor(styled, mandatoryAttributes)
    }

    static func resolveBaseFont(description: TerminalFontDescription, size: CGFloat) -> CTFont {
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
