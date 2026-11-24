import SwiftUI
import SSHMonShared

enum WatchMotion {
    static let select = Animation.snappy(duration: 0.25)
    static let content = Animation.smooth(duration: 0.35)
    static let value = Animation.smooth(duration: 0.45)
    static let press = Animation.snappy(duration: 0.15)
    static let drawIn = Animation.smooth(duration: 0.8)
    static let reducedFade = Animation.easeInOut(duration: MotionPolicy.reducedFadeDuration)

    static func animation(for kind: MotionKind, reduceMotion: Bool, fallbackToFade: Bool = true) -> Animation? {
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

    static func resolved(_ animation: Animation?, reduceMotion: Bool, fallbackToFade: Bool = true) -> Animation? {
        guard animation != nil else { return nil }
        if !reduceMotion { return animation }
        return fallbackToFade ? reducedFade : nil
    }
}

private struct WatchMotionAwareModifier<V: Equatable>: ViewModifier {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let animation: Animation?
    let value: V
    let fallbackToFade: Bool

    func body(content: Content) -> some View {
        content.animation(
            WatchMotion.resolved(animation, reduceMotion: reduceMotion, fallbackToFade: fallbackToFade),
            value: value
        )
    }
}

/// Cross-OS sync icon handling watchOS 11 `.symbolEffect(.rotate)` with watchOS 10 `.symbolEffect(.pulse)` fallback.
struct WatchSyncAnimatedIcon: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let isSyncing: Bool
    let showSuccessCheckmark: Bool

    var body: some View {
        Group {
            if showSuccessCheckmark {
                Image(systemName: "checkmark")
                    .fontWeight(.bold)
            } else {
                syncSpinnerIcon
            }
        }
        .contentTransition(.symbolEffect(.replace))
    }

    @ViewBuilder
    private var syncSpinnerIcon: some View {
        #if os(watchOS)
        if #available(watchOS 11.0, *) {
            if reduceMotion {
                Image(systemName: "arrow.triangle.2.circlepath")
            } else {
                Image(systemName: "arrow.triangle.2.circlepath")
                    .symbolEffect(.rotate, isActive: isSyncing)
            }
        } else {
            if reduceMotion {
                Image(systemName: "arrow.triangle.2.circlepath")
            } else {
                Image(systemName: "arrow.triangle.2.circlepath")
                    .symbolEffect(.pulse, isActive: isSyncing)
            }
        }
        #else
        Image(systemName: "arrow.triangle.2.circlepath")
        #endif
    }
}

extension View {
    func watchMotionAware<V: Equatable>(
        _ animation: Animation?,
        value: V,
        fallbackToFade: Bool = true
    ) -> some View {
        modifier(WatchMotionAwareModifier(animation: animation, value: value, fallbackToFade: fallbackToFade))
    }
}
