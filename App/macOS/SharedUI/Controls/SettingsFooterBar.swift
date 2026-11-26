import SwiftUI

struct SettingsFooterBar<Content: View>: View {
    @ViewBuilder var content: Content

    var body: some View {
        HStack(spacing: 10) {
            content
        }
        .padding(.horizontal, 18)
        .frame(height: 48)
        .frame(maxWidth: .infinity)
        .background(SettingsPalette.toolbar)
        .overlay(alignment: .top) {
            Rectangle().fill(SettingsPalette.divider).frame(height: 1)
        }
    }
}
