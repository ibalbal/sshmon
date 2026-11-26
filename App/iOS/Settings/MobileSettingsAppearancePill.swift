import SwiftUI

/// Inline 3-way appearance switcher (自动 / 深色 / 浅色) with a matched-geometry selection pill.
struct MobileSettingsAppearancePill: View {
    @Environment(MobileAppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme

    @Namespace private var appearanceNamespace

    var body: some View {
        HStack(spacing: 2) {
            ForEach(MobileAppearanceMode.allCases) { mode in
                let selected = model.appearanceMode == mode
                let shortLabel = mode == .system ? "自动" : mode.title
                Button {
                    let anim = MobileMotion.resolved(MobileMotion.springSnappy, reduceMotion: reduceMotion)
                    withAnimation(anim) {
                        model.appearanceMode = mode
                    }
                } label: {
                    Text(shortLabel)
                        .font(MobileType.captionStrong)
                        .foregroundStyle(selected ? MobilePalette.text : MobilePalette.secondary)
                        .padding(.horizontal, 11)
                        .padding(.vertical, 6)
                        .background {
                            if selected {
                                RoundedRectangle(cornerRadius: 8, style: .continuous)
                                    .fill(MobilePalette.segmentActive)
                                    .shadow(color: Color.black.opacity(colorScheme == .dark ? 0.25 : 0.08), radius: 2.5, y: 1)
                                    .matchedGeometryEffect(id: "settingsAppearancePill", in: appearanceNamespace)
                            }
                        }
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(3)
        .background(MobilePalette.segmentTrack, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .sensoryFeedback(.selection, trigger: model.appearanceMode)
    }
}
