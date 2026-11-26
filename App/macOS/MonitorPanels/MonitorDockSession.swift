import Foundation
import Observation
import SSHMonCore

typealias MultiHostStripSession = MonitorDockSession

@MainActor
@Observable
final class MonitorDockSession {
    @ObservationIgnored unowned let model: AppModel
    var currentID: UUID?
    var previewID: UUID?
    var held = false
    var paused = false
    var terminalExpanded = false
    var sftpExpanded = false
    var terminalInputFocused = false
    var terminalOpenHostIDs: Set<UUID> = []
    var sftpOpenHostIDs: Set<UUID> = []
    var visibleTerminalTabIDs: [UUID] = []
    var activeTerminalTabID: UUID?
    var monitorCollapsed = false {
        didSet {
            if oldValue != monitorCollapsed {
                changedMonitorLayout?()
            }
        }
    }
    var lastAdvance: TimeInterval = 0
    var query = "" { didSet { changedFilter?() } }
    var alertsOnly = false { didSet { changedFilter?() } }
    var staleRefreshToken: Int = 0 {
        didSet {
            if oldValue != staleRefreshToken, alertsOnly {
                changedFilter?()
            }
        }
    }
    var workspaceExpanded: Bool { terminalExpanded || sftpExpanded }
    @ObservationIgnored var resetDockPosition: (() -> Void)?
    @ObservationIgnored var changedFilter: (() -> Void)?
    var visibleServers: [ServerDefinition] {
        if alertsOnly { _ = staleRefreshToken }
        return model.orderedDockServers.filter { server in
            (query.isEmpty || server.displayName.localizedCaseInsensitiveContains(query) || server.host.localizedCaseInsensitiveContains(query))
                && (!alertsOnly || isAlert(server.id))
        }
    }
    @ObservationIgnored var interaction = MonitorDockInteraction()
    var preferences = MonitorDockPreferences()
    var ids: [UUID] = []
    @ObservationIgnored var changedPreview: (() -> Void)?
    @ObservationIgnored var focusPreview: (() -> Void)?
    @ObservationIgnored var activateTerminal: (() -> Void)?
    @ObservationIgnored var activateSFTP: (() -> Void)?
    @ObservationIgnored var changedWorkspace: (() -> Void)?
    @ObservationIgnored var changedMonitorLayout: (() -> Void)?
    @ObservationIgnored var didPublishInteraction: (() -> Void)?
    @ObservationIgnored var terminalInputIsFocused: (() -> Bool)?
    var now: TimeInterval { ProcessInfo.processInfo.systemUptime }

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

    func publish() {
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
