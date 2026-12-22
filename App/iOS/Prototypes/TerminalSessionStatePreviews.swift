import SwiftUI

#Preview("iPhone terminal page") {
    TerminalSessionStatePrototype(scene: .terminal, platformStyle: .iPhone)
        .environment(\.locale, Locale(identifier: "zh-Hans"))
}

#Preview("iPad split terminal panes") {
    TerminalSessionStatePrototype(scene: .terminal, platformStyle: .iPadSplit)
        .environment(\.locale, Locale(identifier: "zh-Hans"))
}

#Preview("iOS session states matrix") {
    TerminalSessionStatePrototype(scene: .states, platformStyle: .iPhone)
        .environment(\.locale, Locale(identifier: "zh-Hans"))
}

#Preview("iOS lifecycle actions") {
    TerminalSessionStatePrototype(scene: .lifecycle, platformStyle: .iPhone)
        .environment(\.locale, Locale(identifier: "zh-Hans"))
}

#Preview("iOS archive details sheet") {
    TerminalSessionStatePrototype(scene: .details, platformStyle: .iPhone, rendersDetailContent: true)
        .environment(\.locale, Locale(identifier: "zh-Hans"))
}
