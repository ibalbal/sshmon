import AppKit
import Foundation
import Observation
import SSHMonCore
import SSHMonSSHMac
import SwiftTerm

/// Thin macOS platform shell wrapping `TerminalSessionCore`, `SSHShellView`, and `MacTerminalSurfaceView`.
///
/// Single-owner invariants (`P2-00` §3, §5.2.1, §13.8, §13.9; `P2-05C.plan.md` §2.2):
/// - `TerminalSessionCore` owns transport I/O, parser, buffer, plugins, control arbitration, and checkpoints.
/// - `SSHShellView` + `MacTerminalSurfaceView` own AppKit input, IME, anchored selection, and Metal presentation.
/// - Zero live `Terminal`, zero `terminal.feed`, zero associated-object hacks, zero Metal toggle.
@MainActor
@Observable
final class SSHTerminalSession: Identifiable, MacTerminalBroadcastBarrierOwning {
    /// The pane's identity, which is also its archive identity: the Core and its
    /// checkpoint carry the same UUID. An archived pane can reopen in a different tab.
    let id: TerminalPaneID
    let instanceNumber: Int
    var splitPaneSlot: Int = 0
    let server: ServerDefinition
    let isDemo: Bool
    let isSharedGuestSession: Bool
    var onTerminateSharedGuest: (@MainActor () -> Void)?
    @ObservationIgnored var canTerminateSharedGuest: (@MainActor () -> Bool)?
    let appearanceStore: TerminalAppearanceStore
    let terminal: SSHShellView
    let surfaceView: MacTerminalSurfaceView
    let canvasState: CanvasViewState
    let dimensionsState = ViewportDimensionsState()
    /// Shared terminal-host state: paste, copy, toast, OSC 52, sticky banner, and input preferences.
    let host: MacTerminalHostBinding
    /// SSH reconnect and port-forward state. This session is the only owner.
    let linkChrome = LinkChrome()
    let tabState = TerminalTabState()

    var directoryAttachment: TerminalOpenTab.Attachment?
    var attachmentTrigger: MacAttachmentTrigger = .selection
    private(set) var core: TerminalSessionCore?
    var sessionSnapshot: AirTTYSessionSnapshot?
    var connectionError: AirTTYConnError?
    var streamDenial: AirTTYConnError?
    var lastControlClaimError: String?
    var lastLifecycleNotice: LifecycleNotice?
    var checkpointPolicyNote: String?

    var isPinned = true
    var shellIntegrationAutoInject: Bool
    var persistentSessionMode: TerminalPersistentSessionMode
    var colorTheme: TerminalColorTheme
    var startupSettledAttachmentIdentity: TerminalAttachmentIdentity?

    @ObservationIgnored let connectionService: (any ConnectionService)?
    @ObservationIgnored let checkpoints: TerminalCheckpointStore
    @ObservationIgnored let checkpointingProvider: @MainActor () -> TerminalCheckpointContext?
    @ObservationIgnored let hostingResolverProvider: @MainActor () -> any TerminalHostingResolver
    @ObservationIgnored let closeConfirmation: MacTerminalCloseConfirmation
    @ObservationIgnored var originalBinding: AirTTYMacEditorBinding?
    @ObservationIgnored let storedJumpHost: SSHJumpChannel?
    @ObservationIgnored let useSavedCredentialsProvider: () -> Bool
    @ObservationIgnored let ensureMeshDaemonReadyProvider: () async -> Bool
    @ObservationIgnored var _splitContainer: TerminalSplitContainer<SSHTerminalSession>?
    @ObservationIgnored weak var owningSplitContainer: TerminalSplitContainer<SSHTerminalSession>?
    @ObservationIgnored var broadcastPasteBarrier: TerminalBroadcastPasteBarrier?

    @ObservationIgnored var focusOnNextConnection = false
    @ObservationIgnored var queuedCommandAfterConnect: QueuedShellCommand?
    @ObservationIgnored var queuedInitialDirectory: String?
    @ObservationIgnored var lastSettledSemanticBlockID: UInt64 = 0
    @ObservationIgnored var pendingSemanticBaselineTask: Task<UInt64, Never>?
    @ObservationIgnored var hasInjectedShellIntegration = false
    @ObservationIgnored var lastObservedBellCount: UInt64 = 0
    @ObservationIgnored var lastObservedSemanticRevision: UInt64 = 0
    @ObservationIgnored var lastObservedRouteKind: AirTTYRouteKind?
    @ObservationIgnored var lastDeliveredQuotaHint: TerminalQuotaHint?
    @ObservationIgnored var coreGeneration: UInt64 = 0
    @ObservationIgnored var stateProjectionCount: UInt64 = 0
    @ObservationIgnored var bellTask: Task<Void, Never>?
    @ObservationIgnored var bellToken = UUID()
    @ObservationIgnored private var preferencesObservation: NotificationObserverToken?
    @ObservationIgnored private var accessibilityObservation: NotificationObserverToken?
    @ObservationIgnored var lastExplicitIsDarkAppearance: Bool?
    @ObservationIgnored var fallbackOwnedSFTPSession: SSHSFTPSession?

    @ObservationIgnored var isPresented = false {
        didSet {
            if isPresented {
                if hasUnreadOutput { hasUnreadOutput = false }
                if hasCompletedUnreadTask { hasCompletedUnreadTask = false }
            }
            _splitContainer?.setPresented(isPresented)
        }
    }
    @ObservationIgnored var didConnect: (() -> Void)?
    @ObservationIgnored var onRemoteDirectoryChanged: ((String) -> Void)?
    @ObservationIgnored var onHeuristicDirectoryChanged: ((String) -> Void)?
    @ObservationIgnored var shouldLiveSyncDirectory: (() -> Bool)?
    @ObservationIgnored var onTabShortcut: ((TabShortcutAction) -> Void)?
    @ObservationIgnored var onCommandFinished: (@MainActor (TerminalCommandCompletion) -> Void)?
    #if DEBUG
    @ObservationIgnored var debugBeforeCommandFinishedHandoff: (@MainActor (TerminalCommandCompletion) async -> Void)?
    @ObservationIgnored var debugAfterCommandFinishedHandoff: (@MainActor (TerminalCommandCompletion) -> Void)?
    #endif
    @ObservationIgnored var onOutputChunk: (@MainActor (String) -> Void)?
    @ObservationIgnored var onLayoutChanged: (@MainActor () -> Void)?
    @ObservationIgnored var sftpSessionProvider: (() -> SSHSFTPSession?)?
    @ObservationIgnored var ephemeralPortForwarder: ((Int, URL) async throws -> Int)?
    @ObservationIgnored var existingBoundLocalPortProvider: ((Int) -> Int?)?
    @ObservationIgnored var onConnectionPhaseChange: (() -> Void)?
    @ObservationIgnored var onCleanupEphemeralPortForwards: (() -> Void)?
    @ObservationIgnored var crossServerSessionFactory: ((ServerDefinition, Int, TerminalPaneID?, Bool) -> SSHTerminalSession?)?
    @ObservationIgnored var onTerminalNotification: ((TerminalNotificationPayload) -> Void)?
    @ObservationIgnored var onActivityStateChanged: (() -> Void)?
    @ObservationIgnored var onOpenCommandPalette: (() -> Void)? {
        didSet {
            host.onOpenCommandPalette = onOpenCommandPalette
            _splitContainer?.companions.forEach { $0.onOpenCommandPalette = onOpenCommandPalette }
        }
    }
    @ObservationIgnored var onOpenTabInCurrentDirectory: (() -> Void)? {
        didSet {
            guard owningSplitContainer == nil else { return }
            host.onNewTabInDirectory = onOpenTabInCurrentDirectory == nil
                ? nil
                : { [weak self] in self?.onOpenTabInCurrentDirectory?() }
        }
    }
    @ObservationIgnored var onOpenSFTP: (() -> Void)? {
        didSet {
            host.onOpenSFTP = onOpenSFTP
            _splitContainer?.companions.forEach { $0.onOpenSFTP = onOpenSFTP }
        }
    }

    /// `tabID` names the tab this session opens as. A companion joins another tab
    /// (`wireCompanionSplitSession`) and drops its own.
    init(
        id: TerminalPaneID = TerminalPaneID(),
        tabID: TerminalTabID = TerminalTabID(),
        instanceNumber: Int = 1,
        server: ServerDefinition,
        isDemo: Bool,
        jumpHost: SSHJumpChannel? = nil,
        useSavedCredentials: @escaping () -> Bool = { true },
        connectionService: (any ConnectionService)? = nil,
        ensureMeshDaemonReady: @escaping () async -> Bool = { true },
        appearanceStore: TerminalAppearanceStore,
        checkpoints: TerminalCheckpointStore? = nil,
        checkpointingProvider: (@MainActor () -> TerminalCheckpointContext?)? = nil,
        hostingResolverProvider: (@MainActor () -> any TerminalHostingResolver)? = nil,
        closeConfirmation: MacTerminalCloseConfirmation = MacTerminalCloseConfirmation(),
        isSharedGuestSession: Bool = false
    ) {
        self.id = id
        self.instanceNumber = max(1, instanceNumber)
        self.server = server
        self.isDemo = isDemo
        self.isSharedGuestSession = isSharedGuestSession
        if !isDemo && !server.isPeerSelfHost && server.id != WorkbenchNodeItem.localMacNodeID {
            self.originalBinding = AirTTYConnectionPresentation.shared.bindingRegistry.map {
                AirTTYMacEditorBinding(.server(server.id), in: $0)
            }
        }
        self.storedJumpHost = jumpHost
        self.useSavedCredentialsProvider = useSavedCredentials
        self.connectionService = connectionService
        self.ensureMeshDaemonReadyProvider = ensureMeshDaemonReady
        self.appearanceStore = appearanceStore
        self.checkpoints = checkpoints ?? Self.makeFallbackCheckpointStore(isDemo: isDemo)
        if isSharedGuestSession {
            self.checkpointingProvider = { nil }
        } else {
            self.checkpointingProvider = checkpointingProvider ?? { nil }
        }
        self.closeConfirmation = closeConfirmation
        self.hostingResolverProvider = hostingResolverProvider ?? {
            if isDemo { return DemoTerminalHostingResolver() }
            return MacTerminalHostingResolver(
                isDirectDaemon: true,
                expectedPeerNodeID: server.isPeerSelfHost ? server.peerNodeID : nil,
                isLocalTarget: server.id == WorkbenchNodeItem.localMacNodeID
            )
        }

        let initialShellHook = isDemo ? false : SSHTerminalAppearance.preferredShellIntegrationAutoInject(defaults: appearanceStore.defaults)
        let storedPersistentMode = isDemo ? TerminalPersistentSessionMode.off : TerminalShellIntegration.preferredPersistentSessionMode(for: server.id, defaults: appearanceStore.defaults)
        let serverPersistentMode: TerminalPersistentSessionMode = switch server.persistentSessionMode {
        case .none: .off
        case .tmux: .tmux
        case .zellij: .zellij
        case .auto: .auto
        }
        let initialPersistentMode = storedPersistentMode != .off ? storedPersistentMode : (isDemo ? .off : serverPersistentMode)

        let initialVisualBell = appearanceStore.visualBell
        let initialOSC52Policy = appearanceStore.osc52Policy
        let initialIsDark = AppAppearanceStore.shared.resolvedIsDark()
        let initialTheme = SSHTerminalAppearance.resolvedTheme(from: appearanceStore, isDark: initialIsDark)

        self.shellIntegrationAutoInject = initialShellHook
        self.persistentSessionMode = initialPersistentMode
        self.colorTheme = initialTheme
        self.host = MacTerminalHostBinding(
            appearanceStore: appearanceStore,
            persistsPreferences: !isDemo,
            isDemo: isDemo
        )
        self.canvasState = CanvasViewState(hasStarted: false, colorTheme: initialTheme)
        self.tabState.status = .idle

        let initialFrame = NSRect(x: 0, y: 0, width: 680, height: 350)
        self.surfaceView = MacTerminalSurfaceView(frame: initialFrame)
        self.terminal = SSHShellView(frame: initialFrame)
        self.terminal.osc52Policy = initialOSC52Policy
        self.terminal.visualBellEnabled = initialVisualBell
        self.terminal.broadcastBarrierOwner = self
        self.terminal.isCanvasInteractiveProvider = { [weak self] in self?.isCanvasInteractive ?? false }
        self.canvasState.onHasStartedChanged = { [weak self] _ in
            guard let self, !self.isCanvasInteractive else { return }
            self.terminal.resignFocusIfNonInteractive()
        }
        self.tabState.onStatusChanged = { [weak self] newValue in
            guard let self else { return }
            TerminalActivityAssertion.shared.setActive(
                self.id,
                active: !self.isDemo && (newValue == .connecting || newValue == .daemonRestarting || newValue == .connected)
            )
            if !self.isCanvasInteractive {
                self.terminal.resignFocusIfNonInteractive()
            }
        }
        self.terminal.attachSurfaceHost(surfaceView)
        MacTerminalConfigurationSync.apply(
            to: terminal,
            store: appearanceStore,
            temporaryFontSizeDelta: 0,
            isDarkAppearance: initialIsDark,
            forceLayout: true
        )

        self.preferencesObservation = NotificationObserverToken(name: Self.preferencesDidChangeNotification) { [weak self] notification in
            let senderID = (notification.object as? SSHTerminalSession).map(ObjectIdentifier.init)
            Task { @MainActor [weak self] in
                guard let self, let senderID, ObjectIdentifier(self) != senderID, !self.isDemo else { return }
                self.syncPlatformPreferences()
            }
        }
        self.accessibilityObservation = NotificationObserverToken(
            center: NSWorkspace.shared.notificationCenter,
            name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.syncAppearanceFromStore()
            }
        }

        observeAppearanceStore()
        installHostBindings()
        configureSSHOnlyCallbacks()
        terminal.setAccessibilityLabel("\(cleanLabel(server.displayName)) 交互终端")
        refreshDimensions()
        _splitContainer = TerminalSplitContainer(id: tabID, primarySession: self)
    }

    func installCore(_ nextCore: TerminalSessionCore?) {
        core = nextCore
    }

    private static func makeFallbackCheckpointStore(isDemo: Bool) -> TerminalCheckpointStore {
        let base = isDemo
            ? FileManager.default.temporaryDirectory.appendingPathComponent("airtty-demo-checkpoints", isDirectory: true)
            : FileManager.default.temporaryDirectory.appendingPathComponent("airtty-ephemeral-checkpoints", isDirectory: true)
        return TerminalCheckpointStore(directory: base)
    }

    deinit {
        let sessionID = id
        Task { @MainActor in TerminalActivityAssertion.shared.setActive(sessionID, active: false) }
    }
}
