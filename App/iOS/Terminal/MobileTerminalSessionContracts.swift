//
//  MobileTerminalSessionContracts.swift
//  SSHMonIOS
//
//  Wave 0 frozen boundary between 06C-B (iOS session controller) / 06C-D (recovery & store)
//  and 06C-C (recovery entry & session state UI). Session state is exposed directly via
//  read-only `TerminalSessionState` / `TerminalSessionCore` projections (zero duplicate state),
//  and every action maps 1:1 to real `TerminalSessionCore` / `TerminalCheckpointStore` /
//  `PTYSessionService` / `MobileTerminalHostView` APIs.
//

import CoreGraphics
import Foundation
import SSHMonCore
import SwiftTerm

// MARK: - Value Projections Shared by 06C-B, 06C-C & 06C-D

/// Asynchronous text export payload for `TerminalTextSnapshotSheet`, produced off the main thread
/// via `TerminalSessionCore.screenText(range:)` and `MobileTerminalHostView.presentedSnapshot`.
struct MobileTerminalTextSnapshot: Equatable, Sendable {
    let visibleText: String
    let scrollbackText: String
}

/// Pending checkpoint removal failure surfaced when `TerminalSessionCore.forget(_:)`
/// returns `.removalFailed(hostExitConfirmed:)` (§13.8.2). Retrying invokes `forget(.historyOnly)`
/// without re-sending a host termination request.
struct MobileTerminalRemovalRetryState: Equatable, Sendable {
    let hostExitConfirmed: Bool
}

/// One-shot B -> C presentation event emitted by `06C-B` (`MobileTerminalSessionController`)
/// when hardware shortcuts, accessory-toolbar snippet triggers, localhost link activations,
/// OSC 52 confirmation requests, or target-locked delivery failures arrive, and consumed by
/// `06C-C` (`TerminalSessionPage`).
struct MobileTerminalPresentationEvent: Identifiable, Equatable, Sendable {
    enum Kind: Equatable, Sendable {
        case toggleSearch
        case openTextSnapshot
        case openSnippets(parameterSnippet: TerminalSnippet?)
        case openPortForward(port: Int)
        case clipboardCopyRequest(id: UUID, preview: String)
        case deliveryFailed(reason: String)
    }

    let id: UInt64
    let kind: Kind
}

/// Deduplicated 「正在进行」 list row projection assembled by `06C-D` from live open sessions
/// and `PTYSessionService.list(peerNodeID:)` (deduplicated by `(hostNodeID, ptySessionID)`).
struct MobileTerminalActiveEntry: Identifiable, Equatable, Sendable {
    let id: String
    let openSessionID: UUID?
    /// Verified local checkpoint UUID for this managed PTY (`nil` if no local checkpoint exists).
    /// Enables 「仅删除历史（进程继续运行）」 on unopened managed active rows (pre-card I-1 #4).
    let checkpointSessionID: UUID?
    let hostNodeID: String?
    let ptySessionID: String?
    let title: String
    let terminalTitle: String?
    let subtitle: String
    let hosting: TerminalHosting
    let routeSource: AirTTYRouteBadgeSource
    let controlRole: TerminalControlRole?
    let canWrite: Bool
    /// True for `opener.kind == .share` guest sessions: owner may terminate/revoke, never attach (§8.2).
    let isShareGuest: Bool
    let shareExpiresAt: Date?
    /// True when the hosting peer is offline or `ptySessions.list` failed; preserves offline semantics (§13.9.2).
    let isPeerOffline: Bool
    let startedAt: Date?
    let activity: TerminalActivity

    var hasLocalCheckpoint: Bool { checkpointSessionID != nil }
}

/// Verified 「上次画面」 list row projection assembled by `06C-D` from `TerminalCheckpointStore.all(for:)`
/// excluding sessions already present in 「正在进行」 (§13.9.2 / §13.9.3).
struct MobileTerminalHistoryEntry: Identifiable, Equatable, Sendable {
    let id: UUID
    let hostNodeID: String
    let ptySessionID: String?
    let title: String
    let subtitle: String
    let savedAt: Date
    let hosting: TerminalHosting
    /// True strictly when host exit was confirmed; `false` for `.inProcess` or unknown remote state (§13.9.2).
    let isHostExitConfirmed: Bool
    let canReconnectAsNew: Bool
}

/// Immutable two-group recovery snapshot consumed by `06C-C` (`CockpitTerminalsView`, `CockpitInboxView`).
struct MobileTerminalRecoverySnapshot: Equatable, Sendable {
    var activeEntries: [MobileTerminalActiveEntry]
    var historyEntries: [MobileTerminalHistoryEntry]
    var isLoadingRemoteSessions: Bool
    var offlinePeerNodeIDs: Set<String>
    var lastErrorMessage: String?

    static let empty = MobileTerminalRecoverySnapshot(
        activeEntries: [], historyEntries: [],
        isLoadingRemoteSessions: false, offlinePeerNodeIDs: [], lastErrorMessage: nil
    )
}

// MARK: - Session Controller Boundary (Unique Implementer: 06C-B; Consumer: 06C-C & 06C-D)

/// Read-only session state projections and Core-aligned actions consumed by `06C-C`
/// (`TerminalSessionPage`, `TerminalSessionStateControls`, `TerminalTopStrip`,
/// `TerminalTextSnapshotSheet`, `TerminalSplitCompanionPanes`, `MobileFullScreenTerminalView`,
/// `MobileLifecycleCoordinator`).
///
/// Unique implementer: `06C-B` (`MobileTerminalSessionController`).
@MainActor
protocol MobileTerminalSessionDriving: AnyObject, Identifiable where ID == UUID {
    // MARK: Identity & Target Metadata

    /// Client session UUID shared across split leaf, tab, and checkpoint file.
    /// - Unique implementer: `06C-B`. Core API: `TerminalSessionCore.id`.
    var id: UUID { get }
    /// User/session display name (kept separate from OSC 0/2 `state.title`, §8.2).
    /// - Unique implementer: `06C-B`. Core API: none (session metadata).
    var title: String { get }
    /// Connection destination summary (`user@host:port` or Mesh peer label).
    /// - Unique implementer: `06C-B`. Core API: none (target metadata).
    var subtitle: String { get }
    /// Optional saved `ServerDefinition.id` associated with this session.
    /// - Unique implementer: `06C-B`. Core API: none (target metadata).
    var serverID: UUID? { get }
    /// Connection target used by SFTP, Port Forward, and explicit reconnect-as-new.
    /// - Unique implementer: `06C-B`. Core API: `AirTTYConnectionTarget`.
    var target: AirTTYConnectionTarget { get }
    /// Credential source used by companion SFTP / Port Forward / reconnect flows.
    /// - Unique implementer: `06C-B`. Core API: `AirTTYCredentialSource`.
    var credentialSource: (any AirTTYCredentialSource)? { get }
    /// Verified hosting kind from `TerminalHostingResolver` used to gate UI capabilities (§13.9.1).
    /// - Unique implementer: `06C-B`. Core API: `TerminalHostingResolver.hosting(for:)` / `TerminalHosting`.
    var hosting: TerminalHosting { get }
    /// Stable managed host PTY ID preserved across disconnect, reconnect, daemon restart, and end (`nil` for `.inProcess`).
    /// - Unique implementer: `06C-B`. Core API: `TerminalSessionCore.hostedPTYSessionID` (direct projection, never derived from `state.link`).
    var ptySessionID: String? { get }
    /// Whether this session supports creating a brand-new connection via explicit "重新连接".
    /// `false` for offline managed-peer history views opened from an unreachable peer (06C-C #3).
    /// - Unique implementer: `06C-B`. Core API: none (session capability metadata).
    var canReconnectAsNew: Bool { get }

    // MARK: Core State & Lifecycle Projections (Zero Second State)

    /// Direct read-only projection of `TerminalSessionCore.state` covering link, control, checkpoint,
    /// history-only, activity/hints/port, scroll, modes, and one-shot notices.
    /// - Unique implementer: `06C-B`. Core API: `TerminalSessionCore.state`.
    var state: TerminalSessionState { get }
    /// True while a `claim_control` request is submitted and awaiting `.controlChanged` or denial (§13.1, §14.4).
    /// - Unique implementer: `06C-B`. Core API: `TerminalSessionCore.isRequestingControl`.
    var isRequestingControl: Bool { get }
    /// Session checkpoint policy (`nil` when unverified/unlogged-in) distinguishing sensitive/guest policy from failures.
    /// - Unique implementer: `06C-B`. Core API: `TerminalCheckpointContext.policy`.
    var checkpointPolicy: TerminalCheckpointContext.Policy? { get }
    /// True while a `.deferredAttach` session holds a preparing or staged start permit awaiting `attachIfDeferred()` (Ruling C, I-4).
    /// - Unique implementer: `06C-B`. Core API: `TerminalSessionCore.isAwaitingDeferredAttach` (direct projection, never derived from mode + `state.link`).
    var isAwaitingDeferredAttach: Bool { get }
    /// Route badge source derived from `state.link` and observed route updates for `RouteBadgeView`.
    /// - Unique implementer: `06C-B`. Core API: `TerminalSessionCore.state.link` + `ConnectionEventStore`.
    var routeSource: AirTTYRouteBadgeSource { get }
    /// Latest connection session snapshot for fleet route aggregation (`FleetDeviceIdentity`).
    /// - Unique implementer: `06C-B`. Core API: `ConnectionEventStore` snapshot for `attached.sessionID`.
    var sessionSnapshot: AirTTYSessionSnapshot? { get }
    /// Most recent settled host close verdict, if any.
    /// - Unique implementer: `06C-B`. Core API: `TerminalSessionCore.lastCloseOutcome`.
    var lastCloseOutcome: TerminalCloseOutcome? { get }
    /// Most recent user-triggered reconnect failure while keeping the attachment intact.
    /// - Unique implementer: `06C-B`. Core API: `TerminalSessionCore.lastReconnectFailure`.
    var lastReconnectFailure: AirTTYConnError? { get }
    /// Unconsumed aggregated feedback events (denials, gaps, close outcomes, reconnect failures).
    /// - Unique implementer: `06C-B`. Core API: `TerminalSessionCore.recentFeedbackEvents`.
    var recentFeedbackEvents: [TerminalSessionFeedbackEvent] { get }
    /// Monotonic feedback sequence watermark for `consumeFeedbackEvents(through:)`.
    /// - Unique implementer: `06C-B`. Core API: `TerminalSessionCore.feedbackSequence`.
    var feedbackSequence: UInt64 { get }
    /// Locked write target for explicit business deliveries (Diff review / AIOps); `nil` when unwritable (§13.6.2).
    /// - Unique implementer: `06C-B`. Core API: `TerminalSessionCore.writeTarget`.
    var writeTarget: TerminalWriteTarget? { get }
    /// Immutable identity of the active live attachment and shell generation, available to both controllers
    /// and observers and captured when destructive confirmations open so `close(expecting:)` and
    /// `forget(.terminating(expecting:))` never target a replaced shell (P2-0506-confirm-target).
    /// - Unique implementer: `06C-B`. Core API: `TerminalSessionCore.currentAttachmentIdentity`.
    var currentAttachmentIdentity: TerminalAttachmentIdentity? { get }
    /// Non-nil when the previous `forget(_:)` returned `.removalFailed(hostExitConfirmed:)` (§13.8.2).
    /// - Unique implementer: `06C-B`. Core API: settled from `TerminalSessionCore.forget(_:)`.
    var pendingRemovalRetry: MobileTerminalRemovalRetryState? { get }

    // MARK: Host Focus, B -> C Presentation Events & Single-Owner Search Summary

    /// True iff this session's `MobileTerminalHostView` is currently mounted in a `UIWindow` (`TerminalFirstResponderCoordinator`).
    /// - Unique implementer: `06C-B`. Core API: none (forwards `MobileTerminalHostView.visibilityState.isMountedInWindow`).
    var isHostMountedInWindow: Bool { get }
    /// True iff this session's `MobileTerminalHostView` currently holds UIKit first responder (`TerminalFirstResponderCoordinator`).
    /// - Unique implementer: `06C-B`. Core API: none (forwards `MobileTerminalHostView.isHostFirstResponder`).
    var isHostFirstResponder: Bool { get }
    /// Requests UIKit first responder on this session's host view (`false` if unmounted or `.historyOnly`).
    /// - Unique implementer: `06C-B`. Core API: none (forwards `MobileTerminalHostView.requestHostFocus()`).
    @discardableResult func requestHostFocus() -> Bool
    /// Relinquishes UIKit first responder on this session's host view.
    /// - Unique implementer: `06C-B`. Core API: none (forwards `MobileTerminalHostView.resignHostFocus()`).
    @discardableResult func resignHostFocus() -> Bool
    /// Pending one-shot presentation event (search bar toggle, text snapshot, snippets sheet, localhost port forward) from `06C-B` to `06C-C`.
    /// - Unique implementer: `06C-B`. Core API: none (routed from `MobileTerminalHostEventReceiver` shortcuts/snippets/links).
    var pendingPresentationEvent: MobileTerminalPresentationEvent? { get }
    /// Marks `pendingPresentationEvent` consumed when `id` matches (never clears a newer queued event).
    /// - Unique implementer: `06C-B`. Core API: none (clears one-shot B -> C presentation event).
    func consumePresentationEvent(id: UInt64)
    /// Latest non-superseded search summary forwarded directly from `TerminalSessionCore`.
    /// Sole iOS-layer holder of search `generation`; `06C-C` views pass this summary through without storing a copy.
    /// - Unique implementer: `06C-B`. Core API: `TerminalSessionCore.search(_:)` / `TerminalSessionCore.moveSearch(_:generation:)`.
    var searchSummary: TerminalSearchSummary { get }

    // MARK: Display Geometry, Font HUD, Multiline Paste & Share Metadata

    /// Current terminal grid column count projected from the authoritative `TerminalLayoutSnapshot`.
    /// - Unique implementer: `06C-B`. Core API: `TerminalLayoutSnapshot.columns`.
    var currentCols: Int { get }
    /// Current terminal grid row count projected from the authoritative `TerminalLayoutSnapshot`.
    /// - Unique implementer: `06C-B`. Core API: `TerminalLayoutSnapshot.rows`.
    var currentRows: Int { get }
    /// Effective display font point size (base + Dynamic Type + `temporaryFontSizeOffset`).
    /// - Unique implementer: `06C-B`. Core API: `TerminalAppearanceStore.fontSize` + `TerminalLayoutPresentation.font`.
    var effectiveFontSize: CGFloat { get }
    /// Per-session temporary zoom delta in points (never persisted back to `TerminalAppearanceStore`).
    /// - Unique implementer: `06C-B`. Core API: none (per-session presentation delta).
    var temporaryFontSizeOffset: CGFloat { get }
    /// Monotonic trigger incremented when the transient font-size HUD should appear.
    /// - Unique implementer: `06C-B`. Core API: none (HUD trigger).
    var fontHUDRevision: UInt64 { get }
    /// Monotonic trigger incremented when zoom hits min/max font bounds for rigid haptic feedback.
    /// - Unique implementer: `06C-B`. Core API: none (haptic trigger).
    var fontBoundaryHitCount: UInt64 { get }
    /// Multiline paste payload awaiting explicit user confirmation before `TerminalSessionCore.paste(_:)`.
    /// - Unique implementer: `06C-B`. Core API: staged prior to `TerminalSessionCore.paste(_:)`.
    var pendingMultilinePaste: PendingMultilinePasteItem? { get }
    /// Optional active collaborative share identifier for `MobileShareReadOnlyLockBanner`.
    /// - Unique implementer: `06C-B`. Core API: none (share metadata).
    var shareCollabID: String? { get }
    /// Optional collaborative share policy governing read-only lock banner presentation.
    /// - Unique implementer: `06C-B`. Core API: `ShareCollabPolicy`.
    var shareCollabPolicy: ShareCollabPolicy? { get }

    // MARK: Lifecycle, Control, Checkpoint & Reconnect Actions

    /// Starts initial restoration or connection flow once.
    /// - Unique implementer: `06C-B`. Core API: `TerminalSessionCore.start()`.
    func start()
    /// Launches a cold-restored background session's staged `.deferredAttach` permit on first foreground focus (I-4).
    /// - Unique implementer: `06C-B`. Core API: `TerminalSessionCore.attachIfDeferred()`.
    @discardableResult func attachIfDeferred() async -> AirTTYTerminalStartResult
    /// Requests immediate reconnect on an active/reconnecting attachment (does NOT create a new shell for `.historyOnly`).
    /// - Unique implementer: `06C-B`. Core API: `TerminalSessionCore.reconnectNow()`.
    func reconnectNow()
    /// Commits a checkpoint immediately and settles `state.checkpoint` (used on backgrounding and detail-sheet retry).
    /// - Unique implementer: `06C-B`. Core API: `TerminalSessionCore.saveCheckpoint()`.
    func saveCheckpoint() async
    /// Detaches locally after committing a final checkpoint while keeping the managed host process running.
    /// - Unique implementer: `06C-B`. Core API: `TerminalSessionCore.detach()`.
    func detach() async
    /// Sends a host termination request for a previously captured attachment identity and awaits the host verdict
    /// without deleting checkpoints. Returns `.targetChanged` without sending a close frame if the live attachment
    /// or shell generation changed since confirmation opened (P2-0506-confirm-target).
    /// - Unique implementer: `06C-B`. Core API: `TerminalSessionCore.close(expecting:)`.
    @discardableResult func close(expecting expected: TerminalAttachmentIdentity) async -> TerminalCloseOutcome
    /// Forgets the session checkpoint in `.historyOnly` mode or terminates the previously captured attachment via
    /// `.terminating(expecting:)`, requiring `.confirmedHostExit` before removing and returning `.targetChanged` if
    /// the attachment or shell generation changed (§13.8.2, P2-0506-confirm-target).
    /// When `pendingRemovalRetry != nil`, retrying `.historyOnly` deletes the checkpoint without re-terminating.
    /// - Unique implementer: `06C-B`. Core API: `TerminalSessionCore.forget(_:)`.
    @discardableResult func forget(_ mode: TerminalForgetMode) async -> TerminalForgetOutcome
    /// Explicitly requests write control (`claim_control`) from an observer attachment (§13.1).
    /// - Unique implementer: `06C-B`. Core API: `TerminalSessionCore.requestControl()`.
    @discardableResult func requestControl() async -> TerminalControlRequestResult

    // MARK: Input, Delivery, Custom Snippets, Maintenance, Scroll, Search & Snapshot Actions

    /// Enqueues interactive user input (`key`, `mouse`, `text`, or raw `bytes`) on `parserQueue`.
    /// - Unique implementer: `06C-B`. Core API: `TerminalSessionCore.send(_:)`.
    func send(_ input: TerminalInput)
    /// Encodes and enqueues user-confirmed paste text using live bracketed-paste mode (follows `scrollToBottomOnInput`, §14.4).
    /// - Unique implementer: `06C-B`. Core API: `TerminalSessionCore.paste(_:)`.
    func paste(_ text: String)
    /// Commits `pendingMultilinePaste` via `TerminalSessionCore.deliver(_:to:)` bound to the
    /// `writeTarget` captured when the confirmation prompt appeared, clearing the confirmation bar
    /// and emitting `.deliveryFailed(reason:)` if the target is stale or rejected.
    /// - Unique implementer: `06C-B`. Core API: `TerminalSessionCore.deliver(_:to:)`.
    func confirmPendingMultilinePaste()
    /// Dismisses `pendingMultilinePaste` without writing to the terminal.
    /// - Unique implementer: `06C-B`. Core API: none (clears staged confirmation item).
    func cancelPendingMultilinePaste()
    /// Confirms a pending OSC 52 `.confirmToast` clipboard copy request matching `id` and writes
    /// its decoded text to the system clipboard (no-op if unknown, cancelled, expired, or superseded).
    /// - Unique implementer: `06C-B`. Core API: settles `TerminalSessionPlatformCallbacks.clipboardCopy`.
    func confirmClipboardCopy(id: UUID)
    /// Cancels and discards a pending OSC 52 `.confirmToast` clipboard copy request matching `id`.
    /// - Unique implementer: `06C-B`. Core API: settles `TerminalSessionPlatformCallbacks.clipboardCopy`.
    func cancelClipboardCopy(id: UUID)
    /// Reads the system clipboard, stages confirmation for multiline text, or forwards single-line paste to Core.
    /// - Unique implementer: `06C-B`. Core API: `TerminalSessionCore.paste(_:)`.
    func requestPasteFromClipboard()
    /// Performs target-locked business delivery (Diff review / AIOps) without Q40 queueing or input-follow (§13.6.2).
    /// - Unique implementer: `06C-B`. Core API: `TerminalSessionCore.deliver(_:to:)`.
    func deliver(_ request: TerminalDeliveryRequest, to target: TerminalWriteTarget) async -> TerminalDeliveryResult
    /// Pushes the latest custom snippets to `MobileTerminalHostView.updateCustomSnippets(_:)`, preserving
    /// `requiresVariableInput` and `autoExecute` metadata (`TerminalSnippetsSheet` dismiss / vault updates).
    /// - Unique implementer: `06C-B`. Core API: none (forwards `MobileTerminalHostView.updateCustomSnippets(_:)`).
    func syncCustomSnippets(_ snippets: [TerminalSnippet])
    /// Handles custom snippet selection: emits `.openSnippets(parameterSnippet:)` when `snippet.requiresVariableInput`,
    /// otherwise submits `snippet.commandTemplate` with `autoExecute` semantics via `TerminalSessionCore.send(.text(_:))`.
    /// - Unique implementer: `06C-B`. Core API: `TerminalSessionCore.send(.text(_:))` or B -> C `.openSnippets(parameterSnippet:)`.
    func selectCustomSnippet(_ snippet: TerminalSnippet)
    /// Submits command text from snippets / rendered parameter templates, appending `\r` when `executeImmediately == true`.
    /// - Unique implementer: `06C-B`. Core API: `TerminalSessionCore.send(.text(_:))`.
    func sendCommandText(_ command: String, executeImmediately: Bool)
    /// Clears normal-screen scrollback history on `parserQueue` and invalidates rendering (I-3).
    /// - Unique implementer: `06C-B`. Core API: `TerminalSessionCore.clearScrollback()`.
    func clearScrollback()
    /// Resets transient terminal modes and parser continuation state while preserving scrollback (I-3).
    /// - Unique implementer: `06C-B`. Core API: `TerminalSessionCore.resetTerminalModes()`.
    func resetTerminalModes()
    /// Locks history scrollback off the live bottom edge (`TerminalTabStrip`), cancelling host inertia and stepping
    /// into scrollback via Core (`no-op` in alternate screen or when `state.scroll.bottomLine == 0`).
    /// - Unique implementer: `06C-B`. Core API: `TerminalSessionCore.scroll(.lines(-1))` + `MobileTerminalHostView.cancelScrollInertiaAndResetSubrowOffset()`.
    func lockScrollback()
    /// Atomically cancels host scroll inertia, zeroes sub-row offset, and scrolls to latest output (`interaction-motion.md` §5).
    /// - Unique implementer: `06C-B`. Core API: `TerminalSessionCore.scroll(.toBottom)` + `MobileTerminalHostView.cancelScrollInertiaAndResetSubrowOffset()`.
    func scrollToBottom()
    /// Executes an asynchronous logical-line search off the main thread (`nil` clears highlights, §13.3)
    /// and updates `searchSummary` with Core's latest non-superseded result.
    /// - Unique implementer: `06C-B`. Core API: `TerminalSessionCore.search(_:)`.
    @discardableResult func search(_ query: TerminalSearchQuery?) async -> TerminalSearchSummary
    /// Steps search highlights in order using the single `searchSummary.generation` owned by `06C-B`
    /// (shared by `06C-C` search bar controls and `⌘G`/`⇧⌘G` shortcuts from `06C-A`) and updates `searchSummary`.
    /// - Unique implementer: `06C-B`. Core API: `TerminalSessionCore.moveSearch(_:generation:)`.
    @discardableResult func moveSearch(_ direction: TerminalSearchDirection) async -> TerminalSearchSummary
    /// Extracts currently selected logical text off-lock (`nil` if no valid selection).
    /// - Unique implementer: `06C-B`. Core API: `TerminalSessionCore.selectedText()`.
    func selectedText() async -> String?
    /// Extracts logical text for an explicit buffer range off-lock.
    /// - Unique implementer: `06C-B`. Core API: `TerminalSessionCore.screenText(range:)`.
    func screenText(range: TerminalTextRange) async -> String
    /// Asynchronously captures visible and recent scrollback text for `TerminalTextSnapshotSheet` off main thread.
    /// - Unique implementer: `06C-B`. Core API: `TerminalSessionCore.screenText(range:)` + `MobileTerminalHostView.presentedSnapshot`.
    func captureTextSnapshot(maxScrollbackLines: Int) async -> MobileTerminalTextSnapshot

    // MARK: Notice Clearing & Font Scaling

    /// Clears the current one-shot `state.inputNotice`.
    /// - Unique implementer: `06C-B`. Core API: `TerminalSessionCore.clearInputNotice()`.
    func clearInputNotice()
    /// Dismisses the one-shot `state.restoreGap` banner while preserving history.
    /// - Unique implementer: `06C-B`. Core API: `TerminalSessionCore.clearRestoreGap()`.
    func clearRestoreGap()
    /// Dismisses the one-shot `state.shellReplacedNotice` banner.
    /// - Unique implementer: `06C-B`. Core API: `TerminalSessionCore.clearShellReplacedNotice()`.
    func clearShellReplacedNotice()
    /// Clears `lastCloseOutcome` after user acknowledgment (single owner in Core, 06C-C #2).
    /// - Unique implementer: `06C-B`. Core API: `TerminalSessionCore.clearCloseOutcome()`.
    func clearCloseOutcome()
    /// Clears `lastReconnectFailure` after user acknowledgment.
    /// - Unique implementer: `06C-B`. Core API: `TerminalSessionCore.clearReconnectFailure()`.
    func clearReconnectFailure()
    /// Marks feedback events through `sequence` as consumed.
    /// - Unique implementer: `06C-B`. Core API: `TerminalSessionCore.consumeFeedbackEvents(through:)`.
    func consumeFeedbackEvents(through sequence: UInt64)
    /// Adjusts per-session temporary font zoom and commits a monotonic `TerminalEngineConfiguration`.
    /// - Unique implementer: `06C-B`. Core API: `TerminalSessionCore.applyConfiguration(_:)`.
    func adjustFontSize(by delta: CGFloat)
    /// Resets per-session temporary font zoom to the shared `TerminalAppearanceStore` baseline.
    /// - Unique implementer: `06C-B`. Core API: `TerminalSessionCore.applyConfiguration(_:)`.
    func resetFontSize()
}

// MARK: - Derived Read-Only Projections & Helpers on MobileTerminalSessionDriving

extension MobileTerminalSessionDriving {
    /// Target peer node identifier projected from `target.peerNodeID`.
    var peerNodeID: String? { target.peerNodeID }

    /// Preserves B1 (`f4a0c00`) invariant: true strictly when `state.link` is `.attached` AND initial `state.controlState != nil`.
    var isConnectedAndControlConfirmed: Bool {
        if case .attached = state.link { return state.controlState != nil }
        return false
    }

    /// True while the session has a live or reconnecting transport (excludes awaiting deferred attach, `.restored`, `.historyOnly`, and `.ended`).
    var hasLiveOrConnectingTransport: Bool {
        guard !state.isHistoryOnly, !isAwaitingDeferredAttach else { return false }
        switch state.link {
        case .connecting, .attached, .reconnecting, .daemonRestarting: return true
        case .restored, .ended: return false
        }
    }

    /// Fail-closed UI input lock derived strictly from `TerminalSessionCore.state.canWrite` and share policy.
    var isPTYInputLocked: Bool {
        if !state.canWrite { return true }
        if let sid = shareCollabID?.trimmingCharacters(in: .whitespacesAndNewlines), !sid.isEmpty {
            return !(shareCollabPolicy?.effectiveAllowsPTYInput ?? false)
        }
        return false
    }

    /// True when normal-screen scrollback history exists and can be locked off the live bottom edge.
    var canLockScrollback: Bool {
        !state.modes.alternateScreen && state.scroll.bottomLine > 0
    }

    /// Toggles history scrollback lock strictly against Core's `state.scroll.isUserScrolling` (`TerminalTabStrip`).
    func toggleScrollbackLock() {
        if state.scroll.isUserScrolling { scrollToBottom() } else { lockScrollback() }
    }
}

// MARK: - Recovery Entry & Two-Group List Boundary (Unique Implementer: 06C-D; Consumer: 06C-C)

/// Recovery entry, two-group terminal list（「正在进行」/「上次画面」）, and tab lifecycle coordinator
/// consumed by `06C-C` (`CockpitTerminalsView`, `CockpitInboxView`, `TerminalTopStrip`, `TerminalSessionStateControls`).
///
/// Unique implementer: `06C-D` (`TerminalStore` / cold-restore integration).
@MainActor
protocol MobileTerminalRecoveryControlling: AnyObject {
    /// Read-only two-group snapshot deduplicated across live sessions, `PTYSessionService.list`, and `TerminalCheckpointStore.all(for:)`.
    /// - Unique implementer: `06C-D`. Core API: `PTYSessionService.list(peerNodeID:)` + `TerminalCheckpointStore.all(for:)`.
    var recoverySnapshot: MobileTerminalRecoverySnapshot { get }
    /// Refreshes remote managed PTY listings and verified local checkpoints without misclassifying offline peers as ended.
    /// - Unique implementer: `06C-D`. Core API: `PTYSessionService.list(peerNodeID:)` + `TerminalCheckpointStore.all(for:)`.
    func refreshRecoveryEntries() async
    /// Focuses an open 「正在进行」 session or attaches a remote managed PTY with `.observe` intent (never attaches share-guest rows).
    /// - Unique implementer: `06C-D`. Core API: `TerminalSessionCore(opening: .restore(AirTTYPTYResume(..., attachIntent: .observe, controlLease: nil)))`.
    func attachActiveEntry(_ entry: MobileTerminalActiveEntry, presentWorkspace: Bool) async -> UUID?
    /// Opens a verified 「上次画面」 checkpoint strictly in read-only history mode without starting a transport (§13.9.2).
    /// - Unique implementer: `06C-D`. Core API: `TerminalCheckpointStore.all(for:)` + `TerminalSessionCore(restoring: read, restorationMode: .historyOnly)`.
    func openHistoryEntry(_ entry: MobileTerminalHistoryEntry, presentWorkspace: Bool) async -> UUID?
    /// Explicitly creates a brand-new `.new` session from a `.historyOnly` or `.ended` session without reusing old input or leases (§13.9.2).
    /// Returns a structured error on refusal or failure so the UI presents feedback to the user (06C-C #3).
    /// - Unique implementer: `06C-D`. Core API: `TerminalSessionCore(opening: .new, ...)`.
    func reconnectAsNewSession(from sessionID: UUID) async -> Result<UUID, AirTTYConnError>
    /// Captures the live attachment identity of an open session when opening a destructive confirmation dialog (P2-0506-confirm-target).
    /// - Unique implementer: `06C-D`. Core API: `TerminalSessionCore.currentAttachmentIdentity`.
    func currentAttachmentIdentity(for sessionID: UUID) -> TerminalAttachmentIdentity?
    /// Detaches an open session, commits its final checkpoint, and removes the local tab while keeping the host process running.
    /// - Unique implementer: `06C-D`. Core API: `TerminalSessionCore.detach()`.
    @discardableResult func detachSession(id: UUID) async -> Bool
    /// Closes/forgets an open session via Core and removes the tab strictly when `.forgotten` is returned (§13.8.2, Ruling D, P2-0506-confirm-target).
    /// - Unique implementer: `06C-D`. Core API: `TerminalSessionCore.forget(_:)`.
    @discardableResult func forgetSession(id: UUID, mode: TerminalForgetMode) async -> TerminalForgetOutcome
    /// Deletes an unopened 「上次画面」 checkpoint via an unstarted `.historyOnly` Core (I-1 #4; zero Store bypass).
    /// - Unique implementer: `06C-D`. Core API: `TerminalSessionCore(restoring: read, restorationMode: .historyOnly)` + `TerminalSessionCore.forget(.historyOnly)`.
    @discardableResult func forgetUnopenedHistoryEntry(_ entry: MobileTerminalHistoryEntry) async -> TerminalForgetOutcome
    /// Deletes ONLY local checkpoint history for an unopened managed 「正在进行」 entry (`openSessionID == nil && checkpointSessionID != nil`),
    /// keeping the managed process running via an unstarted `.historyOnly` Core (pre-card I-1 #4; never calls `PTYSessionService.terminate`).
    /// - Unique implementer: `06C-D`. Core API: `TerminalCheckpointStore.all(for:)` + `TerminalSessionCore(restoring: read, restorationMode: .historyOnly)` + `TerminalSessionCore.forget(.historyOnly)`.
    @discardableResult func forgetHistoryOnlyForUnopenedActiveEntry(_ entry: MobileTerminalActiveEntry) async -> TerminalForgetOutcome
    /// Terminates a non-open remote managed PTY (or owner-managed share-guest session) via `PTYSessionService`.
    /// - Unique implementer: `06C-D`. Core API: `PTYSessionService.terminate(ptySessionID:peerNodeID:)`.
    @discardableResult func terminateRemoteActiveEntry(_ entry: MobileTerminalActiveEntry) async -> Result<Void, AirTTYConnError>
}
