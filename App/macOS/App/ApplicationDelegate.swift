import AppKit
import CoreServices
import Network
import SSHMonCore
import SSHMonSSHMac
import SSHMonShared
import SwiftUI

@MainActor
final class ApplicationDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate, NSWindowDelegate, NSMenuItemValidation {
    static let mainMenuIdentifier = NSUserInterfaceItemIdentifier("com.sshmon.mainMenu")

    var model: AppModel?
    private var pendingHostURLs: [URL] = []
    private(set) var settingsWindow: NSWindow?
    let keyWindowProvider: @MainActor () -> NSWindow?

    override convenience init() {
        self.init(keyWindowProvider: { NSApp.keyWindow })
    }

    init(keyWindowProvider: @escaping @MainActor () -> NSWindow?) {
        self.keyWindowProvider = keyWindowProvider
        super.init()
    }

    var statusItem: NSStatusItem?
    var terminationPending = false
    private var terminationReplied = false
    private var sleeping = false
    private var pathAvailable: Bool?
    private let pathMonitor = NWPathMonitor()
    private var connectionEnvironmentEvents: AsyncStream<AirTTYEnvironmentEvent>.Continuation?
    private var connectionEnvironmentTask: Task<Void, Never>?
    var statusBarObservationActive = false
    var statusBarDebounceWorkItem: DispatchWorkItem?
    var statusBarStaleTimer: Timer?
    private var languageObserver: NSObjectProtocol?

    func configureForTesting(model: AppModel, observeStatusBar: Bool = false) {
        self.model = model
        installLanguageObserverIfNeeded()
        installMainMenu()
        if observeStatusBar {
            observeStatusBarUpdates()
        }
    }

    func installLanguageObserverIfNeeded() {
        guard languageObserver == nil else { return }
        languageObserver = NotificationCenter.default.addObserver(
            forName: AppLanguageStore.didChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.handleLanguageDidChange()
            }
        }
    }

    private func handleLanguageDidChange() {
        guard !terminationPending else { return }
        if NSApp.mainMenu?.identifier == Self.mainMenuIdentifier {
            installMainMenu()
        }
        refreshStatusItemIcon()
        if let menu = statusItem?.menu {
            rebuildMenu(menu)
        }
        for workspace in model?.workspaceWindows ?? [] {
            workspace.updateWindowTitle()
        }
    }

    func installPreferencesAppleEventHandler() {
        NSAppleEventManager.shared().setEventHandler(
            self,
            andSelector: #selector(handleShowPreferencesAppleEvent(_:withReplyEvent:)),
            forEventClass: AEEventClass(kCoreEventClass),
            andEventID: AEEventID(kAEShowPreferences)
        )
    }

    @objc func handleShowPreferencesAppleEvent(
        _ event: NSAppleEventDescriptor,
        withReplyEvent replyEvent: NSAppleEventDescriptor
    ) {
        guard model != nil else { return }
        openGlobalSettings()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // D4 Clean Reboot: always launch as a standard `.regular` macOS application (Dock + Cmd-Tab).
        NSApp.setActivationPolicy(.regular)
        _ = AirTTYDataRoot.process
        if AirTTYProcessKind.isXCTestHost {
            return
        }
        installPreferencesAppleEventHandler()
        installLanguageObserverIfNeeded()
        installMainMenu()
        DispatchQueue.main.async { [weak self] in
            guard let self, self.model != nil else { return }
            self.installPreferencesAppleEventHandler()
            if NSApp.mainMenu?.identifier != Self.mainMenuIdentifier {
                self.installMainMenu()
            }
        }
        var sharedDirectory: URL?
        if let index = CommandLine.arguments.firstIndex(of: "--shared-snapshot-directory"), index + 1 < CommandLine.arguments.count {
            sharedDirectory = URL(fileURLWithPath: CommandLine.arguments[index + 1], isDirectory: true)
        }
        let appModel: AppModel
        do {
            appModel = try makeAppModel(isDemo: SSHMonMacApp.demoMode, sharedDirectory: sharedDirectory)
        } catch {
            NSAlert(error: error).runModal()
            NSApp.terminate(nil)
            return
        }
        model = appModel
        if appModel.isDemo {
            appModel.seedDemoBotsIfNeeded()
        }
        if appModel.isDemo && CommandLine.arguments.contains("--management-preview") {
            SSHMonCLIRenderer.populateDemoIdentitiesAndChannels(on: appModel)
        }
        AppAppearanceStore.shared.apply()
        appModel.appearanceDidChange = { [weak self] appearance in
            self?.settingsWindow?.appearance = appearance.nativeAppearance
        }
        if !appModel.isDemo {
            #if SSHMON_MAS
            DispatchQueue.global(qos: .utility).async { SSHOrphanSweeper.sweep() }
            #else
            DispatchQueue.global(qos: .utility).async {
                SSHOrphanSweeper.sweep(
                    additionalStagingRoots: [URL(fileURLWithPath: "/tmp", isDirectory: true)]
                )
            }
            #endif
            LocalNetworkPermissionService.shared.triggerAuthorizationIfNeeded()
        }
        appModel.openSettings = { [weak self] in self?.openSettings() }
        appModel.standardWindowsDidChange = { [weak self] activate in
            self?.reconcileActivationPolicy(activateIfRegular: activate)
        }
        createStatusItem()
        observeStatusBarUpdates()
        appModel.showInitialPanels()
        if appModel.isDemo && CommandLine.arguments.contains("--terminal-preview") { appModel.showTerminalPreview() }
        for url in pendingHostURLs { openHostURL(url) }
        pendingHostURLs = []
        if CommandLine.arguments.contains("--settings") { openSettings() }
        if let connectionService = appModel.connectionService {
            let (events, continuation) = AsyncStream<AirTTYEnvironmentEvent>.makeStream()
            connectionEnvironmentEvents = continuation
            connectionEnvironmentTask = Task {
                for await event in events {
                    await connectionService.notifyEnvironment(event)
                }
            }
        }
        let center = NSWorkspace.shared.notificationCenter
        center.addObserver(self, selector: #selector(willSleep), name: NSWorkspace.willSleepNotification, object: nil)
        center.addObserver(self, selector: #selector(didWake), name: NSWorkspace.didWakeNotification, object: nil)
        pathMonitor.pathUpdateHandler = { [weak self] path in
            let available = path.status == .satisfied
            Task { @MainActor [weak self] in self?.networkChanged(available) }
        }
        pathMonitor.start(queue: DispatchQueue(label: "sshmon.network-path"))
        if let index = CommandLine.arguments.firstIndex(of: "--snapshot"), index + 1 < CommandLine.arguments.count {
            let output = URL(fileURLWithPath: CommandLine.arguments[index + 1])
            Task { @MainActor [weak self] in
                do {
                    try await Task.sleep(for: .milliseconds(800))
                    try await self?.model?.writeSelectedSnapshotAsync(to: output)
                } catch {
                    NSLog("AirTTY snapshot export failed: \(error.localizedDescription)")
                }
                NSApp.terminate(nil)
            }
        }
    }

    private func makeAppModel(isDemo: Bool, sharedDirectory: URL?) throws -> AppModel {
        guard !isDemo else { return AppModel(isDemo: true, sharedDirectory: sharedDirectory) }
        let root = AirTTYDataRoot.process
        #if SSHMON_MAS
        let stateDirectory = Self.inProcessStateDirectory()
        let runtime = try AirTTYInProcessRuntime.start(stateDirectory: stateDirectory)
        let daemon = MeshDaemonController(
            isDemo: false,
            dataRoot: root.paths,
            customStateDirectory: stateDirectory,
            inProcessClient: InProcessMeshIPCClient(meshCall: runtime.meshCall),
            defaults: root.defaults
        )
        let connectionService = runtime.connectionClient
        #else
        let daemon = MeshDaemonController(isDemo: false, dataRoot: root.paths, defaults: root.defaults)
        let transport = UnixSocketTransport(
            socketPath: daemon.controlSocketPath,
            stateDirectory: daemon.stateDirectory.path
        )
        let connectionService = ConnectionClient(transport: transport)
        #endif
        let model = AppModel(
            isDemo: false,
            sharedDirectory: sharedDirectory,
            dataRoot: root,
            customMeshController: daemon,
            connectionService: connectionService
        )
        AirTTYConnectionPresentation.shared.observe(
            connectionService,
            bindingRegistry: model.credentialBindingRegistry,
            passwordCommitter: model
        )
        daemon.startObservingDaemonLink { await connectionService.events.updates() }
        return model
    }

    #if SSHMON_MAS
    static func inProcessStateDirectory() -> URL {
        AirTTYDataRoot.process.paths.inProcessStateDirectory
    }
    #endif

    func applicationDidBecomeActive(_ notification: Notification) {
        guard model != nil else { return }
        AppLanguageStore.shared.refreshSystemLanguageIfNeeded()
        if NSApp.mainMenu?.identifier != Self.mainMenuIdentifier {
            installMainMenu()
        }
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        if model == nil {
            pendingHostURLs = Array((pendingHostURLs + urls).suffix(16))
            return
        }
        for url in urls.prefix(16) { openHostURL(url) }
    }

    private func openHostURL(_ url: URL) {
        guard let model else { return }
        if let share = MeshShareLinkParser.parse(url) {
            model.handleMeshShareLink(share)
            openSettings()
            return
        }
        guard let id = WidgetSnapshotContract.hostID(from: url), model.states[id] != nil else { return }
        // Showing a configured host never starts or changes a connection.
        model.workbenchRouter.ensureWindow(selecting: id, focus: true)
    }

    @objc private func willSleep() {
        sleeping = true
        connectionEnvironmentEvents?.yield(.sleep)
        model?.suspendAll()
    }

    @objc private func didWake() {
        sleeping = false
        connectionEnvironmentEvents?.yield(.wake)
        if pathAvailable != false { model?.resumeAll() }
    }

    private func networkChanged(_ available: Bool) {
        let previous = pathAvailable
        pathAvailable = available
        if previous != nil {
            connectionEnvironmentEvents?.yield(.networkChanged)
        }
        if previous != available {
            if !available {
                model?.suspendAll()
            } else if !sleeping, previous == false {
                model?.resumeAll()
            }
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if let model, model.workbenchWindows.contains(where: { $0.isOpenInDock }) {
            model.workbenchRouter.ensureWindow()
            return true
        }
        if let workspace = model?.workspaceWindows.last(where: { $0.window.isMiniaturized })
            ?? model?.workspaceWindows.last(where: { $0.window.isVisible }) {
            workspace.bringToFront()
            return true
        }
        if let settingsWindow, settingsWindow.isMiniaturized || settingsWindow.isVisible {
            if settingsWindow.isMiniaturized { settingsWindow.deminiaturize(nil) }
            settingsWindow.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return true
        }
        if let model {
            model.workbenchRouter.ensureWindow(selecting: model.selectedID, focus: true)
            return true
        }
        return false
    }

    func reconcileActivationPolicy(excluding closingWindow: NSWindow? = nil, activateIfRegular: Bool = false) {
        // D4 Clean Reboot: stay permanently `.regular` so Dock & Cmd-Tab access remain available
        // even after closing the main Workbench window to detach background sessions.
        if NSApp.activationPolicy() != .regular {
            NSApp.setActivationPolicy(.regular)
        }
        if activateIfRegular {
            NSApp.activate(ignoringOtherApps: true)
        }
    }

    func windowWillClose(_ notification: Notification) {
        let closing = notification.object as? NSWindow
        if closing === settingsWindow {
            model?.meshController.setSettingsVisible(false)
        }
        reconcileActivationPolicy(excluding: closing, activateIfRegular: false)
        DispatchQueue.main.async { [weak self] in
            self?.reconcileActivationPolicy(activateIfRegular: false)
        }
    }

    func windowDidMiniaturize(_ notification: Notification) {
        reconcileActivationPolicy(activateIfRegular: false)
    }

    func windowDidDeminiaturize(_ notification: Notification) {
        reconcileActivationPolicy(activateIfRegular: true)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let model else { return .terminateNow }
        if terminationPending { return .terminateLater }
        // Like Terminal and iTerm: quitting asks first when it ends local
        // sessions, i.e. when netd is the App's own child (⌥⌘Q says so itself).
        if !model.stopBackgroundDaemonOnNextShutdown,
           !Self.confirmQuitEnding(sessions: model.meshController.sessionsEndingOnQuit) {
            return .terminateCancel
        }
        terminationPending = true
        model.meshController.stopObservingDaemonLink()
        statusBarStaleTimer?.invalidate()
        statusBarStaleTimer = nil
        statusBarObservationActive = false
        statusBarDebounceWorkItem?.cancel()
        statusBarDebounceWorkItem = nil
        pathMonitor.cancel()
        connectionEnvironmentEvents?.finish()
        connectionEnvironmentEvents = nil
        connectionEnvironmentTask?.cancel()
        connectionEnvironmentTask = nil
        Task { [weak self] in
            await model.shutdown()
            self?.finishTermination()
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in self?.finishTermination() }
        return .terminateLater
    }

    private static func confirmQuitEnding(sessions: Int) -> Bool {
        guard sessions > 0 else { return true }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "退出将结束 \(sessions) 个本机会话"
        alert.informativeText = "这些会话运行在 AirTTY 中。允许 AirTTY 在后台运行后，退出 App 会话仍会保留。"
        alert.addButton(withTitle: "退出")
        alert.addButton(withTitle: "取消")
        return alert.runModal() == .alertFirstButtonReturn
    }

    private func finishTermination() {
        guard terminationPending, !terminationReplied else { return }
        terminationReplied = true
        NSApp.reply(toApplicationShouldTerminate: true)
    }

    func applicationWillTerminate(_ notification: Notification) {
    }

    @objc func openSettings() {
        guard let model else { return }
        model.restoreLastSettingsPaneIfNeeded()
        if model.settingsRoute == .connection, model.selectedID == nil {
            model.requestAddServerSheet()
        }
        let currentTitle = SettingsView.windowTitle(
            for: model.settingsRoute,
            globalPage: model.globalSettingsPage
        )
        if settingsWindow == nil {
            let availableHeight = NSScreen.main?.visibleFrame.height ?? 860
            let initialSize = NSSize(width: 860, height: min(680, max(580, availableHeight - 80)))
            let root = SettingsView(
                model: model,
                onWindowTitleChange: { [weak self] title in
                    guard let window = self?.settingsWindow, window.title != title else { return }
                    window.title = title
                }
            )
                .ignoresSafeArea(.container, edges: .top)
                .withAppLanguageEnvironment()
            let container = NSView(frame: NSRect(origin: .zero, size: initialSize))
            container.autoresizesSubviews = true
            container.autoresizingMask = [.width, .height]
            let hosting = NSHostingView(rootView: root)
            hosting.safeAreaRegions = []
            hosting.sizingOptions = []
            hosting.frame = container.bounds
            hosting.autoresizingMask = [.width, .height]
            container.addSubview(hosting)
            let controller = NSViewController()
            controller.view = container
            let window = NSWindow(
                contentRect: NSRect(origin: .zero, size: initialSize),
                styleMask: [.titled, .closable, .resizable, .fullSizeContentView],
                backing: .buffered,
                defer: false
            )
            window.contentViewController = controller
            window.title = currentTitle
            window.collectionBehavior.insert(.fullScreenNone)
            window.titlebarAppearsTransparent = true
            window.titleVisibility = .hidden
            window.titlebarSeparatorStyle = .none
            window.isMovableByWindowBackground = false
            window.standardWindowButton(.miniaturizeButton)?.isEnabled = false
            window.standardWindowButton(.zoomButton)?.isEnabled = false
            window.appearance = model.appAppearance.nativeAppearance
            window.setContentSize(initialSize)
            window.contentMinSize = NSSize(width: 780, height: 560)
            window.isReleasedWhenClosed = false
            window.delegate = self
            window.center()
            settingsWindow = window
        }
        if model.settingsRoute == .mesh {
            model.meshController.setSettingsVisible(true)
        }
        settingsWindow?.title = currentTitle
        settingsWindow?.standardWindowButton(.miniaturizeButton)?.isEnabled = false
        settingsWindow?.standardWindowButton(.zoomButton)?.isEnabled = false
        settingsWindow?.appearance = model.appAppearance.nativeAppearance
        if settingsWindow?.isMiniaturized == true { settingsWindow?.deminiaturize(nil) }
        reconcileActivationPolicy(activateIfRegular: true)
        settingsWindow?.makeKeyAndOrderFront(nil)
        reconcileActivationPolicy(activateIfRegular: true)
    }
}
