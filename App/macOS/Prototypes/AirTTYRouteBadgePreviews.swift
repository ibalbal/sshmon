import SwiftUI

#Preview("Mac route states and route switching") {
    AirTTYRouteBadgePrototype(scene: .states)
        .frame(width: 780, height: 730)
}

#Preview("Mac workbench locations") {
    AirTTYRouteBadgePrototype(scene: .sidebar)
        .frame(width: 780, height: 550)
}

#Preview("Mac route details") {
    AirTTYRouteBadgePrototype(scene: .details, rendersDetailContent: true)
        .fixedSize()
}
