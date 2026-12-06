import SwiftUI

struct SettingsModalSheet<HeaderAccessory: View, Content: View, Footer: View>: View {
    private let titleText: Text
    var width: CGFloat = 560
    let creationIcon: String?
    let creationStep: SettingsCreationStep?
    let embeddedInSystemSheet: Bool
    let onClose: () -> Void
    @ViewBuilder var headerAccessory: HeaderAccessory
    @ViewBuilder var content: Content
    @ViewBuilder var footer: Footer
    @State private var formContentHeight: CGFloat?

    init(
        title: LocalizedStringKey,
        width: CGFloat = 560,
        creationIcon: String? = nil,
        creationStep: SettingsCreationStep? = nil,
        embeddedInSystemSheet: Bool = false,
        onClose: @escaping () -> Void,
        @ViewBuilder headerAccessory: () -> HeaderAccessory = { EmptyView() },
        @ViewBuilder content: () -> Content,
        @ViewBuilder footer: () -> Footer
    ) {
        self.titleText = Text(title)
        self.width = width
        self.creationIcon = creationIcon
        self.creationStep = creationStep
        self.embeddedInSystemSheet = embeddedInSystemSheet
        self.onClose = onClose
        self.headerAccessory = headerAccessory()
        self.content = content()
        self.footer = footer()
    }

    @_disfavoredOverload
    init(
        title: String,
        width: CGFloat = 560,
        creationIcon: String? = nil,
        creationStep: SettingsCreationStep? = nil,
        embeddedInSystemSheet: Bool = false,
        onClose: @escaping () -> Void,
        @ViewBuilder headerAccessory: () -> HeaderAccessory = { EmptyView() },
        @ViewBuilder content: () -> Content,
        @ViewBuilder footer: () -> Footer
    ) {
        self.titleText = Text(LocalizedStringKey(title))
        self.width = width
        self.creationIcon = creationIcon
        self.creationStep = creationStep
        self.embeddedInSystemSheet = embeddedInSystemSheet
        self.onClose = onClose
        self.headerAccessory = headerAccessory()
        self.content = content()
        self.footer = footer()
    }

    init(
        verbatim title: String,
        width: CGFloat = 560,
        creationIcon: String? = nil,
        creationStep: SettingsCreationStep? = nil,
        embeddedInSystemSheet: Bool = false,
        onClose: @escaping () -> Void,
        @ViewBuilder headerAccessory: () -> HeaderAccessory = { EmptyView() },
        @ViewBuilder content: () -> Content,
        @ViewBuilder footer: () -> Footer
    ) {
        self.titleText = Text(verbatim: title)
        self.width = width
        self.creationIcon = creationIcon
        self.creationStep = creationStep
        self.embeddedInSystemSheet = embeddedInSystemSheet
        self.onClose = onClose
        self.headerAccessory = headerAccessory()
        self.content = content()
        self.footer = footer()
    }

    var body: some View {
        if embeddedInSystemSheet {
            sheet(width: min(width, 660), scrollLimit: creationIcon == nil ? 470 : 414)
        } else if creationIcon != nil {
            GeometryReader { viewport in
                ZStack {
                    backdrop
                    sheet(
                        width: min(width, max(0, viewport.size.width - 28)),
                        scrollLimit: min(creationStep == .setup ? 380 : 520, max(140, viewport.size.height - 160))
                    )
                }
                .preference(key: SettingsCreationPresentedKey.self, value: creationStep != nil)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        } else {
            ZStack {
                backdrop
                sheet(width: width, scrollLimit: 480)
            }
        }
    }

    private var backdrop: some View {
        Color.black.opacity(0.46)
            .ignoresSafeArea()
            .onTapGesture { if creationStep == nil { onClose() } }
    }

    private func sheet(width: CGFloat, scrollLimit: CGFloat) -> some View {
        let layout: SettingsCreationLayout = creationIcon == nil ? .inspector : .form
        let cornerRadius: CGFloat = layout.isForm ? 16 : 12
        let formHeight = layout.isForm ? min(formContentHeight ?? scrollLimit, scrollLimit) : nil
        return VStack(spacing: 0) {
            header

            ScrollView {
                VStack(alignment: .leading, spacing: layout.isForm ? 18 : 14) {
                    content
                }
                .padding(.horizontal, layout.isForm ? 22 : 20)
                .padding(.vertical, 20)
                .frame(maxWidth: .infinity, alignment: .topLeading)
                .fixedSize(horizontal: false, vertical: layout.isForm)
                .onGeometryChange(for: CGFloat.self) { geometry in
                    geometry.size.height
                } action: { height in
                    if layout.isForm && formContentHeight != height { formContentHeight = height }
                }
            }
            .scrollBounceBehavior(.basedOnSize)
            .id(creationStep)
            .frame(height: formHeight, alignment: .top)
            .frame(maxHeight: scrollLimit)
            .background(SettingsPalette.canvas)

            footer
        }
        .environment(\.settingsCreationLayout, layout)
        .foregroundStyle(MonitorColor.text)
        .frame(width: width)
        .background(SettingsPalette.toolbar)
        .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                .strokeBorder(SettingsPalette.fieldBorder, lineWidth: 1)
                .allowsHitTesting(false)
        }
        .shadow(color: .black.opacity(embeddedInSystemSheet ? 0 : 0.40), radius: 28, y: 12)
    }

    private var header: some View {
        HStack(spacing: creationIcon == nil ? 10 : 13) {
            if let creationIcon {
                Image(systemName: creationIcon)
                    .font(.system(size: 17, weight: .medium))
                    .foregroundStyle(MonitorColor.mint)
                    .frame(width: 38, height: 38)
                    .background(MonitorColor.mint.opacity(0.12), in: RoundedRectangle(cornerRadius: 10))
                    .accessibilityHidden(true)
            }
            titleText
                .font(.system(size: creationIcon == nil ? 15 : 22, weight: .semibold))
                .tracking(creationIcon == nil ? 0 : -0.4)
                .foregroundStyle(MonitorColor.text)
                .lineLimit(1)
                .accessibilityAddTraits(.isHeader)
            headerAccessory
            Spacer(minLength: 8)
            Button(action: onClose) {
                Image(systemName: "xmark")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(MonitorColor.secondary)
                    .frame(width: creationIcon == nil ? 24 : 30, height: creationIcon == nil ? 24 : 30)
                    .background(SettingsPalette.subtleFill, in: Circle())
            }
            .buttonStyle(.plain)
            .keyboardShortcut(.cancelAction)
            .accessibilityLabel(Text("关闭"))
        }
        .padding(.horizontal, creationIcon == nil ? 20 : 22)
        .frame(height: creationIcon == nil ? 50 : 68)
        .background(SettingsPalette.toolbar)
        .overlay(alignment: .bottom) {
            Rectangle().fill(SettingsPalette.divider).frame(height: 1)
        }
    }
}
