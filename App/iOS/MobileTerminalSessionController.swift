import Foundation
import Observation
import SSHMonCore
import SwiftTerm
import SwiftUI
import UIKit

/// Thin iOS/iPadOS platform shell over `TerminalSessionCore` conforming to `MobileTerminalSessionDriving`.
/// Owns zero duplicate terminal, scroll, mode, link, control, or checkpoint state: every session state
/// field projects directly from `core` while `bridge` synchronizes `MobileTerminalHostView` presentation,
/// policy, monotonic engine configuration, and input/gesture events.
@Observable
@MainActor
public final class MobileTerminalSessionController: MobileTerminalSessionDriving {
    // MARK: - Owned Collaborators & Metadata

    @ObservationIgnored public let core: TerminalSessionCore
    @ObservationIgnored public let hostView: any MobileTerminalHostView
    @ObservationIgnored public let appearanceStore: TerminalAppearanceStore
    @ObservationIgnored let platformAdapter: any MobileTerminalPlatformAdapting
    @ObservationIgnored let bridge: MobileTerminalSessionCoreBridge

    public nonisolated var id: UUID { core.id }
    public var title: String
    public let subtitle: String
    public let serverID: UUID?
    public let target: AirTTYConnectionTarget
    @ObservationIgnored public let credentialSource: (any AirTTYCredentialSource)?
    public let hosting: TerminalHosting
    public let checkpointPolicy: TerminalCheckpointContext.Policy?
    var directoryActions: Set<TerminalSessionAction> {
        guard let workspaceDelegate else { return [] }
        return workspaceDelegate.directoryActions(for: id)
    }

    @ObservationIgnored public weak var workspaceDelegate: (any MobileTerminalSessionWorkspaceDelegate)?

    // MARK: - Direct Core State Projections (Zero Duplicate State)

    public var ptySessionID: String? { core.hostedPTYSessionID }
    public var state: TerminalSessionState {
        var display = core.state
        // A staged restore has no running transport. Expose only read-only controls until admitted.
        if core.isAwaitingDeferredAttach { display.isHistoryOnly = true }
        return display
    }
    public var isRequestingControl: Bool { core.isRequestingControl }
    public var isAwaitingDeferredAttach: Bool { core.isAwaitingDeferredAttach }
    public var lastCloseOutcome: TerminalCloseOutcome? { core.lastCloseOutcome }
    public var lastReconnectFailure: AirTTYConnError? { core.lastReconnectFailure }
    public var recentFeedbackEvents: [TerminalSessionFeedbackEvent] { core.recentFeedbackEvents }
    public var feedbackSequence: UInt64 { core.feedbackSequence }
    public var writeTarget: TerminalWriteTarget? { core.writeTarget }
    public var currentAttachmentIdentity: TerminalAttachmentIdentity? { core.currentAttachmentIdentity }
    public var remoteGridSize: TerminalSize { core.state.gridSize }
    public var localViewportCapacity: TerminalSize { TerminalSize(cols: currentCols, rows: currentRows) }

    // MARK: - Single-Owner Platform Shell State

    public internal(set) var sessionSnapshot: AirTTYSessionSnapshot?
    var pendingRemovalRetry: MobileTerminalRemovalRetryState?
    var pendingPresentationEvent: MobileTerminalPresentationEvent?
    public internal(set) var searchSummary = TerminalSearchSummary(
        generation: 0, matchCount: 0, currentIndex: nil, truncated: false, status: .cleared
    )

    public internal(set) var currentCols: Int
    public internal(set) var currentRows: Int
    public internal(set) var viewportTransform: TerminalViewportTransform = .identity
    public internal(set) var isManualViewportScaleActive = false
    public internal(set) var isTwoFingerViewportPanActive = false
    public var blocksOuterHorizontalPaging: Bool {
        MobileTerminalViewportGeometry.blocksOuterHorizontalPaging(
            transform: viewportTransform,
            isTwoFingerPanning: isTwoFingerViewportPanActive
        )
    }
    public internal(set) var temporaryFontSizeOffset: CGFloat = 0
    public internal(set) var dynamicTypeSize: DynamicTypeSize = .large
    public internal(set) var isDarkAppearance = true
    public internal(set) var accessibilityPreferences: TerminalAccessibilityPreferences = .default
    public internal(set) var fontHUDRevision: UInt64 = 0
    public internal(set) var fontBoundaryHitCount: UInt64 = 0
    public var pendingMultilinePaste: PendingMultilinePasteItem?
    public var shareCollabID: String?
    public var shareCollabPolicy: ShareCollabPolicy?

    var isShareCollabLocked: Bool {
        guard let sid = shareCollabID?.trimmingCharacters(in: .whitespacesAndNewlines), !sid.isEmpty else {
            return false
        }
        return !(shareCollabPolicy?.effectiveAllowsPTYInput ?? false)
    }

    var routeSource: AirTTYRouteBadgeSource {
        switch state.link {
        case .attached(let info):
            if let sessionSnapshot { return .session(sessionSnapshot) }
            return .session(.init(route: info.route, state: .connected))
        case .reconnecting:
            return .session(sessionSnapshot, reconnectingSince: reconnectingStartedAt)
        case .connecting, .daemonRestarting:
            return .session(sessionSnapshot)
        case .restored, .ended:
            return .session(.init(state: .closed()))
        }
    }

    var routeSummary: String? { routeSource.summary(languageCode: Locale.current.identifier) }

    // MARK: - Host Focus Forwarding

    public var isHostMountedInWindow: Bool { hostView.visibilityState.isMountedInWindow }
    public var isHostFirstResponder: Bool { hostView.isHostFirstResponder }

    @discardableResult
    public func requestHostFocus() -> Bool {
        guard !state.isHistoryOnly else { return false }
        return hostView.requestHostFocus()
    }

    @discardableResult
    public func resignHostFocus() -> Bool { hostView.resignHostFocus() }

    // MARK: - Internal Observation & Task Storage

    struct PendingClipboardCopy: Sendable {
        let id: UUID
        let eventID: UInt64
        let text: String
        var cancelTimer: (@Sendable () -> Void)?
    }

    @ObservationIgnored let connectionEvents: ConnectionEventStore?
    @ObservationIgnored let requestSource: AirTTYPromptPresenter.Source
    @ObservationIgnored var nextPresentationEventID: UInt64 = 0
    @ObservationIgnored var sessionObserverTask: Task<Void, Never>?
    @ObservationIgnored var lifecycleObserverTasks: [Task<Void, Never>] = []
    @ObservationIgnored var pendingConfigTask: Task<Void, Never>?
    @ObservationIgnored var pendingDeliveryTasks: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored var pendingClipboardCopy: PendingClipboardCopy?
    @ObservationIgnored var observedConnectionSessionID: String?
    @ObservationIgnored var hasEverAttachedConnection = false
    @ObservationIgnored var reportedOpenFailure = false
    @ObservationIgnored var lastObservedLink: TerminalSessionState.Link?
    @ObservationIgnored var lastObservedActivity: TerminalActivity?
    var reconnectingStartedAt: Date?

    // MARK: - Initializers

    /// Primary designated initializer wiring `TerminalSessionCore` and `MobileTerminalHostView`.
    public init(
        id: UUID = UUID(),
        title: String,
        subtitle: String,
        serverID: UUID? = nil,
        target: AirTTYConnectionTarget,
        credentialSource: (any AirTTYCredentialSource)? = nil,
        transport: any TerminalPTYTransport,
        connectionEvents: ConnectionEventStore?,
        requestSource: AirTTYPromptPresenter.Source = .foreground,
        hostView: any MobileTerminalHostView,
        appearanceStore: TerminalAppearanceStore,
        checkpoints: TerminalCheckpointStore,
        checkpointing: TerminalCheckpointContext?,
        hostingResolver: any TerminalHostingResolver,
        restoring read: AirTTYCheckpointRead? = nil,
        restorationMode: TerminalRestorationMode = .automatic,
        opening intent: AirTTYTerminalOpenIntent = .new,
        initialSize: TerminalSize = TerminalSize(cols: 80, rows: 24),
        platformAdapter: any MobileTerminalPlatformAdapting = LiveMobileTerminalPlatformAdapter()
    ) {
        let clampedSize = TerminalSize(cols: max(2, initialSize.cols), rows: max(1, initialSize.rows))
        let initialFontSize = MobileTerminalAppearancePolicy.effectiveDisplayFontSize(
            baseSize: MobileTerminalAppearancePolicy.resolvedBaseFontSize(from: appearanceStore),
            dynamicTypeSize: .large
        )
        let targetHosting = MobileHostingResolver.resolveTargetHosting(for: target)
        let resolvedHosting = (hostingResolver as? MobileHostingResolver)?.targetHosting ?? targetHosting
        let validatedCheckpointing = Self.validatedCheckpointContext(
            checkpointing,
            targetHosting: targetHosting,
            resolvedHosting: resolvedHosting,
            restoring: read,
            restorationMode: restorationMode
        )

        self.title = title
        self.subtitle = subtitle
        self.serverID = serverID
        self.target = target
        self.credentialSource = credentialSource
        self.hosting = resolvedHosting
        self.checkpointPolicy = validatedCheckpointing?.policy
        self.hostView = hostView
        self.appearanceStore = appearanceStore
        self.connectionEvents = connectionEvents
        self.requestSource = requestSource
        self.platformAdapter = platformAdapter
        self.currentCols = clampedSize.cols
        self.currentRows = clampedSize.rows
        self.bridge = MobileTerminalSessionCoreBridge(initialSize: clampedSize, initialFontSize: initialFontSize)

        let callbackBox = CallbackBox()
        let callbacks = TerminalSessionPlatformCallbacks(
            clipboardCopy: { request in
                Task { @MainActor in callbackBox.owner?.handleOSC52ClipboardCopy(request) }
            },
            notification: { noteTitle, noteBody in
                Task { @MainActor in
                    guard let owner = callbackBox.owner else { return }
                    owner.platformAdapter.deliverNotification(
                        session: owner,
                        title: noteTitle.isEmpty ? owner.title : noteTitle,
                        body: noteBody.isEmpty ? "终端收到通知" : noteBody,
                        isApprovalRequired: false
                    )
                }
            },
            inputFollowRequested: { callbackBox.owner?.bridge.resetSubrowOffsetAtomically() }
        )

        self.core = TerminalSessionCore(
            id: id, transport: transport, appearance: appearanceStore,
            checkpoints: checkpoints, checkpointing: validatedCheckpointing, hostingResolver: hostingResolver,
            restoring: read, restorationMode: restorationMode, opening: intent,
            initialSize: clampedSize, provenance: .remote, platformCallbacks: callbacks
        )

        callbackBox.owner = self
        self.bridge.owner = self
        if let view = hostView as? MobileTerminalView {
            let defaults = appearanceStore.defaults
            let key = MobileTerminalAccessoryToolbar.slotsDefaultsKey
            let toolbar = MobileTerminalAccessoryToolbar(
                frame: CGRect(x: 0, y: 0, width: 390, height: 48),
                savedSlots: defaults.stringArray(forKey: key)
            ) { defaults.set($0, forKey: key) }
            toolbar.attach(to: view)
            view.accessoryToolbar = toolbar
        }
        self.hostView.eventReceiver = self.bridge

        let clearColor = MobileTerminalAppearancePolicy.clearColor(
            forThemeID: resolvedTerminalThemeID, appIsDark: isDarkAppearance
        )
        self.hostView.bind(to: core.renderSource, clearColor: clearColor)
        self.bridge.pushInteractionContext(from: core.state)
        self.syncPresentationAndEngineConfiguration(emitHUDIfFontChanged: false)
        self.observeAppearanceStore()
        self.observeCoreState()
        self.observeAppLifecycleAndPowerState()
    }

    /// Production convenience initializer constructing the single `AirTTYTerminalAttachment`
    /// transport over `ConnectionService` and binding `MobileHostingResolver(target:)`.
    public convenience init(
        id: UUID = UUID(),
        title: String,
        subtitle: String,
        serverID: UUID? = nil,
        target: AirTTYConnectionTarget,
        credentialSource: (any AirTTYCredentialSource)? = nil,
        service: any ConnectionService,
        requestSource: AirTTYPromptPresenter.Source = .foreground,
        labels: [String: String] = [:],
        hostView: any MobileTerminalHostView,
        appearanceStore: TerminalAppearanceStore,
        checkpoints: TerminalCheckpointStore,
        checkpointing: TerminalCheckpointContext?,
        restoring read: AirTTYCheckpointRead? = nil,
        restorationMode: TerminalRestorationMode = .automatic,
        opening intent: AirTTYTerminalOpenIntent = .new,
        initialSize: TerminalSize = TerminalSize(cols: 80, rows: 24),
        platformAdapter: any MobileTerminalPlatformAdapting = LiveMobileTerminalPlatformAdapter()
    ) {
        let clampedSize = TerminalSize(cols: max(2, initialSize.cols), rows: max(1, initialSize.rows))
        let requestContext = AirTTYConnectionRequestContext(source: requestSource, owner: id)
        var effectiveLabels = labels
        if effectiveLabels["clientSessionId"] == nil { effectiveLabels["clientSessionId"] = id.uuidString }
        let attachment = AirTTYTerminalAttachment(
            service: service, target: target, size: clampedSize, term: "xterm-256color",
            name: title, labels: effectiveLabels, credentialSource: credentialSource,
            requestContext: requestContext
        )
        self.init(
            id: id, title: title, subtitle: subtitle, serverID: serverID,
            target: target, credentialSource: credentialSource,
            transport: attachment, connectionEvents: service.events, requestSource: requestSource,
            hostView: hostView, appearanceStore: appearanceStore, checkpoints: checkpoints,
            checkpointing: checkpointing, hostingResolver: MobileHostingResolver(target: target),
            restoring: read, restorationMode: restorationMode, opening: intent,
            initialSize: clampedSize, platformAdapter: platformAdapter
        )
    }

    deinit {
        sessionObserverTask?.cancel()
        for task in lifecycleObserverTasks { task.cancel() }
        pendingConfigTask?.cancel()
        pendingClipboardCopy?.cancelTimer?()
        for task in pendingDeliveryTasks.values { task.cancel() }
    }

    private func observeAppLifecycleAndPowerState() {
        let names: [Notification.Name] = [
            UIApplication.didBecomeActiveNotification,
            UIApplication.willEnterForegroundNotification,
            UIApplication.didEnterBackgroundNotification,
            Notification.Name.NSProcessInfoPowerStateDidChange,
        ]
        lifecycleObserverTasks = names.map { name in
            Task { @MainActor [weak self] in
                for await _ in NotificationCenter.default.notifications(named: name) {
                    guard let self, !Task.isCancelled else { return }
                    self.syncPresentationAndEngineConfiguration(emitHUDIfFontChanged: false)
                }
            }
        }
    }

    // MARK: - Lifecycle, Control, Checkpoint & Reconnect Actions

    public func start() { core.start() }

    @discardableResult
    public func attachIfDeferred() async -> AirTTYTerminalStartResult { await core.attachIfDeferred() }

    public func reconnectNow() { core.reconnectNow() }
    public func saveCheckpoint() async { await core.saveCheckpoint() }

    public func detach() async {
        pendingMultilinePaste = nil
        clearPendingClipboardCopy()
        cancelPendingDeliveries()
        await core.detach()
        stopConnectionObserver()
        hostView.unbindRenderSource()
    }

    @discardableResult
    public func close(expecting expected: TerminalAttachmentIdentity) async -> TerminalCloseOutcome {
        await core.close(expecting: expected)
    }

    @discardableResult
    public func forget(_ mode: TerminalForgetMode) async -> TerminalForgetOutcome {
        let outcome = await core.forget(mode)
        switch outcome {
        case .forgotten:
            pendingRemovalRetry = nil
            pendingMultilinePaste = nil
            clearPendingClipboardCopy()
            cancelPendingDeliveries()
            stopConnectionObserver()
            hostView.unbindRenderSource()
        case .removalFailed(let hostExitConfirmed):
            pendingRemovalRetry = MobileTerminalRemovalRetryState(hostExitConfirmed: hostExitConfirmed)
        case .denied, .terminationUnconfirmed, .targetChanged:
            break
        }
        return outcome
    }

    @discardableResult
    public func requestControl() async -> TerminalControlRequestResult { await core.requestControl() }

    /// Immediately revokes host rendering and pending local state during account logout (§13.9.1).
    public func revokeForLogout() {
        stopConnectionObserver()
        pendingConfigTask?.cancel()
        pendingConfigTask = nil
        cancelPendingDeliveries()
        pendingMultilinePaste = nil
        clearPendingClipboardCopy()
        pendingPresentationEvent = nil
        hostView.unbindRenderSource()
    }

    // MARK: - Font Scaling & Configuration Commit

    public func adjustFontSize(by delta: CGFloat) {
        guard delta.isFinite, delta != 0 else { return }
        let current = effectiveFontSize
        let next = MobileTerminalAppearancePolicy.clampDisplayFontSize(current + delta)
        if abs(next - current) >= 0.25 {
            temporaryFontSizeOffset = MobileTerminalAppearancePolicy.quantizeHalfPoint(next - currentBaselineDisplayFontSize)
        }
        fontHUDRevision &+= 1
        if (delta > 0 && next >= MobileTerminalAppearancePolicy.maxDisplayFontSize)
            || (delta < 0 && next <= MobileTerminalAppearancePolicy.minDisplayFontSize) {
            fontBoundaryHitCount &+= 1
        }
        syncPresentationAndEngineConfiguration(emitHUDIfFontChanged: false)
    }

    public func resetFontSize() {
        temporaryFontSizeOffset = 0
        if isManualViewportScaleActive { hostView.resetViewportZoom() }
        fontHUDRevision &+= 1
        syncPresentationAndEngineConfiguration(emitHUDIfFontChanged: false)
    }

    public func resetViewportZoom() {
        hostView.resetViewportZoom()
    }

    public func shouldAllowOuterHorizontalPaging(translationX: CGFloat, velocityX: CGFloat) -> Bool {
        hostView.shouldAllowOuterHorizontalPaging(
            translationX: Double(translationX),
            velocityX: Double(velocityX)
        )
    }

    /// Synchronizes presentation/policy to `hostView` and awaits Core's configuration commit (§13.4).
    @discardableResult
    public func applyCurrentConfiguration() async -> TerminalConfigurationResult {
        guard let config = bridge.preparePresentationAndConfiguration(
            emitHUDIfFontChanged: false, forceEngineConfig: true
        ) else {
            return .unchanged
        }
        return await core.applyConfiguration(config)
    }

    /// Enforces that `checkpointing` and any restored checkpoint match the actual connection
    /// target's hosting and node identity (P2-00 §13.9.1). Any mismatch fails closed to `nil`.
    private static func validatedCheckpointContext(
        _ checkpointing: TerminalCheckpointContext?,
        targetHosting: TerminalHosting,
        resolvedHosting: TerminalHosting,
        restoring read: AirTTYCheckpointRead?,
        restorationMode: TerminalRestorationMode
    ) -> TerminalCheckpointContext? {
        guard let checkpointing, targetHosting == resolvedHosting else { return nil }
        switch targetHosting {
        case .peerDaemon(let nodeID):
            guard checkpointing.hostNodeID == nodeID else { return nil }
            if let read {
                guard let checkpoint = read.checkpoint,
                      checkpoint.accountID == checkpointing.accountID,
                      checkpoint.hostNodeID == nodeID else {
                    return nil
                }
                if restorationMode != .historyOnly {
                    guard let ptyID = checkpoint.ptySessionID?.trimmingCharacters(in: .whitespacesAndNewlines),
                          !ptyID.isEmpty else {
                        return nil
                    }
                }
            }
            return checkpointing
        case .inProcess:
            if let read {
                guard let checkpoint = read.checkpoint,
                      checkpoint.accountID == checkpointing.accountID,
                      checkpoint.hostNodeID == checkpointing.hostNodeID else {
                    return nil
                }
                if restorationMode != .historyOnly, checkpoint.ptySessionID != nil {
                    return nil
                }
            }
            return checkpointing
        case .localDaemon, .unknown:
            return nil
        }
    }
}

private final class CallbackBox: @unchecked Sendable {
    @MainActor weak var owner: MobileTerminalSessionController?
}
