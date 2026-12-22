import AppKit
import Foundation
import SSHMonCore
import SwiftTerm

// MARK: - Window Render Thread Lookup (Adopts SwiftTerm.MacWindowRenderThreadProviding)

extension NSWindow {
    /// Stateless lookup for the window's `SwiftTerm.MacWindowRenderThreadProviding` host
    /// (checks the window itself, its `NSWindowDelegate`, and its `NSWindowController`).
    @MainActor
    var macWindowRenderThreadProvider: (any MacWindowRenderThreadProviding)? {
        if let direct = self as? any MacWindowRenderThreadProviding { return direct }
        if let delegateProvider = delegate as? any MacWindowRenderThreadProviding { return delegateProvider }
        if let controllerProvider = windowController as? any MacWindowRenderThreadProviding { return controllerProvider }
        return nil
    }
}

// MARK: - Search Value Bridges (SwiftTerm View Contracts <-> SSHMonCore Search Types)

extension MacTerminalSearchSummary {
    init(_ summary: TerminalSearchSummary) {
        let mappedStatus: TerminalSearchCommitStatus
        switch summary.status {
        case .ready: mappedStatus = .ready
        case .noMatches: mappedStatus = .noMatches
        case .cleared: mappedStatus = .cleared
        case .invalidRegex: mappedStatus = .invalidRegex
        case .superseded: mappedStatus = .superseded
        case .stale: mappedStatus = .stale
        }
        self.init(
            generation: summary.generation,
            matchCount: summary.matchCount,
            currentIndex: summary.currentIndex,
            truncated: summary.truncated,
            status: mappedStatus
        )
    }
}

extension TerminalSearchQuery {
    init(_ query: MacTerminalSearchQuery) {
        self.init(text: query.text, caseSensitive: query.caseSensitive, isRegex: query.isRegex)
    }
}

extension TerminalSearchDirection {
    init(_ step: TerminalSearchStep) {
        switch step {
        case .previous: self = .previous
        case .next: self = .next
        }
    }
}

// MARK: - Presentation & Layout Value Contracts

/// Immutable snapshot of the inputs required to derive engine configuration and Metal presentation state
/// without storing a second mutable copy of `TerminalAppearanceStore` preferences (P2-00 §5.2.1, §13.4).
struct MacTerminalAppearanceInput: Equatable, Sendable {
    static let minMacFontSize: Double = 10.0
    static let maxMacFontSize: Double = 22.0

    let fontFamily: String
    let baseFontSize: Double
    let temporaryFontSizeDelta: Double
    let lineHeightMultiplier: Double
    let themeIDLight: String
    let themeIDDark: String
    let ligaturesEnabled: Bool
    let cursorStyle: TerminalCursorStyle
    let osc52Policy: TerminalOSC52Policy
    let scrollbackLines: Int
    let isDarkAppearance: Bool
    let accessibility: TerminalAccessibilityPreferences

    init(
        fontFamily: String,
        baseFontSize: Double,
        temporaryFontSizeDelta: Double = 0,
        lineHeightMultiplier: Double,
        themeIDLight: String,
        themeIDDark: String,
        ligaturesEnabled: Bool,
        cursorStyle: TerminalCursorStyle,
        osc52Policy: TerminalOSC52Policy,
        scrollbackLines: Int,
        isDarkAppearance: Bool,
        accessibility: TerminalAccessibilityPreferences = .default
    ) {
        self.fontFamily = fontFamily
        self.baseFontSize = baseFontSize
        self.temporaryFontSizeDelta = temporaryFontSizeDelta
        self.lineHeightMultiplier = lineHeightMultiplier
        self.themeIDLight = themeIDLight
        self.themeIDDark = themeIDDark
        self.ligaturesEnabled = ligaturesEnabled
        self.cursorStyle = cursorStyle
        self.osc52Policy = osc52Policy
        self.scrollbackLines = scrollbackLines
        self.isDarkAppearance = isDarkAppearance
        self.accessibility = accessibility
    }

    @MainActor
    init(
        store: TerminalAppearanceStore,
        temporaryFontSizeDelta: Double = 0,
        isDarkAppearance: Bool,
        accessibility: TerminalAccessibilityPreferences = .default
    ) {
        self.init(
            fontFamily: store.fontFamily,
            baseFontSize: store.fontSize,
            temporaryFontSizeDelta: temporaryFontSizeDelta,
            lineHeightMultiplier: store.lineHeightMultiplier,
            themeIDLight: store.themeIDLight,
            themeIDDark: store.themeIDDark,
            ligaturesEnabled: store.ligaturesEnabled,
            cursorStyle: store.cursorStyle,
            osc52Policy: store.osc52Policy,
            scrollbackLines: store.scrollbackLines,
            isDarkAppearance: isDarkAppearance,
            accessibility: accessibility
        )
    }

    /// Effective macOS point size clamped to the macOS range (`10...22 pt`, P2-00 User Ruling F).
    var effectiveFontSize: Double {
        let base = baseFontSize.isFinite ? baseFontSize : 13.0
        let delta = temporaryFontSizeDelta.isFinite ? temporaryFontSizeDelta : 0.0
        return min(Self.maxMacFontSize, max(Self.minMacFontSize, base + delta))
    }
}

/// Monotonic per-group revisions matching `TerminalPresentationState` invalidation tiers (P2-00 §5.2.1).
struct MacTerminalPresentationRevisions: Equatable, Sendable {
    var layoutRevision: UInt64
    var appearanceRevision: UInt64
    var interactionRevision: UInt64
    var transformRevision: UInt64

    init(
        layoutRevision: UInt64 = 0,
        appearanceRevision: UInt64 = 0,
        interactionRevision: UInt64 = 0,
        transformRevision: UInt64 = 0
    ) {
        self.layoutRevision = layoutRevision
        self.appearanceRevision = appearanceRevision
        self.interactionRevision = interactionRevision
        self.transformRevision = transformRevision
    }
}

/// Authoritative macOS cell-metric and layout-snapshot calculator shared by live resize,
/// surface layout, and session configuration sync (P2-00 §5.2.1, §13.4; P2-05C §2.2, §3.2).
///
/// - Unique Implementer: `05C-C` (`SSHTerminalAppearance.swift`).
/// - Consumers: `05C-C` (`SSHShellView+LiveResize`), `05C-B` (`LocalPTYSession`),
///   `05C-D` (`MacTerminalConfigurationSync`).
@MainActor
protocol MacTerminalLayoutMetrics {
    /// Computes deterministic CoreText cell metrics for a value-typed font description and backing scale.
    /// Never leaks `NSFont` across threads.
    /// - Unique Implementer: `05C-C` (`SSHTerminalAppearance.swift`).
    /// - Core / SwiftTerm API: produces `TerminalCellMetrics` for `TerminalLayoutSnapshot` and `TerminalEngineConfiguration`.
    func cellMetrics(
        for font: TerminalFontDescription,
        backingScale: Double
    ) -> TerminalCellMetrics

    /// Computes a deterministic `TerminalLayoutSnapshot` guaranteeing monotonic column/row growth
    /// as `boundsSize` expands and clamping grid bounds to `cols >= 2`, `rows >= 1` (`P2-00` §13.4).
    /// - Unique Implementer: `05C-C` (`SSHTerminalAppearance.swift`).
    /// - Core / SwiftTerm API: calls `TerminalLayoutSnapshot.computeGridDimensions(...)`; shared by
    ///   `TerminalPresentationState.layout` and `TerminalEngineConfiguration.layout`.
    func layoutSnapshot(
        revision: UInt64,
        boundsSize: CGSize,
        backingScale: Double,
        font: TerminalFontDescription,
        contentInsets: TerminalEdgeInsets,
        subrowOffset: Double
    ) -> TerminalLayoutSnapshot
}

/// Pure stateless builder transforming `MacTerminalAppearanceInput` and `TerminalLayoutSnapshot`
/// into immutable engine configurations and Metal presentation snapshots (P2-00 §5.2.1, §13.4).
///
/// - Unique Implementer: `05C-C` (`SSHTerminalAppearance.swift`).
/// - Consumers: `05C-B` (`LocalPTYSession`), `05C-D` (`MacTerminalConfigurationSync`).
@MainActor
protocol MacTerminalPresentationBuilder {
    /// Resolves value-typed primary monospace/Nerd Font family and CJK/icon fallback families.
    /// - Unique Implementer: `05C-C` (`SSHTerminalAppearance.swift`).
    /// - Core / SwiftTerm API: produces `TerminalFontDescription` for `TerminalLayoutPresentation.font`
    ///   and `MacTerminalLayoutMetrics`.
    func fontDescription(for input: MacTerminalAppearanceInput) -> TerminalFontDescription

    /// Resolves engine default foreground/background/cursor and 16 ANSI colors.
    /// `input.accessibility.increasedContrast` applies only to AirTTY default colors and never rewrites
    /// ANSI or explicit OSC colors (P2-00 §5.2.1, §13.4).
    /// - Unique Implementer: `05C-C` (`SSHTerminalAppearance.swift`).
    /// - Core / SwiftTerm API: produces `TerminalEnginePalette` for `TerminalEngineConfiguration.palette`.
    func enginePalette(for input: MacTerminalAppearanceInput) -> TerminalEnginePalette

    /// Builds a complete monotonic `TerminalEngineConfiguration` ready for parser-queue commit.
    /// - Unique Implementer: `05C-C` (`SSHTerminalAppearance.swift`).
    /// - Core / SwiftTerm API: produces `TerminalEngineConfiguration` submitted to `TerminalSessionCore.applyConfiguration(_:)`.
    func engineConfiguration(
        revision: UInt64,
        layout: TerminalLayoutSnapshot,
        input: MacTerminalAppearanceInput
    ) -> TerminalEngineConfiguration

    /// Builds the appearance-only presentation group for zero-reshape theme, light/dark, or accessibility updates.
    /// - Unique Implementer: `05C-C` (`SSHTerminalAppearance.swift`).
    /// - SwiftTerm API: produces `TerminalAppearancePresentation` passed to `MacTerminalPresentationSink.updateDisplayAppearance(_:accessibility:)`.
    func appearancePresentation(
        revision: UInt64,
        input: MacTerminalAppearanceInput
    ) -> TerminalAppearancePresentation

    /// Builds an immutable `TerminalPresentationState` preserving per-group invalidation revisions so
    /// theme edits do not re-shape rows and sub-row scroll edits stay zero-reshape (P2-00 §5.2.1).
    /// - Unique Implementer: `05C-C` (`SSHTerminalAppearance.swift`).
    /// - Core / SwiftTerm API: produces `TerminalPresentationState` submitted to `TerminalRenderSurface.updatePresentation(_:)`.
    func presentationState(
        revisions: MacTerminalPresentationRevisions,
        layout: TerminalLayoutSnapshot,
        input: MacTerminalAppearanceInput,
        interaction: TerminalInteractionPresentation,
        transform: TerminalTransformPresentation
    ) -> TerminalPresentationState

    /// Computes linear-light background clear color for cross-session layer isolation frames (P2-00 §5.2.1).
    /// - Unique Implementer: `05C-C` (`SSHTerminalAppearance.swift`).
    /// - Core / SwiftTerm API: produces `TerminalLinearColor` passed to `TerminalRenderSurface.bind(to:clearColor:)`.
    func clearColor(for input: MacTerminalAppearanceInput) -> TerminalLinearColor
}

// MARK: - Session Driver Boundary (Strict Subset of TerminalSessionCore)

/// Strict subset of `TerminalSessionCore`'s existing public API used by `SSHShellView`,
/// `SemanticCommandGutterView`, `WorkbenchReviewPaste` (`05C-C`), and `MacTerminalConfigurationSync` (`05C-D`).
///
/// Every requirement matches an existing `public` property or method on `TerminalSessionCore` verbatim
/// (verified by `extension TerminalSessionCore: MacTerminalSessionDriver {}` with an empty body in
/// `SSHMonAppTests`), so `05C-D` adopts `TerminalSessionCore` directly with zero forwarding wrapper class.
/// Surface/presentation updates (IME preedit, interaction, sub-row offset, layout/appearance presentation,
/// policy, find readout) live separately on `SwiftTerm.MacTerminalPresentationSink` (`05C-A`).
///
/// - Unique Implementer: `SSHMonCore.TerminalSessionCore` directly (conformance declared in `05C-D`, zero wrapper).
/// - Consumers: `05C-C` (`SSHShellView*`, `SemanticCommandGutterView`, `TerminalContainer`, `WorkbenchReviewPaste`)
///   and `05C-D` (`MacTerminalConfigurationSync`).
@MainActor
protocol MacTerminalSessionDriver: AnyObject {
    // MARK: Read-Only State Projections (Single Owner: TerminalSessionCore)

    /// Client session identifier matching tabs, split leaves, and checkpoints.
    /// - Unique Implementer: `TerminalSessionCore` (adopted directly in `05C-D`).
    /// - Core API: `TerminalSessionCore.id`.
    var id: UUID { get }

    /// Live observable session state projection (link, modes, scroll, control role, `canWrite`,
    /// checkpoint status, `isHistoryOnly`, `semanticRevision`, `detectedLocalhostPort`, notices).
    /// - Unique Implementer: `TerminalSessionCore` (adopted directly in `05C-D`).
    /// - Core API: `TerminalSessionCore.state`.
    var state: TerminalSessionState { get }

    /// Cross-thread render source bound to `MacTerminalSurfaceView`'s `TerminalRenderSurface`.
    /// - Unique Implementer: `TerminalSessionCore` (adopted directly in `05C-D`).
    /// - Core API: `TerminalSessionCore.renderSource`.
    var renderSource: TerminalRenderSource { get }

    /// True while an explicit user control claim is awaiting arbitration on the current attachment.
    /// - Unique Implementer: `TerminalSessionCore` (adopted directly in `05C-D`).
    /// - Core API: `TerminalSessionCore.isRequestingControl`.
    var isRequestingControl: Bool { get }

    /// Immutable write target bound to the active writable attachment and shell generation, captured
    /// before async targeted delivery (`WorkbenchReviewPaste`, P2-00 §13.6.2).
    /// - Unique Implementer: `TerminalSessionCore` (adopted directly in `05C-D`).
    /// - Core API: `TerminalSessionCore.writeTarget`.
    var writeTarget: TerminalWriteTarget? { get }

    /// Immutable identity of the active live attachment and shell generation, available to both
    /// controllers and observers and captured when destructive confirmations open so `close(expecting:)`
    /// and `forget(.terminating(expecting:))` never target a replaced shell (P2-0506-confirm-target).
    /// - Unique Implementer: `TerminalSessionCore` (adopted directly in `05C-D`).
    /// - Core API: `TerminalSessionCore.currentAttachmentIdentity`.
    var currentAttachmentIdentity: TerminalAttachmentIdentity? { get }

    /// Most recent host close-request verdict settled by `close(expecting:)` / `forget(.terminating(expecting:))`.
    /// - Unique Implementer: `TerminalSessionCore` (adopted directly in `05C-D`).
    /// - Core API: `TerminalSessionCore.lastCloseOutcome`.
    var lastCloseOutcome: TerminalCloseOutcome? { get }

    // MARK: Input, Configuration & Terminal Maintenance (P2-00 §3, §3.1, §13.4, §13.7, Pre I-2/I-3)

    /// Encodes and enqueues keyboard, mouse, DEC 1004 focus, committed text (including IME commit
    /// and drag-and-drop paths), or raw byte input on `parserQueue`.
    /// - Unique Implementer: `TerminalSessionCore` (adopted directly in `05C-D`).
    /// - Core API: `TerminalSessionCore.send(_:)`.
    func send(_ input: TerminalInput)

    /// Sanitizes and encodes user paste text against live `bracketedPasteMode` on `parserQueue`,
    /// obeying `TerminalAppearanceStore.scrollToBottomOnInput` (P2-00 §14.4).
    /// - Unique Implementer: `TerminalSessionCore` (adopted directly in `05C-D`).
    /// - Core API: `TerminalSessionCore.paste(_:)`.
    func paste(_ text: String)

    /// Clears main-buffer scrollback history on `parserQueue` and invalidates rendering.
    /// Platform separately decides whether to send `Ctrl-L` (`0x0C`) when online and writable.
    /// - Unique Implementer: `TerminalSessionCore` (adopted directly in `05C-D`).
    /// - Core API: `TerminalSessionCore.clearScrollback()`.
    func clearScrollback()

    /// Resets transient VT/TUI modes (DEC 2026, hidden cursor, alt-screen, Kitty keyboard stack,
    /// mouse reporting, DEC 1004 focus reporting, bracketed paste) while preserving scrollback history.
    /// - Unique Implementer: `TerminalSessionCore` (adopted directly in `05C-D`).
    /// - Core API: `TerminalSessionCore.resetTerminalModes()`.
    func resetTerminalModes()

    /// Commits a complete monotonic engine configuration (layout grid, metrics, default palette,
    /// scrollback, cursor style, OSC 52 policy) on `parserQueue` (P2-00 §13.4).
    /// - Unique Implementer: `TerminalSessionCore` (adopted directly in `05C-D`).
    /// - Core API: `TerminalSessionCore.applyConfiguration(_:)`.
    @discardableResult
    func applyConfiguration(_ configuration: TerminalEngineConfiguration) async -> TerminalConfigurationResult

    // MARK: Viewport & Selection (P2-00 §3, §5.3, §13.2)

    /// Applies an engine-owned viewport scroll request under short lock.
    /// - Unique Implementer: `TerminalSessionCore` (adopted directly in `05C-D`).
    /// - Core API: `TerminalSessionCore.scroll(_:)`.
    func scroll(_ request: TerminalScrollRequest)

    /// Installs a `TerminalPresentedSnapshot`-anchored selection validated against buffer, trim,
    /// and reflow generations without clamping to row 0 or selecting recycled rows (P2-00 §13.2).
    /// - Unique Implementer: `TerminalSessionCore` (adopted directly in `05C-D`).
    /// - Core API: `TerminalSessionCore.select(_: TerminalAnchoredSelectionRequest)`.
    @discardableResult
    func select(_ request: TerminalAnchoredSelectionRequest) -> TerminalAnchoredSelectionOutcome

    /// Applies clear, word, line, or select-all selection requests.
    /// - Unique Implementer: `TerminalSessionCore` (adopted directly in `05C-D`).
    /// - Core API: `TerminalSessionCore.select(_: TerminalSelectionRequest)`.
    func select(_ request: TerminalSelectionRequest)

    /// Extracts currently valid logical selection text between parse slices (joining soft wraps,
    /// preserving hard newlines), returning `nil` if cleared or invalidated.
    /// - Unique Implementer: `TerminalSessionCore` (adopted directly in `05C-D`).
    /// - Core API: `TerminalSessionCore.selectedText()`.
    func selectedText() async -> String?

    /// Reads logical text for an absolute-row range between parse slices (VoiceOver / excerpts).
    /// - Unique Implementer: `TerminalSessionCore` (adopted directly in `05C-D`).
    /// - Core API: `TerminalSessionCore.screenText(range:)`.
    func screenText(range: TerminalTextRange) async -> String

    // MARK: Search & Navigation (P2-00 §13.3)

    /// Executes or clears a buffer search between parse slices; match highlights remain exclusively
    /// owned by `TerminalStateGuard`.
    /// - Unique Implementer: `TerminalSessionCore` (adopted directly in `05C-D`).
    /// - Core API: `TerminalSessionCore.search(_:)`.
    func search(_ query: TerminalSearchQuery?) async -> TerminalSearchSummary

    /// Steps to the next or previous search match for `generation` and atomically scrolls it into view.
    /// - Unique Implementer: `TerminalSessionCore` (adopted directly in `05C-D`).
    /// - Core API: `TerminalSessionCore.moveSearch(_:generation:)`.
    func moveSearch(_ direction: TerminalSearchDirection, generation: UInt64) async -> TerminalSearchSummary

    // MARK: OSC 133 Semantics (P2-00 §13.6.1)

    /// Captures an atomic point-in-time snapshot of OSC 133 semantic command blocks and buffer coordinates.
    /// - Unique Implementer: `TerminalSessionCore` (adopted directly in `05C-D`).
    /// - Core API: `TerminalSessionCore.semanticSnapshot()`.
    func semanticSnapshot() async -> TerminalSemanticSnapshot

    /// Extracts logical output text for `blockID` validated against `revision`, throwing
    /// `TerminalSemanticReadError` when stale, trimmed, or unavailable.
    /// - Unique Implementer: `TerminalSessionCore` (adopted directly in `05C-D`).
    /// - Core API: `TerminalSessionCore.commandOutput(blockID:revision:includeCommand:)`.
    func commandOutput(blockID: UInt64, revision: UInt64, includeCommand: Bool) async throws -> String

    // MARK: Targeted Confirmable Delivery (P2-00 §13.6.2)

    /// Delivers programmatic text, bracketed paste, or raw bytes strictly to a previously captured
    /// `TerminalWriteTarget` without following focus changes or entering Q40 offline queuing.
    /// - Unique Implementer: `TerminalSessionCore` (adopted directly in `05C-D`).
    /// - Core API: `TerminalSessionCore.deliver(_:to:)`.
    func deliver(_ request: TerminalDeliveryRequest, to target: TerminalWriteTarget) async -> TerminalDeliveryResult

    // MARK: Lifecycle, Control & One-Shot Notices (P2-00 §13.1, §13.8, Pre I-4)

    /// Explicitly requests controller role (`claim_control`) for the active attachment.
    /// Never called implicitly on keystroke, focus gain, or tab switch (P2-00 §13.1).
    /// - Unique Implementer: `TerminalSessionCore` (adopted directly in `05C-D`).
    /// - Core API: `TerminalSessionCore.requestControl()`.
    @discardableResult
    func requestControl() async -> TerminalControlRequestResult

    /// Triggers manual reconnect on an active reconnecting or daemon-restarting attachment.
    /// - Unique Implementer: `TerminalSessionCore` (adopted directly in `05C-D`).
    /// - Core API: `TerminalSessionCore.reconnectNow()`.
    func reconnectNow()

    /// Launches the retained one-shot start permit for a `.deferredAttach` background tab on first
    /// foreground activation (P2-00 User Ruling C, Pre I-4).
    /// - Unique Implementer: `TerminalSessionCore` (adopted directly in `05C-D`).
    /// - Core API: `TerminalSessionCore.attachIfDeferred()`.
    @discardableResult
    func attachIfDeferred() async -> AirTTYTerminalStartResult

    /// Detaches the client view while keeping the hosted background process alive and committing a final checkpoint.
    /// - Unique Implementer: `TerminalSessionCore` (adopted directly in `05C-D`).
    /// - Core API: `TerminalSessionCore.detach()`.
    func detach() async

    /// Requests host process termination for a previously captured attachment identity without deleting
    /// checkpoints (used for non-archived sessions such as Demo/unverified sessions or explicit process
    /// termination before forget). Returns `.targetChanged` without sending a close frame if the live
    /// attachment or shell generation changed since confirmation opened (P2-0506-confirm-target).
    /// - Unique Implementer: `TerminalSessionCore` (adopted directly in `05C-D`).
    /// - Core API: `TerminalSessionCore.close(expecting:)`.
    @discardableResult
    func close(expecting expected: TerminalAttachmentIdentity) async -> TerminalCloseOutcome

    /// Forgets the session checkpoint in `.historyOnly` mode or terminates the previously captured
    /// attachment via `.terminating(expecting:)` (`⌘W` on active session after confirmation), waiting
    /// for confirmed host exit before deleting the checkpoint or returning `.targetChanged` if the
    /// attachment or shell generation changed (P2-00 §13.8.2, P2-0506-confirm-target).
    /// - Unique Implementer: `TerminalSessionCore` (adopted directly in `05C-D`).
    /// - Core API: `TerminalSessionCore.forget(_:)`.
    @discardableResult
    func forget(_ mode: TerminalForgetMode) async -> TerminalForgetOutcome

    /// Performs a best-effort checkpoint save (e.g. window close or app deactivation).
    /// - Unique Implementer: `TerminalSessionCore` (adopted directly in `05C-D`).
    /// - Core API: `TerminalSessionCore.saveCheckpoint()`.
    func saveCheckpoint() async

    /// Clears the one-shot `state.inputNotice` after UI presentation.
    /// - Unique Implementer: `TerminalSessionCore` (adopted directly in `05C-D`).
    /// - Core API: `TerminalSessionCore.clearInputNotice()`.
    func clearInputNotice()

    /// Clears the one-shot `state.restoreGap` notice after UI dismissal.
    /// - Unique Implementer: `TerminalSessionCore` (adopted directly in `05C-D`).
    /// - Core API: `TerminalSessionCore.clearRestoreGap()`.
    func clearRestoreGap()

    /// Clears the one-shot `state.shellReplacedNotice` notice after UI dismissal.
    /// - Unique Implementer: `TerminalSessionCore` (adopted directly in `05C-D`).
    /// - Core API: `TerminalSessionCore.clearShellReplacedNotice()`.
    func clearShellReplacedNotice()
}
