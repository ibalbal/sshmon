import Foundation

/// Pure Foundation spacing scale shared across macOS and iOS/iPadOS surfaces (points).
public enum AirTTYSpacing {
    public static let xxs: Double = 4
    public static let xs: Double = 6
    public static let sm: Double = 8
    public static let md: Double = 12
    public static let lg: Double = 16
    public static let xl: Double = 20
    public static let xxl: Double = 24
}

/// Concentric corner radius metrics aligned with Apple HIG container nesting (points).
public enum AirTTYCornerRadius {
    public static let control: Double = 8
    public static let innerCard: Double = 10
    public static let windowInset: Double = 12
    public static let card: Double = 14
    public static let sheet: Double = 18
    public static let pill: Double = 999
}

/// Minimum optical hit-target floors across touch (iOS/iPadOS) and pointer (macOS) ergonomics.
public enum AirTTYHitTarget {
    public static let iosMinTap: Double = 44
    public static let macMinControl: Double = 28
    public static let iosComfortableRow: Double = 48
}

/// Pure numeric spring/fade timing descriptor mapped by app layers to SwiftUI `Animation`.
public struct AirTTYSpringToken: Codable, Equatable, Hashable, Sendable {
    public let name: String
    public let response: Double
    public let dampingFraction: Double
    public let duration: Double
    public let isReducedMotion: Bool

    public init(
        name: String,
        response: Double,
        dampingFraction: Double,
        duration: Double,
        isReducedMotion: Bool = false
    ) {
        self.name = name
        self.response = response.isFinite ? max(0, response) : 0
        self.dampingFraction = dampingFraction.isFinite ? min(1.0, max(0.05, dampingFraction)) : 1.0
        self.duration = duration.isFinite ? max(0, duration) : 0
        self.isReducedMotion = isReducedMotion
    }

    /// Crisp feedback for tab toggles, chips, and compact disclosure states.
    public static let snappy = AirTTYSpringToken(
        name: "snappy",
        response: 0.28,
        dampingFraction: 0.86,
        duration: 0.25
    )

    /// Balanced motion for cards, sidebars, drawers, and matched-geometry selection pills.
    public static let smooth = AirTTYSpringToken(
        name: "smooth",
        response: 0.38,
        dampingFraction: 0.88,
        duration: 0.35
    )

    /// Calm, expansive motion for sheets, DAG layout transitions, and detail panes.
    public static let gentle = AirTTYSpringToken(
        name: "gentle",
        response: 0.50,
        dampingFraction: 0.90,
        duration: 0.45
    )

    /// Short tactile press/release detent paired with `AirTTYDesignTokens.pressScale`.
    public static let tactilePress = AirTTYSpringToken(
        name: "tactilePress",
        response: 0.18,
        dampingFraction: 0.82,
        duration: 0.16
    )

    /// Accessibility `reduceMotion` cross-fade substitute with zero spring overshoot.
    public static let reducedMotionFade = AirTTYSpringToken(
        name: "reducedMotionFade",
        response: 0.0,
        dampingFraction: 1.0,
        duration: 0.15,
        isReducedMotion: true
    )

    /// Returns `.reducedMotionFade` when `reduceMotion` is enabled.
    public func resolved(reduceMotion: Bool) -> AirTTYSpringToken {
        reduceMotion ? .reducedMotionFade : self
    }
}

/// Tactile interaction scalars for pointer and touch controls.
public enum AirTTYInteraction {
    public static let pressScale: Double = 0.975
    public static let hoverTransitionDuration: Double = 0.14
    public static let edgeDockHoverDelayMs: Int = 65
}

/// Semantic badge contrast & translucency metrics targeting WCAG AA / Increase Contrast.
public enum AirTTYBadgeContrast {
    public static let minTextContrastRatio: Double = 4.5
    public static let minLargeTextContrastRatio: Double = 3.0
    public static let highContrastTextRatio: Double = 7.0
    public static let fillOpacityLight: Double = 0.14
    public static let fillOpacityDark: Double = 0.22
    public static let borderOpacityLight: Double = 0.26
    public static let borderOpacityDark: Double = 0.38
    public static let pillHorizontalPadding: Double = 8
    public static let pillVerticalPadding: Double = 3
}

/// Configurable entry placement for the macOS M4 Orchestration & Triggers section (locked per N4).
public enum OrchestrationEntryPlacement: String, Codable, CaseIterable, Equatable, Hashable, Sendable {
    /// Default per master plan N4: bottom of the left workbench sidebar, collapsed by default.
    case sidebarBottomCollapsed = "sidebar_bottom_collapsed"
    /// Optional compact topbar popover launcher toggleable in settings.
    case topbarPopover = "topbar_popover"

    public static let defaultPlacement: OrchestrationEntryPlacement = .sidebarBottomCollapsed
}

/// Foundation-only umbrella namespace for shared Apple HIG numeric & semantic design tokens.
public enum AirTTYDesignTokens {
    public typealias Spacing = AirTTYSpacing
    public typealias CornerRadius = AirTTYCornerRadius
    public typealias HitTarget = AirTTYHitTarget
    public typealias Motion = AirTTYSpringToken
    public typealias Interaction = AirTTYInteraction
    public typealias BadgeContrast = AirTTYBadgeContrast

    public static let pressScale: Double = AirTTYInteraction.pressScale
    public static let defaultOrchestrationEntryPlacement: OrchestrationEntryPlacement = .sidebarBottomCollapsed

    /// Computes a concentric inner corner radius `max(minimum, outer - padding)` clamped to `[0, outer]`.
    /// Non-finite or negative `outer` returns `0`; negative `padding` is clamped to `0`.
    public static func concentricInnerRadius(
        outer: Double,
        padding: Double,
        minimum: Double = 0
    ) -> Double {
        guard outer.isFinite, outer > 0 else { return 0 }
        let safePadding = padding.isFinite ? max(0, padding) : outer
        let safeMinimum = minimum.isFinite ? min(outer, max(0, minimum)) : 0
        return min(outer, max(safeMinimum, outer - safePadding))
    }
}
