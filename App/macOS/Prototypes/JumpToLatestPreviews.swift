import SwiftUI

#Preview("Mac jump to latest · new output") {
    JumpToLatestPrototype(scene: .newOutput, platformStyle: .macOS)
        .frame(width: 980, height: 620)
        .environment(\.locale, Locale(identifier: "zh-Hans"))
}

#Preview("Mac jump to latest · reading") {
    JumpToLatestPrototype(scene: .reading, platformStyle: .macOS)
        .frame(width: 980, height: 620)
        .environment(\.locale, Locale(identifier: "zh-Hans"))
}

#Preview("Mac scroll-on-input setting") {
    JumpToLatestPrototype(scene: .settings, platformStyle: .macOS)
        .frame(width: 980, height: 620)
        .environment(\.locale, Locale(identifier: "zh-Hans"))
}
