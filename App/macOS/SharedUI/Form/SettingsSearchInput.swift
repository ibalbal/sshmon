import SwiftUI

struct SettingsSearchInput: View {
    @Binding var text: String
    private let placeholderText: Text
    var hasSearchShortcut = false
    @FocusState private var focused: Bool

    init(text: Binding<String>, placeholder: LocalizedStringKey = "搜索名称或地址") {
        self._text = text
        self.placeholderText = Text(placeholder)
    }

    @_disfavoredOverload
    init(text: Binding<String>, placeholder: String) {
        self._text = text
        self.placeholderText = Text(LocalizedStringKey(placeholder))
    }

    init(text: Binding<String>, verbatimPlaceholder placeholder: String) {
        self._text = text
        self.placeholderText = Text(verbatim: placeholder)
    }

    func withFindShortcut() -> Self {
        var input = self
        input.hasSearchShortcut = true
        return input
    }

    var body: some View {
        HStack(spacing: 6) {
            if hasSearchShortcut {
                Button { focused = true } label: { searchIcon }
                    .buttonStyle(.plain)
                    .keyboardShortcut("f", modifiers: .command)
                    .help(Text("查找（⌘F）"))
                    .accessibilityLabel(placeholderText)
            } else {
                searchIcon.accessibilityHidden(true)
            }
            TextField("", text: $text, prompt: placeholderText.foregroundStyle(MonitorColor.secondary.opacity(0.78)))
                .textFieldStyle(.plain)
                .font(.system(size: 12))
                .focused($focused)
                .accessibilityLabel(placeholderText)
                .onExitCommand { text = "" }
            if !text.isEmpty {
                Button { text = ""; focused = true } label: { Image(systemName: "xmark.circle.fill") }
                    .buttonStyle(MonitorControlStyle(icon: true))
                    .foregroundStyle(MonitorColor.secondary)
                    .accessibilityLabel(Text("清除搜索"))
                    .help(Text("清除搜索（Esc）"))
            }
        }
        .padding(.horizontal, 8.5)
        .frame(height: SettingsMetrics.fieldHeight)
        .background(SettingsPalette.field, in: RoundedRectangle(cornerRadius: SettingsMetrics.fieldRadius, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: SettingsMetrics.fieldRadius, style: .continuous)
                .strokeBorder(focused ? MonitorColor.mint : SettingsPalette.fieldBorder, lineWidth: focused ? 1.5 : 1)
        }
    }

    private var searchIcon: some View {
        Image(systemName: "magnifyingglass")
            .font(.system(size: 12, weight: .medium))
            .foregroundStyle(MonitorColor.secondary)
    }
}
