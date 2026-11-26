import SwiftUI

// MARK: - Semantic Dynamic Type Typography Tokens (`Font.TextStyle` + `relativeTo:`)

public enum MobileType {
    public static func scaled(
        _ size: CGFloat,
        relativeTo textStyle: Font.TextStyle,
        weight: Font.Weight = .regular,
        design: Font.Design = .default
    ) -> Font {
        if design == .monospaced {
            return Font.custom("Menlo", size: size, relativeTo: textStyle).weight(weight)
        }
        return Font.system(textStyle, design: design, weight: weight)
    }

    // Display & Numeric Instrument Readouts
    public static let heroMetric = Font.system(.largeTitle, design: .rounded, weight: .bold)
    public static let spotlightMetric = Font.system(.title, design: .rounded, weight: .bold)
    public static let tileMetric = Font.system(.title2, design: .rounded, weight: .bold)
    public static let cardMetric = Font.system(.title3, design: .rounded, weight: .bold)

    // Titles & Headings
    public static let pageTitle = Font.system(.title2, design: .default, weight: .bold)
    public static let title3 = Font.system(.title3, design: .default, weight: .bold)
    public static let headline = Font.system(.headline, design: .default, weight: .semibold)
    public static let cardTitle = Font.system(.callout, design: .default, weight: .semibold)
    public static let rowTitle = Font.system(.subheadline, design: .default, weight: .medium)

    // Body & Supporting Copy
    public static let body = Font.system(.body, design: .default, weight: .regular)
    public static let bodyStrong = Font.system(.body, design: .default, weight: .semibold)
    public static let callout = Font.system(.callout, design: .default, weight: .medium)
    public static let subheadline = Font.system(.subheadline, design: .default, weight: .regular)
    public static let subheadlineStrong = Font.system(.subheadline, design: .default, weight: .semibold)
    public static let footnote = Font.system(.footnote, design: .default, weight: .regular)
    public static let footnoteMedium = Font.system(.footnote, design: .default, weight: .medium)
    public static let footnoteStrong = Font.system(.footnote, design: .default, weight: .semibold)
    public static let footnoteBold = Font.system(.footnote, design: .default, weight: .bold)

    // Captions & Micro Badges
    public static let caption = Font.system(.caption, design: .default, weight: .regular)
    public static let captionMedium = Font.system(.caption, design: .default, weight: .medium)
    public static let captionStrong = Font.system(.caption, design: .default, weight: .semibold)
    public static let captionBold = Font.system(.caption, design: .default, weight: .bold)
    public static let badge = Font.system(.caption2, design: .rounded, weight: .bold)
    public static let micro = Font.system(.caption2, design: .default, weight: .semibold)

    // Monospaced Technical Readouts (scaled relative to `Font.TextStyle`)
    public static let monoHeadline = Font.system(.callout, design: .monospaced, weight: .bold)
    public static let monoSubheadline = Font.system(.subheadline, design: .monospaced, weight: .semibold)
    public static let monoFootnote = Font.system(.footnote, design: .monospaced, weight: .medium)
    public static let monoFootnoteStrong = Font.system(.footnote, design: .monospaced, weight: .semibold)
    public static let monoCaption = Font.system(.caption, design: .monospaced, weight: .medium)
    public static let monoCaptionStrong = Font.system(.caption, design: .monospaced, weight: .semibold)
    public static let monoMicro = scaled(10, relativeTo: .caption2, weight: .medium, design: .monospaced)
}
