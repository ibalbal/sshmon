import SwiftUI

struct SettingsPasswordInput: View {
    private enum PlaceholderMode {
        case localized(String.LocalizationValue)
        case runtimeKey(String)
        case verbatim(String)
    }

    @Binding var text: String
    private let placeholderMode: PlaceholderMode
    let invalid: Bool
    let onSubmit: (() -> Void)?
    var languageStore: AppLanguageStore = .shared

    @State private var secureFocused = false
    @FocusState private var plainFocused: Bool
    @State private var isRevealed = false

    init(
        text: Binding<String>,
        placeholder: String.LocalizationValue = "输入登录密码",
        invalid: Bool = false,
        onSubmit: (() -> Void)? = nil
    ) {
        self._text = text
        self.placeholderMode = .localized(placeholder)
        self.invalid = invalid
        self.onSubmit = onSubmit
    }

    @_disfavoredOverload
    init(
        text: Binding<String>,
        placeholder: String,
        invalid: Bool = false,
        onSubmit: (() -> Void)? = nil
    ) {
        self._text = text
        self.placeholderMode = .runtimeKey(placeholder)
        self.invalid = invalid
        self.onSubmit = onSubmit
    }

    init(
        text: Binding<String>,
        verbatimPlaceholder placeholder: String,
        invalid: Bool = false,
        onSubmit: (() -> Void)? = nil
    ) {
        self._text = text
        self.placeholderMode = .verbatim(placeholder)
        self.invalid = invalid
        self.onSubmit = onSubmit
    }

    private var resolvedPlaceholder: String {
        switch placeholderMode {
        case .localized(let value):
            let localized = String(localized: value, locale: languageStore.resolvedLocale)
            return languageStore.tr(localized)
        case .runtimeKey(let key):
            return languageStore.tr(key)
        case .verbatim(let raw):
            return raw
        }
    }

    private var isFocused: Bool {
        isRevealed ? plainFocused : secureFocused
    }

    var body: some View {
        let placeholderString = resolvedPlaceholder
        HStack(spacing: 6) {
            if isRevealed {
                TextField(
                    "",
                    text: Binding(
                        get: { text },
                        set: { text = PasteableSecureField.sanitize($0) }
                    ),
                    prompt: Text(verbatim: placeholderString).foregroundStyle(MonitorColor.secondary.opacity(0.75))
                )
                .textFieldStyle(.plain)
                .labelsHidden()
                .lineLimit(1)
                .autocorrectionDisabled(true)
                .font(.system(size: 12.5))
                .focused($plainFocused)
                .onSubmit { onSubmit?() }
                .frame(maxWidth: .infinity, minHeight: 18)
                .accessibilityLabel(Text(verbatim: placeholderString))
            } else {
                PasteableSecureField(
                    placeholderString,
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
            .help(isRevealed ? Text("隐藏密码") : Text("显示密码以便核对"))
            .accessibilityLabel(isRevealed ? Text("隐藏密码") : Text("显示密码"))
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
