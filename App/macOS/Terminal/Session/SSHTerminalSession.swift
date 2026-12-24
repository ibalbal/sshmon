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
    let appearanceStore: TerminalAppearanceStore
    let terminal: SSHShellView
    let surfaceView: MacTerminalSurfaceView
    let canvasState: CanvasViewState
    let dimensionsState = ViewportDimensionsState()
    let overlayState = ViewportOverlayState()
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

    var temporaryFontSizeDelta: CGFloat = 0
    var hasStarted = false
    var inputFocused = false
    var isPinned = true
    var optionAsMeta = false
    var confirmMultilinePaste = true
    var copyOnSelect = true
    var shellIntegrationAutoInject: Bool
    var persistentSessionMode: TerminalPersistentSessionMode
    var allowMouseReporting = true
    var allowRightClickMouseReporting = false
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
    @ObservationIgnored var bellTask: Task<Void, Never>?
    @ObservationIgnored var bellToken = UUID()
    @ObservationIgnored var copiedBannerTask: Task<Void, Never>?
    @ObservationIgnored var copiedBannerToken = UUID()
    @ObservationIgnored var statusToastTask: Task<Void, Never>?
    @ObservationIgnored var statusToastToken = UUID()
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
    @ObservationIgnored var onOutputChunk: (@MainActor (String) -> Void)?
    @ObservationIgnored var onLayoutChanged: (@MainActor () -> Void)?
    @ObservationIgnored var sftpSessionProvider: (() -> SSHSFTPSession?)?
    @ObservationIgnored var ephemeralPortForwarder: ((Int, URL) async throws -> Int)?
    @ObservationIgnored var existingBoundLocalPortProvider: ((Int) -> Int?)?
    @ObservationIgnored var onConnectionPhaseChange: (() -> Void)?
    @ObservationIgnored var onCleanupEphemeralPortForwards: (() -> Void)?
    @ObservationIgnored var crossServerSessionFactory: ((ServerDefinition, Int, TerminalPaneID?) -> SSHTerminalSession?)?
    @ObservationIgnored var onTerminalNotification: ((TerminalNotificationPayload) -> Void)?
    @ObservationIgnored var onActivityStateChanged: (() -> Void)?
    @ObservationIgnored var onOpenCommandPalette: (() -> Void)? {
        didSet {
            terminal.openCommandPaletteRequested = onOpenCommandPalette
            _splitContainer?.companions.forEach { $0.onOpenCommandPalette = onOpenCommandPalette }
        }
    }
    @ObservationIgnored var onOpenTabInCurrentDirectory: (() -> Void)? {
        didSet { terminal.newTabInCurrentDirectoryRequested = onOpenTabInCurrentDirectory }
    }
    @ObservationIgnored var onOpenSFTP: (() -> Void)? {
        didSet { terminal.openSFTPRequested = onOpenSFTP }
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
        closeConfirmation: MacTerminalCloseConfirmation = MacTerminalCloseConfirmation()
    ) {
        self.id = id
        self.instanceNumber = max(1, instanceNumber)
        self.server = server
        self.isDemo = isDemo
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
        self.checkpointingProvider = checkpointingProvider ?? { nil }
        self.closeConfirmation = closeConfirmation
        self.hostingResolverProvider = hostingResolverProvider ?? {
            if isDemo { return DemoTerminalHostingResolver() }
            return MacTerminalHostingResolver(
                isDirectDaemon: true,
                expectedPeerNodeID: server.isPeerSelfHost ? server.peerNodeID : nil,
                isLocalTarget: server.id == WorkbenchNodeItem.localMacNodeID
            )
        }

        let initialOptionAsMeta = isDemo ? false : SSHTerminalAppearance.preferredOptionAsMeta(defaults: appearanceStore.defaults)
        let initialConfirmPaste = isDemo ? true : SSHTerminalAppearance.preferredConfirmMultilinePaste(defaults: appearanceStore.defaults)
        let initialCopyOnSelect = isDemo ? true : SSHTerminalAppearance.preferredCopyOnSelect(defaults: appearanceStore.defaults)
        let initialShellHook = isDemo ? false : SSHTerminalAppearance.preferredShellIntegrationAutoInject(defaults: appearanceStore.defaults)
        let storedPersistentMode = isDemo ? TerminalPersistentSessionMode.off : TerminalShellIntegration.preferredPersistentSessionMode(for: server.id, defaults: appearanceStore.defaults)
        let serverPersistentMode: TerminalPersistentSessionMode = switch server.persistentSessionMode {
        case .none: .off
        case .tmux: .tmux
        case .zellij: .zellij
        case .auto: .auto
        }
        let initialPersistentMode = storedPersistentMode != .off ? storedPersistentMode : (isDemo ? .off : serverPersistentMode)
        let initialAllowMouseReporting = isDemo ? true : SSHTerminalAppearance.preferredAllowMouseReporting(defaults: appearanceStore.defaults)
        let initialRightClickMouseReporting = isDemo ? false : SSHTerminalAppearance.preferredRightClickMouseReporting(defaults: appearanceStore.defaults)

        let initialVisualBell = appearanceStore.visualBell
        let initialOSC52Policy = appearanceStore.osc52Policy
        let initialIsDark = AppAppearanceStore.shared.resolvedIsDark()
        let initialTheme = SSHTerminalAppearance.resolvedTheme(from: appearanceStore, isDark: initialIsDark)

        self.optionAsMeta = initialOptionAsMeta
        self.confirmMultilinePaste = initialConfirmPaste
        self.copyOnSelect = initialCopyOnSelect
        self.shellIntegrationAutoInject = initialShellHook
        self.persistentSessionMode = initialPersistentMode
        self.allowMouseReporting = initialAllowMouseReporting
        self.allowRightClickMouseReporting = initialRightClickMouseReporting
        self.colorTheme = initialTheme
        self.canvasState = CanvasViewState(hasStarted: false, colorTheme: initialTheme)
        self.tabState.status = .idle

        let initialFrame = NSRect(x: 0, y: 0, width: 680, height: 350)
        self.surfaceView = MacTerminalSurfaceView(frame: initialFrame)
        self.terminal = SSHShellView(frame: initialFrame)
        self.terminal.optionAsMetaKey = initialOptionAsMeta
        self.terminal.confirmMultilinePasteEnabled = initialConfirmPaste
        self.terminal.copyOnSelectEnabled = initialCopyOnSelect
        self.terminal.osc52Policy = initialOSC52Policy
        self.terminal.visualBellEnabled = initialVisualBell
        self.terminal.allowMouseReporting = initialAllowMouseReporting
        self.terminal.allowRightClickMouseReporting = initialRightClickMouseReporting
        self.terminal.broadcastBarrierOwner = self
        self.terminal.attachSurfaceHost(surfaceView)
        MacTerminalConfigurationSync.apply(
            to: terminal,
            store: appearanceStore,
            temporaryFontSizeDelta: 0,
            isDarkAppearance: initialIsDark,
            forceLayout: true
        )

        self.terminal.appearanceChanged = { [weak self] in self?.refreshAppearance() }
        self.terminal.windowKeyFocusChanged = { [weak self] focused in
            guard let self else { return }
            if self.inputFocused != focused { self.inputFocused = focused }
        }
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
        configureTerminalCallbacks()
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
