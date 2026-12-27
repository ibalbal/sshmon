import SwiftUI

/// Target platform visual style rendered by the ACC-00-H prototypes.
enum RemoteAccessPlatformStyle: String, CaseIterable, Sendable {
    case macOS
    case iPhone

    var filePrefix: String {
        switch self {
        case .macOS: "macos"
        case .iPhone: "iphone"
        }
    }

    var minControlTarget: CGFloat {
        switch self {
        case .macOS: 28
        case .iPhone: 44
        }
    }

    var pagePadding: CGFloat {
        switch self {
        case .macOS: 20
        case .iPhone: 14
        }
    }

    var cardPadding: CGFloat {
        switch self {
        case .macOS: 16
        case .iPhone: 13
        }
    }

    var sectionSpacing: CGFloat {
        switch self {
        case .macOS: 14
        case .iPhone: 12
        }
    }
}

/// Supported prototype copy locales (verified independently of process locale).
enum RemoteAccessPrototypeLocale: String, CaseIterable, Sendable {
    case zhHans = "zh-Hans"
    case en = "en"

    var locale: Locale { Locale(identifier: rawValue) }
}

/// Exact sRGB RGBA representation so SwiftUI views and WCAG AA contrast tests
/// consume the single source of truth for every surface, overlay, and ink token.
struct RemoteAccessRGBA: Equatable, Sendable {
    let red: Double
    let green: Double
    let blue: Double
    let alpha: Double

    init(_ r: Double, _ g: Double, _ b: Double, _ a: Double = 1.0) {
        self.red = r
        self.green = g
        self.blue = b
        self.alpha = a
    }

    var color: Color {
        Color(.sRGB, red: red, green: green, blue: blue, opacity: alpha)
    }

    func withAlpha(_ newAlpha: Double) -> Self {
        Self(red, green, blue, newAlpha)
    }

    /// Standard sRGB source-over alpha composite against an opaque backdrop.
    func over(_ backdrop: Self) -> Self {
        let a = alpha
        return Self(
            red * a + backdrop.red * (1 - a),
            green * a + backdrop.green * (1 - a),
            blue * a + backdrop.blue * (1 - a),
            1.0
        )
    }

    var relativeLuminance: Double {
        func linearize(_ c: Double) -> Double {
            c <= 0.03928 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * linearize(red) + 0.7152 * linearize(green) + 0.0722 * linearize(blue)
    }

    func contrastRatio(against background: Self) -> Double {
        let l1 = max(relativeLuminance, background.relativeLuminance)
        let l2 = min(relativeLuminance, background.relativeLuminance)
        return (l1 + 0.05) / (l2 + 0.05)
    }
}

/// WCAG 2.1 AA verified semantic color tokens for ACC-00-H prototypes.
/// Every rendered text/foreground pair — across card, insetWell, menuBar, terminalCanvas,
/// and layered alpha-tinted callouts/badges — is asserted >= 4.5:1 in `RemoteAccessPrototypeTests`.
enum RemoteAccessPalette {
    static func windowCanvasRGBA(_ scheme: ColorScheme) -> RemoteAccessRGBA {
        scheme == .dark ? RemoteAccessRGBA(0.078, 0.090, 0.110) : RemoteAccessRGBA(0.960, 0.965, 0.973)
    }

    static func cardRGBA(_ scheme: ColorScheme) -> RemoteAccessRGBA {
        scheme == .dark ? RemoteAccessRGBA(0.110, 0.125, 0.153) : RemoteAccessRGBA(1.0, 1.0, 1.0)
    }

    static func insetWellRGBA(_ scheme: ColorScheme) -> RemoteAccessRGBA {
        scheme == .dark ? RemoteAccessRGBA(0.141, 0.161, 0.196) : RemoteAccessRGBA(0.933, 0.941, 0.957)
    }

    static func menuBarRGBA(_ scheme: ColorScheme) -> RemoteAccessRGBA {
        scheme == .dark ? RemoteAccessRGBA(0.102, 0.114, 0.137) : RemoteAccessRGBA(0.918, 0.925, 0.941)
    }

    static func terminalCanvasRGBA(_ scheme: ColorScheme) -> RemoteAccessRGBA {
        scheme == .dark ? RemoteAccessRGBA(0.055, 0.067, 0.086) : RemoteAccessRGBA(0.976, 0.980, 0.984)
    }

    static func primaryInkRGBA(_ scheme: ColorScheme) -> RemoteAccessRGBA {
        scheme == .dark ? RemoteAccessRGBA(0.945, 0.953, 0.965) : RemoteAccessRGBA(0.078, 0.098, 0.125)
    }

    static func secondaryInkRGBA(_ scheme: ColorScheme) -> RemoteAccessRGBA {
        scheme == .dark ? RemoteAccessRGBA(0.651, 0.690, 0.749) : RemoteAccessRGBA(0.294, 0.333, 0.388)
    }

    static func tertiaryInkRGBA(_ scheme: ColorScheme) -> RemoteAccessRGBA {
        scheme == .dark ? RemoteAccessRGBA(0.580, 0.627, 0.698) : RemoteAccessRGBA(0.337, 0.376, 0.439)
    }

    /// AirTTY's reserved "Needs You" signal — exclusively for live confirmation prompts.
    static func needsYouRGBA(_ scheme: ColorScheme) -> RemoteAccessRGBA {
        scheme == .dark ? RemoteAccessRGBA(0.416, 0.890, 0.847) : RemoteAccessRGBA(0.000, 0.353, 0.333)
    }

    static let actionFillRGBA = RemoteAccessRGBA(0.082, 0.329, 0.659) // #1554A8 (7.34:1 with white)

    static func actionTextRGBA(_ scheme: ColorScheme) -> RemoteAccessRGBA {
        scheme == .dark ? RemoteAccessRGBA(0.451, 0.702, 1.000) : RemoteAccessRGBA(0.075, 0.306, 0.620)
    }

    static func safeMintRGBA(_ scheme: ColorScheme) -> RemoteAccessRGBA {
        scheme == .dark ? RemoteAccessRGBA(0.431, 0.878, 0.659) : RemoteAccessRGBA(0.039, 0.420, 0.278)
    }

    /// Solid emerald fill paired with white ink (6.54:1 in both light and dark appearances).
    static let safeMintFillRGBA = RemoteAccessRGBA(0.039, 0.420, 0.278) // #0A6B47

    static func warningAmberRGBA(_ scheme: ColorScheme) -> RemoteAccessRGBA {
        scheme == .dark ? RemoteAccessRGBA(0.949, 0.690, 0.400) : RemoteAccessRGBA(0.580, 0.290, 0.047)
    }

    static func destructiveCoralRGBA(_ scheme: ColorScheme) -> RemoteAccessRGBA {
        scheme == .dark ? RemoteAccessRGBA(1.000, 0.522, 0.502) : RemoteAccessRGBA(0.725, 0.110, 0.110)
    }

    static func destructiveFillRGBA(_ scheme: ColorScheme) -> RemoteAccessRGBA {
        scheme == .dark ? RemoteAccessRGBA(0.788, 0.165, 0.165) : RemoteAccessRGBA(0.725, 0.110, 0.110)
    }

    static func privacyIndigoRGBA(_ scheme: ColorScheme) -> RemoteAccessRGBA {
        scheme == .dark ? RemoteAccessRGBA(0.639, 0.659, 1.000) : RemoteAccessRGBA(0.231, 0.220, 0.659)
    }

    static func softTintAlpha(_ scheme: ColorScheme) -> Double {
        scheme == .dark ? 0.14 : 0.10
    }

    // MARK: SwiftUI Color accessors

    static func windowCanvas(_ scheme: ColorScheme) -> Color { windowCanvasRGBA(scheme).color }
    static func card(_ scheme: ColorScheme) -> Color { cardRGBA(scheme).color }
    static func insetWell(_ scheme: ColorScheme) -> Color { insetWellRGBA(scheme).color }
    static func menuBar(_ scheme: ColorScheme) -> Color { menuBarRGBA(scheme).color }
    static func terminalCanvas(_ scheme: ColorScheme) -> Color { terminalCanvasRGBA(scheme).color }
    static func primaryInk(_ scheme: ColorScheme) -> Color { primaryInkRGBA(scheme).color }
    static func secondaryInk(_ scheme: ColorScheme) -> Color { secondaryInkRGBA(scheme).color }
    static func tertiaryInk(_ scheme: ColorScheme) -> Color { tertiaryInkRGBA(scheme).color }
    static func needsYou(_ scheme: ColorScheme) -> Color { needsYouRGBA(scheme).color }
    static let actionFill: Color = actionFillRGBA.color
    static func actionText(_ scheme: ColorScheme) -> Color { actionTextRGBA(scheme).color }
    static func safeMint(_ scheme: ColorScheme) -> Color { safeMintRGBA(scheme).color }
    static let safeMintFill: Color = safeMintFillRGBA.color
    static func warningAmber(_ scheme: ColorScheme) -> Color { warningAmberRGBA(scheme).color }
    static func destructiveCoral(_ scheme: ColorScheme) -> Color { destructiveCoralRGBA(scheme).color }
    static func destructiveFill(_ scheme: ColorScheme) -> Color { destructiveFillRGBA(scheme).color }
    static func privacyIndigo(_ scheme: ColorScheme) -> Color { privacyIndigoRGBA(scheme).color }

    static func border(_ scheme: ColorScheme, contrast: ColorSchemeContrast) -> Color {
        let alpha: Double = contrast == .increased ? 0.42 : (scheme == .dark ? 0.14 : 0.12)
        return (scheme == .dark ? Color.white : Color.black).opacity(alpha)
    }

    static func divider(_ scheme: ColorScheme, contrast: ColorSchemeContrast) -> Color {
        let alpha: Double = contrast == .increased ? 0.28 : (scheme == .dark ? 0.10 : 0.09)
        return (scheme == .dark ? Color.white : Color.black).opacity(alpha)
    }

    static func softFill(_ color: Color, scheme: ColorScheme) -> Color {
        color.opacity(softTintAlpha(scheme))
    }

    static func softBorder(_ color: Color, scheme: ColorScheme, contrast: ColorSchemeContrast) -> Color {
        color.opacity(contrast == .increased ? 0.62 : (scheme == .dark ? 0.34 : 0.26))
    }
}

/// Faithful Apple HIG Dynamic Type point-size mapping (`typography.md › Specifications`).
/// iPhone uses Apple's exact iOS Large (default) and AX1–AX5 point sizes (e.g. AX2 Body = 33 pt,
/// Footnote = 27 pt); macOS uses macOS built-in sizes scaled for accessibility previews.
enum RemoteAccessTypographySpec {
    static func pointSize(
        for style: Font.TextStyle,
        platform: RemoteAccessPlatformStyle,
        dynamicTypeSize: DynamicTypeSize
    ) -> CGFloat {
        switch platform {
        case .iPhone:
            return iosPointSize(for: style, dynamicTypeSize: dynamicTypeSize)
        case .macOS:
            let base: CGFloat = switch style {
            case .largeTitle: 26
            case .title: 22
            case .title2: 17
            case .title3: 15
            case .headline, .body: 13
            case .callout: 12
            case .subheadline: 11
            case .footnote, .caption, .caption2: 10
            @unknown default: 13
            }
            let scale: CGFloat = switch dynamicTypeSize {
            case .xSmall: 0.85
            case .small: 0.90
            case .medium: 0.95
            case .large: 1.00
            case .xLarge: 1.10
            case .xxLarge: 1.20
            case .xxxLarge: 1.30
            case .accessibility1: 1.40
            case .accessibility2: 1.55
            case .accessibility3: 1.70
            case .accessibility4: 1.85
            case .accessibility5: 2.00
            @unknown default: 1.00
            }
            return max(10, base * scale)
        }
    }

    /// Proportional leading icon column width that grows with Dynamic Type so SF Symbols
    /// never collide with adjacent text at AX1–AX5 sizes.
    static func iconColumnWidth(
        for style: Font.TextStyle,
        platform: RemoteAccessPlatformStyle,
        dynamicTypeSize: DynamicTypeSize
    ) -> CGFloat {
        let pt = pointSize(for: style, platform: platform, dynamicTypeSize: dynamicTypeSize)
        return max(24, ceil(pt * 1.75))
    }

    private static func iosPointSize(for style: Font.TextStyle, dynamicTypeSize: DynamicTypeSize) -> CGFloat {
        switch dynamicTypeSize {
        case .accessibility1:
            switch style {
            case .largeTitle: 44; case .title: 38; case .title2: 34; case .title3: 31
            case .headline, .body: 28; case .callout: 26; case .subheadline: 25
            case .footnote: 23; case .caption: 22; case .caption2: 20
            @unknown default: 28
            }
        case .accessibility2:
            switch style {
            case .largeTitle: 48; case .title: 43; case .title2: 39; case .title3: 37
            case .headline, .body: 33; case .callout: 32; case .subheadline: 30
            case .footnote: 27; case .caption: 26; case .caption2: 24
            @unknown default: 33
            }
        case .accessibility3:
            switch style {
            case .largeTitle: 52; case .title: 48; case .title2: 44; case .title3: 43
            case .headline, .body: 40; case .callout: 38; case .subheadline: 36
            case .footnote: 33; case .caption: 32; case .caption2: 29
            @unknown default: 40
            }
        case .accessibility4:
            switch style {
            case .largeTitle: 56; case .title: 53; case .title2: 50; case .title3: 49
            case .headline, .body: 47; case .callout: 44; case .subheadline: 42
            case .footnote: 38; case .caption: 37; case .caption2: 34
            @unknown default: 47
            }
        case .accessibility5:
            switch style {
            case .largeTitle: 60; case .title: 58; case .title2: 56; case .title3: 55
            case .headline, .body: 53; case .callout: 51; case .subheadline: 49
            case .footnote: 44; case .caption: 43; case .caption2: 40
            @unknown default: 53
            }
        default:
            switch style {
            case .largeTitle: 34; case .title: 28; case .title2: 22; case .title3: 20
            case .headline, .body: 17; case .callout: 16; case .subheadline: 15
            case .footnote: 13; case .caption: 12; case .caption2: 11
            @unknown default: 17
            }
        }
    }
}

extension View {
    func remoteAccessFont(
        _ style: Font.TextStyle,
        weight: Font.Weight = .regular,
        design: Font.Design = .default,
        platform: RemoteAccessPlatformStyle
    ) -> some View {
        modifier(RemoteAccessTypographyModifier(
            style: style,
            weight: weight,
            design: design,
            platform: platform
        ))
    }
}

private struct RemoteAccessTypographyModifier: ViewModifier {
    let style: Font.TextStyle
    let weight: Font.Weight
    let design: Font.Design
    let platform: RemoteAccessPlatformStyle

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    func body(content: Content) -> some View {
        let size = RemoteAccessTypographySpec.pointSize(
            for: style,
            platform: platform,
            dynamicTypeSize: dynamicTypeSize
        )
        content.font(.system(size: size, weight: weight, design: design))
    }
}

/// Shared accessible badge pill (always pairs an SF Symbol with text — never color alone).
struct RemoteAccessBadgePill: View {
    let icon: String
    let label: String
    let tint: Color
    let platform: RemoteAccessPlatformStyle

    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        let cornerRadius: CGFloat = dynamicTypeSize.isAccessibilitySize ? 12 : 999
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Image(systemName: icon)
                .remoteAccessFont(.caption, weight: .semibold, platform: platform)
                .accessibilityHidden(true)
            Text(verbatim: label)
                .remoteAccessFont(.caption, weight: .semibold, platform: platform)
                .fixedSize(horizontal: false, vertical: true)
        }
        .foregroundStyle(tint)
        .padding(.horizontal, dynamicTypeSize.isAccessibilitySize ? 12 : 9)
        .padding(.vertical, dynamicTypeSize.isAccessibilitySize ? 6 : 4)
        .background(
            RemoteAccessPalette.softFill(tint, scheme: scheme),
            in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        )
        .overlay {
            RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                .strokeBorder(RemoteAccessPalette.softBorder(tint, scheme: scheme, contrast: contrast), lineWidth: 1)
        }
    }
}

/// Shared semantic callout box for security/privacy disclosures and status banners.
struct RemoteAccessCalloutBox: View {
    let icon: String
    let title: String?
    let message: String
    let tint: Color
    let platform: RemoteAccessPlatformStyle

    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: icon)
                .remoteAccessFont(.subheadline, weight: .semibold, platform: platform)
                .foregroundStyle(tint)
                .padding(.top, 2)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 4) {
                if let title, !title.isEmpty {
                    Text(verbatim: title)
                        .remoteAccessFont(.subheadline, weight: .semibold, platform: platform)
                        .foregroundStyle(tint)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Text(verbatim: message)
                    .remoteAccessFont(.footnote, platform: platform)
                    .foregroundStyle(RemoteAccessPalette.primaryInk(scheme))
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(12)
        .background(RemoteAccessPalette.softFill(tint, scheme: scheme), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(RemoteAccessPalette.softBorder(tint, scheme: scheme, contrast: contrast), lineWidth: 1)
        }
        .accessibilityElement(children: .combine)
    }
}

/// Passive SwiftUI layout-anchor preference for deterministic hit-target, icon-clearance,
/// and scrolled-viewport bounds auditing with zero runtime side effects.
enum RemoteAccessLayoutAnchor: String, Hashable, Sendable {
    case menuBarActivePill
    case clientCancelButton
    case capabilityIconTerminal
    case capabilityTitleTerminal
}

struct RemoteAccessLayoutFramesPreferenceKey: PreferenceKey {
    static let defaultValue: [RemoteAccessLayoutAnchor: CGRect] = [:]
    static func reduce(value: inout [RemoteAccessLayoutAnchor: CGRect], nextValue: () -> [RemoteAccessLayoutAnchor: CGRect]) {
        value.merge(nextValue(), uniquingKeysWith: { _, new in new })
    }
}

extension View {
    func reportRemoteAccessFrame(_ anchor: RemoteAccessLayoutAnchor) -> some View {
        background(
            GeometryReader { geo in
                Color.clear.preference(key: RemoteAccessLayoutFramesPreferenceKey.self, value: [anchor: geo.frame(in: .global)])
            }
        )
    }
}
