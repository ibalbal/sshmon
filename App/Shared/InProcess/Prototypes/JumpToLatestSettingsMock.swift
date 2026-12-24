import SwiftUI

/// macOS: the toggle joins the existing terminal settings menu (`TerminalAppearanceMenuButton`),
/// directly under "回滚历史行数" so the two scrolling options sit together.
/// Neighbouring rows are static context copied from that menu; only the new row toggles.
struct JumpToLatestMacSettingsMenu: View {
    @Binding var isOn: Bool

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            contextRow("终端配色方案", submenu: true)
            contextRow("终端字体", submenu: true)
            contextRow("放大字号", shortcut: "⌘+")
            contextRow("缩小字号", shortcut: "⌘−")
            contextRow("恢复默认字号 (13pt)", shortcut: "⌘0")
            contextRow("编程字体连字 (Ligatures)", checked: true)
            contextRow("回滚历史行数 (10,000 行)", submenu: true)
            Button { isOn.toggle() } label: {
                row("打字时回到底部", checked: isOn, highlighted: true)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text("打字时回到底部"))
            .accessibilityValue(isOn ? Text("开") : Text("关"))
            .accessibilityAddTraits(.isToggle)
            contextRow("视觉响铃闪烁 (Visual Bell)", checked: true)
            Divider().padding(.vertical, 5).padding(.horizontal, 10)
            contextRow("Shell 语义集成 (OSC 133)", submenu: true)
            contextRow("交互与剪贴板", submenu: true)
        }
        .padding(5)
        .frame(width: 300)
        .background(menuFill, in: RoundedRectangle(cornerRadius: 10))
        .overlay {
            RoundedRectangle(cornerRadius: 10).strokeBorder(Color.primary.opacity(0.14), lineWidth: 0.5)
        }
        .shadow(color: .black.opacity(0.22), radius: 14, y: 6)
    }

    private var menuFill: Color {
        colorScheme == .dark ? Color(red: 0.17, green: 0.17, blue: 0.18) : Color(red: 0.96, green: 0.96, blue: 0.96)
    }

    private func contextRow(_ title: LocalizedStringKey, checked: Bool = false, submenu: Bool = false, shortcut: String? = nil) -> some View {
        row(title, checked: checked, highlighted: false, submenu: submenu, shortcut: shortcut)
            .accessibilityElement(children: .combine)
    }

    private func row(
        _ title: LocalizedStringKey,
        checked: Bool,
        highlighted: Bool,
        submenu: Bool = false,
        shortcut: String? = nil
    ) -> some View {
        HStack(spacing: 6) {
            Image(systemName: "checkmark")
                .airttyConnectionPromptFont(.caption, weight: .semibold)
                .opacity(checked ? 1 : 0)
                .frame(width: 14)
                .accessibilityHidden(true)
            Text(title).airttyConnectionPromptFont(.body)
            Spacer(minLength: 12)
            if let shortcut {
                Text(verbatim: shortcut)
                    .airttyConnectionPromptFont(.body)
                    .foregroundStyle(highlighted ? Color.white.opacity(0.85) : Color.secondary)
            }
            if submenu {
                Image(systemName: "chevron.right")
                    .airttyConnectionPromptFont(.caption, weight: .semibold)
                    .accessibilityHidden(true)
            }
        }
        .foregroundStyle(highlighted ? Color.white : Color.primary)
        .padding(.horizontal, 8)
        .frame(minHeight: 22)
        .background(highlighted ? Color.accentColor : .clear, in: RoundedRectangle(cornerRadius: 5))
        .contentShape(.rect)
    }
}

/// iPhone: a system `Toggle` row added to the existing "显示与终端手感" card
/// (`MobileSettingsDisplayTerminalCard`), after the font-size row. The theme and font rows
/// are static context; only the new toggle is live.
struct JumpToLatestPhoneSettingsPage: View {
    @Binding var isOn: Bool

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 8) {
                Text("设置")
                    .airttyConnectionPromptFont(.largeTitle, weight: .bold)
                    .accessibilityAddTraits(.isHeader)
                    .padding(.bottom, 10)
                Text("显示与终端手感")
                    .airttyConnectionPromptFont(.footnote, weight: .semibold)
                    .foregroundStyle(.secondary)
                    .padding(.leading, 6)
                VStack(alignment: .leading, spacing: 13) {
                    contextRow("外观主题", value: "自动")
                    Divider()
                    contextRow("终端字号", value: "13 pt")
                    Divider()
                    Toggle(isOn: $isOn) {
                        Text("打字时回到底部")
                            .airttyConnectionPromptFont(.body)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .frame(minHeight: JumpToLatestMetrics.minTarget)
                }
                .padding(14)
                .background(JumpToLatestPalette.groupedRowFill(), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                Text("关闭后，阅读历史时输入不会移动画面，用「回到最新」返回。")
                    .airttyConnectionPromptFont(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 6)
            }
            .padding(.horizontal, 16)
            .padding(.top, 12)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .background(JumpToLatestPalette.windowFill())
    }

    @ViewBuilder
    private func contextRow(_ title: LocalizedStringKey, value: LocalizedStringKey) -> some View {
        let layout = dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4))
            : AnyLayout(HStackLayout(spacing: 10))
        layout {
            Text(title).airttyConnectionPromptFont(.body)
            if !dynamicTypeSize.isAccessibilitySize { Spacer(minLength: 6) }
            Text(value)
                .airttyConnectionPromptFont(.body)
                .foregroundStyle(.secondary)
        }
        .frame(minHeight: JumpToLatestMetrics.minTarget, alignment: .leading)
        .accessibilityElement(children: .combine)
    }
}
