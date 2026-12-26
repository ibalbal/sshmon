//
//  MobileTerminalHostContracts.swift
//  SwiftTerm
//
//  Wave 0 frozen boundary between 06C-A (SwiftTerm iOS Metal host view) and
//  06C-B (iOS session controller). Core types stay platform-independent so
//  SwiftTerm unit tests verify protocol conformance on macOS while iOS builds
//  verify both core and UIWindow render-thread contracts.
//

import Foundation
#if os(iOS) || os(visionOS)
import QuartzCore
import UIKit
#endif

// MARK: - Gesture, Shortcut, Selection, Visibility & Interaction Value Types

/// Lifecycle phase of a continuous touch gesture (e.g. pinch font-size zoom).
/// Produced by `06C-A` (`MobileTerminalView`) and consumed by `06C-B` (`MobileTerminalSessionController`).
public enum MobileTerminalGesturePhase: Sendable, Equatable, Hashable {
    case began
    case changed
    case ended
    case cancelled
}

/// Cardinal direction for iPad/hardware-keyboard split focus navigation (`⌥⌘←→↑↓`).
/// Produced by `06C-A` (`MobileTerminalView`) and mapped by `06C-B` / `06C-D` to `TerminalSplitTree.Direction`.
public enum MobileTerminalSplitFocusDirection: Sendable, Equatable, Hashable {
    case left
    case right
    case up
    case down
}

/// Hardware-keyboard and edit-menu commands routed from `06C-A` (`MobileTerminalView`)
/// to `06C-B` (`MobileTerminalSessionController`) and `06C-D` (`TerminalStore`).
/// Every case corresponds to a real wired action (zero placeholder commands).
public enum MobileTerminalHostShortcut: Sendable, Equatable, Hashable {
    /// Unique handler: `06C-D` (`TerminalStore`); presents new-session flow (`⌘T`).
    case newTab
    /// Unique handler: `06C-B` / `06C-D`; triggers confirmed `TerminalSessionCore.forget(terminating:)` (`⌘W`).
    case closeTab
    /// Unique handler: `06C-D` (`TerminalStore.selectSessionByNumber(_:)`); 1-based tab index (`⌘1`–`⌘9`).
    case selectTab(Int)
    /// Unique handler: `06C-B` (emits B -> C `.toggleSearch` presentation event; closing calls `TerminalSessionCore.search(nil)`, `⌘F`).
    case toggleSearch
    /// Unique handler: `06C-B` (calls `TerminalSessionCore.moveSearch(.next, generation:)` using `06C-B`'s single `searchSummary.generation`; view holds no generation, `⌘G`).
    case searchNext
    /// Unique handler: `06C-B` (calls `TerminalSessionCore.moveSearch(.previous, generation:)` using `06C-B`'s single `searchSummary.generation`; view holds no generation, `⇧⌘G`).
    case searchPrevious
    /// Unique handler: `06C-D` (`TerminalStore.splitNewSession` / `splitSession` `.horizontal`, `⌘D`).
    case splitRight
    /// Unique handler: `06C-D` (`TerminalStore.splitNewSession` / `splitSession` `.vertical`, `⇧⌘D`).
    case splitDown
    /// Unique handler: `06C-D` (`TerminalStore.equalizeSplits()`, `⇧⌘=`).
    case equalizeSplits
    /// Unique handler: `06C-D` (`TerminalStore.focusNeighbor(_:)`, `⌥⌘←→↑↓`).
    case focusSplitNeighbor(MobileTerminalSplitFocusDirection)
    /// Unique handler: `06C-B` (emits B -> C `.openTextSnapshot` presentation event; sheet reads via `TerminalSessionCore.screenText(range:)`).
    case openTextSnapshot
    /// Unique handler: `06C-B` (emits B -> C `.openSnippets(parameterSnippet: nil)` presentation event).
    case openSnippets
    /// Unique handler: `06C-B`; calls `TerminalSessionCore.selectedText()` (`⌘C`).
    case copySelection
    /// Unique handler: `06C-B`; sanitizes clipboard and calls `TerminalSessionCore.paste(_:)` (`⌘V`).
    case pasteFromClipboard
    /// Unique handler: `06C-B`; calls `TerminalSessionCore.clearScrollback()` and optional Ctrl-L (`⌘K`).
    case clearScrollback
    /// Unique handler: `06C-B`; increments temporary font offset and calls `TerminalSessionCore.applyConfiguration(_:)` (`⌘+`).
    case zoomIn
    /// Unique handler: `06C-B`; decrements temporary font offset and calls `TerminalSessionCore.applyConfiguration(_:)` (`⌘-`).
    case zoomOut
    /// Unique handler: `06C-B`; resets temporary font offset and calls `TerminalSessionCore.applyConfiguration(_:)` (`⌘0`).
    case zoomReset
}

/// Read-only custom snippet projection pushed by `06C-B` to `06C-A`'s accessory toolbar menu.
/// Preserves variable-template and auto-execute metadata while `06C-B` remains the sole executor.
public struct MobileTerminalHostSnippet: Identifiable, Sendable, Equatable, Hashable {
    public let id: String
    public let title: String
    public let command: String
    public let category: String
    public let requiresVariableInput: Bool
    public let autoExecute: Bool

    public init(
        id: String,
        title: String,
        command: String,
        category: String,
        requiresVariableInput: Bool = false,
        autoExecute: Bool = true
    ) {
        self.id = id
        self.title = title
        self.command = command
        self.category = category
        self.requiresVariableInput = requiresVariableInput
        self.autoExecute = autoExecute
    }
}

/// Non-drag selection intent reported by `06C-A` (`MobileTerminalView`) to `06C-B`.
/// Drag and handle adjustments use `TerminalAnchoredSelectionRequest` directly (§13.2).
public enum MobileTerminalHostSelectionCommand: Sendable, Equatable {
    /// Unique handler: `06C-B`; calls `TerminalSessionCore.select(.clear)`.
    case clear
    /// Unique handler: `06C-B`; calls `TerminalSessionCore.select(.word(row:col:))` from `TerminalPresentedSnapshot.hitTest(point:)`.
    case word(absoluteRow: Int, column: Int)
    /// Unique handler: `06C-B`; calls `TerminalSessionCore.select(.line(row:))` from `TerminalPresentedSnapshot.hitTest(point:)`.
    case line(absoluteRow: Int)
    /// Unique handler: `06C-B`; calls `TerminalSessionCore.select(.all)`.
    case all
}

/// Read-only UIKit window/layout visibility snapshot emitted by `06C-A` (`MobileTerminalView`)
/// so `06C-B` updates `TerminalSurfacePolicyState` and submits `TerminalEngineConfiguration`
/// without `06C-A` owning a second policy or layout state machine.
public struct MobileTerminalHostVisibilityState: Sendable, Equatable {
    public var isMountedInWindow: Bool
    public var isVisible: Bool
    public var drawableSize: TerminalPixelSize
    public var scale: Double
    public var displayMaxRefreshRateHz: Int
    public var contentInsets: TerminalEdgeInsets

    public init(
        isMountedInWindow: Bool,
        isVisible: Bool,
        drawableSize: TerminalPixelSize,
        scale: Double,
        displayMaxRefreshRateHz: Int,
        contentInsets: TerminalEdgeInsets = .zero
    ) {
        self.isMountedInWindow = isMountedInWindow
        self.isVisible = isVisible
        self.drawableSize = drawableSize
        self.scale = max(1.0, scale)
        self.displayMaxRefreshRateHz = max(1, displayMaxRefreshRateHz)
        self.contentInsets = contentInsets
    }
}

/// Read-only projection of `TerminalSessionCore.state` pushed by `06C-B` to `06C-A`
/// so touch gesture routing (mouse reporting vs local scroll vs alternate screen) and
/// sub-row boundary clamping never touch a live `Terminal`.
///
/// Ownership rule: `TerminalSessionCore` remains the sole admission and mode authority.
/// `06C-A` MUST NOT short-circuit key/text admission for non-history-only observer sessions.
public struct MobileTerminalHostInteractionContext: Sendable, Equatable {
    /// Projected from `TerminalSessionCore.state.modes.alternateScreen`.
    public var isAlternateScreen: Bool
    /// Projected from `TerminalSessionCore.state.modes.mouseReportingEnabled`.
    public var isMouseReportingEnabled: Bool
    /// Projected from `TerminalSessionCore.state.modes.mouseButtonMotionEnabled`.
    public var isMouseButtonMotionEnabled: Bool
    /// Projected from `TerminalSessionCore.state.modes.mouseAnyMotionEnabled`.
    public var isMouseAnyMotionEnabled: Bool
    /// Projected from `TerminalSessionCore.state.canWrite`.
    public var isWritable: Bool
    /// Projected from `TerminalSessionCore.state.isHistoryOnly`.
    public var isHistoryOnly: Bool
    /// Projected from `TerminalSessionCore.state.scroll`.
    public var scroll: TerminalScrollState
    /// Projected from `TerminalSessionCore.state.gridSize.cols` (authoritative host grid width).
    public var authoritativeColumns: Int?
    /// Projected from `TerminalSessionCore.state.gridSize.rows` (authoritative host grid height).
    public var authoritativeRows: Int?

    public init(
        isAlternateScreen: Bool = false,
        isMouseReportingEnabled: Bool = false,
        isMouseButtonMotionEnabled: Bool = false,
        isMouseAnyMotionEnabled: Bool = false,
        isWritable: Bool = false,
        isHistoryOnly: Bool = false,
        scroll: TerminalScrollState = TerminalRenderFrame().scroll,
        authoritativeColumns: Int? = nil,
        authoritativeRows: Int? = nil
    ) {
        self.isAlternateScreen = isAlternateScreen
        self.isMouseReportingEnabled = isMouseReportingEnabled
        self.isMouseButtonMotionEnabled = isMouseButtonMotionEnabled
        self.isMouseAnyMotionEnabled = isMouseAnyMotionEnabled
        self.isWritable = isWritable
        self.isHistoryOnly = isHistoryOnly
        self.scroll = scroll
        self.authoritativeColumns = authoritativeColumns
        self.authoritativeRows = authoritativeRows
    }
}

// MARK: - View -> Controller Event Boundary (Unique Implementer: 06C-B)

/// Outbound event boundary from the SwiftTerm iOS Metal view (`06C-A`) to the iOS session
/// controller (`06C-B`). Covers input, gestures, selection, IME, and visibility/focus events.
///
/// Unique implementer: `06C-B` (`MobileTerminalSessionCoreBridge` / `MobileTerminalSessionController`).
@MainActor
public protocol MobileTerminalHostEventReceiver: AnyObject {
    /// Reports a hardware, accessory-toolbar, or sticky-modified logical key event.
    /// - Unique implementer: `06C-B`.
    /// - Core API: `TerminalSessionCore.send(.key(_:))`.
    func hostView(_ view: any MobileTerminalHostView, didReceiveKey event: TerminalKeyEvent)

    /// Reports committed text from `UITextInput.insertText(_:)` (typing, IME commit, Dictation, Scribble).
    /// - Unique implementer: `06C-B`.
    /// - Core API: `TerminalSessionCore.send(.text(_:))`.
    func hostView(_ view: any MobileTerminalHostView, didReceiveText text: String)

    /// Reports a TUI mouse event when mouse reporting is active (tap, drag, hover, alternate-screen wheel).
    /// - Unique implementer: `06C-B`.
    /// - Core API: `TerminalSessionCore.send(.mouse(_:))` (never triggers input follow).
    func hostView(_ view: any MobileTerminalHostView, didReceiveMouse event: TerminalMouseEvent)

    /// Reports raw clipboard/paste text for sanitization, optional multiline confirmation, and submission.
    /// - Unique implementer: `06C-B`.
    /// - Core API: `TerminalSessionCore.paste(_:)` (single-line immediate; multiline after confirmation).
    func hostView(_ view: any MobileTerminalHostView, didRequestPaste text: String)

    /// Reports a keyboard or edit-menu shortcut command.
    /// - Unique implementer: `06C-B` (forwards workspace-scoped cases to `06C-D` `TerminalStore`).
    /// - Core API: `TerminalSessionCore.selectedText()` / `paste(_:)` / `clearScrollback()` /
    ///   `moveSearch(_:generation:)` / `applyConfiguration(_:)` / `forget(terminating:)`.
    func hostView(_ view: any MobileTerminalHostView, didTriggerShortcut shortcut: MobileTerminalHostShortcut)

    /// Reports a continuous scroll step from touch drag, kinetic deceleration, or explicit scroll-to-bottom.
    /// Combining whole-line `request` and `subrowOffsetPoints` lets `06C-B` commit both in one `@MainActor` turn.
    /// - Unique implementer: `06C-B`.
    /// - Core API: `TerminalSessionCore.scroll(_:)` (when `request != nil`), plus updating
    ///   `TerminalPresentationState.transform.subrowOffset` on `TerminalRenderSurface`.
    func hostView(
        _ view: any MobileTerminalHostView,
        didRequestScroll request: TerminalScrollRequest?,
        subrowOffsetPoints: Double
    )

    /// Reports continuous two-finger pinch font-size scaling anchored at `anchorPoint` (top-down points).
    /// Settles at current scale on `.ended` without spring rebound (`interaction-motion.md` §4).
    /// - Unique implementer: `06C-B`.
    /// - Core API: `TerminalSessionCore.applyConfiguration(_:)` + `MobileTerminalHostView.applyPresentation(_:)`.
    func hostView(
        _ view: any MobileTerminalHostView,
        didChangePinchScale scale: Double,
        anchorPoint: TerminalPoint,
        phase: MobileTerminalGesturePhase
    )

    /// Reports hyperlink activation resolved strictly from `TerminalPresentedSnapshot` or selected text.
    /// - Unique implementer: `06C-B`.
    /// - Core API: none (routes localhost URLs to port-forward sheet and external URLs to `UIApplication`).
    func hostView(_ view: any MobileTerminalHostView, didActivateLink url: URL)

    /// Reports entry/exit of interactive touch scroll, drag selection, or pinch gesture for 120 Hz pacing.
    /// - Unique implementer: `06C-B`.
    /// - Core API: none (updates `TerminalPresentationState.interaction.isInteractiveGestureActive`).
    func hostView(_ view: any MobileTerminalHostView, didChangeInteractiveGestureActive isActive: Bool)

    /// Submits a history-anchored drag/handle selection constructed strictly from `TerminalPresentedSnapshot`.
    /// Returns Core's synchronous outcome so `06C-A` handles rejection without clamping to row 0 (§13.2).
    /// - Unique implementer: `06C-B`.
    /// - Core API: `TerminalSessionCore.select(_ request: TerminalAnchoredSelectionRequest) -> TerminalAnchoredSelectionOutcome`.
    @discardableResult
    func hostView(
        _ view: any MobileTerminalHostView,
        didRequestAnchoredSelection request: TerminalAnchoredSelectionRequest
    ) -> TerminalAnchoredSelectionOutcome

    /// Submits a non-drag selection command (clear, double-tap word, triple-tap line, select all).
    /// - Unique implementer: `06C-B`.
    /// - Core API: `TerminalSessionCore.select(_ request: TerminalSelectionRequest)`.
    func hostView(_ view: any MobileTerminalHostView, didRequestSelection command: MobileTerminalHostSelectionCommand)

    /// Requests asynchronous copy of the active selection (preserving soft-wrap join and hard newlines).
    /// - Unique implementer: `06C-B`.
    /// - Core API: `TerminalSessionCore.selectedText()`.
    func hostViewDidRequestCopySelection(_ view: any MobileTerminalHostView)

    /// Reports live `UITextInput` IME marked-text composition changes (`nil` when unmarked/committed).
    /// Never writes to `Terminal` buffer, copy output, or checkpoint.
    /// - Unique implementer: `06C-B`.
    /// - Core API: none (publishes `TerminalPresentationState.interaction.ime` to `TerminalRenderSurface`).
    func hostView(_ view: any MobileTerminalHostView, didUpdateIMEComposition composition: TerminalIMEComposition?)

    /// Reports UIKit window attachment, visibility, drawable pixel size, scale, refresh rate, or inset changes.
    /// - Unique implementer: `06C-B`.
    /// - Core API: `TerminalSessionCore.applyConfiguration(_:)` (on layout/scale changes) +
    ///   `MobileTerminalHostView.applyPolicy(_:)` / `applyPresentation(_:)`.
    func hostView(_ view: any MobileTerminalHostView, didChangeVisibility visibility: MobileTerminalHostVisibilityState)

    /// Reports UIKit first-responder focus transitions (`becomeFirstResponder` / `resignFirstResponder`).
    /// - Unique implementer: `06C-B`.
    /// - Core API: none (updates `TerminalSurfacePolicyState.isFocused` and `TerminalInteractionPresentation.isFocused`).
    func hostView(_ view: any MobileTerminalHostView, didChangeFocus isFocused: Bool)

    /// Reports selection of a custom snippet from `06C-A`'s accessory toolbar menu (`06C-A` never writes bytes directly).
    /// Preserves variable-template routing (`.openSnippets(parameterSnippet:)`) and `autoExecute` (`\r`) semantics.
    /// - Unique implementer: `06C-B`.
    /// - Core API: `TerminalSessionCore.send(.text(_:))` (direct execution) or B -> C `.openSnippets(parameterSnippet:)` event.
    func hostView(_ view: any MobileTerminalHostView, didSelectCustomSnippet snippet: MobileTerminalHostSnippet)

    /// Reports live `TerminalViewportTransform` updates (scale, pan offset, pan bounds).
    func hostView(_ view: any MobileTerminalHostView, didChangeViewportTransform transform: TerminalViewportTransform)

    /// Requests a clamped 2D viewport pan offset update in view points (zero row re-shape).
    func hostView(_ view: any MobileTerminalHostView, didRequestViewportPan panOffset: TerminalPoint)

    /// Requests resetting manual pinch display scale override and pan offset back to auto-fit.
    func hostViewDidRequestResetViewportZoom(_ view: any MobileTerminalHostView)

    /// Reports entry/exit of the dedicated two-finger viewport pan gesture for outer paging arbitration.
    func hostView(_ view: any MobileTerminalHostView, didChangeTwoFingerViewportPanActive isActive: Bool)
}

// MARK: - Controller -> View Command & Snapshot Boundary (Unique Implementer: 06C-A)

/// Inbound control and read-only snapshot boundary of the SwiftTerm iOS Metal view (`06C-A`).
/// Receives render-source bindings, immutable presentation/policy snapshots, and layout requests
/// from `06C-B`; exposes strictly read-only `TerminalPresentedSnapshot` and diagnostics.
///
/// Unique implementer: `06C-A` (`MobileTerminalView`).
@MainActor
public protocol MobileTerminalHostView: AnyObject {
    /// Weak receiver for outbound view events (input, gestures, selection, IME, visibility, focus).
    /// - Unique implementer: `06C-A` (wired by `06C-B`).
    /// - Core API: none (event bridge).
    var eventReceiver: (any MobileTerminalHostEventReceiver)? { get set }

    /// Binds this view's `TerminalRenderSurface` to `TerminalSessionCore.renderSource`.
    /// Immediately enforces cross-session layer isolation and revokes prior `TerminalPresentedSnapshot`.
    /// - Unique implementer: `06C-A`.
    /// - Core API: consumes `TerminalSessionCore.renderSource`; calls `TerminalRenderSurface.bind(to:clearColor:)`.
    func bind(to renderSource: TerminalRenderSource, clearColor: TerminalLinearColor?)

    /// Unbinds the current `TerminalRenderSource`, revokes `presentedSnapshot`, stops kinetic inertia,
    /// and clears uncommitted IME composition (logout revocation and teardown, §13.9.1 / Q3).
    /// - Unique implementer: `06C-A`.
    /// - Core API: paired with `TerminalCheckpointStore.removeAll(for:)` / `TerminalStateGuard.revokeRenderAccess()`;
    ///   calls `TerminalRenderSurface.unbind()`.
    func unbindRenderSource()

    /// Pushes the complete immutable presentation state to `TerminalRenderSurface` and syncs UIKit traits
    /// (keyboard appearance, selection handle tint) without storing a second presentation truth.
    /// - Unique implementer: `06C-A`.
    /// - Core API: none; calls `TerminalRenderSurface.updatePresentation(_:)`.
    func applyPresentation(_ presentation: TerminalPresentationState)

    /// Pushes surface visibility, focus, low-power, display-rate, and accessibility policy to `TerminalRenderSurface`.
    /// - Unique implementer: `06C-A`.
    /// - Core API: none; calls `TerminalRenderSurface.updatePolicy(_:)`.
    func applyPolicy(_ policy: TerminalSurfacePolicyState)

    /// Installs the latest read-only projection of `TerminalSessionCore.state` modes/scroll/writability
    /// for gesture routing; cancels kinetic scroll immediately when entering alternate screen.
    /// - Unique implementer: `06C-A`.
    /// - Core API: read-only projection of `TerminalSessionCore.state.{modes, scroll, canWrite, isHistoryOnly}`.
    func applyInteractionContext(_ context: MobileTerminalHostInteractionContext)

    /// Computes the single authoritative `TerminalLayoutSnapshot` from current view geometry, display scale,
    /// content insets, and CoreText cell metrics for `font`. Returns `nil` when drawable size is zero.
    /// - Unique implementer: `06C-A`.
    /// - Core API: result submitted identically to `TerminalSessionCore.applyConfiguration(_:)` and
    ///   `TerminalRenderSurface.updatePresentation(_:)` (§13.4).
    func computeLayoutSnapshot(
        for font: TerminalFontDescription,
        revision: UInt64,
        subrowOffset: Double
    ) -> TerminalLayoutSnapshot?

    /// Stops active kinetic scroll deceleration and clears internal sub-row residual velocity in the same
    /// `@MainActor` frame as `TerminalSessionCore.scroll(.toBottom)` (`interaction-motion.md` §5, §13.7).
    /// - Unique implementer: `06C-A`.
    /// - Core API: triggered by `TerminalSessionPlatformCallbacks.inputFollowRequested` and jump-to-latest.
    func cancelScrollInertiaAndResetSubrowOffset()

    /// Discards uncommitted `UITextInput` marked text on pane/session switch or write-permission loss
    /// so pending CJK composition never reaches the wrong session (`interaction-motion.md` §6).
    /// - Unique implementer: `06C-A`.
    /// - Core API: none (presentation-only IME cleanup).
    func clearIMEComposition()

    /// Updates the accessory toolbar's custom snippet menu items pushed from `06C-B`.
    /// - Unique implementer: `06C-A`.
    /// - Core API: none (projected by `06C-B` from `TerminalSnippetStore`).
    func updateCustomSnippets(_ snippets: [MobileTerminalHostSnippet])

    /// Single authoritative immutable pixel <-> text snapshot paired 1:1 with the last presented frame.
    /// Read-only forward to `TerminalRenderSurface.latestPresentedSnapshot`; `nil` after unbind or revocation.
    /// - Unique implementer: `06C-A`.
    /// - Core API: read-only projection of `TerminalRenderSurface.latestPresentedSnapshot` (§5.2.1).
    var presentedSnapshot: TerminalPresentedSnapshot? { get }

    /// Fixed-capacity render diagnostics snapshot for tests and performance telemetry (zero user text/secrets).
    /// - Unique implementer: `06C-A`.
    /// - Core API: read-only projection of `TerminalRenderSurface.diagnostics.snapshot()`.
    var renderDiagnostics: TerminalRenderDiagnosticsSnapshot { get }

    /// Current UIKit visibility, window mount, drawable pixel size, scale, max refresh rate, and insets.
    /// - Unique implementer: `06C-A`.
    /// - Core API: none (view geometry projection).
    var visibilityState: MobileTerminalHostVisibilityState { get }

    /// True iff the underlying `UIView` currently holds UIKit first responder.
    /// - Unique implementer: `06C-A`.
    /// - Core API: none (forwards `UIView.isFirstResponder`).
    var isHostFirstResponder: Bool { get }

    /// Requests UIKit first responder for keyboard input (returns `false` when unmounted or `isHistoryOnly`).
    /// - Unique implementer: `06C-A`.
    /// - Core API: none (forwards `UIView.becomeFirstResponder()`).
    @discardableResult
    func requestHostFocus() -> Bool

    /// Relinquishes UIKit first responder.
    /// - Unique implementer: `06C-A`.
    /// - Core API: none (forwards `UIView.resignFirstResponder()`).
    @discardableResult
    func resignHostFocus() -> Bool

    /// Live uniform scale and 2D pan transform derived from authoritative grid and view geometry.
    var viewportTransform: TerminalViewportTransform { get }

    /// Readable minimum font floor in points for automatic viewport scaling (iOS default `9.0 pt`).
    var minReadableFontPointSize: Double { get set }

    /// Active manual pinch display scale override (`(0, 1.0]`), or `nil` when using automatic fit.
    var manualViewportScale: Double? { get }

    /// Cancels pan inertia and requests resetting manual display zoom back to automatic fit.
    func resetViewportZoom()

    /// Reveals the logical cursor after accepted user input (keyboard, paste, or IME) and arms
    /// one-shot post-presentation reveal if the remote cursor moves outside the visible clip rect.
    func revealInsertionPointAfterAcceptedInput()

    /// Reports whether outer `TabView(.page)` horizontal paging may claim a horizontal drag.
    func shouldAllowOuterHorizontalPaging(translationX: Double, velocityX: Double) -> Bool
}

// MARK: - Per-UIWindow Metal Render Thread Registry (iOS / visionOS, Unique Implementer: 06C-A)

#if os(iOS) || os(visionOS)
/// Per-`UIWindow` owner of the single `TerminalWindowRenderThread` and dedicated `TerminalMetalRenderer`
/// (ensuring two window render threads never share one mutable glyph atlas, §5.2.1 / S1).
///
/// Unique implementer: `06C-A` (`MobileTerminalWindowRenderRegistry`).
@MainActor
public protocol MobileWindowRenderThreadProviding: AnyObject {
    /// Returns (creating on demand) the dedicated `TerminalWindowRenderThread` for `window`.
    /// - Unique implementer: `06C-A`.
    /// - Core API: SwiftTerm `TerminalWindowRenderThread`.
    func renderThread(for window: UIWindow) -> TerminalWindowRenderThread

    /// Asynchronously attaches `surface` and its `CAMetalLayer` to `window`'s render thread.
    /// - Unique implementer: `06C-A`.
    /// - Core API: `TerminalWindowRenderThread.attachPane(surface:layer:configuration:completion:)`.
    func attachPane(
        surface: TerminalRenderSurface,
        layer: CAMetalLayer,
        in window: UIWindow,
        completion: (@Sendable () -> Void)?
    )

    /// Asynchronously migrates `surface` across iPad multi-window / Stage Manager windows without sharing atlases.
    /// - Unique implementer: `06C-A`.
    /// - Core API: `TerminalWindowRenderThread.movePane(surface:from:to:layer:configuration:completion:)`.
    func movePane(
        surface: TerminalRenderSurface,
        layer: CAMetalLayer,
        from sourceWindow: UIWindow,
        to destinationWindow: UIWindow,
        completion: (@Sendable () -> Void)?
    )

    /// Asynchronously detaches `surfaceID` from `window`'s render thread.
    /// - Unique implementer: `06C-A`.
    /// - Core API: `TerminalWindowRenderThread.detachPaneAsync(surfaceID:completion:)`.
    func detachPane(
        surfaceID: UInt64,
        from window: UIWindow,
        completion: (@Sendable (Bool) -> Void)?
    )
}
#endif
