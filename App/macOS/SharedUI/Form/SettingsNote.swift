import SwiftUI

struct SettingsNote: View {
    private let noteText: Text
    var icon = "info.circle"
    var tone: Color = MonitorColor.secondary

    init(text: LocalizedStringKey, icon: String = "info.circle", tone: Color = MonitorColor.secondary) {
        self.noteText = Text(text)
        self.icon = icon
        self.tone = tone
    }

    @_disfavoredOverload
    init(text: String, icon: String = "info.circle", tone: Color = MonitorColor.secondary) {
        self.noteText = Text(LocalizedStringKey(text))
        self.icon = icon
        self.tone = tone
    }

    init(verbatim text: String, icon: String = "info.circle", tone: Color = MonitorColor.secondary) {
        self.noteText = Text(verbatim: text)
        self.icon = icon
        self.tone = tone
    }

    var body: some View {
        HStack(alignment: .top, spacing: 7) {
            Image(systemName: icon)
                .font(.system(size: 11, weight: .medium))
                .frame(width: 14)
                .padding(.top, 1.5)
                .foregroundStyle(tone)
                .accessibilityHidden(true)
            noteText
                .font(.system(size: 11))
                .foregroundStyle(MonitorColor.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .lineSpacing(1.5)
        }
    }
}
