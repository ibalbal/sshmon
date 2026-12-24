import SwiftUI

#Preview("iPhone jump to latest · new output") {
    JumpToLatestPrototype(scene: .newOutput, platformStyle: .iPhone)
        .environment(\.locale, Locale(identifier: "zh-Hans"))
}

#Preview("iPhone jump to latest · reading") {
    JumpToLatestPrototype(scene: .reading, platformStyle: .iPhone)
        .environment(\.locale, Locale(identifier: "zh-Hans"))
}

#Preview("iPhone scroll-on-input setting") {
    JumpToLatestPrototype(scene: .settings, platformStyle: .iPhone)
        .environment(\.locale, Locale(identifier: "zh-Hans"))
}
