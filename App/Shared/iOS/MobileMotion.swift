import SwiftUI
import SSHMonShared

public enum MobileMotion {
    public static let select = Animation.snappy(duration: 0.25)
    public static let content = Animation.smooth(duration: 0.35)
    public static let value = Animation.smooth(duration: 0.45)
    public static let press = Animation.snappy(duration: 0.15)
    public static let drawIn = Animation.smooth(duration: 0.8)
    public static let springInteractive = Animation.spring(response: 0.34, dampingFraction: 0.78)
    public static let springSnappy = Animation.spring(response: 0.26, dampingFraction: 0.84)
    public static let springBouncy = Animation.spring(response: 0.38, dampingFraction: 0.74)
    public static let reducedFade = Animation.easeInOut(duration: MotionPolicy.reducedFadeDuration)

    public static func animation(for kind: MotionKind, reduceMotion: Bool, fallbackToFade: Bool = true) -> Animation? {
        switch MotionPolicy.resolve(kind, reduceMotion: reduceMotion, fallbackToFade: fallbackToFade) {
        case .standard(.select): return select
        case .standard(.content): return content
        case .standard(.value): return value
        case .standard(.press): return press
        case .standard(.drawIn): return drawIn
        case .reducedFade(let duration): return .easeInOut(duration: duration)
        case .disabled: return nil
        }
    }

    public static var cardTransition: AnyTransition {
        .asymmetric(
            insertion: .move(edge: .top).combined(with: .opacity),
            removal: .scale(scale: 0.96).combined(with: .opacity)
        )
    }

    public static func resolved(
        _ animation: Animation?,
        reduceMotion: Bool,
        fallbackToFade: Bool = true
    ) -> Animation? {
        guard animation != nil else { return nil }
        if !reduceMotion {
            return animation
        }
        return fallbackToFade ? reducedFade : nil
    }

    public static func withMotionAwareAnimation<Result>(
        _ animation: Animation? = springSnappy,
        reduceMotion: Bool,
        fallbackToFade: Bool = true,
        _ body: () throws -> Result
    ) rethrows -> Result {
        try withAnimation(resolved(animation, reduceMotion: reduceMotion, fallbackToFade: fallbackToFade), body)
    }
}

/// Tactile Apple-native press feedback style (0.97 scale, 0.90 opacity); degrades to opacity-only fade under Reduce Motion.
public struct PressableButtonStyle: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public init() {}

    public func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect((configuration.isPressed && !reduceMotion) ? 0.97 : 1.0)
            .opacity(configuration.isPressed ? 0.90 : 1.0)
            .animation(
                MobileMotion.animation(for: .press, reduceMotion: reduceMotion),
                value: configuration.isPressed
            )
    }
}

/// Subtle Bento card tactile spring press feedback (0.985 scale); degrades cleanly under Reduce Motion.
public struct BentoCardPressStyle: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public init() {}

    public func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect((configuration.isPressed && !reduceMotion) ? 0.982 : 1.0)
            .opacity(configuration.isPressed ? 0.93 : 1.0)
            .animation(
                MobileMotion.resolved(MobileMotion.springSnappy, reduceMotion: reduceMotion),
                value: configuration.isPressed
            )
    }
}

/// Strictly for the navigation & control chrome layer per Apple iOS 26/27 Liquid Glass HIG.
/// Preserves structural identity via `@ViewBuilder` (zero `AnyView`) with `accessibilityReduceTransparency`
/// and `colorSchemeContrast` opaque elevated fallbacks. Never apply to scrollable content cards or list cells.
private struct LiquidGlassChromeModifier<S: InsettableShape>: ViewModifier {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    let shape: S
    let tint: Color?
    let interactive: Bool

    private var strokeWidth: CGFloat {
        colorSchemeContrast == .increased ? 1.25 : 0.75
    }

    @available(iOS 26.0, *)
    private var resolvedGlass: Glass {
        var glass: Glass = .regular
        if let tint {
            glass = glass.tint(tint)
        }
        if interactive {
            glass = glass.interactive()
        }
        return glass
    }

    @ViewBuilder
    func body(content: Content) -> some View {
        if reduceTransparency {
            content
                .background {
                    ZStack {
                        shape.fill(MobilePalette.surface)
                        if let tint {
                            shape.fill(tint.opacity(colorScheme == .dark ? 0.14 : 0.08))
                        }
                    }
                }
                .overlay {
                    shape.strokeBorder(MobilePalette.strongLine, lineWidth: max(1.0, strokeWidth))
                }
                .shadow(
                    color: Color.black.opacity(colorScheme == .dark ? 0.28 : 0.07),
                    radius: 8,
                    x: 0,
                    y: 3
                )
        } else if #available(iOS 26.0, *) {
            content
                .glassEffect(resolvedGlass, in: shape)
                .overlay {
                    if colorSchemeContrast == .increased {
                        shape.strokeBorder(MobilePalette.strongLine, lineWidth: strokeWidth)
                    } else {
                        shape.strokeBorder(
                            LinearGradient(
                                colors: [MobilePalette.cardHighlight, Color.clear],
                                startPoint: .top,
                                endPoint: .bottom
                            ),
                            lineWidth: 0.5
                        )
                    }
                }
        } else {
            content
                .background {
                    ZStack {
                        shape.fill(.ultraThinMaterial)
                        if let tint {
                            shape.fill(tint.opacity(colorScheme == .dark ? 0.16 : 0.12))
                        }
                    }
                }
                .overlay {
                    shape.strokeBorder(
                        colorSchemeContrast == .increased
                            ? MobilePalette.strongLine
                            : (colorScheme == .dark ? Color.white.opacity(0.18) : Color.black.opacity(0.08)),
                        lineWidth: strokeWidth
                    )
                }
                .shadow(
                    color: Color.black.opacity(colorScheme == .dark ? 0.32 : 0.08),
                    radius: 12,
                    x: 0,
                    y: 4
                )
        }
    }
}

/// Silky first-appearance staggered rise + fade for top-level Bento modules; instant under Reduce Motion.
private struct StaggeredAppearModifier: ViewModifier {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let index: Int
    @State private var appeared = false

    func body(content: Content) -> some View {
        let clamped = min(max(index, 0), 8)
        content
            .opacity(reduceMotion || appeared ? 1.0 : 0.0)
            .offset(y: (reduceMotion || appeared) ? 0 : 10)
            .onAppear {
                guard !appeared else { return }
                if reduceMotion {
                    appeared = true
                } else {
                    withAnimation(MobileMotion.springInteractive.delay(Double(clamped) * 0.035)) {
                        appeared = true
                    }
                }
            }
    }
}

private struct MotionAwareAnimationModifier<V: Equatable>: ViewModifier {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let animation: Animation?
    let value: V
    let fallbackToFade: Bool

    func body(content: Content) -> some View {
        content.animation(
            MobileMotion.resolved(animation, reduceMotion: reduceMotion, fallbackToFade: fallbackToFade),
            value: value
        )
    }
}

private struct MotionAwareTransitionModifier: ViewModifier {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let standard: AnyTransition

    func body(content: Content) -> some View {
        content.transition(reduceMotion ? .opacity : standard)
    }
}

/// One-shot status dot pulse halo when entering `.attention` or `.offline`.
public struct StatusDotView: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    public let health: HostHealth
    public var size: CGFloat = MobileMetrics.statusDotSize

    @State private var pulseTrigger: Int = 0

    public init(health: HostHealth, size: CGFloat = MobileMetrics.statusDotSize) {
        self.health = health
        self.size = size
    }

    public var body: some View {
        ZStack {
            if !reduceMotion {
                Circle()
                    .fill(health.color.opacity(0.30))
                    .frame(width: size, height: size)
                    .phaseAnimator([1.0, 1.6, 1.0], trigger: pulseTrigger) { content, scale in
                        content
                            .scaleEffect(scale)
                            .opacity(scale > 1.05 ? 0.30 : 0.0)
                    } animation: { _ in
                        .easeInOut(duration: 0.3)
                    }
            }
            Circle()
                .fill(health.color)
                .frame(width: size, height: size)
                .motionAware(MobileMotion.value, value: health)
        }
        .frame(width: size, height: size)
        .onChange(of: health) { oldHealth, newHealth in
            if oldHealth != newHealth && (newHealth == .attention || newHealth == .offline) {
                pulseTrigger += 1
            }
        }
        .accessibilityHidden(true)
    }
}

/// Skeleton opacity pulse (0.5 <-> 1.0, 0.8s per phase) for initial uncached loading state.
public struct SkeletonBreathingModifier: ViewModifier {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public func body(content: Content) -> some View {
        if reduceMotion {
            content.opacity(0.75)
        } else {
            content.phaseAnimator([0.5, 1.0]) { view, opacity in
                view.opacity(opacity)
            } animation: { _ in
                .easeInOut(duration: 0.8)
            }
        }
    }
}

private struct TerminalZoomNamespaceKey: EnvironmentKey {
    static let defaultValue: Namespace.ID? = nil
}

public extension EnvironmentValues {
    var terminalZoomNamespace: Namespace.ID? {
        get { self[TerminalZoomNamespaceKey.self] }
        set { self[TerminalZoomNamespaceKey.self] = newValue }
    }
}

/// iOS 18 zoom transition source wrapper with clean iOS 17 & Reduce Motion fallback.
private struct ZoomSourceModifier<ID: Hashable>: ViewModifier {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let id: ID
    let namespace: Namespace.ID?

    func body(content: Content) -> some View {
        if #available(iOS 18.0, *), !reduceMotion, let namespace {
            content.matchedTransitionSource(id: id, in: namespace)
        } else {
            content
        }
    }
}

/// iOS 18 zoom navigation transition destination wrapper with clean iOS 17 & Reduce Motion fallback.
private struct ZoomDestinationModifier<ID: Hashable>: ViewModifier {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let sourceID: ID
    let namespace: Namespace.ID?

    func body(content: Content) -> some View {
        if #available(iOS 18.0, *), !reduceMotion, let namespace {
            content.navigationTransition(.zoom(sourceID: sourceID, in: namespace))
        } else {
            content
        }
    }
}

public extension View {
    func motionAware<V: Equatable>(
        _ animation: Animation?,
        value: V,
        fallbackToFade: Bool = true
    ) -> some View {
        modifier(MotionAwareAnimationModifier(animation: animation, value: value, fallbackToFade: fallbackToFade))
    }

    func motionAwareTransition(_ standard: AnyTransition) -> some View {
        modifier(MotionAwareTransitionModifier(standard: standard))
    }

    func skeletonBreathing() -> some View {
        modifier(SkeletonBreathingModifier())
    }

    func zoomTransitionSource<ID: Hashable>(id: ID, in namespace: Namespace.ID?) -> some View {
        modifier(ZoomSourceModifier(id: id, namespace: namespace))
    }

    func zoomTransitionDestination<ID: Hashable>(sourceID: ID, in namespace: Namespace.ID?) -> some View {
        modifier(ZoomDestinationModifier(sourceID: sourceID, namespace: namespace))
    }

    /// Applies authentic iOS 26/27 Liquid Glass strictly to floating controls and navigation chrome.
    func liquidGlassChrome<S: InsettableShape>(
        in shape: S,
        tint: Color? = nil,
        interactive: Bool = true
    ) -> some View {
        modifier(LiquidGlassChromeModifier(shape: shape, tint: tint, interactive: interactive))
    }

    func staggeredAppear(index: Int) -> some View {
        modifier(StaggeredAppearModifier(index: index))
    }
}
