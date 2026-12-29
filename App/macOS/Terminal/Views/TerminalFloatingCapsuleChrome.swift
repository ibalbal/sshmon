import SSHMonCore
import SwiftUI

/// Floating functional-layer Liquid Glass / frosted capsule surface for terminal overlays
/// (`apple-design` HIG: glass strictly on floating controls above the opaque terminal canvas).
///
/// Honors:
/// - `accessibilityReduceTransparency` (opaque high-contrast fallback)
/// - `colorSchemeContrast == .increased` (reinforced border)
/// - Independent dark/light terminal themes via `isDark`
struct TerminalFloatingGlassSurface: ViewModifier {
    let isDark: Bool
    var cornerRadius: CGFloat = 15
    var tint: Color? = nil

    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast

    private var strokeWidth: CGFloat {
        contrast == .increased ? 1.25 : 0.75
    }

    private var borderColor: Color {
        if let tint, contrast == .increased {
            return tint.opacity(isDark ? 0.65 : 0.55)
        }
        return isDark
            ? Color.white.opacity(contrast == .increased ? 0.34 : 0.14)
            : Color.black.opacity(contrast == .increased ? 0.28 : 0.10)
    }

    private var opaqueFallbackFill: Color {
        isDark
            ? Color(red: 0.13, green: 0.15, blue: 0.18)
            : Color(red: 0.96, green: 0.97, blue: 0.985)
    }

    @ViewBuilder
    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        let shadowColor = Color.black.opacity(isDark ? 0.34 : 0.12)
        content
            .background {
                Group {
                    if reduceTransparency {
                        shape
                            .fill(opaqueFallbackFill)
                            .overlay { shape.strokeBorder(borderColor, lineWidth: max(1.0, strokeWidth)) }
                    } else if #available(macOS 26.0, *) {
                        shape
                            .fill(.clear)
                            .glassEffect(tint.map { Glass.regular.tint($0) } ?? .regular, in: shape)
                            .overlay { shape.strokeBorder(borderColor, lineWidth: strokeWidth) }
                    } else {
                        ZStack {
                            shape.fill(.regularMaterial)
                            shape.fill(opaqueFallbackFill.opacity(isDark ? 0.52 : 0.66))
                            if let tint { shape.fill(tint.opacity(isDark ? 0.16 : 0.10)) }
                        }
                        .overlay { shape.strokeBorder(borderColor, lineWidth: strokeWidth) }
                    }
                }
                .shadow(color: shadowColor, radius: 10, x: 0, y: 4)
            }
            .environment(\.colorScheme, isDark ? .dark : .light)
    }
}

/// Interactive button inside a floating terminal capsule with guaranteed `>= 28×28pt` macOS hit target,
/// hover & press feedback, keyboard focus ring, and optional semantic role styling.
struct TerminalFloatingCapsuleButton: View {
    enum Emphasis {
        case standard
        case primary(Color)
        case destructive
    }

    let title: String
    let systemImage: String?
    let primaryText: Color
    let isDark: Bool
    var emphasis: Emphasis = .standard
    var accessibilityHintText: String? = nil
    let action: () -> Void

    private var foreground: Color {
        switch emphasis {
        case .standard: primaryText
        case .primary: isDark ? Color.white : primaryText
        case .destructive: MonitorColor.coral
        }
    }

    private var restFill: Color? {
        switch emphasis {
        case .standard: nil
        case .primary(let accent): accent.opacity(isDark ? 0.24 : 0.16)
        case .destructive: MonitorColor.coral.opacity(isDark ? 0.16 : 0.11)
        }
    }

    private var hoverFill: Color {
        switch emphasis {
        case .standard: isDark ? Color.white.opacity(0.11) : Color.black.opacity(0.08)
        case .primary(let accent): accent.opacity(isDark ? 0.34 : 0.24)
        case .destructive: MonitorColor.coral.opacity(isDark ? 0.26 : 0.18)
        }
    }

    var body: some View {
        Button(action: action) {
            HStack(spacing: 4.5) {
                if let systemImage {
                    Image(systemName: systemImage)
                        .font(.system(size: 11, weight: .semibold))
                        .accessibilityHidden(true)
                }
                Text(title)
                    .font(.system(size: 11.5, weight: .semibold))
                    .lineLimit(1)
            }
            .foregroundStyle(foreground)
            .padding(.horizontal, 9)
            .padding(.vertical, 4)
            .background {
                if let restFill {
                    RoundedRectangle(cornerRadius: 10, style: .continuous).fill(restFill)
                }
            }
        }
        .buttonStyle(WorkbenchPressableStyle(
            cornerRadius: 10,
            hoverFill: hoverFill,
            selectedFill: nil,
            minWidth: 28,
            minHeight: 28
        ))
        .fixedSize(horizontal: true, vertical: false)
        .accessibilityLabel(accessibilityHintText ?? title)
        .help(accessibilityHintText ?? title)
    }
}

/// Compact adaptive-width floating capsule row used by both local and remote terminal status overlays.
struct TerminalFloatingCapsuleStrip<Actions: View>: View {
    let symbol: String
    let tint: Color
    let text: String
    let primaryText: Color
    let isDark: Bool
    let cornerRadius: CGFloat
    let surfaceTint: Color?
    let fixedSingleLineHeight: CGFloat?
    let hasActions: Bool
    let actions: Actions

    init(
        symbol: String,
        tint: Color,
        text: String,
        primaryText: Color,
        isDark: Bool,
        cornerRadius: CGFloat = 15,
        surfaceTint: Color? = nil,
        fixedSingleLineHeight: CGFloat? = nil,
        hasActions: Bool = true,
        @ViewBuilder actions: () -> Actions
    ) {
        self.symbol = symbol
        self.tint = tint
        self.text = text
        self.primaryText = primaryText
        self.isDark = isDark
        self.cornerRadius = cornerRadius
        self.surfaceTint = surfaceTint
        self.fixedSingleLineHeight = fixedSingleLineHeight
        self.hasActions = hasActions
        self.actions = actions()
    }

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: symbol)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(tint)
                .accessibilityHidden(true)
            Text(text)
                .font(.system(size: 11.5, weight: .medium))
                .monospacedDigit()
                .foregroundStyle(primaryText)
                .lineLimit(fixedSingleLineHeight != nil ? 1 : 2)
                .truncationMode(.tail)
            actions
                .layoutPriority(1)
        }
        .padding(.leading, 11)
        .padding(.trailing, hasActions ? 6 : 11)
        .padding(.vertical, fixedSingleLineHeight != nil ? 0 : 4)
        .frame(minHeight: fixedSingleLineHeight ?? 34, maxHeight: fixedSingleLineHeight)
        .modifier(TerminalFloatingGlassSurface(isDark: isDark, cornerRadius: cornerRadius, tint: surfaceTint))
        .help(text)
    }
}

enum TerminalSharedGuestBannerCopy {
    static let controlled = "共享访客 · 本机已接管"
    static let awaitingControl = "共享访客 · 正在确认控制状态…"

    static func observer(holder: String?, error: String?, mismatchedSize: TerminalSize?) -> String {
        if let error, !error.isEmpty {
            if let holder, !holder.isEmpty { return "未获得控制权 · \(holder) 仍持有" }
            return "未获得控制权：\(error)"
        }
        if let size = mismatchedSize {
            if let holder, !holder.isEmpty {
                return "共享访客 · \(size.cols)×\(size.rows)（\(holder)）"
            }
            return "共享访客 · \(size.cols)×\(size.rows)"
        }
        if let holder, !holder.isEmpty {
            return "共享访客 · 只读（\(holder)）"
        }
        return "共享访客 · 只读"
    }
}

/// Adaptive top floating overlay coordinator for terminal canvases (`apple-design` HIG `layout.md`):
/// - Keeps the non-interactive backdrop completely transparent to pointer events (`allowsHitTesting(false)`).
/// - On wide panes (`>= 560pt`), partitions leading auxiliary pills (<= 40% width) and trailing primary
///   control/safety capsules (<= 56% width) with a guaranteed center gap so they never overlap.
/// - On narrow panes (`< 560pt`, including 220pt splits) when both sides are active, stacks them
///   vertically at `.topTrailing` with primary safety/control capsules on top and auxiliary info below.
struct TerminalTopFloatingOverlayLayout<Leading: View, Trailing: View>: View {
    static var sideBySideMinWidth: CGFloat { 560 }

    let hasLeading: Bool
    let hasTrailing: Bool
    let leading: Leading
    let trailing: Trailing

    @State private var paneWidth: CGFloat = 0

    init(
        hasLeading: Bool,
        hasTrailing: Bool,
        @ViewBuilder leading: () -> Leading,
        @ViewBuilder trailing: () -> Trailing
    ) {
        self.hasLeading = hasLeading
        self.hasTrailing = hasTrailing
        self.leading = leading()
        self.trailing = trailing()
    }

    private var stacksVertically: Bool {
        hasLeading && hasTrailing && paneWidth < Self.sideBySideMinWidth
    }

    var body: some View {
        Color.clear
            .allowsHitTesting(false)
            .onGeometryChange(for: CGFloat.self) { proxy in
                proxy.size.width
            } action: { newWidth in
                if abs(newWidth - paneWidth) > 0.5 { paneWidth = newWidth }
            }
            .overlay(alignment: .topLeading) {
                if hasLeading && !stacksVertically {
                    leading
                        .frame(
                            maxWidth: hasTrailing ? max(140, paneWidth * 0.40 - 16) : nil,
                            alignment: .leading
                        )
                        .padding(.top, 10)
                        .padding(.leading, 12)
                        .padding(.trailing, hasTrailing ? 0 : 16)
                }
            }
            .overlay(alignment: .topTrailing) {
                if hasTrailing || stacksVertically {
                    let trailingMaxWidth: CGFloat? = {
                        guard paneWidth > 0 else { return nil }
                        if hasLeading && !stacksVertically {
                            return max(200, paneWidth * 0.56 - 20)
                        }
                        return max(120, paneWidth - 28)
                    }()
                    WorkbenchGlassGroup(spacing: 6) {
                        VStack(alignment: .trailing, spacing: 6) {
                            if hasTrailing { trailing }
                            if stacksVertically { leading }
                        }
                        .frame(maxWidth: trailingMaxWidth, alignment: .trailing)
                    }
                    .padding(.top, 10)
                    .padding(.trailing, 16)
                    .padding(.leading, 12)
                }
            }
    }
}
