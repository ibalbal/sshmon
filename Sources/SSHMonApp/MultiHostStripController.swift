import AppKit
import Combine
import QuartzCore
import SwiftUI
import SSHMonCore

typealias MultiHostStripSession = MonitorDockSession

@MainActor
final class MonitorDockSession: ObservableObject {
    unowned let model: AppModel
    @Published private(set) var currentID: UUID?
    @Published private(set) var previewID: UUID?
    @Published private(set) var held = false
    @Published private(set) var paused = false
    @Published private(set) var terminalExpanded = false
    @Published private(set) var sftpExpanded = false
    @Published private(set) var terminalInputFocused = false
    @Published private(set) var terminalOpenHostIDs: Set<UUID> = []
    @Published private(set) var sftpOpenHostIDs: Set<UUID> = []
    @Published private(set) var visibleTerminalTabIDs: [UUID] = []
    @Published private(set) var activeTerminalTabID: UUID?
    @Published var monitorCollapsed = false {
        didSet {
            if oldValue != monitorCollapsed {
                changedMonitorLayout?()
            }
        }
    }
    @Published private(set) var lastAdvance: TimeInterval = 0
    @Published var query = "" { didSet { changedFilter?() } }
    @Published var alertsOnly = false { didSet { changedFilter?() } }
    var workspaceExpanded: Bool { terminalExpanded || sftpExpanded }
    var resetDockPosition: (() -> Void)?
    var changedFilter: (() -> Void)?
    var visibleServers: [ServerDefinition] {
        model.orderedDockServers.filter { server in
            (query.isEmpty || server.displayName.localizedCaseInsensitiveContains(query) || server.host.localizedCaseInsensitiveContains(query))
                && (!alertsOnly || isAlert(server.id))
        }
    }
    private(set) var interaction = MonitorDockInteraction()
    private(set) var preferences = MonitorDockPreferences()
    private(set) var ids: [UUID] = []
    var changedPreview: (() -> Void)?
    var focusPreview: (() -> Void)?
    var activateTerminal: (() -> Void)?
    var activateSFTP: (() -> Void)?
    var changedWorkspace: (() -> Void)?
    var changedMonitorLayout: (() -> Void)?
    var didPublishInteraction: (() -> Void)?
    var terminalInputIsFocused: (() -> Bool)?
    private var now: TimeInterval { ProcessInfo.processInfo.systemUptime }

    init(model: AppModel) { self.model = model }

    func configure(ids: [UUID], preferences: MonitorDockPreferences) {
        let selectedChanged = self.preferences.selectedHostID != preferences.selectedHostID
        let behaviorChanged = self.preferences.expanded != preferences.expanded
            || self.preferences.carouselEnabled != preferences.carouselEnabled
            || self.preferences.carouselInterval != preferences.carouselInterval
        self.ids = preferences.orderedIDs(ids); self.preferences = preferences
        let validIDSet = Set(self.ids)
        terminalOpenHostIDs.formIntersection(validIDSet)
        sftpOpenHostIDs.formIntersection(validIDSet)
        visibleTerminalTabIDs = visibleTerminalTabIDs.filter {
            guard let tab = model.session(byTabID: $0) else { return false }
            return validIDSet.contains(tab.server.id)
        }
        if let active = activeTerminalTabID, !visibleTerminalTabIDs.contains(active) {
            activeTerminalTabID = visibleTerminalTabIDs.last
        }
        interaction.synchronize(ids: self.ids, preferred: preferences.selectedHostID, now: now)
        if selectedChanged, let id = preferences.selectedHostID, ids.contains(id) {
            interaction.choose(id, hold: false, now: now)
        }
        if behaviorChanged { interaction.resetClock(now: now) }
        interaction.tick(ids: self.ids, preferences: preferences, now: now)
        publish()
    }

    func tick() {
        refreshTerminalFocus()
        interaction.tick(ids: ids, preferences: preferences, now: now); publish()
    }

    func interactionClockReset() { interaction.resetClock(now: now); publish() }

    func hover(_ id: UUID, entered: Bool) {
        guard preferences.hoverPreview else { return }
        if workspaceExpanded { return }
        refreshTerminalFocus()
        interaction.hover(id, entered: entered, now: now); publish()
    }

    func refreshTerminalFocus() { interaction.setTerminalInputFocused(terminalInputIsFocused?() ?? false, now: now) }

    func resolvedVisibleTabs() -> [SSHTerminalSession] {
        var seen = Set<UUID>()
        var result: [SSHTerminalSession] = []
        for tabID in visibleTerminalTabIDs where seen.insert(tabID).inserted {
            if let tab = model.session(byTabID: tabID), ids.contains(tab.server.id) {
                result.append(tab)
            }
        }
        if visibleTerminalTabIDs.count != result.count {
            visibleTerminalTabIDs = result.map(\.id)
        }
        return result
    }

    func ensureHostTabsVisible(_ id: UUID, preferredTabID: UUID? = nil) {
        guard ids.contains(id) else { return }
        var hostSessions = model.sessions(for: id)
        if hostSessions.isEmpty, let created = model.prepareSharedTerminal(for: id) {
            hostSessions = [created]
        }
        let alreadyHasVisibleTabForHost = visibleTerminalTabIDs.contains {
            model.session(byTabID: $0)?.server.id == id
        }
        if !alreadyHasVisibleTabForHost {
            for session in hostSessions where !visibleTerminalTabIDs.contains(session.id) {
                visibleTerminalTabIDs.append(session.id)
            }
        }
        if let preferred = preferredTabID,
           hostSessions.contains(where: { $0.id == preferred }) {
            activeTerminalTabID = preferred
            model.setActiveTerminalTab(preferred)
        } else if let current = activeTerminalTabID,
                  hostSessions.contains(where: { $0.id == current }) {
            model.setActiveTerminalTab(current)
        } else if let active = model.existingTerminalSession(for: id) ?? hostSessions.last {
            activeTerminalTabID = active.id
            model.setActiveTerminalTab(active.id)
        }
    }

    func toggleMonitorCollapsed() {
        guard workspaceExpanded else { return }
        monitorCollapsed.toggle()
    }

    func addSameServerTerminalTab(initialDirectory: String? = nil) {
        guard let id = previewID, ids.contains(id),
              let created = model.createAdditionalTerminalSession(for: id) else { return }
        if let initialDirectory, !initialDirectory.isEmpty {
            created.queueInitialDirectory(initialDirectory)
        }
        if let lastSameHostIdx = visibleTerminalTabIDs.lastIndex(where: { model.session(byTabID: $0)?.server.id == id }) {
            visibleTerminalTabIDs.insert(created.id, at: lastSameHostIdx + 1)
        } else {
            visibleTerminalTabIDs.append(created.id)
        }
        activeTerminalTabID = created.id
        model.setActiveTerminalTab(created.id)
        terminalOpenHostIDs.insert(id)
        interaction.choose(id, hold: true, now: now)
        interaction.setTerminalExpanded(true, now: now)
        publish()
        changedWorkspace?()
        activateTerminal?()
    }

    func openTabInCurrentDirectory(from sourceTabID: UUID) {
        guard let sourceTab = model.session(byTabID: sourceTabID),
              ids.contains(sourceTab.server.id),
              let created = model.createAdditionalTerminalSession(for: sourceTab.server.id) else { return }
        if let dir = sourceTab.currentWorkingDirectoryForNewTab {
            created.queueInitialDirectory(dir)
        }
        let hostID = sourceTab.server.id
        if let sourceIdx = visibleTerminalTabIDs.firstIndex(of: sourceTabID) {
            visibleTerminalTabIDs.insert(created.id, at: sourceIdx + 1)
        } else if let lastSameHostIdx = visibleTerminalTabIDs.lastIndex(where: { model.session(byTabID: $0)?.server.id == hostID }) {
            visibleTerminalTabIDs.insert(created.id, at: lastSameHostIdx + 1)
        } else {
            visibleTerminalTabIDs.append(created.id)
        }
        let previousHost = previewID
        activeTerminalTabID = created.id
        model.setActiveTerminalTab(created.id)
        terminalOpenHostIDs.insert(hostID)
        interaction.choose(hostID, hold: true, now: now)
        interaction.setTerminalExpanded(true, now: now)
        interaction.setSFTPExpanded(sftpOpenHostIDs.contains(hostID), now: now)
        publish()
        model.updateDockPreferences { $0.selectedHostID = hostID }
        if previousHost == hostID {
            changedWorkspace?()
        }
        activateTerminal?()
    }

    func openServerTerminalTab(_ serverID: UUID) {
        guard ids.contains(serverID) else { return }
        let existingVisibleForHost = resolvedVisibleTabs().filter { $0.server.id == serverID }
        if let target = existingVisibleForHost.first(where: { $0.id == model.existingTerminalSession(for: serverID)?.id })
            ?? existingVisibleForHost.last {
            selectTerminalTab(target.id)
        } else {
            openTerminal(serverID)
        }
    }

    func selectTerminalTab(_ tabID: UUID) {
        guard let tab = model.session(byTabID: tabID), ids.contains(tab.server.id) else { return }
        if !visibleTerminalTabIDs.contains(tabID) {
            visibleTerminalTabIDs.append(tabID)
        }
        let previousHost = previewID
        activeTerminalTabID = tabID
        model.setActiveTerminalTab(tabID)
        terminalOpenHostIDs.insert(tab.server.id)
        interaction.choose(tab.server.id, hold: true, now: now)
        interaction.setTerminalExpanded(true, now: now)
        interaction.setSFTPExpanded(sftpOpenHostIDs.contains(tab.server.id), now: now)
        publish()
        model.updateDockPreferences { $0.selectedHostID = tab.server.id }
        if previousHost == tab.server.id {
            changedWorkspace?()
        }
        activateTerminal?()
    }

    func closeTerminalTab(_ tabID: UUID) {
        let currentIndex = visibleTerminalTabIDs.firstIndex(of: tabID)
        let closedHostID = model.session(byTabID: tabID)?.server.id
        visibleTerminalTabIDs.removeAll { $0 == tabID }
        model.removeIdleDuplicateSessionIfUnused(tabID)
        let remaining = resolvedVisibleTabs()
        if let closedHostID, !remaining.contains(where: { $0.server.id == closedHostID }) {
            terminalOpenHostIDs.remove(closedHostID)
        }
        guard !remaining.isEmpty else {
            activeTerminalTabID = nil
            if !sftpExpanded {
                monitorCollapsed = false
            }
            interaction.setTerminalExpanded(false, now: now)
            publish()
            return
        }
        let nextTab: SSHTerminalSession
        if let currentActive = activeTerminalTabID,
           let stillActive = remaining.first(where: { $0.id == currentActive }) {
            nextTab = stillActive
        } else if let idx = currentIndex {
            let clamped = min(max(0, idx - 1), remaining.count - 1)
            nextTab = remaining[clamped]
        } else {
            nextTab = remaining[remaining.count - 1]
        }
        let previousHost = previewID
        activeTerminalTabID = nextTab.id
        model.setActiveTerminalTab(nextTab.id)
        terminalOpenHostIDs.insert(nextTab.server.id)
        interaction.choose(nextTab.server.id, hold: true, now: now)
        interaction.setTerminalExpanded(true, now: now)
        interaction.setSFTPExpanded(sftpOpenHostIDs.contains(nextTab.server.id), now: now)
        publish()
        model.updateDockPreferences { $0.selectedHostID = nextTab.server.id }
        if previousHost == nextTab.server.id {
            changedWorkspace?()
        }
        activateTerminal?()
    }

    func closeTerminalPane() {
        visibleTerminalTabIDs.removeAll()
        activeTerminalTabID = nil
        terminalOpenHostIDs.removeAll()
        if !sftpExpanded {
            monitorCollapsed = false
        }
        interaction.setTerminalExpanded(false, now: now)
        publish()
    }

    func setTerminalExpanded(_ value: Bool) {
        if let id = previewID {
            if value {
                terminalOpenHostIDs.insert(id)
                ensureHostTabsVisible(id)
            } else {
                terminalOpenHostIDs.remove(id)
                visibleTerminalTabIDs.removeAll { model.session(byTabID: $0)?.server.id == id }
                if !sftpExpanded { monitorCollapsed = false }
            }
        } else if !value && !sftpExpanded {
            monitorCollapsed = false
        }
        interaction.setTerminalExpanded(value, now: now); publish()
    }

    func openTerminal(_ id: UUID) {
        guard ids.contains(id) else { return }
        terminalOpenHostIDs.insert(id)
        ensureHostTabsVisible(id)
        interaction.choose(id, hold: true, now: now)
        interaction.setTerminalExpanded(true, now: now)
        interaction.setSFTPExpanded(sftpOpenHostIDs.contains(id), now: now)
        publish()
        model.updateDockPreferences { $0.selectedHostID = id }
        activateTerminal?()
    }

    func closeTerminal(for id: UUID? = nil) {
        guard let target = id else {
            closeTerminalPane()
            return
        }
        terminalOpenHostIDs.remove(target)
        visibleTerminalTabIDs.removeAll { model.session(byTabID: $0)?.server.id == target }
        if previewID == target {
            if !sftpExpanded { monitorCollapsed = false }
            interaction.setTerminalExpanded(false, now: now)
            publish()
        } else {
            changedWorkspace?()
        }
    }

    // MARK: - SFTP Expansion Controls

    func setSFTPExpanded(_ value: Bool) {
        if let id = previewID {
            if value {
                sftpOpenHostIDs.insert(id)
            } else {
                sftpOpenHostIDs.remove(id)
                if !terminalExpanded { monitorCollapsed = false }
            }
        } else if !value && !terminalExpanded {
            monitorCollapsed = false
        }
        interaction.setSFTPExpanded(value, now: now)
        publish()
        if value {
            activateSFTP?()
        }
    }

    func openSFTP(_ id: UUID) {
        guard ids.contains(id) else { return }
        sftpOpenHostIDs.insert(id)
        let restoreTerminal = terminalOpenHostIDs.contains(id)
        if restoreTerminal {
            ensureHostTabsVisible(id)
        }
        interaction.choose(id, hold: true, now: now)
        interaction.setTerminalExpanded(restoreTerminal, now: now)
        interaction.setSFTPExpanded(true, now: now)
        publish()
        model.updateDockPreferences { $0.selectedHostID = id }
        activateSFTP?()
        focusPreview?()
    }

    func closeSFTPPane() {
        if let id = previewID {
            sftpOpenHostIDs.remove(id)
        }
        if !terminalExpanded {
            monitorCollapsed = false
        }
        interaction.setSFTPExpanded(false, now: now)
        publish()
    }

    func closeSFTP(for id: UUID? = nil) {
        guard let target = id else {
            closeSFTPPane()
            return
        }
        sftpOpenHostIDs.remove(target)
        if previewID == target {
            if !terminalExpanded { monitorCollapsed = false }
            interaction.setSFTPExpanded(false, now: now)
            publish()
        } else {
            changedWorkspace?()
        }
    }

    func toggleSFTP() {
        setSFTPExpanded(!sftpExpanded)
    }

    func pointer(dock: Bool? = nil, preview: Bool? = nil) {
        interaction.pointer(dock: dock, preview: preview, now: now); publish()
    }

    func open(_ id: UUID) {
        guard ids.contains(id) else { return }
        interaction.choose(id, hold: true, now: now)
        let restoreTerminal = terminalOpenHostIDs.contains(id)
        let restoreSFTP = sftpOpenHostIDs.contains(id)
        if restoreTerminal {
            ensureHostTabsVisible(id)
        }
        interaction.setTerminalExpanded(restoreTerminal, now: now)
        interaction.setSFTPExpanded(restoreSFTP, now: now)
        publish()
        model.updateDockPreferences { $0.selectedHostID = id }
        if restoreTerminal {
            activateTerminal?()
        } else if restoreSFTP {
            activateSFTP?()
            focusPreview?()
        } else {
            focusPreview?()
        }
    }

    func keepOpen() {
        guard !held, let id = previewID else { return }
        interaction.choose(id, hold: true, now: now)
        publish()
        model.updateDockPreferences { $0.selectedHostID = id }
    }

    func dismiss() { interaction.dismiss(now: now); publish() }

    func step(_ delta: Int) {
        interaction.step(delta, ids: ids, now: now); publish()
        let selected = interaction.currentID
        model.updateDockPreferences { $0.selectedHostID = selected }
    }

    func select(_ id: UUID) {
        guard let destination = ids.firstIndex(of: id), let currentID,
              let current = ids.firstIndex(of: currentID) else { return }
        step(destination - current)
    }

    func setMenuOpen(_ value: Bool) { interaction.setMenuOpen(value, now: now); publish() }
    func drag(_ value: Bool, dismissPreview: Bool = true) { interaction.setDragging(value, now: now, dismissPreview: dismissPreview); publish() }

    func toggleExpanded() {
        if let id = previewID { interaction.choose(id, hold: false, now: now) }
        dismiss(); query = ""; alertsOnly = false
        model.updateDockPreferences { $0.expanded.toggle(); $0.selectedHostID = interaction.currentID }
    }

    func detach(_ id: UUID) {
        let expandTerminal = (terminalExpanded && previewID == id) || terminalOpenHostIDs.contains(id)
        let expandSFTP = (sftpExpanded && previewID == id) || sftpOpenHostIDs.contains(id)
        dismiss()
        model.detachWorkspace(for: id, expandTerminal: expandTerminal, expandSFTP: expandSFTP)
    }

    func favorite(_ id: UUID) {
        model.updateDockPreferences { if !$0.favorites.insert(id).inserted { $0.favorites.remove(id) } }
    }
    func addServer() { model.selectServer(nil); model.openSettings?() }
    func showSettings() { model.showGlobalSettings(page: .strip); model.openSettings?() }
    func showAlerts() {
        dismiss(); query = ""; alertsOnly = true
        model.updateDockPreferences { $0.expanded = true }
    }
    func isAlert(_ id: UUID, at date: Date = .now) -> Bool {
        guard let state = model.states[id] else { return false }
        return !state.alertMessage.isEmpty || (state.isMonitoring && state.isStale(at: date))
    }

    private func publish() {
        var restoredTerminal = false
        var restoredSFTP = false
        if let nextPreview = interaction.previewID, nextPreview != previewID {
            let shouldExpandTerminal = terminalOpenHostIDs.contains(nextPreview)
            let shouldExpandSFTP = sftpOpenHostIDs.contains(nextPreview)
            if shouldExpandTerminal {
                ensureHostTabsVisible(nextPreview)
            }
            if interaction.terminalExpanded != shouldExpandTerminal {
                interaction.setTerminalExpanded(shouldExpandTerminal, now: now)
            }
            if interaction.sftpExpanded != shouldExpandSFTP {
                interaction.setSFTPExpanded(shouldExpandSFTP, now: now)
            }
            restoredTerminal = shouldExpandTerminal
            restoredSFTP = shouldExpandSFTP
        }
        let previewChanged = previewID != interaction.previewID
        let termChanged = terminalExpanded != interaction.terminalExpanded
        let sftpChanged = sftpExpanded != interaction.sftpExpanded
        let workspaceChanged = termChanged || sftpChanged

        if currentID != interaction.currentID { currentID = interaction.currentID }
        if previewChanged { previewID = interaction.previewID }
        if held != interaction.held { held = interaction.held }
        if paused != interaction.paused { paused = interaction.paused }
        if lastAdvance != interaction.lastAdvance { lastAdvance = interaction.lastAdvance }
        if termChanged { terminalExpanded = interaction.terminalExpanded }
        if sftpChanged { sftpExpanded = interaction.sftpExpanded }
        if terminalInputFocused != interaction.terminalInputFocused { terminalInputFocused = interaction.terminalInputFocused }

        if previewChanged { changedPreview?() }
        else if workspaceChanged { changedWorkspace?() }
        if restoredTerminal && previewChanged {
            activateTerminal?()
        }
        if restoredSFTP && previewChanged {
            activateSFTP?()
        }
        didPublishInteraction?()
    }
}

private final class DockTrackingHostView: NSView {
    var onMousePresenceChanged: ((Bool) -> Void)?
    private var trackingAreaRef: NSTrackingArea?

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingAreaRef {
            removeTrackingArea(existing)
        }
        let area = NSTrackingArea(
            rect: .zero,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingAreaRef = area
    }

    override func mouseEntered(with event: NSEvent) {
        super.mouseEntered(with: event)
        onMousePresenceChanged?(true)
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        onMousePresenceChanged?(false)
    }
}

@MainActor
final class MultiHostStripController: NSObject, NSWindowDelegate {
    let panel: DockPanel
    let preview = DockPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel, .resizable], backing: .buffered, defer: false)
    private unowned let model: AppModel
    let session: MonitorDockSession
    private enum ScheduledTimerMode: Equatable {
        case none
        case transition
        case carousel(TimeInterval)
    }

    private var subscriptions: Set<AnyCancellable> = []
    private var timer: Timer?
    private var timerMode: ScheduledTimerMode = .none
    private var isTrackingBridgeCorridor = false
    private var suspended = false

    var hasActiveTimerForTesting: Bool { timer != nil }
    var activeTimerIntervalForTesting: TimeInterval? {
        guard timer != nil else { return nil }
        switch timerMode {
        case .none:
            return nil
        case .transition:
            return 0.05
        case .carousel(let dueIn):
            return dueIn
        }
    }
    private var notifications: [NSObjectProtocol] = []
    private var localMouse: Any?
    private var globalMouse: Any?
    private var stopped = false
    private var sizing = false
    private var detailPlacement = FloatingDetailPlacement()
    private var workspaceObserver: NSObjectProtocol?
    private var draggingPreview = false
    private var hostIDs: [UUID] = []
    private var presentedTerminal: SSHTerminalSession?
    private var presentedSFTP: SSHSFTPSession?
    private var keepsPreviewPersistent: Bool {
        session.workspaceExpanded
    }
    private var terminalWidth = ServerDetailLayout.defaultTerminalWidth
    private var sftpWidth = ServerDetailLayout.defaultSFTPWidth
    private var previewHeight: CGFloat = 680
    private var layoutWasExpanded = false
    private var previousExpansionState: (terminal: Bool, sftp: Bool) = (false, false)
    private var narrowFrameBeforeExpansion: CGRect?
    let presentation = ServerDetailPresentation()
    private var renderedHostID: UUID?

    init(model: AppModel) {
        self.model = model; session = MonitorDockSession(model: model)
        let screen = NSScreen.main?.visibleFrame ?? CGRect(x: 0, y: 0, width: 1440, height: 875)
        let size = MonitorDockLayout.size(expanded: model.dockPreferences.expanded, hostCount: model.servers.count, screen: screen.size)
        let initial = CGRect(x: screen.maxX - size.width - 24, y: screen.minY + 24, width: size.width, height: size.height)
        panel = DockPanel(contentRect: initial, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        super.init()
        for window in [panel, preview] {
            window.hidesOnDeactivate = false; window.isReleasedWhenClosed = false
            window.isFloatingPanel = true; window.becomesKeyOnlyIfNeeded = true
            window.level = .floating; window.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary]
            window.isOpaque = false; window.backgroundColor = .clear; window.hasShadow = true; window.delegate = self
            window.onEscape = { [weak self] in
                guard let self, !self.session.workspaceExpanded else { return }
                self.session.dismiss()
                self.panel.makeKeyAndOrderFront(nil)
                self.panel.makeFirstResponder(nil)
            }
        }
        preview.level = NSWindow.Level(rawValue: panel.level.rawValue + 1)
        panel.title = "多服务器监控坞"; preview.title = "服务器详情"
        panel.onStep = { [weak self] delta in self?.session.step(delta) }
        panel.allowsScrollSwitching = { [weak self] in !(self?.session.preferences.expanded ?? true) }
        panel.onOpen = { [weak self] in if let id = self?.session.currentID { self?.session.open(id) } }
        let hosting = floatingHostingView(rootView: MonitorDockView(model: model, session: session),
            drag: { [weak self] moving in
                guard let self else { return }
                self.session.drag(moving, dismissPreview: !self.session.workspaceExpanded)
                if !moving { self.persist(); self.updateDemoPositionTitle() }
            })
        hosting.sizingOptions = []
        let dockTrackingContainer = DockTrackingHostView(frame: NSRect(origin: .zero, size: initial.size))
        hosting.frame = dockTrackingContainer.bounds
        hosting.autoresizingMask = [.width, .height]
        dockTrackingContainer.addSubview(hosting)
        dockTrackingContainer.onMousePresenceChanged = { [weak self] entered in
            self?.handleSurfaceTrackingChanged(isDock: true, entered: entered)
        }
        panel.contentView = dockTrackingContainer
        if !model.isDemo, let saved = UserDefaults.standard.string(forKey: "dock.frame.v2") {
            let old = NSRectFromString(saved)
            panel.setFrameOrigin(CGPoint(x: old.maxX - size.width, y: old.minY))
        }
        if !model.isDemo, let data = UserDefaults.standard.data(forKey: "dock.detail-placement.v1"),
           let saved = try? JSONDecoder().decode(FloatingDetailPlacement.self, from: data) { detailPlacement = saved }
        workspaceObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self] notification in
                guard let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                      app.processIdentifier != ProcessInfo.processInfo.processIdentifier else { return }
                MainActor.assumeIsolated { self?.applicationActivated(processIdentifier: app.processIdentifier) }
            }
        session.changedPreview = { [weak self] in self?.renderPreview(); self?.reconcileTimerSchedule() }
        session.changedWorkspace = { [weak self] in self?.renderPreview(); self?.reconcileTimerSchedule() }
        session.didPublishInteraction = { [weak self] in self?.reconcileTimerSchedule() }
        session.changedMonitorLayout = { [weak self] in
            guard let self else { return }
            if let id = self.session.previewID, let state = self.model.states[id] {
                self.presentation.syncWorkspaceContext(
                    hostState: state,
                    openTabs: self.session.resolvedVisibleTabs(),
                    availableServers: self.model.orderedDockServers,
                    monitorCollapsed: self.session.monitorCollapsed,
                    sftp: self.presentedSFTP
                )
            }
            self.positionPreview(animated: true)
        }
        session.terminalInputIsFocused = { [weak self] in
            guard let self, self.session.terminalExpanded, self.preview.isVisible, self.preview.isKeyWindow,
                  let terminal = self.presentedTerminal else { return false }
            return terminal.terminal.ownsInputResponder
        }
        preview.onInputFocusChanged = { [weak self] _ in
            guard let self, let terminal = self.presentedTerminal else { return }
            let focused = self.preview.isKeyWindow && terminal.terminal.ownsInputResponder
            if terminal.inputFocused != focused { terminal.inputFocused = focused }
            self.session.refreshTerminalFocus()
        }
        session.resetDockPosition = { [weak self] in self?.resetPosition() }
        session.changedFilter = { [weak self] in self?.resize() }
        session.focusPreview = { [weak self] in
            guard let self, self.preview.isVisible, !self.preview.isKeyWindow else { return }
            self.preview.makeKeyAndOrderFront(nil)
        }
        session.activateTerminal = { [weak self] in
            guard let self else { return }
            self.presentedTerminal?.activate(in: self.preview, focus: true)
        }
        session.activateSFTP = { [weak self] in
            guard let self else { return }
            self.presentedSFTP?.activate()
        }
        synchronizeModel()
        model.$servers.sink { [weak self] _ in
            Task { @MainActor in self?.synchronizeModel() }
        }.store(in: &subscriptions)
        model.$dockPreferences.sink { [weak self] _ in
            Task { @MainActor in self?.synchronizeModel() }
        }.store(in: &subscriptions)
        let center = NotificationCenter.default
        notifications.append(center.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.resize(); self?.persist() }
        })
        notifications.append(center.addObserver(forName: NSMenu.didBeginTrackingNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.session.setMenuOpen(true) }
        })
        notifications.append(center.addObserver(forName: NSMenu.didEndTrackingNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.session.setMenuOpen(false) }
        })
        localMouse = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] event in
            MainActor.assumeIsolated { self?.closeIfOutside(event: event) }
            return event
        }
        globalMouse = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            Task { @MainActor in self?.closeIfOutside() }
        }
        setOpacity(model.stripOpacity); setAppearance(model.stripAppearance); resize()
    }

    func show() {
        guard !stopped else { return }
        panel.orderFrontRegardless()
        updateDemoPositionTitle()
        guard !suspended else { return }
        syncPointerFromCurrentMouseLocation()
        session.interactionClockReset()
        reconcileTimerSchedule()
    }
    func hide() {
        stopTimer()
        isTrackingBridgeCorridor = false
        session.dismiss(); preview.orderOut(nil); panel.orderOut(nil)
    }
    func setSuspended(_ value: Bool) {
        guard suspended != value else { return }
        suspended = value
        if value {
            stopTimer()
            isTrackingBridgeCorridor = false
        } else if !stopped, panel.isVisible {
            syncPointerFromCurrentMouseLocation()
            session.interactionClockReset()
            reconcileTimerSchedule()
        }
    }
    private func stopTimer() {
        timer?.invalidate()
        timer = nil
        timerMode = .none
    }
    private var needsCarouselTimer: Bool {
        guard !session.preferences.expanded,
              session.preferences.carouselEnabled,
              !session.interaction.paused else { return false }
        let rotationCount = session.ids.filter { !session.preferences.rotationExcluded.contains($0) }.count
        return rotationCount > 1
    }
    func reconcileTimerSchedule() {
        guard !stopped, !suspended, panel.isVisible else {
            stopTimer()
            return
        }
        if session.interaction.hasPendingTransition || isTrackingBridgeCorridor {
            guard timer == nil || timerMode != .transition else { return }
            stopTimer()
            timerMode = .transition
            let next = Timer(timeInterval: 0.05, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.tick() }
            }
            next.tolerance = 0.015
            RunLoop.main.add(next, forMode: .common)
            timer = next
            return
        }
        if needsCarouselTimer {
            let now = ProcessInfo.processInfo.systemUptime
            let elapsed = max(0, now - session.interaction.lastAdvance)
            let dueIn = max(0.05, session.preferences.carouselInterval - elapsed)
            if case .carousel(let existingInterval) = timerMode,
               timer != nil,
               abs(existingInterval - dueIn) < 0.05 {
                return
            }
            stopTimer()
            timerMode = .carousel(dueIn)
            let next = Timer(timeInterval: dueIn, repeats: false) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.timer = nil
                    self.timerMode = .none
                    self.tick()
                }
            }
            next.tolerance = min(0.4, dueIn * 0.1)
            RunLoop.main.add(next, forMode: .common)
            timer = next
            return
        }
        stopTimer()
    }
    private func handleSurfaceTrackingChanged(isDock: Bool, entered: Bool) {
        guard !stopped, panel.isVisible else { return }
        if entered {
            isTrackingBridgeCorridor = false
            if isDock {
                session.pointer(dock: true)
            } else {
                session.pointer(preview: true)
            }
        } else {
            syncPointerFromCurrentMouseLocation()
        }
        reconcileTimerSchedule()
    }
    private func syncPointerFromCurrentMouseLocation() {
        guard !stopped, panel.isVisible else { return }
        let point = NSEvent.mouseLocation
        let dockInside = panel.frame.contains(point)
        var previewInside = preview.isVisible && preview.frame.contains(point)
        if !dockInside && !previewInside && preview.isVisible && (session.interaction.overDock || session.interaction.overPreview) {
            let inBridge = Self.bridgeCorridor(between: panel.frame, and: preview.frame)?.contains(point) == true
            isTrackingBridgeCorridor = inBridge
            previewInside = inBridge
        } else {
            isTrackingBridgeCorridor = false
        }
        if dockInside != session.interaction.overDock || previewInside != session.interaction.overPreview {
            session.pointer(dock: dockInside, preview: previewInside)
        }
    }
    func closePreview() { session.dismiss() }
    func openTerminal(for id: UUID) {
        session.openTerminal(id)
    }
    func collapseTerminal(for id: UUID) {
        session.closeTerminal(for: id)
    }
    func openSFTP(for id: UUID) {
        session.openSFTP(id)
    }
    func collapseSFTP(for id: UUID) {
        session.closeSFTP(for: id)
    }
    func handoffTerminalPreview(for id: UUID) {
        if session.previewID == id {
            session.dismiss()
        }
    }
    private func toggleTerminal() {
        if session.terminalExpanded {
            session.closeTerminal()
        } else {
            session.setTerminalExpanded(true)
            presentedTerminal?.activate(in: preview, focus: true)
        }
    }
    private func toggleSFTP() {
        session.toggleSFTP()
    }
    func refreshPreview(for id: UUID) {
        guard session.previewID == id, let state = model.states[id] else { return }
        preview.appearance = model.appAppearance.nativeAppearance
        preview.alphaValue = state.preferences.opacity
        positionPreview()
    }
    func shutdown() {
        stopped = true; hide(); subscriptions.removeAll()
        for observer in notifications { NotificationCenter.default.removeObserver(observer) }
        notifications.removeAll()
        if let workspaceObserver { NSWorkspace.shared.notificationCenter.removeObserver(workspaceObserver) }; workspaceObserver = nil
        if let localMouse { NSEvent.removeMonitor(localMouse) }; localMouse = nil
        if let globalMouse { NSEvent.removeMonitor(globalMouse) }; globalMouse = nil
        preview.contentView = nil; panel.contentView = nil
    }
    func setOpacity(_ value: Double) { panel.alphaValue = value; preview.alphaValue = value }
    func setAppearance(_ value: PanelAppearance) {
        panel.appearance = value.nativeAppearance
        preview.appearance = value.nativeAppearance
        presentedTerminal?.refreshAppearance()
    }
    func restoreInteraction() { panel.ignoresMouseEvents = false; preview.ignoresMouseEvents = false }
    func resetPosition() {
        session.dismiss()
        let screen = MonitorScreenGeometry.visibleFrame(for: panel)
        panel.setFrameOrigin(CGPoint(x: screen.maxX - panel.frame.width - 24, y: screen.minY + 24))
        resize(); persist(); show()
    }
    func resetPreviewPosition() {
        detailPlacement.reset(); persistDetailPlacement()
        narrowFrameBeforeExpansion = nil
        positionPreview(animated: true, resetAnchor: true)
    }
    private func persistDetailPlacement() {
        if !model.isDemo, let data = try? JSONEncoder().encode(detailPlacement) {
            UserDefaults.standard.set(data, forKey: "dock.detail-placement.v1")
        }
    }
    func windowDidMove(_ notification: Notification) {
        guard !sizing, (notification.object as? NSWindow) === panel else { return }
        positionPreview()
        updateDemoPositionTitle()
        if !session.interaction.dragging { persist() }
    }
    func windowDidBecomeKey(_ notification: Notification) {
        if (notification.object as? NSWindow) === preview { session.keepOpen() }
    }
    func windowDidResignKey(_ notification: Notification) {
        if (notification.object as? NSWindow) === preview { presentedTerminal?.inputFocused = false; session.refreshTerminalFocus() }
    }
    func windowWillStartLiveResize(_ notification: Notification) {
        if (notification.object as? NSWindow) === preview { presentation.finish() }
    }
    func windowDidEndLiveResize(_ notification: Notification) {
        guard (notification.object as? NSWindow) === preview else { return }
        detailPlacement.pin(preview.frame); persistDetailPlacement()
        previewHeight = preview.frame.height
        if let id = session.previewID {
            let monW = model.states[id]?.preferences.width ?? 320
            if session.terminalExpanded {
                terminalWidth = ServerDetailLayout.terminalWidthBudget(
                    windowWidth: preview.frame.width,
                    monitorWidth: monW,
                    monitorCollapsed: session.monitorCollapsed,
                    sftpExpanded: session.sftpExpanded,
                    sftpWidth: sftpWidth
                )
            } else if session.sftpExpanded {
                sftpWidth = ServerDetailLayout.sftpWidthBudget(
                    windowWidth: preview.frame.width,
                    monitorWidth: monW,
                    monitorCollapsed: session.monitorCollapsed
                )
            }
        }
        presentedTerminal?.refreshDimensions()
    }
    private func synchronizeModel() {
        guard !stopped else { return }
        hostIDs = model.servers.map(\.id)
        session.configure(ids: hostIDs, preferences: model.dockPreferences)
        resize()
    }
    private func tick() {
        guard !stopped, panel.isVisible else {
            stopTimer()
            return
        }
        if isTrackingBridgeCorridor || session.interaction.hasPendingTransition {
            syncPointerFromCurrentMouseLocation()
        }
        session.tick()
        let focused = session.terminalInputFocused
        if let terminal = presentedTerminal, terminal.inputFocused != focused { terminal.inputFocused = focused }
        reconcileTimerSchedule()
    }

    private static func bridgeCorridor(between a: CGRect, and b: CGRect) -> CGRect? {
        let unionX = min(a.minX, b.minX)...max(a.maxX, b.maxX)
        let unionY = min(a.minY, b.minY)...max(a.maxY, b.maxY)
        if b.minY >= a.maxY - 2 && b.minY - a.maxY <= 20 {
            return CGRect(x: unionX.lowerBound, y: a.maxY - 2, width: unionX.upperBound - unionX.lowerBound, height: b.minY - a.maxY + 4)
        }
        if a.minY >= b.maxY - 2 && a.minY - b.maxY <= 20 {
            return CGRect(x: unionX.lowerBound, y: b.maxY - 2, width: unionX.upperBound - unionX.lowerBound, height: a.minY - b.maxY + 4)
        }
        if b.minX >= a.maxX - 2 && b.minX - a.maxX <= 20 {
            return CGRect(x: a.maxX - 2, y: unionY.lowerBound, width: b.minX - a.maxX + 4, height: unionY.upperBound - unionY.lowerBound)
        }
        if a.minX >= b.maxX - 2 && a.minX - b.maxX <= 20 {
            return CGRect(x: b.maxX - 2, y: unionY.lowerBound, width: a.minX - b.maxX + 4, height: unionY.upperBound - unionY.lowerBound)
        }
        return nil
    }
    func applicationActivated(processIdentifier: pid_t) {
        guard !keepsPreviewPersistent else {
            preview.hidesOnDeactivate = false
            return
        }
        if processIdentifier != ProcessInfo.processInfo.processIdentifier { session.dismiss() }
    }
    func closeIfOutside(event: NSEvent? = nil) {
        guard session.previewID != nil, !keepsPreviewPersistent, !session.interaction.menuOpen, !draggingPreview else { return }
        if let window = event?.window, window === panel || window === preview || window.level == .modalPanel { return }
        let point = NSEvent.mouseLocation
        if !panel.frame.contains(point) && !(preview.isVisible && preview.frame.contains(point)) { session.dismiss() }
    }
    private func resize() {
        guard !stopped else { return }
        let screen = MonitorScreenGeometry.visibleFrame(for: panel)
        var size = MonitorDockLayout.size(expanded: session.preferences.expanded, hostCount: session.preferences.expanded ? session.visibleServers.count : hostIDs.count, screen: screen.size)
        if session.preferences.expanded && session.alertsOnly { size.height = min(600, screen.height - 32, size.height + 24) }
        let frame = CGRect(x: panel.frame.maxX - size.width, y: panel.frame.minY, width: size.width, height: size.height)
        sizing = true
        panel.setFrame(PanelLayout.clampedFrame(frame, visibleFrames: MonitorScreenGeometry.visibleFrames, minimumSize: CGSize(width: 1, height: 1)), display: true)
        sizing = false; positionPreview()
    }

    private func renderPreview() {
        let currentExpansion = (terminal: session.terminalExpanded, sftp: session.sftpExpanded)
        let modeChanged = previousExpansionState != currentExpansion
        let previousTerminal = presentedTerminal
        let previousSFTP = presentedSFTP
        presentedTerminal?.isPresented = false
        presentedTerminal?.inputFocused = false
        presentedSFTP?.isPresented = false
        if preview.firstResponder is any FloatingDragExcluding { preview.makeFirstResponder(nil) }
        let wasExpanded = previousTerminal != nil || previousSFTP != nil
        presentedTerminal = nil
        presentedSFTP = nil

        guard !stopped, panel.isVisible, let id = session.previewID, let state = model.states[id] else {
            presentation.prepare(terminal: nil, monitorWidth: 320, sftp: nil, sftpWidth: 0)
            preview.orderOut(nil); preview.contentView = nil; renderedHostID = nil
            layoutWasExpanded = false; previousExpansionState = (false, false); narrowFrameBeforeExpansion = nil
            model.refreshDetailVisibility()
            return
        }

        let sameHost = renderedHostID == id && preview.contentView != nil
        let reuseExpandedWorkspace = preview.contentView != nil && session.workspaceExpanded && wasExpanded
        let switching = !sameHost && preview.isVisible && preview.contentView != nil && !session.workspaceExpanded && !wasExpanded

        let visibleTabs: [SSHTerminalSession]
        let terminal: SSHTerminalSession?
        if session.terminalExpanded {
            panelsCollapseSharedHost(id)
            session.ensureHostTabsVisible(id, preferredTabID: session.activeTerminalTabID)
            visibleTabs = session.resolvedVisibleTabs()
            if let activeID = session.activeTerminalTabID,
               let matched = visibleTabs.first(where: { $0.id == activeID && $0.server.id == id }) {
                terminal = matched
            } else {
                terminal = model.prepareSharedTerminal(for: id)
            }
        } else {
            visibleTabs = []
            terminal = nil
        }

        let sftp: SSHSFTPSession?
        if session.sftpExpanded {
            sftp = model.prepareSharedSFTP(for: id)
        } else {
            sftp = nil
        }

        presentedTerminal = terminal
        presentedSFTP = sftp
        terminal?.isPresented = true
        sftp?.isPresented = true
        if let terminal {
            SSHTerminalSession.installTabShortcutHandler(
                for: terminal,
                tabsProvider: { [weak self] in self?.session.resolvedVisibleTabs() ?? [] },
                addSameServerTab: { [weak self] in self?.session.addSameServerTerminalTab() },
                openTabInCurrentDirectory: { [weak self] tabID in self?.session.openTabInCurrentDirectory(from: tabID) },
                closeTab: { [weak self] tabID in self?.session.closeTerminalTab(tabID) },
                selectTab: { [weak self] tabID in self?.session.selectTerminalTab(tabID) }
            )
        }

        let effectiveCollapsed = session.workspaceExpanded && session.monitorCollapsed
        if sameHost || reuseExpandedWorkspace, let container = preview.contentView {
            for child in container.subviews.dropLast() { child.removeFromSuperview() }
            container.subviews.last?.alphaValue = 1
            presentation.syncWorkspaceContext(
                hostState: state,
                openTabs: visibleTabs,
                availableServers: model.orderedDockServers,
                monitorCollapsed: effectiveCollapsed,
                sftp: sftp
            )
            renderedHostID = id
        } else {
            presentation.prepare(
                terminal: terminal,
                monitorWidth: ServerDetailLayout.monitorColumnWidth(
                    state.preferences.width,
                    terminalExpanded: session.terminalExpanded,
                    monitorCollapsed: effectiveCollapsed,
                    sftpExpanded: session.sftpExpanded
                ),
                hostState: state,
                openTabs: visibleTabs,
                availableServers: model.orderedDockServers,
                monitorCollapsed: effectiveCollapsed,
                sftp: sftp,
                sftpWidth: ServerDetailLayout.sftpColumnWidth(sftpWidth, sftpExpanded: session.sftpExpanded)
            )
            let actions = PanelPreviewActions(
                detach: { [weak self] in
                    guard let self, let currentID = self.session.previewID else { return }
                    self.session.detach(currentID)
                },
                dismiss: { [weak self] in self?.session.dismiss() },
                openTerminal: { [weak self] in self?.toggleTerminal() },
                openSFTP: { [weak self] in self?.toggleSFTP() },
                resetPosition: { [weak self] in self?.resetPreviewPosition() }
            )
            let content = ServerDetailWorkspace(
                state: state,
                presentation: presentation,
                previewActions: actions,
                connectTerminal: { [weak self] in
                    guard let self else { return }
                    self.presentedTerminal?.activate(in: self.preview, focus: true)
                },
                collapseTerminal: { [weak self] in self?.session.closeTerminalPane() },
                toggleSFTP: { [weak self] in self?.toggleSFTP() },
                collapseSFTP: { [weak self] in self?.session.closeSFTPPane() },
                toggleMonitorCollapsed: { [weak self] in self?.session.toggleMonitorCollapsed() },
                selectTerminalTab: { [weak self] tabID in self?.session.selectTerminalTab(tabID) },
                closeTerminalTab: { [weak self] tabID in self?.session.closeTerminalTab(tabID) },
                addSameServerTab: { [weak self] in self?.session.addSameServerTerminalTab() },
                openTabInCurrentDirectory: { [weak self] tabID in self?.session.openTabInCurrentDirectory(from: tabID) },
                openServerTab: { [weak self] serverID in self?.session.openServerTerminalTab(serverID) },
                onColumnWidthsAdjusted: { [weak self] _, nextSFTP in
                    guard let self else { return }
                    if let nextSFTP, nextSFTP >= ServerDetailLayout.minimumSFTPWidth {
                        self.sftpWidth = nextSFTP
                    }
                }
            )
            let hosting = floatingHostingView(rootView: content
                .onHover { [weak self] entered in self?.session.pointer(preview: entered) }
                .simultaneousGesture(TapGesture().onEnded { [weak self] in self?.session.keepOpen() }),
                drag: { [weak self] moving in
                    guard let self else { return }
                    self.draggingPreview = moving
                    self.session.drag(moving, dismissPreview: false)
                    if moving { self.presentation.cancel(); self.session.keepOpen() }
                    else {
                        self.detailPlacement.pin(self.preview.frame); self.persistDetailPlacement()
                        self.narrowFrameBeforeExpansion = nil
                        self.positionPreview()
                    }
                })
            hosting.sizingOptions = []
            let reduced = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
            let duration = reduced ? 0.12 : 0.34
            let container: DockTrackingHostView = {
                if let existing = preview.contentView as? DockTrackingHostView {
                    return existing
                }
                let created = DockTrackingHostView(frame: NSRect(x: 0, y: 0, width: state.preferences.width, height: 680))
                created.onMousePresenceChanged = { [weak self] entered in
                    self?.handleSurfaceTrackingChanged(isDock: false, entered: entered)
                }
                return created
            }()
            container.wantsLayer = true
            let previous = container.subviews.last
            for child in container.subviews where !switching || child !== previous { child.removeFromSuperview() }
            previous?.alphaValue = 1
            hosting.frame = container.bounds
            hosting.autoresizingMask = [.width, .height]
            hosting.alphaValue = switching ? 0 : 1
            container.addSubview(hosting)
            if preview.contentView !== container { preview.contentView = container }
            if switching {
                NSAnimationContext.runAnimationGroup { context in
                    context.duration = duration
                    context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                    hosting.animator().alphaValue = 1
                }
                Task { @MainActor [weak previous] in
                    try? await Task.sleep(for: .seconds(duration))
                    previous?.removeFromSuperview()
                }
            }
            renderedHostID = id
        }

        preview.hidesOnDeactivate = false
        if session.workspaceExpanded {
            preview.isFloatingPanel = false
            preview.level = .normal
        } else {
            preview.isFloatingPanel = true
            preview.level = NSWindow.Level(rawValue: panel.level.rawValue + 1)
        }
        preview.appearance = model.appAppearance.nativeAppearance
        preview.alphaValue = state.preferences.opacity
        preview.ignoresMouseEvents = false
        positionPreview(animated: modeChanged)
        if !preview.isVisible || !session.workspaceExpanded || modeChanged {
            preview.orderFrontRegardless()
        }
        sftp?.activate()
        model.refreshDetailVisibility()
        DispatchQueue.main.async { [weak self] in
            self?.preview.contentView?.layoutSubtreeIfNeeded()
            self?.presentedTerminal?.refreshDimensions()
        }
    }

    private func panelsCollapseSharedHost(_ id: UUID) {
        _ = model.prepareSharedTerminal(for: id)
    }

    private func positionPreview(animated: Bool = false, resetAnchor: Bool = false) {
        guard session.previewID != nil, !presentation.isAnimating || animated else { return }
        let screen = MonitorScreenGeometry.visibleFrame(for: panel)
        let width = session.previewID.flatMap { model.states[$0]?.preferences.width } ?? 340
        let expanded = session.workspaceExpanded
        let effectiveCollapsed = expanded && session.monitorCollapsed
        let size = ServerDetailLayout.size(
            monitorWidth: width,
            terminalExpanded: session.terminalExpanded,
            monitorCollapsed: effectiveCollapsed,
            terminalWidth: terminalWidth,
            sftpExpanded: session.sftpExpanded,
            sftpWidth: sftpWidth,
            height: previewHeight,
            screen: screen.size
        )
        let columnWidth = ServerDetailLayout.monitorColumnWidth(
            width,
            terminalExpanded: session.terminalExpanded,
            monitorCollapsed: effectiveCollapsed,
            sftpExpanded: session.sftpExpanded
        )
        let targetSFTPWidth = ServerDetailLayout.sftpColumnWidth(sftpWidth, sftpExpanded: session.sftpExpanded)

        if expanded && !layoutWasExpanded && preview.isVisible && narrowFrameBeforeExpansion == nil {
            narrowFrameBeforeExpansion = preview.frame
        }
        let manual = detailPlacement.topLeft != nil
        let keepPosition = !resetAnchor && preview.isVisible && (expanded || layoutWasExpanded)
        var frame = keepPosition
            ? ServerDetailLayout.resizedFrame(preview.frame, size: size, screens: MonitorScreenGeometry.visibleFrames)
            : MonitorDockLayout.previewFrame(anchor: panel.frame, size: size, screens: MonitorScreenGeometry.visibleFrames)
        if !manual && !resetAnchor, !expanded, layoutWasExpanded, let narrow = narrowFrameBeforeExpansion {
            frame = ServerDetailLayout.resizedFrame(narrow, size: size, screens: MonitorScreenGeometry.visibleFrames)
        }
        if manual {
            frame = detailPlacement.frame(size: size, dock: panel.frame, screens: MonitorScreenGeometry.visibleFrames)
        }
        if !manual && expanded && frame.intersects(panel.frame) {
            frame = MonitorDockLayout.previewFrame(anchor: panel.frame, size: size, screens: MonitorScreenGeometry.visibleFrames)
        }
        if session.terminalExpanded, let presentedTerminal, !presentedTerminal.hasStarted || !animated {
            presentedTerminal.prepareViewport(windowSize: frame.size, monitorWidth: columnWidth, sftpWidth: targetSFTPWidth)
        }
        let minWidth = ServerDetailLayout.minimumWindowWidth(
            monitorWidth: width,
            terminalExpanded: session.terminalExpanded,
            monitorCollapsed: effectiveCollapsed,
            sftpExpanded: session.sftpExpanded
        )
        presentation.transition(
            window: preview,
            frame: frame,
            monitorWidth: columnWidth,
            terminal: presentedTerminal,
            sftp: presentedSFTP,
            sftpWidth: targetSFTPWidth,
            minimumSize: NSSize(width: minWidth, height: 280),
            maximumSize: NSSize(width: expanded ? screen.width : width, height: screen.height),
            animated: animated
        ) { [weak self] in
            guard let self else { return }
            if !self.session.workspaceExpanded { self.narrowFrameBeforeExpansion = nil }
        }
        layoutWasExpanded = expanded
        previousExpansionState = (session.terminalExpanded, session.sftpExpanded)
    }

    private func updateDemoPositionTitle() {
        if model.isDemo {
            let top = (NSScreen.screens.first?.frame.maxY ?? 900) - panel.frame.maxY
            panel.title = "多服务器监控坞 · 演示位置 x\(Int(panel.frame.minX)) top\(Int(top))"
        }
    }
    private func persist() {
        if !model.isDemo { UserDefaults.standard.set(NSStringFromRect(panel.frame), forKey: "dock.frame.v2") }
    }
}

@MainActor
final class DockPanel: FloatingMonitorPanel {
    var onEscape: (() -> Void)?
    var onStep: ((Int) -> Void)?
    var onOpen: (() -> Void)?
    var allowsScrollSwitching: (() -> Bool)?
    private var scrollAccumulator: CGFloat = 0
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
    override func cancelOperation(_ sender: Any?) {
        if firstResponder is any FloatingDragExcluding { return }
        onEscape?()
    }
    override func scrollWheel(with event: NSEvent) {
        guard allowsScrollSwitching?() == true else {
            super.scrollWheel(with: event)
            return
        }
        if event.phase == .began || event.momentumPhase == .began {
            scrollAccumulator = 0
        }
        guard event.momentumPhase.isEmpty else { return }
        let delta = abs(event.scrollingDeltaY) >= abs(event.scrollingDeltaX) ? event.scrollingDeltaY : event.scrollingDeltaX
        let threshold: CGFloat = event.hasPreciseScrollingDeltas ? 22 : 1
        scrollAccumulator += delta
        if scrollAccumulator <= -threshold {
            scrollAccumulator = 0
            onStep?(1)
        } else if scrollAccumulator >= threshold {
            scrollAccumulator = 0
            onStep?(-1)
        }
    }
    override func keyDown(with event: NSEvent) {
        if !(firstResponder is NSTextView), !(firstResponder is any FloatingDragExcluding), event.modifierFlags.intersection([.command, .control, .option]).isEmpty {
            if event.keyCode == 123 || event.keyCode == 126 { onStep?(-1); return }
            if event.keyCode == 124 || event.keyCode == 125 { onStep?(1); return }
            if event.keyCode == 36 { onOpen?(); return }
        }
        super.keyDown(with: event)
    }
}
