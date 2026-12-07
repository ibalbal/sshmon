import AppKit
import Foundation
import Observation
import SwiftTerm
import SSHMonCore
import SSHMonSSHMac

/// Owns one interactive shell session, coordinating `SSHShellView`, `TerminalTabState`,
/// `TerminalActivityStateMachine`, `TerminalTitleResolver`, `TerminalDirectoryTracker`, and `TerminalConnectionDriver`.
@MainActor
@Observable
final class SSHTerminalSession: Identifiable, @preconcurrency LocalProcessTerminalViewDelegate {
    enum DirectUpgradePhase: Equatable, Sendable {
        case idle
        case upgrading
        case succeeded(rttMillis: Int?)
        case fallback(String)
    }

    enum LinkDisplayKind: Equatable, Sendable {
        case meshDirect
        case meshRelay
        case jumpSSH
        case directSSH
    }

    let id: UUID
    let instanceNumber: Int
    var splitPaneSlot: Int = 0
    let server: ServerDefinition
    let isDemo: Bool
    let terminal: SSHShellView
    let canvasState: CanvasViewState
    let dimensionsState = ViewportDimensionsState()
    let overlayState = ViewportOverlayState()
    let tabState = TerminalTabState()

    var fontSize: CGFloat
    var hasStarted = false {
        didSet {
            if canvasState.hasStarted != hasStarted {
                canvasState.hasStarted = hasStarted
            }
            if hasStarted != oldValue {
                publishResolvedActivityState()
            }
        }
    }
    var inputFocused = false
    var isPinned = true
    var optionAsMeta = false
    var confirmMultilinePaste = true
    var copyOnSelect = true
    var osc52Policy: TerminalOSC52Policy = .allow
    var fontLigaturesEnabled: Bool
    var scrollbackLimit: Int
    var visualBellEnabled: Bool
    var shellIntegrationAutoInject: Bool
    var persistentSessionMode: TerminalPersistentSessionMode
    var allowMouseReporting = true
    var allowRightClickMouseReporting = false
    var autoReconnectEnabled = true
    var antiIdleEnabled = false
    var colorTheme: TerminalColorTheme {
        didSet {
            if canvasState.colorTheme != colorTheme {
                canvasState.colorTheme = colorTheme
            }
        }
    }
    var metalRendererEnabled: Bool {
        didSet {
            if canvasState.metalRendererEnabled != metalRendererEnabled {
                canvasState.metalRendererEnabled = metalRendererEnabled
            }
        }
    }
    var fontFamily: String

    @ObservationIgnored let connectionDriver: TerminalConnectionDriver
    @ObservationIgnored let presenter: AuthenticationPresenter
    @ObservationIgnored let storedJumpHost: SSHJumpChannel?
    @ObservationIgnored let useSavedCredentialsProvider: () -> Bool
    @ObservationIgnored let netdURLProvider: () -> URL?
    @ObservationIgnored let meshControlSocketProvider: () -> String?
    @ObservationIgnored let ensureMeshDaemonReadyProvider: () async -> Bool
    @ObservationIgnored let selfMeshNodeIDProvider: () -> String?
    @ObservationIgnored var _splitContainer: TerminalSplitContainer?
    @ObservationIgnored weak var owningSplitContainer: TerminalSplitContainer?
    @ObservationIgnored let directoryTracker = TerminalDirectoryTracker()
    @ObservationIgnored var activityMachine = TerminalActivityStateMachine()
    @ObservationIgnored var lastScreenProbeAt: ContinuousClock.Instant?

    @ObservationIgnored var streamQuietTask: Task<Void, Never>?
    @ObservationIgnored var streamQuietToken = UUID()
    @ObservationIgnored var busyTitleLeaseTask: Task<Void, Never>?
    @ObservationIgnored var busyTitleLeaseToken = UUID()
    @ObservationIgnored var progressTimeoutTask: Task<Void, Never>?
    @ObservationIgnored var progressTimeoutToken = UUID()
    @ObservationIgnored var bellTask: Task<Void, Never>?
    @ObservationIgnored var bellToken = UUID()
    @ObservationIgnored var copiedBannerTask: Task<Void, Never>?
    @ObservationIgnored var copiedBannerToken = UUID()
    @ObservationIgnored var statusToastTask: Task<Void, Never>?
    @ObservationIgnored var statusToastToken = UUID()
    @ObservationIgnored var directUpgradeTask: Task<Void, Never>?
    @ObservationIgnored var directUpgradeToken = UUID()
    @ObservationIgnored var autoReconnectTask: Task<Void, Never>?
    @ObservationIgnored var autoReconnectToken = UUID()
    @ObservationIgnored var antiIdleTask: Task<Void, Never>?
    @ObservationIgnored var antiIdleToken = UUID()
    @ObservationIgnored var userInitiatedStop = false
    @ObservationIgnored var lastConnectedDirectory: String?
    @ObservationIgnored var queuedCommandAfterConnect: (command: String, execute: Bool)?
    @ObservationIgnored private var preferencesObservation: NotificationObserverToken?
    @ObservationIgnored var previewShown = false
    @ObservationIgnored var hasInjectedShellIntegration = false
    @ObservationIgnored var hasReceivedNativeOSC133 = false
    @ObservationIgnored var metalDeviceAvailableOverrideForTesting: Bool?
    @ObservationIgnored var isAppActiveOverrideForTesting: Bool?
    @ObservationIgnored var onRequestUserAttentionForTesting: ((NSApplication.RequestUserAttentionType) -> Void)?
    @ObservationIgnored var fallbackOwnedSFTPSession: SSHSFTPSession?

    @ObservationIgnored var isPresented = false {
        didSet {
            if isPresented {
                if hasUnreadOutput { hasUnreadOutput = false }
                if hasCompletedUnreadTask { hasCompletedUnreadTask = false }
                if !isDemo && status == .connected && latencyMilliseconds == nil {
                    startLatencyMonitoring()
                }
            }
            _splitContainer?.setPresented(isPresented)
        }
    }
    @ObservationIgnored var didConnect: (() -> Void)?
    @ObservationIgnored var onRemoteDirectoryChanged: ((String) -> Void)?
    @ObservationIgnored var onHeuristicDirectoryChanged: ((String) -> Void)?
    @ObservationIgnored var shouldLiveSyncDirectory: (() -> Bool)?
    @ObservationIgnored var onTabShortcut: ((TabShortcutAction) -> Void)?
    @ObservationIgnored var sftpSessionProvider: (() -> SSHSFTPSession?)?
    @ObservationIgnored var ephemeralPortForwarder: ((Int, URL) async throws -> Int)?
    @ObservationIgnored var existingBoundLocalPortProvider: ((Int) -> Int?)?
    @ObservationIgnored var onCleanupEphemeralPortForwards: (() -> Void)?
    @ObservationIgnored var crossServerSessionFactory: ((ServerDefinition, Int) -> SSHTerminalSession?)?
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
    @ObservationIgnored var onPerformDirectUpgrade: (() async -> (isDirect: Bool, rttMillis: Int?, fallbackReason: String?))? {
        didSet {
            syncDirectUpgradeTerminalCallbacks()
            _splitContainer?.companions.forEach {
                if $0.server.id == server.id { $0.onPerformDirectUpgrade = onPerformDirectUpgrade }
            }
        }
    }
    @ObservationIgnored var onUpgradePeerDirect: (() -> Void)? {
        didSet {
            syncDirectUpgradeTerminalCallbacks()
            _splitContainer?.companions.forEach {
                if $0.server.id == server.id { $0.onUpgradePeerDirect = onUpgradePeerDirect }
            }
        }
    }

    init(
        id: UUID = UUID(),
        instanceNumber: Int = 1,
        server: ServerDefinition,
        isDemo: Bool,
        presenter: AuthenticationPresenter,
        jumpHost: SSHJumpChannel? = nil,
        useSavedCredentials: @escaping () -> Bool = { true },
        netdURLProvider: @escaping () -> URL? = { SSHAppSupport.netdURL() },
        meshControlSocketProvider: @escaping () -> String? = { nil },
        ensureMeshDaemonReady: @escaping () async -> Bool = { true },
        selfMeshNodeIDProvider: @escaping () -> String? = { nil }
    ) {
        self.id = id
        self.instanceNumber = max(1, instanceNumber)
        self.server = server
        self.isDemo = isDemo
        self.presenter = presenter
        self.storedJumpHost = jumpHost
        self.useSavedCredentialsProvider = useSavedCredentials
        self.netdURLProvider = netdURLProvider
        self.meshControlSocketProvider = meshControlSocketProvider
        self.ensureMeshDaemonReadyProvider = ensureMeshDaemonReady
        self.selfMeshNodeIDProvider = selfMeshNodeIDProvider
        self.connectionDriver = TerminalConnectionDriver(
            server: server,
            jumpHost: jumpHost,
            presenter: presenter,
            useSavedCredentials: useSavedCredentials,
            netdURLProvider: netdURLProvider,
            meshControlSocketProvider: meshControlSocketProvider,
            ensureMeshDaemonReady: ensureMeshDaemonReady,
            selfMeshNodeIDProvider: selfMeshNodeIDProvider
        )
        let initialFontSize = isDemo ? SSHTerminalAppearance.defaultFontSize : SSHTerminalAppearance.preferredFontSize()
        let initialOptionAsMeta = isDemo ? false : SSHTerminalAppearance.preferredOptionAsMeta()
        let initialConfirmPaste = isDemo ? true : SSHTerminalAppearance.preferredConfirmMultilinePaste()
        let initialCopyOnSelect = isDemo ? true : SSHTerminalAppearance.preferredCopyOnSelect()
        let initialOSC52Policy = isDemo ? TerminalOSC52Policy.allow : SSHTerminalAppearance.preferredOSC52Policy()
        let initialLigatures = isDemo ? true : SSHTerminalAppearance.preferredFontLigaturesEnabled()
        let initialScrollback = isDemo ? SSHTerminalAppearance.defaultScrollbackLimit : SSHTerminalAppearance.preferredScrollbackLimit()
        let initialVisualBell = isDemo ? true : SSHTerminalAppearance.preferredVisualBellEnabled()
        let initialShellHook = isDemo ? false : SSHTerminalAppearance.preferredShellIntegrationAutoInject()
        let storedPersistentMode = isDemo ? TerminalPersistentSessionMode.off : TerminalShellIntegration.preferredPersistentSessionMode(for: server.id)
        let serverPersistentMode: TerminalPersistentSessionMode = switch server.persistentSessionMode {
        case .none: .off
        case .tmux: .tmux
        case .zellij: .zellij
        case .auto: .auto
        }
        let initialPersistentMode = storedPersistentMode != .off ? storedPersistentMode : (isDemo ? .off : serverPersistentMode)
        let initialAllowMouseReporting = isDemo ? true : SSHTerminalAppearance.preferredAllowMouseReporting()
        let initialRightClickMouseReporting = isDemo ? false : SSHTerminalAppearance.preferredRightClickMouseReporting()
        let initialAutoReconnect = isDemo ? false : SSHTerminalAppearance.preferredAutoReconnect()
        let initialAntiIdle = isDemo ? false : SSHTerminalAppearance.preferredAntiIdleEnabled()
        let initialTheme = isDemo ? .adaptive : SSHTerminalAppearance.preferredTheme()
        let initialMetal = isDemo ? false : Self.preferredMetalRendererEnabled()
        let initialFontFamily = isDemo ? SSHTerminalAppearance.autoFontID : SSHTerminalAppearance.preferredFontFamily()

        fontSize = initialFontSize
        optionAsMeta = initialOptionAsMeta
        confirmMultilinePaste = initialConfirmPaste
        copyOnSelect = initialCopyOnSelect
        osc52Policy = initialOSC52Policy
        fontLigaturesEnabled = initialLigatures
        scrollbackLimit = initialScrollback
        visualBellEnabled = initialVisualBell
        shellIntegrationAutoInject = initialShellHook
        persistentSessionMode = initialPersistentMode
        allowMouseReporting = initialAllowMouseReporting
        allowRightClickMouseReporting = initialRightClickMouseReporting
        autoReconnectEnabled = initialAutoReconnect
        antiIdleEnabled = initialAntiIdle
        colorTheme = initialTheme
        metalRendererEnabled = initialMetal
        canvasState = CanvasViewState(hasStarted: false, colorTheme: initialTheme, metalRendererEnabled: initialMetal)
        fontFamily = initialFontFamily
        tabState.status = .idle
        if isDemo, server.peerNodeID != nil {
            tabState.meshLinkType = .direct
            tabState.latencyMilliseconds = server.isPeerSelfHost ? 5 : 12
        }
        terminal = SSHShellView(frame: NSRect(x: 0, y: 0, width: 680, height: 350))
        terminal.processDelegate = self
        terminal.acceptsShellInput = false
        terminal.optionAsMetaKey = initialOptionAsMeta
        terminal.confirmMultilinePasteEnabled = initialConfirmPaste
        terminal.copyOnSelectEnabled = initialCopyOnSelect
        terminal.osc52Policy = initialOSC52Policy
        terminal.visualBellEnabled = initialVisualBell
        terminal.allowMouseReporting = initialAllowMouseReporting
        terminal.allowRightClickMouseReporting = initialRightClickMouseReporting
        terminal.metalRendererEnabled = initialMetal
        SSHTerminalAppearance.apply(
            to: terminal,
            fontSize: initialFontSize,
            fontFamily: initialFontFamily,
            fontLigatures: initialLigatures,
            scrollbackLimit: initialScrollback,
            theme: initialTheme,
            isDark: AppAppearanceStore.shared.resolvedIsDark(for: terminal)
        )
        terminal.appearanceChanged = { [weak self] in self?.refreshAppearance() }
        terminal.windowAttachmentChanged = { [weak self] attached in
            if attached { self?.applyMetalRendererPreference() }
        }
        terminal.windowKeyFocusChanged = { [weak self] focused in
            guard let self else { return }
            if self.inputFocused != focused { self.inputFocused = focused }
        }
        terminal.didBecomeFirstResponder = { [weak self] in
            guard let self else { return }
            self.splitContainer.focus(self.id, makeFirstResponder: false)
        }
        preferencesObservation = NotificationObserverToken(name: Self.preferencesDidChangeNotification) { [weak self] notification in
            let senderID = (notification.object as? SSHTerminalSession).map(ObjectIdentifier.init)
            Task { @MainActor [weak self] in
                guard let self, let senderID, ObjectIdentifier(self) != senderID, !self.isDemo else { return }
                self.syncSharedPreferences()
            }
        }
        configureTerminalCallbacks()
        terminal.getTerminal().setCursorStyle(.blinkBar)
        terminal.setAccessibilityLabel("\(cleanLabel(server.displayName)) 交互终端")
        refreshDimensions()
        _ = self.splitContainer
    }

    deinit {
        let sessionID = id
        Task { @MainActor in TerminalActivityAssertion.shared.setActive(sessionID, active: false) }
    }
}
