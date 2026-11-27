import SwiftUI

struct SettingsModalSheet<HeaderAccessory: View, Content: View, Footer: View>: View {
    private let titleText: Text
    var width: CGFloat = 560
    let onClose: () -> Void
    @ViewBuilder var headerAccessory: HeaderAccessory
    @ViewBuilder var content: Content
    @ViewBuilder var footer: Footer

    init(
        title: LocalizedStringKey,
        width: CGFloat = 560,
        onClose: @escaping () -> Void,
        @ViewBuilder headerAccessory: () -> HeaderAccessory = { EmptyView() },
        @ViewBuilder content: () -> Content,
        @ViewBuilder footer: () -> Footer
    ) {
        self.titleText = Text(title)
        self.width = width
        self.onClose = onClose
        self.headerAccessory = headerAccessory()
        self.content = content()
        self.footer = footer()
    }

    @_disfavoredOverload
    init(
        title: String,
        width: CGFloat = 560,
        onClose: @escaping () -> Void,
        @ViewBuilder headerAccessory: () -> HeaderAccessory = { EmptyView() },
        @ViewBuilder content: () -> Content,
        @ViewBuilder footer: () -> Footer
    ) {
        self.titleText = Text(LocalizedStringKey(title))
        self.width = width
        self.onClose = onClose
        self.headerAccessory = headerAccessory()
        self.content = content()
        self.footer = footer()
    }

    init(
        verbatim title: String,
        width: CGFloat = 560,
        onClose: @escaping () -> Void,
        @ViewBuilder headerAccessory: () -> HeaderAccessory = { EmptyView() },
        @ViewBuilder content: () -> Content,
        @ViewBuilder footer: () -> Footer
    ) {
        self.titleText = Text(verbatim: title)
        self.width = width
        self.onClose = onClose
        self.headerAccessory = headerAccessory()
        self.content = content()
        self.footer = footer()
    }

    var body: some View {
        ZStack {
            Color.black.opacity(0.46)
                .ignoresSafeArea()
                .onTapGesture { onClose() }

            VStack(spacing: 0) {
                HStack(spacing: 10) {
                    titleText
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(MonitorColor.text)
                        .lineLimit(1)
                    headerAccessory
                    Spacer(minLength: 8)
                    Button(action: onClose) {
                        Image(systemName: "xmark")
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundStyle(MonitorColor.secondary)
                            .frame(width: 24, height: 24)
                            .background(SettingsPalette.subtleFill, in: Circle())
                    }
                    .buttonStyle(.plain)
                    .keyboardShortcut(.cancelAction)
                    .accessibilityLabel(Text("关闭"))
                }
                .padding(.horizontal, 20)
                .frame(height: 50)
                .background(SettingsPalette.toolbar)
                .overlay(alignment: .bottom) {
                    Rectangle().fill(SettingsPalette.divider).frame(height: 1)
                }

                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        content
                    }
                    .padding(20)
                    .frame(maxWidth: .infinity, alignment: .topLeading)
                }
                .frame(maxHeight: 480)
                .background(SettingsPalette.canvas)

                footer
            }
            .frame(width: width)
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(SettingsPalette.fieldBorder, lineWidth: 1)
            }
            .shadow(color: .black.opacity(0.45), radius: 28, y: 12)
        }
    }
}
