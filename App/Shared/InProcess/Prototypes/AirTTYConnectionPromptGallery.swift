import SwiftUI

struct AirTTYConnectionPromptGallery: View {
    @State private var index = AirTTYConnectionPromptScene.snapshots.firstIndex {
        if case .backgroundQueue = $0 { return true }
        return false
    } ?? 0
    @State private var chinese = false

    private var language: AirTTYPrototypeLanguage { chinese ? .chinese : .english }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Picker(language.text("preview.scene"), selection: $index) {
                    ForEach(Array(AirTTYConnectionPromptScene.snapshots.enumerated()), id: \.offset) { offset, scene in
                        Text(scene.snapshotPath).tag(offset)
                    }
                }
                .pickerStyle(.menu)
                Spacer(minLength: 8)
                Toggle("中文", isOn: $chinese).toggleStyle(.switch)
            }
            .padding(12)
            Divider()
            AirTTYConnectionPromptPrototype(
                scene: AirTTYConnectionPromptScene.snapshots[index],
                language: language,
                showsSnapshotControl: true
            )
            .id("\(index)-\(language.rawValue)")
        }
    }
}
