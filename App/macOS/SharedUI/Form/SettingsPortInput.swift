import SwiftUI

struct SettingsPortInput: View {
    @Binding var value: Int
    var invalid = false
    private let titleText: Text
    @FocusState private var focused: Bool

    init(value: Binding<Int>, invalid: Bool = false, title: LocalizedStringKey = "SSH 端口") {
        self._value = value
        self.invalid = invalid
        self.titleText = Text(title)
    }

    @_disfavoredOverload
    init(value: Binding<Int>, invalid: Bool = false, title: String) {
        self._value = value
        self.invalid = invalid
        self.titleText = Text(LocalizedStringKey(title))
    }

    init(value: Binding<Int>, invalid: Bool = false, verbatim title: String) {
        self._value = value
        self.invalid = invalid
        self.titleText = Text(verbatim: title)
    }

    var body: some View {
        TextField("", value: $value, format: .number.grouping(.never), prompt: titleText.foregroundStyle(MonitorColor.secondary.opacity(0.75)))
            .textFieldStyle(.plain)
            .labelsHidden()
            .font(.system(size: 12.5, design: .monospaced))
            .focused($focused)
            .modifier(SettingsInputBorder(focused: focused, invalid: invalid))
            .accessibilityLabel(titleText)
            .accessibilityHint(invalid ? Text("输入有误，请查看底部提示。") : Text(verbatim: ""))
            .onChange(of: invalid) { _, value in if value { focused = true } }
    }
}
