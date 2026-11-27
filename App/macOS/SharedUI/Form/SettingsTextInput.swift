import SwiftUI

struct SettingsTextInput: View {
    private let titleText: Text
    @Binding var text: String
    var monospaced = false
    var invalid = false
    @FocusState private var focused: Bool

    init(
        title: LocalizedStringKey,
        text: Binding<String>,
        monospaced: Bool = false,
        invalid: Bool = false
    ) {
        self.titleText = Text(title)
        self._text = text
        self.monospaced = monospaced
        self.invalid = invalid
    }

    @_disfavoredOverload
    init(
        title: String,
        text: Binding<String>,
        monospaced: Bool = false,
        invalid: Bool = false
    ) {
        self.titleText = Text(LocalizedStringKey(title))
        self._text = text
        self.monospaced = monospaced
        self.invalid = invalid
    }

    init(
        verbatim title: String,
        text: Binding<String>,
        monospaced: Bool = false,
        invalid: Bool = false
    ) {
        self.titleText = Text(verbatim: title)
        self._text = text
        self.monospaced = monospaced
        self.invalid = invalid
    }

    var body: some View {
        TextField("", text: $text, prompt: titleText.foregroundStyle(MonitorColor.secondary.opacity(0.75)))
            .textFieldStyle(.plain)
            .labelsHidden()
            .autocorrectionDisabled(true)
            .font(.system(size: 12.5, design: monospaced ? .monospaced : .default))
            .focused($focused)
            .modifier(SettingsInputBorder(focused: focused, invalid: invalid))
            .accessibilityLabel(titleText)
            .accessibilityHint(invalid ? Text("输入有误，请查看底部提示。") : Text(verbatim: ""))
            .onChange(of: invalid) { _, value in if value { focused = true } }
    }
}
