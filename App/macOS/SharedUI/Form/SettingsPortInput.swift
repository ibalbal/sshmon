import SwiftUI

struct SettingsPortInput: View {
    @Binding var value: Int
    var invalid = false
    var title = "SSH 端口"
    @FocusState private var focused: Bool

    var body: some View {
        TextField(title, value: $value, format: .number.grouping(.never))
            .textFieldStyle(.plain)
            .labelsHidden()
            .font(.system(size: 12.5, design: .monospaced))
            .focused($focused)
            .modifier(SettingsInputBorder(focused: focused, invalid: invalid))
            .accessibilityLabel(title)
            .accessibilityHint(invalid ? "输入有误，请查看底部提示。" : "")
            .onChange(of: invalid) { _, value in if value { focused = true } }
    }
}
