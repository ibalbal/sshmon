import SwiftUI

extension Color {
    static let airttyConnectionActionFill = Color(red: 0.09, green: 0.32, blue: 0.64)

    static func airttyConnectionAttention(_ colorScheme: ColorScheme) -> Color {
        colorScheme == .dark
            ? Color(red: 0.45, green: 0.89, blue: 0.84)
            : Color(red: 0.00, green: 0.34, blue: 0.32)
    }
}

extension View {
    func airttyConnectionPromptFont(
        _ style: Font.TextStyle,
        weight: Font.Weight = .regular,
        design: Font.Design = .default
    ) -> some View {
        modifier(AirTTYConnectionPromptTypography(style: style, weight: weight, design: design))
    }
}

private struct AirTTYConnectionPromptTypography: ViewModifier {
    let style: Font.TextStyle
    let weight: Font.Weight
    let design: Font.Design

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    func body(content: Content) -> some View {
        #if os(macOS)
        // macOS leaves semantic fonts unchanged when the Dynamic Type environment changes.
        content.font(.system(size: max(10, pointSize * scale), weight: weight, design: design))
        #else
        content.font(.system(style, design: design, weight: weight))
        #endif
    }

    #if os(macOS)
    private var pointSize: CGFloat {
        switch style {
        case .largeTitle: 26
        case .title: 22
        case .title2: 17
        case .title3: 15
        case .body, .headline: 13
        case .callout, .subheadline: 12
        case .footnote, .caption: 11
        case .caption2: 10
        @unknown default: 13
        }
    }

    private var scale: CGFloat {
        switch dynamicTypeSize {
        case .xSmall: 0.85
        case .small: 0.9
        case .medium: 0.95
        case .large: 1
        case .xLarge: 1.1
        case .xxLarge: 1.2
        case .xxxLarge: 1.3
        case .accessibility1: 1.4
        case .accessibility2: 1.55
        case .accessibility3: 1.7
        case .accessibility4: 1.85
        case .accessibility5: 2
        @unknown default: 1
        }
    }
    #endif
}
