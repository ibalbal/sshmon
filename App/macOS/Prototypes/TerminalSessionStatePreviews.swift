import SwiftUI

#Preview("Mac terminal session window") {
    TerminalSessionStatePrototype(scene: .terminal, platformStyle: .macOS)
        .frame(width: 960, height: 600)
        .environment(\.locale, Locale(identifier: "zh-Hans"))
}

#Preview("Mac session states matrix") {
    TerminalSessionStatePrototype(scene: .states, platformStyle: .macOS)
        .frame(width: 820, height: 900)
        .environment(\.locale, Locale(identifier: "zh-Hans"))
}

#Preview("Mac lifecycle confirmations") {
    TerminalSessionStatePrototype(scene: .lifecycle, platformStyle: .macOS)
        .frame(width: 860, height: 760)
        .environment(\.locale, Locale(identifier: "zh-Hans"))
}

#Preview("Mac archive details popover") {
    TerminalSessionStatePrototype(scene: .details, platformStyle: .macOS, rendersDetailContent: true)
        .fixedSize()
        .environment(\.locale, Locale(identifier: "zh-Hans"))
}
