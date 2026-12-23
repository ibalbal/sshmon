import SSHMonCore
import SwiftUI

// MARK: - 4. Tactile Inline Display & Live Terminal Preview Card

struct MobileSettingsDisplayTerminalCard: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    @Environment(\.locale) private var locale
    @Bindable var appearanceStore: TerminalAppearanceStore
    @State private var fontStepTrigger = 0

    private var baseFontSize: CGFloat {
        MobileTerminalAppearancePolicy.resolvedBaseFontSize(from: appearanceStore)
    }

    private var previewDisplayFontSize: CGFloat {
        MobileTerminalAppearancePolicy.effectiveDisplayFontSize(
            baseSize: baseFontSize,
            dynamicTypeSize: dynamicTypeSize,
            temporaryOffset: 0
        )
    }

    private var canDecreaseBaseFontSize: Bool {
        baseFontSize > MobileTerminalAppearancePolicy.minBaseFontSize
    }

    private var canIncreaseBaseFontSize: Bool {
        baseFontSize < MobileTerminalAppearancePolicy.maxBaseFontSize
    }

    var body: some View {
        let copy = JumpToLatestCopy(locale: locale)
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
                    Group {
                        if dynamicTypeSize.isAccessibilitySize {
                            VStack(alignment: .leading, spacing: 8) {
                                Text("终端字号")
                                    .font(MobileType.subheadlineStrong)
                                    .foregroundStyle(MobilePalette.text)
                                fontSizeStepperControls
                            }
                        } else {
                            HStack(spacing: 10) {
                                Text("终端字号")
                                    .font(MobileType.subheadlineStrong)
                                    .foregroundStyle(MobilePalette.text)
                                Spacer(minLength: 6)
                                fontSizeStepperControls
                            }
                        }
                    }

                    MobileSettingsTerminalFontPreview(
                        baseFontSize: baseFontSize,
                        displayFontSize: previewDisplayFontSize
                    )
                }

                Divider().overlay(MobilePalette.line)
                Toggle(isOn: $appearanceStore.scrollToBottomOnInput) {
                    Text(verbatim: copy.scrollOnInputTitle)
                        .font(MobileType.subheadlineStrong)
                        .foregroundStyle(MobilePalette.text)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(minHeight: 44)
                .accessibilityHint(Text(verbatim: copy.scrollOnInputFootnote))
            }
            .padding(14)
            .serverCard()

            Text(verbatim: copy.scrollOnInputFootnote)
                .font(.footnote)
                .foregroundStyle(MobilePalette.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 6)
        }
    }

    private var fontSizeStepperControls: some View {
        let baseLabel = MobileTerminalAppearancePolicy.formattedFontSize(baseFontSize)
        return HStack(spacing: 6) {
            fontStepButton(
                label: "A-",
                accessibilityLabel: "减小终端字号",
                enabled: canDecreaseBaseFontSize
            ) {
                stepBaseFontSize(by: -1)
            }
            Text("\(baseLabel)pt")
                .font(MobileType.monoCaptionStrong)
                .foregroundStyle(MobilePalette.text)
                .contentTransition(.numericText(value: Double(baseFontSize)))
                .frame(minWidth: 38)
                .accessibilityLabel("终端基础字号 \(baseLabel) 磅")
            fontStepButton(
                label: "A+",
                accessibilityLabel: "增大终端字号",
                enabled: canIncreaseBaseFontSize
            ) {
                stepBaseFontSize(by: 1)
            }
        }
        .sensoryFeedback(.impact(weight: .light), trigger: fontStepTrigger)
    }

    private func fontStepButton(
        label: String,
        accessibilityLabel: String,
        enabled: Bool,
        action: @escaping () -> Void
    ) -> some View {
        let baseLabel = MobileTerminalAppearancePolicy.formattedFontSize(baseFontSize)
        return Button(action: action) {
            Text(label)
                .font(dynamicTypeSize.isAccessibilitySize ? MobileType.captionBold : .system(size: 12, weight: .bold, design: .rounded))
                .foregroundStyle(enabled ? MobilePalette.text : MobilePalette.muted)
                .padding(.horizontal, dynamicTypeSize.isAccessibilitySize ? 10 : 0)
                .padding(.vertical, dynamicTypeSize.isAccessibilitySize ? 6 : 0)
                .frame(
                    minWidth: dynamicTypeSize.isAccessibilitySize ? MobileMetrics.minTapSize : 32,
                    minHeight: dynamicTypeSize.isAccessibilitySize ? MobileMetrics.minTapSize : 28
                )
                .background(MobilePalette.wellBackground, in: RoundedRectangle(cornerRadius: 7.5, style: .continuous))
                .frame(minWidth: MobileMetrics.minTapSize, minHeight: MobileMetrics.minTapSize)
                .contentShape(Rectangle())
        }
        .buttonStyle(PressableButtonStyle())
        .disabled(!enabled)
        .accessibilityLabel(accessibilityLabel)
        .accessibilityValue("\(baseLabel) 磅")
    }

    private func stepBaseFontSize(by delta: CGFloat) {
        let next = MobileTerminalAppearancePolicy.clampBaseFontSize(baseFontSize + delta)
        guard abs(next - baseFontSize) >= 0.01 else { return }
        fontStepTrigger += 1
        MobileTerminalAppearancePolicy.setBaseFontSize(next, in: appearanceStore)
    }
}

/// Live dark terminal command preview strip rendering the actual effective terminal display size
/// (base preference scaled by current Dynamic Type, without double-scaling).
struct MobileSettingsTerminalFontPreview: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    let baseFontSize: CGFloat
    let displayFontSize: CGFloat

    private var previewAccessibilityLabel: String {
        let baseText = MobileTerminalAppearancePolicy.formattedFontSize(baseFontSize)
        let displayText = MobileTerminalAppearancePolicy.formattedFontSize(displayFontSize)
        if abs(displayFontSize - baseFontSize) >= 0.25 {
            return "终端字号实时预览，基础 \(baseText) 磅，当前显示 \(displayText) 磅"
        }
        return "终端字号实时预览 \(displayText) 磅"
    }

    var body: some View {
        HStack(spacing: 8) {
            Group {
                Text("deploy@prod-01")
                    .foregroundStyle(MobilePalette.pulse)
                + Text(":")
                    .foregroundStyle(Color.white.opacity(0.65))
                + Text("~")
                    .foregroundStyle(MobilePalette.accentText)
                + Text("$ uptime")
                    .foregroundStyle(Color.white.opacity(0.92))
            }
            .lineLimit(displayFontSize >= 18 || dynamicTypeSize.isAccessibilitySize ? 2 : 1)
            .fixedSize(horizontal: false, vertical: true)

            Spacer(minLength: 8)

            RoundedRectangle(cornerRadius: 1)
                .fill(MobilePalette.accentText)
                .frame(width: 6, height: max(11, displayFontSize * 0.92))
        }
        .font(.system(size: displayFontSize, weight: .medium, design: .monospaced))
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(MobilePalette.terminalPreviewSurface, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
        .motionAware(MobileMotion.springSnappy, value: displayFontSize)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(previewAccessibilityLabel)
    }
}
