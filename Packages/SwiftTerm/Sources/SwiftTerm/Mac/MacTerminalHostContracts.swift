#if os(macOS)
import AppKit
import Foundation

// MARK: - Per-Window Metal Render Thread Boundary

/// Per-window Metal render-thread provider for macOS terminal panes (P2-00 §1, §5.2.1; P2-05C §2.2).
///
/// Defined in `SwiftTerm` so `05C-A` (`MacTerminalSurfaceView`) can bind directly to the window's
/// dedicated `TerminalWindowRenderThread` without depending on `SSHMonApp`, while `App/macOS`
/// adopts this protocol directly with zero duplicate definition.
///
/// - Unique Implementer: `05C-D` (`MacWindowRenderHost`, exposed by `WorkspaceWindowController`
///   and `WorkbenchWindowController`).
/// - Consumers: `05C-A` (`MacTerminalSurfaceView`), `05C-C` (`SSHShellView`, `TerminalContainer`),
///   and `05C-D` (`AppModel+PanelsAndAppearance`).
@MainActor
public protocol MacWindowRenderThreadProviding: AnyObject {
    /// The window's dedicated render thread, or `nil` once window teardown has invalidated it.
    /// - Unique Implementer: `05C-D` (`MacWindowRenderHost`).
    /// - SwiftTerm API: `TerminalWindowRenderThread`.
    var windowRenderThread: TerminalWindowRenderThread? { get }

    /// Active display maximum refresh rate in Hz (e.g. `60` on external 60 Hz display, `120` on ProMotion).
    /// - Unique Implementer: `05C-D` (`MacWindowRenderHost`).
    /// - SwiftTerm API: feeds `TerminalSurfacePolicyState.displayMaxRefreshRateHz`.
    var displayMaxRefreshRateHz: Int { get }

    /// Reinstalls the window's macOS display cadence clock after moving to a different display/screen.
    /// - Unique Implementer: `05C-D` (`MacWindowRenderHost`).
    /// - SwiftTerm API: `TerminalWindowRenderThread.installCadenceClock(for:completion:)`.
    func refreshDisplayCadence(for view: NSView)

    /// Captures an asynchronous offscreen Metal snapshot of `surface` on this window's render thread
    /// without invoking `bitmapImageRepForCachingDisplay`.
    /// - Unique Implementer: `05C-D` (`MacWindowRenderHost`).
    /// - SwiftTerm API: `TerminalWindowRenderThread.captureOffscreen(surface:completion:)`.
    func captureOffscreen(
        surface: TerminalRenderSurface,
        completion: @escaping @Sendable (Result<TerminalOffscreenCaptureResult?, Error>) -> Void
    )
}

// MARK: - View-Level Value Contracts (Package-Visible to SwiftTerm)

/// Non-IME interaction changes applied to the single presentation owner so unrelated interaction
/// fields (such as active IME preedit) are never overwritten and `interactionRevision` remains
/// monotonically owned in one place (P2-00 §5.2.1, §9.1).
public enum MacTerminalInteractionChange: Equatable, Sendable {
    case focus(Bool, at: ContinuousClock.Instant)
    case hoveredLink(TerminalHoveredLink?, modifierActive: Bool)
    case interactiveGesture(Bool)
    case inputActivity(sequence: UInt64, at: ContinuousClock.Instant)
}

/// Immutable search query emitted by `MacFindBarView` (`05C-A`) to the host without importing `SSHMonCore`.
/// Maps 1:1 to `SSHMonCore.TerminalSearchQuery` (P2-00 §13.3).
public struct MacTerminalSearchQuery: Equatable, Hashable, Sendable {
    public var text: String
    public var caseSensitive: Bool
    public var isRegex: Bool

    public init(text: String, caseSensitive: Bool = false, isRegex: Bool = false) {
        self.text = text
        self.caseSensitive = caseSensitive
        self.isRegex = isRegex
    }
}

/// Immutable search result readout consumed by `MacFindBarView` (`05C-A`) inside `SwiftTerm`
/// without importing `SSHMonCore`. Maps 1:1 from `SSHMonCore.TerminalSearchSummary` (P2-00 §13.3).
public struct MacTerminalSearchSummary: Equatable, Sendable {
    public let generation: UInt64
    public let matchCount: Int
    public let currentIndex: Int?
    public let truncated: Bool
    public let status: TerminalSearchCommitStatus

    public init(
        generation: UInt64,
        matchCount: Int,
        currentIndex: Int?,
        truncated: Bool,
        status: TerminalSearchCommitStatus
    ) {
        self.generation = generation
        self.matchCount = matchCount
        self.currentIndex = currentIndex
        self.truncated = truncated
        self.status = status
    }
}

/// Logical user input emitted by the macOS terminal view (`05C-A` / `05C-C`) to its host without
/// depending on `SSHMonCore`. Maps 1:1 to `TerminalSessionCore.send(_:)` and `paste(_:)`.
public enum MacTerminalViewInput: Equatable, Sendable {
    case key(TerminalKeyEvent)
    case mouse(TerminalMouseEvent)
    case focus(Bool)
    case text(String)
    case paste(String)
    case bytes(Data)
}

/// Selection intent emitted by the macOS terminal view from `TerminalPresentedSnapshot` hit-testing.
/// Maps 1:1 to `TerminalSessionCore.select(_: TerminalAnchoredSelectionRequest)` and `select(_: TerminalSelectionRequest)`.
public enum MacTerminalSelectionAction: Equatable, Sendable {
    case clear
    case anchored(TerminalAnchoredSelectionRequest)
    case word(row: Int, col: Int)
    case line(row: Int)
    case all
}

// MARK: - Surface Presentation Sink (View / Surface Owner: 05C-A)

/// Surface-side presentation and find-bar readout sink owned exclusively by the macOS rendering view host.
///
/// Separates view/surface presentation synchronization (IME preedit, interaction metadata, 120 Hz sub-row
/// offset, layout presentation, display appearance, policy, and find-bar summary) from `MacTerminalSessionDriver`
/// so `TerminalSessionCore` needs zero forwarding wrapper class.
///
/// - Unique Implementer: `05C-A` (`MacTerminalSurfaceView`).
/// - Consumers: `05C-C` (`SSHShellView*`, `TerminalContainer`) and `05C-D` (`MacTerminalConfigurationSync`).
@MainActor
public protocol MacTerminalPresentationSink: AnyObject {
    /// Updates presentation-only IME preedit composition without touching the terminal buffer, copy,
    /// checkpoint, or triggering input-follow. Pass `nil` on commit, cancel, or pane switch.
    /// - Unique Implementer: `05C-A` (`MacTerminalSurfaceView`).
    /// - SwiftTerm API: updates `TerminalInteractionPresentation.ime` via `TerminalRenderSurface.updatePresentation(_:)`.
    func updateIMEComposition(_ composition: TerminalIMEComposition?)

    /// Updates non-IME presentation interaction metadata advancing only `interactionRevision` (zero row re-shape).
    /// - Unique Implementer: `05C-A` (`MacTerminalSurfaceView`).
    /// - SwiftTerm API: updates `TerminalPresentationState.interaction` via `TerminalRenderSurface.updatePresentation(_:)`.
    func updateInteraction(_ change: MacTerminalInteractionChange)

    /// Updates zero-reshape fractional sub-row scroll offset advancing only `transformRevision` (P2-00 §5.2.1).
    /// - Unique Implementer: `05C-A` (`MacTerminalSurfaceView`).
    /// - SwiftTerm API: updates `TerminalTransformPresentation.subrowOffset` via `TerminalRenderSurface.updatePresentation(_:)`.
    func updateSubrowOffset(_ subrowOffset: Double)

    /// Applies layout geometry and font presentation to the surface, advancing `layoutRevision`
    /// (and `transformRevision` when drawable size or insets change) without overwriting IME or appearance.
    /// Host pairs this with `TerminalSessionCore.applyConfiguration(_:)` for engine-side grid commit.
    /// - Unique Implementer: `05C-A` (`MacTerminalSurfaceView`).
    /// - SwiftTerm / Core API: `TerminalRenderSurface.updatePresentation(_:)` (paired with `TerminalSessionCore.applyConfiguration(_:)`).
    func applyLayout(_ layout: TerminalLayoutPresentation)

    /// Applies display appearance colors and accessibility preferences, advancing only `appearanceRevision`
    /// (zero row re-shape) without overwriting layout, IME, or sub-row offset.
    /// Host pairs this with `TerminalSessionCore.applyConfiguration(_:)` for engine-side default palette commit.
    /// - Unique Implementer: `05C-A` (`MacTerminalSurfaceView`).
    /// - SwiftTerm / Core API: `TerminalRenderSurface.updatePresentation(_:)` and `TerminalRenderSurface.updatePolicy(_:)`
    ///   (paired with `TerminalSessionCore.applyConfiguration(_:)`).
    func updateDisplayAppearance(
        _ appearance: TerminalAppearancePresentation,
        accessibility: TerminalAccessibilityPreferences
    )

    /// Applies surface scheduling policy (visibility, minimization, active, focused, low-power, display Hz, drawable size).
    /// - Unique Implementer: `05C-A` (`MacTerminalSurfaceView`).
    /// - SwiftTerm API: `TerminalRenderSurface.updatePolicy(_:)`.
    func updateSurfacePolicy(_ policy: TerminalSurfacePolicyState)

    /// Updates the find bar readout with the latest search result summary reported by the host.
    /// - Unique Implementer: `05C-A` (`MacTerminalSurfaceView` → `MacFindBarView`).
    /// - SwiftTerm API: `MacFindBarView` readout update from `MacTerminalSearchSummary`.
    func updateSearchSummary(_ summary: MacTerminalSearchSummary)
}

// MARK: - View-to-Host Event Delegate (SwiftTerm -> App Host)

/// Host event delegate through which `MacTerminalSurfaceView` (`05C-A`) reports user input, selection,
/// scrolling, search requests, IME preedit changes, and layout geometry updates without importing `SSHMonCore`.
///
/// - Unique Implementer: `05C-C` / `05C-D` (macOS terminal view/session host wiring view events to `TerminalSessionCore`).
/// - Caller: `05C-A` (`MacTerminalSurfaceView`, `MacFindBarView`).
@MainActor
public protocol MacTerminalViewEventDelegate: AnyObject {
    /// Reports keyboard, mouse, DEC 1004 focus, committed text, paste, or raw byte input.
    /// - Unique Implementer: `05C-C` / `05C-D`.
    /// - Core API: `TerminalSessionCore.send(_:)` / `TerminalSessionCore.paste(_:)`.
    func terminalView(_ view: NSView, didEmitInput input: MacTerminalViewInput)

    /// Reports a `TerminalPresentedSnapshot`-anchored or semantic selection request.
    /// - Unique Implementer: `05C-C` / `05C-D`.
    /// - Core API: `TerminalSessionCore.select(_: TerminalAnchoredSelectionRequest)` / `TerminalSessionCore.select(_: TerminalSelectionRequest)`.
    func terminalView(_ view: NSView, didRequestSelection action: MacTerminalSelectionAction)

    /// Reports a viewport scroll request (lines, page, top, bottom, or absolute line).
    /// - Unique Implementer: `05C-C` / `05C-D`.
    /// - Core API: `TerminalSessionCore.scroll(_:)`.
    func terminalView(_ view: NSView, didRequestScroll request: TerminalScrollRequest)

    /// Reports a search query change or clear (`nil`) initiated from `MacFindBarView` or find actions.
    /// - Unique Implementer: `05C-C` / `05C-D`.
    /// - Core API: `TerminalSessionCore.search(_:)`.
    func terminalView(_ view: NSView, didRequestSearch query: MacTerminalSearchQuery?)

    /// Reports next/previous match navigation for `generation`.
    /// - Unique Implementer: `05C-C` / `05C-D`.
    /// - Core API: `TerminalSessionCore.moveSearch(_:generation:)`.
    func terminalView(_ view: NSView, didRequestMoveSearch step: TerminalSearchStep, generation: UInt64)

    /// Reports presentation-only IME composition preedit changes (`nil` on commit, cancel, or pane switch).
    /// - Unique Implementer: `05C-C` / `05C-D`.
    /// - SwiftTerm API: `MacTerminalPresentationSink.updateIMEComposition(_:)` → `TerminalRenderSurface.updatePresentation(_:)`.
    func terminalView(_ view: NSView, didUpdateIMEComposition composition: TerminalIMEComposition?)

    /// Reports a deterministic layout geometry change triggered by bounds or backing-scale updates so
    /// the host can submit a matching `TerminalEngineConfiguration` to Core.
    /// - Unique Implementer: `05C-C` / `05C-D`.
    /// - Core API: `TerminalSessionCore.applyConfiguration(_:)`.
    func terminalView(_ view: NSView, didChangeLayout layout: TerminalLayoutSnapshot)
}
#endif
