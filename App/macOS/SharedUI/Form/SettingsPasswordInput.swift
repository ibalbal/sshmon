import SwiftUI

struct SettingsPasswordInput: View {
    @Binding var text: String
    var invalid = false
    var onSubmit: (() -> Void)? = nil
    @State private var focused = false

    var body: some View {
        PasteableSecureField("输入登录密码", text: $text, onSubmit: onSubmit, bordered: false,
                             onFocusChange: { focused = $0 })
            .frame(height: 18)
            .modifier(SettingsInputBorder(focused: focused, invalid: invalid))
    }
}
