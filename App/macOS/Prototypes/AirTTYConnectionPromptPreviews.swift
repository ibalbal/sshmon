import SwiftUI

#Preview("Authentication Queue") {
    AirTTYConnectionPromptPrototype(scene: .backgroundQueue)
        .frame(width: 990, height: 640)
}

#Preview("Snapshot Removes an Active Prompt") {
    AirTTYConnectionPromptPrototype(scene: .foregroundQueue, showsSnapshotControl: true)
        .frame(width: 990, height: 640)
}

#Preview("Connection Prompt Gallery") {
    AirTTYConnectionPromptGallery()
        .frame(width: 990, height: 640)
}
