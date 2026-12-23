import SwiftUI

/// P2-07 prototype root: one still per `JumpToLatestScene`, fake data only.
/// Tapping the button runs the prototype's stand-in for the Core jump so the fade can be tried.
struct JumpToLatestPrototype: View {
    let scene: JumpToLatestScene
    let platformStyle: JumpToLatestPlatformStyle

    @State private var fixture: JumpToLatestFixture
    @State private var scrollsToBottomOnInput = true

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.locale) private var locale

    private var copy: JumpToLatestCopy { .init(locale: locale) }

    init(scene: JumpToLatestScene, platformStyle: JumpToLatestPlatformStyle = .current) {
        self.scene = scene
        self.platformStyle = platformStyle
        _fixture = State(initialValue: .initial(for: scene))
    }

    var body: some View {
        switch platformStyle {
        case .macOS: macWindow
        case .iPhone: iPhonePage
        }
    }

    // MARK: macOS

    private var macWindow: some View {
        VStack(spacing: 0) {
            macTabBar
            Divider()
            terminalPane
        }
        .background(JumpToLatestPalette.windowFill())
        .overlay(alignment: .topTrailing) {
            if scene == .settings {
                JumpToLatestMacSettingsMenu(isOn: $scrollsToBottomOnInput)
                    .padding(.top, 40)
                    .padding(.trailing, 10)
            }
        }
    }

    private var macTabBar: some View {
        HStack(spacing: 6) {
            macTab(fixture.isAlternateScreen ? "vim main.go" : "prod-db 2", detail: "deploy@prod-db-2", selected: true)
            macTab("build-worker", detail: "ci@build-4", selected: false)
            Spacer(minLength: 8)
            Image(systemName: "slider.horizontal.3")
                .airttyConnectionPromptFont(.body)
                .frame(width: JumpToLatestMetrics.minTarget, height: JumpToLatestMetrics.minTarget)
                .background(
                    scene == .settings ? Color.primary.opacity(0.12) : .clear,
                    in: RoundedRectangle(cornerRadius: 6)
                )
                .accessibilityLabel(Text(verbatim: copy.text("终端会话与外观设置", "Terminal Session & Appearance Settings")))
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 4)
    }

    private func macTab(_ title: String, detail: String, selected: Bool) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(verbatim: title).airttyConnectionPromptFont(.caption, weight: .semibold)
            Text(verbatim: detail)
                .airttyConnectionPromptFont(.caption2)
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 4)
        .frame(minHeight: JumpToLatestMetrics.minTarget)
        .background(selected ? JumpToLatestPalette.groupedRowFill() : .clear, in: RoundedRectangle(cornerRadius: 8))
        .overlay {
            RoundedRectangle(cornerRadius: 8)
                .strokeBorder(Color.primary.opacity(selected ? (contrast == .increased ? 0.55 : 0.22) : 0.08), lineWidth: 1)
        }
    }

    // MARK: iPhone

    @ViewBuilder
    private var iPhonePage: some View {
        if scene == .settings {
            JumpToLatestPhoneSettingsPage(isOn: $scrollsToBottomOnInput)
        } else {
            VStack(spacing: 0) {
                phoneNavigationBar
                Divider()
                terminalPane
                phoneShortcutBar
            }
            .background(JumpToLatestPalette.windowFill())
        }
    }

    private var phoneNavigationBar: some View {
        ZStack {
            Text(verbatim: fixture.isAlternateScreen ? "vim main.go" : "prod-db 2")
                .airttyConnectionPromptFont(.headline, weight: .semibold)
                .lineLimit(1)
                .padding(.horizontal, 96)
            HStack {
                Label {
                    Text(verbatim: copy.terminalsBack)
                } icon: {
                    Image(systemName: "chevron.left").fontWeight(.semibold)
                }
                .airttyConnectionPromptFont(.body)
                .labelStyle(.titleAndIcon)
                .foregroundStyle(Color.accentColor)
                .frame(minHeight: JumpToLatestMetrics.minTarget)
                Spacer()
                Image(systemName: "ellipsis.circle")
                    .airttyConnectionPromptFont(.body)
                    .frame(width: JumpToLatestMetrics.minTarget, height: JumpToLatestMetrics.minTarget)
                    .foregroundStyle(Color.accentColor)
                    .accessibilityLabel(Text(verbatim: copy.text("更多", "More")))
            }
            .padding(.horizontal, 8)
        }
        .padding(.vertical, 2)
    }

    /// Static stand-in for the existing keyboard shortcut bar (not a control in this prototype).
    private var phoneShortcutBar: some View {
        HStack(spacing: 6) {
            ForEach(["esc", "tab", "ctrl", "↑", "↓", "←", "→"], id: \.self) { key in
                Text(verbatim: key)
                    .font(.system(size: 15, design: .monospaced))
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, minHeight: JumpToLatestMetrics.minTarget)
                    .background(JumpToLatestPalette.groupedRowFill(), in: RoundedRectangle(cornerRadius: 8))
            }
        }
        .padding(.horizontal, 8)
        .padding(.top, 6)
        .padding(.bottom, 6)
        .accessibilityHidden(true)
    }

    // MARK: Shared

    private var terminalPane: some View {
        JumpToLatestTerminalPane(
            fixture: fixture,
            platformStyle: platformStyle,
            showsPressedStill: scene == .pressed,
            jumpAction: { fixture.jumpToLatest() }
        )
    }
}
