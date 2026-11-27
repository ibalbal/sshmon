import SwiftUI

struct SettingsPasswordInput: View {
    @Binding var text: String
    let placeholder: String
    let invalid: Bool
    let onSubmit: (() -> Void)?

    @State private var secureFocused = false
    @FocusState private var plainFocused: Bool
    @State private var isRevealed = false

    init(
        text: Binding<String>,
        placeholder: String = "输入登录密码",
        invalid: Bool = false,
        onSubmit: (() -> Void)? = nil
    ) {
        self._text = text
        self.placeholder = placeholder
        self.invalid = invalid
        self.onSubmit = onSubmit
    }

    private var isFocused: Bool {
        isRevealed ? plainFocused : secureFocused
    }

    var body: some View {
        HStack(spacing: 6) {
            if isRevealed {
                TextField(
                    placeholder,
                    text: Binding(
                        get: { text },
                        set: { text = PasteableSecureField.sanitize($0) }
                    ),
                    prompt: Text(placeholder).foregroundStyle(MonitorColor.secondary.opacity(0.75))
                )
                .textFieldStyle(.plain)
                .labelsHidden()
                .lineLimit(1)
                .autocorrectionDisabled(true)
                .font(.system(size: 12.5))
                .focused($plainFocused)
                .onSubmit { onSubmit?() }
                .frame(maxWidth: .infinity, minHeight: 18)
                .accessibilityLabel(placeholder)
            } else {
                PasteableSecureField(
                    placeholder,
                    text: $text,
                    onSubmit: onSubmit,
                    bordered: false,
                    onFocusChange: { secureFocused = $0 }
                )
                .frame(height: 18)
            }

            Button {
                let hadFocus = isFocused
                isRevealed.toggle()
                if isRevealed && hadFocus {
                    plainFocused = true
                } else if !isRevealed {
                    plainFocused = false
                }
            } label: {
                Image(systemName: isRevealed ? "eye.slash" : "eye")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(MonitorColor.secondary)
                    .frame(width: 20, height: 18)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(isRevealed ? "隐藏密码" : "显示密码以便核对")
            .accessibilityLabel(isRevealed ? "隐藏密码" : "显示密码")
        }
        .modifier(SettingsInputBorder(focused: isFocused, invalid: invalid))
        .onChange(of: invalid) { _, next in
            if next && isRevealed {
                plainFocused = true
            }
        }
        .onDisappear {
            isRevealed = false
        }
    }
}
