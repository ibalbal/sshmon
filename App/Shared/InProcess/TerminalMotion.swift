import SwiftUI

// MARK: - Motion Tokens (interaction-motion.md §2)

/// Single source of truth for terminal peripheral motion tokens (`interaction-motion.md` §2).
/// Terminal content, pane layouts, selection handles, cursor, and high-frequency actions use zero animation.
enum TerminalMotion {
    static let fadeQuickDuration: Double = 0.15
    static let panelSpring = Animation.spring(response: 0.35, dampingFraction: 1.0)
    static let releaseSpring = Animation.spring(response: 0.35, dampingFraction: 0.85)
    static let fadeQuick = Animation.easeOut(duration: fadeQuickDuration)

    static func panel(reduceMotion: Bool) -> Animation { reduceMotion ? fadeQuick : panelSpring }
    static func release(reduceMotion: Bool) -> Animation { reduceMotion ? fadeQuick : releaseSpring }
    static func statusFade(reduceMotion: Bool) -> Animation? { reduceMotion ? nil : fadeQuick }
}
