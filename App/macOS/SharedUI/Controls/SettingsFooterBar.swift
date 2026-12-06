import SwiftUI

struct SettingsFooterBar<Content: View>: View {
    @ViewBuilder var content: Content
    @Environment(\.settingsCreationLayout) private var layout

    var body: some View {
        HStack(spacing: 10) {
            content
        }
        .padding(.horizontal, layout.isForm ? 22 : 18)
        .frame(height: layout.isForm ? 56 : 48)
        .frame(maxWidth: .infinity)
        .background(SettingsPalette.toolbar)
        .overlay(alignment: .top) {
            Rectangle().fill(SettingsPalette.divider).frame(height: 1)
        }
    }
}
