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
    let id: UUID
    let instanceNumber: Int
    var splitPaneSlot: Int = 0
    let server: ServerDefinition
    let isDemo: Bool
    let appearanceStore: TerminalAppearanceStore
    let terminal: SSHShellView
    let canvasState: CanvasViewState
    let dimensionsState = ViewportDimensionsState()
    let overlayState = ViewportOverlayState()
    let tabState = TerminalTabState()

    var sessionSnapshot: AirTTYSessionSnapshot?
    var connectionRoute: AirTTYRoute? { sessionSnapshot?.route }
    var connectionLifecycle: AirTTYSessionState? { sessionSnapshot?.state }
    var connectionError: AirTTYConnError?
    var queuedInputBytes = 0
    var streamDenial: AirTTYConnError?
    var lastInputNotice: AirTTYPTYInputEvent?
    var lastDiscardedInput: AirTTYPTYInputEvent?
    @ObservationIgnored var focusOnNextConnection = false

    var fontSize: CGFloat
    var temporaryFontSizeDelta: CGFloat = 0
    var lineHeightMultiplier: CGFloat
    var cursorStyle: TerminalCursorStyle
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
    @ObservationIgnored var originalBinding: AirTTYMacEditorBinding?
    @ObservationIgnored let storedJumpHost: SSHJumpChannel?
    @ObservationIgnored let useSavedCredentialsProvider: () -> Bool
    @ObservationIgnored let ensureMeshDaemonReadyProvider: () async -> Bool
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
    @ObservationIgnored var queuedCommandAfterConnect: QueuedShellCommand?
    @ObservationIgnored var pendingShellStartup: PendingShellStartup?
    @ObservationIgnored var shellPromptObservedInOutput: (() -> Void)?
    @ObservationIgnored private var preferencesObservation: NotificationObserverToken?
    @ObservationIgnored var lastAppliedStoreLineHeight: Double
    @ObservationIgnored var lastAppliedStoreCursorStyle: TerminalCursorStyle
    @ObservationIgnored var lastExplicitIsDarkAppearance: Bool?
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
    @ObservationIgnored var onConnectionPhaseChange: (() -> Void)?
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
    init(
        id: UUID = UUID(),
        instanceNumber: Int = 1,
        server: ServerDefinition,
        isDemo: Bool,
        jumpHost: SSHJumpChannel? = nil,
        useSavedCredentials: @escaping () -> Bool = { true },
        connectionService: (any ConnectionService)? = nil,
        ensureMeshDaemonReady: @escaping () async -> Bool = { true },
        appearanceStore: TerminalAppearanceStore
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
        self.ensureMeshDaemonReadyProvider = ensureMeshDaemonReady
        self.connectionDriver = TerminalConnectionDriver(service: connectionService)
        self.appearanceStore = appearanceStore

        let initialOptionAsMeta = isDemo ? false : SSHTerminalAppearance.preferredOptionAsMeta()
        let initialConfirmPaste = isDemo ? true : SSHTerminalAppearance.preferredConfirmMultilinePaste()
        let initialCopyOnSelect = isDemo ? true : SSHTerminalAppearance.preferredCopyOnSelect()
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
        let initialMetal = isDemo ? false : Self.preferredMetalRendererEnabled()

        let initialFontSize = SSHTerminalAppearance.effectiveFontSize(baseSize: appearanceStore.fontSize, delta: 0)
        let initialFontFamily = appearanceStore.fontFamily
        let initialLineHeight = appearanceStore.lineHeightMultiplier
        let initialLigatures = appearanceStore.ligaturesEnabled
        let initialScrollback = appearanceStore.scrollbackLines
        let initialVisualBell = appearanceStore.visualBell
        let initialOSC52Policy = appearanceStore.osc52Policy
        let initialCursorStyle = appearanceStore.cursorStyle
        let initialIsDark = AppAppearanceStore.shared.resolvedIsDark()
        let initialTheme = SSHTerminalAppearance.resolvedTheme(from: appearanceStore, isDark: initialIsDark)

        fontSize = initialFontSize
        lineHeightMultiplier = CGFloat(initialLineHeight)
        cursorStyle = initialCursorStyle
        lastAppliedStoreLineHeight = initialLineHeight
        lastAppliedStoreCursorStyle = initialCursorStyle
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
        colorTheme = initialTheme
        metalRendererEnabled = initialMetal
        canvasState = CanvasViewState(hasStarted: false, colorTheme: initialTheme, metalRendererEnabled: initialMetal)
        fontFamily = initialFontFamily
        tabState.status = .idle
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
            lineHeightMultiplier: CGFloat(initialLineHeight),
            fontLigatures: initialLigatures,
            scrollbackLimit: initialScrollback,
            cursorStyle: initialCursorStyle,
            theme: initialTheme,
            isDark: initialIsDark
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
                self.syncPlatformPreferences()
            }
        }
        observeAppearanceStore()
        configureTerminalCallbacks()
        terminal.setAccessibilityLabel("\(cleanLabel(server.displayName)) 交互终端")
        refreshDimensions()
        _ = self.splitContainer
    }

    deinit {
        let sessionID = id
        Task { @MainActor in TerminalActivityAssertion.shared.setActive(sessionID, active: false) }
    }
}
