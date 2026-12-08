import SSHMonCore
import SSHMonShared
import SwiftUI

/// Compact 4×2 grid selector for choosing a colorful `12×12` session pixel character sprite.
///
/// - Supports an `Auto` option binding to `nil` (previewing the matched default or session slot).
/// - Hovering a sprite tile animates its `.working` pose as a live preview (automatically
///   honoring macOS Reduce Motion and immediately stopping the shared clock on exit).
/// - Renders previews at exact integer multiples of `12×12` (`24pt = 2×`, `36pt = 3×`).
/// - Automatically expands below row 2 when additional JSON sprite packs are registered.
struct PixelSpritePickerView: View {
    @Binding var selection: String?

    var isLocal: Bool = false
    var isPeerDirect: Bool = false
    var isJump: Bool = false
    var nameHint: String = ""
    var sessionFallbackIndex: Int? = nil
    var allowsAutoSelection: Bool = true
    var registry: PixelSpriteRegistry = .shared

    @State private var hoveredID: PixelSpriteID?
    @State private var isHoveringAuto = false
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast

    private let columns = Array(repeating: GridItem(.flexible(), spacing: 8), count: 4)

    private var isChinese: Bool {
        L10n.resolvedLanguageCode.lowercased().hasPrefix("zh")
    }

    private var normalizedSelection: String? {
        guard let trimmed = selection?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }

    private var autoDefaultID: PixelSpriteID {
        if let index = sessionFallbackIndex {
            return PixelSpriteRegistry.sessionSpriteID(for: index)
        }
        return PixelSpriteRegistry.defaultSpriteID(
            isLocal: isLocal,
            isPeerDirect: isPeerDirect,
            isJump: isJump,
            nameHint: nameHint
        )
    }

    private var autoDefaultSprite: PixelSpriteDefinition {
        registry.sprite(for: autoDefaultID) ?? PixelSpriteCatalog.mint
    }

    var body: some View {
        let sprites = registry.allSprites

        VStack(alignment: .leading, spacing: 8) {
            if allowsAutoSelection {
                autoOptionButton
            }

            LazyVGrid(columns: columns, spacing: 8) {
                ForEach(sprites) { sprite in
                    spriteTile(for: sprite)
                }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(isChinese ? "像素小人角色选择" : "Pixel worker character picker")
    }

    private var autoOptionButton: some View {
        let isSelected = normalizedSelection == nil
        let previewSprite = autoDefaultSprite
        let autoTitle: String = {
            if sessionFallbackIndex != nil {
                return isChinese ? "Auto（自动分配）" : "Auto (assign color)"
            }
            return isChinese ? "Auto（自动匹配）" : "Auto (matched)"
        }()
        let autoSubtitle = isChinese
            ? "当前匹配：\(previewSprite.displayName.localized())"
            : "Matched: \(previewSprite.displayName.localized())"

        return Button {
            selection = nil
        } label: {
            HStack(spacing: 10) {
                PixelSpriteView(
                    spriteID: previewSprite.id,
                    pose: isHoveringAuto ? .working : .idle,
                    size: 24,
                    isDecorative: true,
                    registry: registry
                )
                .frame(width: 28, height: 28)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(tilePreviewWellFill(selected: isSelected, accent: MonitorColor.mint))
                )

                VStack(alignment: .leading, spacing: 1) {
                    Text(autoTitle)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(MonitorColor.text)
                        .lineLimit(1)
                    Text(autoSubtitle)
                        .font(.system(size: 10, weight: .regular))
                        .foregroundStyle(MonitorColor.secondary)
                        .lineLimit(1)
                }

                Spacer(minLength: 4)

                if isSelected {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(MonitorColor.mint)
                        .accessibilityHidden(true)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .frame(minHeight: 38)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(tileBackground(selected: isSelected, hovered: isHoveringAuto, accent: MonitorColor.mint))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(
                        tileBorder(selected: isSelected, hovered: isHoveringAuto, accent: MonitorColor.mint),
                        lineWidth: isSelected ? 1.5 : 1
                    )
            )
            .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            isHoveringAuto = hovering
        }
        .accessibilityLabel("\(autoTitle), \(autoSubtitle)")
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private func spriteTile(for sprite: PixelSpriteDefinition) -> some View {
        let isSelected: Bool = {
            guard let raw = normalizedSelection else { return false }
            if raw == sprite.id.rawValue { return true }
            return registry.sprite(forRawID: raw)?.id == sprite.id
        }()
        let isHovered = hoveredID == sprite.id
        let accent = spriteAccentColor(for: sprite)
        let title = sprite.displayName.localized()
        let role = sprite.roleSummary.localized()

        return Button {
            selection = sprite.id.rawValue
        } label: {
            ZStack(alignment: .topTrailing) {
                VStack(spacing: 4) {
                    PixelSpriteView(
                        spriteID: sprite.id,
                        pose: isHovered ? .working : .idle,
                        size: 36,
                        isDecorative: true,
                        registry: registry
                    )
                    .frame(width: 40, height: 40)
                    .background(
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .fill(tilePreviewWellFill(selected: isSelected, accent: accent))
                    )

                    Text(title)
                        .font(.system(size: 11, weight: isSelected ? .semibold : .medium))
                        .foregroundStyle(MonitorColor.text)
                        .lineLimit(1)
                        .minimumScaleFactor(10.0 / 11.0)

                    Text(role)
                        .font(.system(size: 10, weight: .regular))
                        .foregroundStyle(MonitorColor.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                .padding(.horizontal, 6)
                .padding(.vertical, 8)
                .frame(maxWidth: .infinity, minHeight: 74)

                if isSelected {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(accent)
                        .padding(5)
                        .accessibilityHidden(true)
                }
            }
            .background(
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .fill(tileBackground(selected: isSelected, hovered: isHovered, accent: accent))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .strokeBorder(
                        tileBorder(selected: isSelected, hovered: isHovered, accent: accent),
                        lineWidth: isSelected ? 1.75 : 1
                    )
            )
            .contentShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            if hovering {
                hoveredID = sprite.id
            } else if hoveredID == sprite.id {
                hoveredID = nil
            }
        }
        .help("\(title) — \(role)")
        .accessibilityLabel("\(title), \(role)")
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    // MARK: - Surface Styling

    private func spriteAccentColor(for sprite: PixelSpriteDefinition) -> Color {
        guard let rgba = PixelRGBA(hex: sprite.accentHex) else {
            return MonitorColor.mint
        }
        // Darken bright accents in light appearance so all selection rings meet >= 3:1 contrast on #EEF0F4.
        let scale: Double = colorScheme == .light ? 0.70 : 1.0
        return Color(
            .sRGB,
            red: (Double(rgba.r) / 255.0) * scale,
            green: (Double(rgba.g) / 255.0) * scale,
            blue: (Double(rgba.b) / 255.0) * scale,
            opacity: 1.0
        )
    }

    private func tilePreviewWellFill(selected: Bool, accent: Color) -> Color {
        if selected {
            return accent.opacity(colorScheme == .dark ? 0.16 : 0.12)
        }
        return colorScheme == .dark
            ? Color.white.opacity(0.045)
            : Color.black.opacity(0.035)
    }

    private func tileBackground(selected: Bool, hovered: Bool, accent: Color) -> Color {
        if selected {
            return accent.opacity(colorScheme == .dark ? 0.14 : 0.09)
        }
        if hovered {
            return SettingsPalette.hover
        }
        return SettingsPalette.subtleFill
    }

    private func tileBorder(selected: Bool, hovered: Bool, accent: Color) -> Color {
        if selected {
            return accent.opacity(colorSchemeContrast == .increased ? 1.0 : 0.88)
        }
        if hovered {
            return MonitorColor.border
        }
        return SettingsPalette.cardBorder
    }
}
