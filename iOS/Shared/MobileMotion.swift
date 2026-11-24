import SwiftUI
import SSHMonShared

public enum MobileMotion {
    public static let select = Animation.snappy(duration: 0.25)
    public static let content = Animation.smooth(duration: 0.35)
    public static let value = Animation.smooth(duration: 0.45)
    public static let press = Animation.snappy(duration: 0.15)
    public static let drawIn = Animation.smooth(duration: 0.8)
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
}
