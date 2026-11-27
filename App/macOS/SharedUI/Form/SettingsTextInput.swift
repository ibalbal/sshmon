import SwiftUI

struct SettingsTextInput: View {
    let title: String
    @Binding var text: String
    var monospaced = false
    var invalid = false
    @FocusState private var focused: Bool

    var body: some View {
        TextField(title, text: $text, prompt: Text(title).foregroundStyle(MonitorColor.secondary.opacity(0.75)))
            .textFieldStyle(.plain)
            .labelsHidden()
            .autocorrectionDisabled(true)
            .font(.system(size: 12.5, design: monospaced ? .monospaced : .default))
            .focused($focused)
            .modifier(SettingsInputBorder(focused: focused, invalid: invalid))
            .accessibilityLabel(title)
            .accessibilityHint(invalid ? "输入有误，请查看底部提示。" : "")
            .onChange(of: invalid) { _, value in if value { focused = true } }
    }
}
