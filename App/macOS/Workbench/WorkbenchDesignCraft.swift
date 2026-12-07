import SwiftUI
import SSHMonCore

// MARK: - Liquid Glass & Solid Content-Layer Surfaces

/// Two-layer Apple HIG Liquid Glass modifier reserved strictly for floating functional chrome
/// (`WorkbenchTopBar`, `AutopilotGoalBarView`, `WorkbenchHandoffBanner`, zoom capsule, `EdgeApprovalCapsule`).
/// Always provides opaque elevated fallbacks for `accessibilityReduceTransparency` and crisp
/// stroke reinforcement for `colorSchemeContrast == .increased`.
struct WorkbenchGlassSurface: ViewModifier {
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast
    let cornerRadius: CGFloat
    var tint: Color?

    @ViewBuilder
    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        let strokeW: CGFloat = contrast == .increased ? 1.15 : 0.7
        if reduceTransparency {
            content
                .background(SettingsPalette.card, in: shape)
                .overlay { shape.strokeBorder(SettingsPalette.cardBorder, lineWidth: max(1, strokeW)) }
        } else if #available(macOS 26.0, *) {
            content
                .glassEffect(tint.map { Glass.regular.tint($0) } ?? .regular, in: shape)
                .overlay { shape.strokeBorder(SettingsPalette.cardBorder, lineWidth: strokeW) }
        } else {
            content
                .background {
                    ZStack {
                        shape.fill(SettingsPalette.card.opacity(0.76))
                        shape.fill(.ultraThinMaterial)
                        if let tint { shape.fill(tint.opacity(0.28)) }
                    }
                }
                .overlay { shape.strokeBorder(SettingsPalette.cardBorder, lineWidth: strokeW) }
        }
    }
}

/// Generic `InsettableShape` glass chrome for asymmetric floating handles (e.g. `EdgeApprovalCapsuleView`).
struct WorkbenchShapeGlassSurface<S: InsettableShape>: ViewModifier {
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast
    let shape: S
    var tint: Color?
    var borderColor: Color = SettingsPalette.cardBorder

    @ViewBuilder
    func body(content: Content) -> some View {
        let strokeW: CGFloat = contrast == .increased ? 1.25 : 0.9
        if reduceTransparency {
            content
                .background {
                    ZStack {
                        shape.fill(SettingsPalette.card)
                        if let tint { shape.fill(tint.opacity(0.22)) }
                    }
                }
                .overlay { shape.strokeBorder(borderColor, lineWidth: max(1, strokeW)) }
        } else if #available(macOS 26.0, *) {
            content
                .glassEffect(tint.map { Glass.regular.tint($0) } ?? .regular, in: shape)
                .overlay { shape.strokeBorder(borderColor, lineWidth: strokeW) }
        } else {
            content
                .background {
                    ZStack {
                        shape.fill(MonitorColor.background.opacity(0.78))
                        shape.fill(.ultraThinMaterial)
                        if let tint { shape.fill(tint.opacity(0.22)) }
                    }
                }
                .overlay { shape.strokeBorder(borderColor, lineWidth: strokeW) }
        }
    }
}

/// Groups sibling Liquid Glass controls in `GlassEffectContainer` on macOS 26+ (zero double-glass).
struct WorkbenchGlassGroup<Content: View>: View {
    var spacing: CGFloat = CGFloat(AirTTYDesignTokens.Spacing.sm)
    @ViewBuilder let content: () -> Content

    @ViewBuilder
    var body: some View {
        if #available(macOS 26.0, *) {
            GlassEffectContainer(spacing: spacing) { content() }
        } else {
            content()
        }
    }
}

/// Solid elevated content-layer card surface (Plan/Acceptance/Diff/DAG/AIOps cards never stack glass).
struct WorkbenchSolidCard: ViewModifier {
    @Environment(\.colorSchemeContrast) private var contrast
    let cornerRadius: CGFloat
    var borderColor: Color = SettingsPalette.cardBorder
    var fillColor: Color = SettingsPalette.card

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        content
            .background(fillColor, in: shape)
            .overlay { shape.strokeBorder(borderColor, lineWidth: contrast == .increased ? 1.2 : 0.75) }
    }
}

// MARK: - Spring Physics & Reduce-Motion Bridge

/// Maps shared `AirTTYSpringToken` descriptors into `accessibilityReduceMotion`-aware SwiftUI animations.
enum WorkbenchMotion {
    static func animation(_ token: AirTTYSpringToken, reduceMotion: Bool) -> Animation {
        let resolved = token.resolved(reduceMotion: reduceMotion)
        if resolved.isReducedMotion { return .easeInOut(duration: resolved.duration) }
        return .spring(response: resolved.response, dampingFraction: resolved.dampingFraction)
    }

    static func optionalAnimation(_ token: AirTTYSpringToken, reduceMotion: Bool) -> Animation? {
        reduceMotion ? nil : animation(token, reduceMotion: false)
    }

    static func slideTransition(edge: Edge, reduceMotion: Bool) -> AnyTransition {
        reduceMotion ? .opacity : .move(edge: edge).combined(with: .opacity)
    }

    static func concentricRadius(outer: CGFloat, padding: CGFloat, minimum: CGFloat = 4) -> CGFloat {
        CGFloat(AirTTYDesignTokens.concentricInnerRadius(
            outer: Double(outer), padding: Double(padding), minimum: Double(minimum)
        ))
    }
}

// MARK: - Tactile Pointer Controls (Hover, Press Scale, Keyboard Focus Ring)

struct WorkbenchPressableStyle: ButtonStyle {
    var cornerRadius: CGFloat = 6
    var hoverFill: Color = SettingsPalette.hover
    var selectedFill: Color? = nil
    var minWidth: CGFloat? = nil
    var minHeight: CGFloat? = nil
    var focusTint: Color = MonitorColor.mint

    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isHovered = false
    @FocusState private var isFocused: Bool

    func makeBody(configuration: Configuration) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        let scale: CGFloat = (configuration.isPressed && !reduceMotion) ? CGFloat(AirTTYDesignTokens.pressScale) : 1.0
        configuration.label
            .frame(minWidth: minWidth, minHeight: minHeight)
            .background {
                if let selectedFill { shape.fill(selectedFill) }
                else if isHovered && isEnabled { shape.fill(hoverFill) }
            }
            .overlay {
                if isFocused { shape.strokeBorder(focusTint, lineWidth: 1.5) }
            }
            .contentShape(shape)
            .scaleEffect(scale)
            .opacity(!isEnabled ? 0.45 : (configuration.isPressed ? 0.90 : 1.0))
            .focused($isFocused)
            .onHover { isHovered = $0 }
            .animation(reduceMotion ? nil : .easeOut(duration: AirTTYInteraction.hoverTransitionDuration), value: isHovered)
            .animation(WorkbenchMotion.optionalAnimation(.tactilePress, reduceMotion: reduceMotion), value: configuration.isPressed)
    }
}

struct WorkbenchLinkButtonStyle: ButtonStyle {
    var tint: Color = MonitorColor.blue
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isHovered = false
    @FocusState private var isFocused: Bool

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(tint)
            .underline(isHovered && isEnabled, color: tint)
            .padding(.horizontal, 2)
            .padding(.vertical, 2)
            .frame(minHeight: 20)
            .overlay {
                if isFocused {
                    RoundedRectangle(cornerRadius: 4, style: .continuous).strokeBorder(tint.opacity(0.8), lineWidth: 1.25)
                }
            }
            .contentShape(Rectangle())
            .opacity(!isEnabled ? 0.45 : (configuration.isPressed ? 0.82 : 1.0))
            .focused($isFocused)
            .onHover { isHovered = $0 }
            .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: isHovered)
    }
}

// MARK: - Unified Link-Tier Palette

enum WorkbenchTierPalette {
    static func tint(for tier: WorkbenchNodeTier) -> Color {
        switch tier {
        case .local: return SettingsPalette.tierLocalIndigo
        case .tier1SSH: return MonitorColor.secondary
        case .tier2SMLD: return SettingsPalette.tier2Teal
        case .tier3Mesh: return MonitorColor.mint
        }
    }

    static func tint(forRawTier raw: String) -> Color {
        let normalized = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if HandoffSuggestionEvaluator.isTier3Node(tier: normalized) { return MonitorColor.mint }
        if normalized.contains("local") || normalized == "mac" { return SettingsPalette.tierLocalIndigo }
        if normalized.contains("smld") || normalized.contains("tier2") || normalized == "2" { return SettingsPalette.tier2Teal }
        return MonitorColor.secondary
    }

    static func badgeLabel(forRawTier raw: String) -> String {
        let normalized = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if HandoffSuggestionEvaluator.isTier3Node(tier: normalized) { return "T3 Mesh" }
        if normalized.contains("local") || normalized == "mac" { return "本地" }
        if normalized.contains("smld") || normalized.contains("tier2") || normalized == "2" { return "T2 SMLD" }
        return "T1 SSH"
    }
}
