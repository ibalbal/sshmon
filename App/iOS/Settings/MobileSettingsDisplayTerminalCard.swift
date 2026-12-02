import SwiftUI

// MARK: - 4. Tactile Inline Display & Live Terminal Preview Card

struct MobileSettingsDisplayTerminalCard: View {
    @Environment(TerminalStore.self) private var terminalStore
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    @Binding var terminalFontSize: CGFloat
    @State private var fontStepTrigger = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            Text("显示与终端手感")
                .font(MobileType.captionStrong)
                .foregroundStyle(MobilePalette.secondary)
                .padding(.leading, 6)

            VStack(alignment: .leading, spacing: 13) {
                // Inline 3-way Appearance Switcher
                Group {
                    if dynamicTypeSize.isAccessibilitySize {
                        VStack(alignment: .leading, spacing: 8) {
                            Text("外观主题")
                                .font(MobileType.subheadlineStrong)
                                .foregroundStyle(MobilePalette.text)
                            MobileSettingsAppearancePill()
                        }
                    } else {
                        HStack(spacing: 10) {
                            Text("外观主题")
                                .font(MobileType.subheadlineStrong)
                                .foregroundStyle(MobilePalette.text)
                            Spacer(minLength: 6)
                            MobileSettingsAppearancePill()
                        }
                    }
                }

                Divider().overlay(MobilePalette.line)

                // Live Terminal Font Size Stepper + Real Preview Strip
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 10) {
                        Text("终端字号")
                            .font(MobileType.subheadlineStrong)
                            .foregroundStyle(MobilePalette.text)
                        Spacer(minLength: 6)
                        HStack(spacing: 6) {
                            fontStepButton(
                                label: "A-",
                                enabled: terminalFontSize > MobileTerminalFontStore.minSize
                            ) {
                                updateTerminalFontSize(max(MobileTerminalFontStore.minSize, terminalFontSize - 1))
                            }
                            Text("\(Int(terminalFontSize.rounded()))pt")
                                .font(MobileType.monoCaptionStrong)
                                .foregroundStyle(MobilePalette.text)
                                .contentTransition(.numericText(value: Double(terminalFontSize)))
                                .frame(minWidth: 38)
                            fontStepButton(
                                label: "A+",
                                enabled: terminalFontSize < MobileTerminalFontStore.maxSize
                            ) {
                                updateTerminalFontSize(min(MobileTerminalFontStore.maxSize, terminalFontSize + 1))
                            }
                        }
                        .sensoryFeedback(.impact(weight: .light), trigger: fontStepTrigger)
                    }

                    MobileSettingsTerminalFontPreview(fontSize: terminalFontSize)
                }
            }
            .padding(14)
            .serverCard()
        }
    }

    private func fontStepButton(label: String, enabled: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(label)
                .font(.system(size: 12, weight: .bold, design: .rounded))
                .foregroundStyle(enabled ? MobilePalette.text : MobilePalette.muted)
                .frame(width: 32, height: 28)
                .background(MobilePalette.wellBackground, in: RoundedRectangle(cornerRadius: 7.5, style: .continuous))
        }
        .buttonStyle(PressableButtonStyle())
        .disabled(!enabled)
    }

    private func updateTerminalFontSize(_ newSize: CGFloat) {
        fontStepTrigger += 1
        terminalFontSize = newSize
        MobileTerminalFontStore.save(newSize)
        for session in terminalStore.sessions {
            session.applySharedFontSize(newSize)
        }
    }
}

/// Live dark terminal command preview strip that tracks the chosen font size.
struct MobileSettingsTerminalFontPreview: View {
    let fontSize: CGFloat

    var body: some View {
        HStack(spacing: 0) {
            Text("deploy@prod-01")
                .foregroundStyle(MobilePalette.pulse)
            Text(":")
                .foregroundStyle(Color.white.opacity(0.65))
            Text("~")
                .foregroundStyle(MobilePalette.accentText)
            Text("$ uptime")
                .foregroundStyle(Color.white.opacity(0.92))
            Spacer(minLength: 8)
            RoundedRectangle(cornerRadius: 1)
                .fill(MobilePalette.accentText)
                .frame(width: 6, height: max(11, fontSize * 0.92))
        }
        .font(.system(size: fontSize, weight: .medium, design: .monospaced))
        .lineLimit(1)
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(MobilePalette.terminalPreviewSurface, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
        .motionAware(MobileMotion.springSnappy, value: fontSize)
        .accessibilityLabel("终端字号实时预览 \(Int(fontSize.rounded())) 磅")
    }
}
