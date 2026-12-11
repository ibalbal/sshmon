import SwiftUI

#Preview("需要你") {
    AirTTYConnectionPromptPrototype(scene: .backgroundQueue, language: .chinese)
}

#Preview("核对主机指纹") {
    AirTTYConnectionPromptPrototype(scene: .authentication(.hostKeyChanged), language: .chinese)
}

#Preview("Connection Prompt Gallery") {
    AirTTYConnectionPromptGallery()
}
