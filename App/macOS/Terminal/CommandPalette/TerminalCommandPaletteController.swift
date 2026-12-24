import SSHMonShared
import AppKit
import Foundation
import Observation
import SwiftUI
import SSHMonCore

/// Orchestrates the keyboard-first fuzzy Command Palette (`⇧⌘P` / `⌘O`) and parameterized Snippets Vault.
@MainActor
@Observable
final class TerminalCommandPaletteController {
    struct PresentationContext {
        weak var model: AppModel?
        weak var workbench: WorkbenchWindowController?
        weak var activeWorkspace: WorkspaceWindowController?
        weak var activeSession: SSHTerminalSession?
        var sendCommand: ((String, Bool) -> Bool)?
        var tabs: [SSHTerminalSession] = []
        var availableServers: [ServerDefinition] = []
        var selectTab: ((TerminalTabID) -> Void)?
        var openServerTab: ((UUID) -> Void)?
        var toggleSFTP: (() -> Void)?
    }

    static let shared = TerminalCommandPaletteController(snippetStore: TerminalSnippetStore(defaults: AirTTYDataRoot.process.defaults))

    let snippetStore: TerminalSnippetStore
    private(set) var isPresented = false
    var mode: TerminalPaletteMode = .browse
    var query: String = "" {
        didSet {
            if query != oldValue {
                refreshFilteredItems()
            }
        }
    }
    var selectedIndex: Int = 0
    private(set) var allItems: [TerminalPaletteItem] = []
    private(set) var filteredItems: [TerminalPaletteItem] = []

    // Variable prompt state (`{{variable}}` / `{{variable:default}}`)
    var variableValues: [String: String] = [:]
    var quoteVariableValues = false

    // Create snippet form state
    var draftTitle: String = ""
    var draftCommand: String = ""
    var draftCategory: String = "常用运维"
    var draftAutoExecute: Bool = true
    var draftScopeCurrentServerOnly: Bool = false

    @ObservationIgnored var context = PresentationContext()
    @ObservationIgnored private var panel: CommandPalettePanel?
    @ObservationIgnored private weak var previousWindow: NSWindow?
    @ObservationIgnored private weak var previousFirstResponder: NSResponder?
    private(set) var commandError: String?

    init(snippetStore: TerminalSnippetStore) {
        self.snippetStore = snippetStore
    }

    var selectedItem: TerminalPaletteItem? {
        guard filteredItems.indices.contains(selectedIndex) else { return nil }
        return filteredItems[selectedIndex]
    }

    var renderedPreviewForPrompt: String {
        guard case .variablePrompt(let snippet) = mode else { return "" }
        return snippet.render(values: variableValues, shellQuoteValues: quoteVariableValues)
    }

    // MARK: - Presentation Entry Points

    func present(
        model: AppModel,
        in activeWorkbench: WorkbenchWindowController? = nil,
        activeWorkspace: WorkspaceWindowController? = nil,
        showPanel: Bool = true
    ) {
        let workspace = activeWorkbench == nil ? activeWorkspace : nil
        let resolvedSession: SSHTerminalSession?
        if let activeWorkbench {
            if case .remote(let tabID, let paneID) = model.resolveWorkbenchStage(in: activeWorkbench.state).terminal {
                resolvedSession = model.session(byTabID: tabID)?.splitContainer.session(for: paneID)
            } else {
                resolvedSession = nil
            }
        } else {
            resolvedSession = workspace?.terminalSession?.splitContainer.displaySession
        }
        let openTabs = workspace?.openTabs ?? model.terminalSessions

        var ctx = PresentationContext()
        ctx.model = model
        ctx.workbench = activeWorkbench
        ctx.activeWorkspace = workspace
        ctx.activeSession = resolvedSession
        if let wb = activeWorkbench,
           let core = model.activeWorkbenchTerminalCore(in: wb.state, window: wb.window),
           let target = core.writeTarget {
            ctx.sendCommand = { [weak model, weak wb, weak core] command, execute in
                guard let model, let wb, let core,
                      model.activeWorkbenchTerminalCore(in: wb.state, window: wb.window) === core,
                      core.writeTarget == target else { return false }
                let payload = execute ? command + "\r" : command
                Task { @MainActor [weak wb] in
                    guard case .written = await core.deliver(.text(payload), to: target) else {
                        wb?.state.lastLaunchNotice = "终端已变化或不可写，命令未送达。"
                        return
                    }
                }
                return true
            }
        } else if let workspace, let resolvedSession {
            ctx.sendCommand = Self.paneCommand(resolvedSession, in: workspace.window) { [weak workspace, weak resolvedSession] in
                workspace?.terminalSession?.splitContainer.displaySession === resolvedSession
            }
        }
        ctx.tabs = openTabs
        ctx.availableServers = model.orderedDockServers.isEmpty ? model.servers : model.orderedDockServers
        ctx.selectTab = { [weak workspace, weak activeWorkbench, weak model] tabID in
            if let workspace, workspace.hasOpenTab(tabID) {
                workspace.selectTab(tabID)
            } else if let model,
                      let local = model.workbenchApp.localSessions.first(where: { $0.id == tabID }) {
                model.selectWorkbenchSession(nodeID: local.nodeID, sessionID: local.id, in: activeWorkbench)
            } else {
                model?.focusTerminalTarget(hostID: nil, tabID: tabID, paneID: nil, in: activeWorkbench)
            }
        }
        ctx.openServerTab = { [weak workspace, weak activeWorkbench, weak model] serverID in
            if let workspace, workspace.isOpenInDock {
                workspace.openServerTab(serverID)
            } else {
                _ = model?.workbenchRouter.openTerminal(for: serverID, in: activeWorkbench, focus: true)
            }
        }
        ctx.toggleSFTP = { [weak workspace, weak activeWorkbench, weak model, weak resolvedSession] in
            if let workspace {
                workspace.toggleSFTP()
            } else if let model, let hostID = resolvedSession?.server.id ?? activeWorkbench?.state.selectedNodeID,
                      model.states[hostID] != nil {
                _ = model.workbenchRouter.openSFTP(for: hostID, in: activeWorkbench, toggleIfAlreadyShowing: true, focus: true)
            }
        }
        activateWithContext(ctx, showPanel: showPanel)
    }

    func present(
        activeSession: SSHTerminalSession?,
        tabs: [SSHTerminalSession],
        availableServers: [ServerDefinition],
        selectTab: @escaping (TerminalTabID) -> Void,
        openServerTab: @escaping (UUID) -> Void,
        toggleSFTP: @escaping () -> Void,
        showPanel: Bool = true
    ) {
        var ctx = PresentationContext()
        ctx.activeSession = activeSession
        if let activeSession, let window = activeSession.terminal.window {
            ctx.sendCommand = Self.paneCommand(activeSession, in: window) { [weak activeSession] in
                guard let activeSession else { return false }
                let container = activeSession.owningSplitContainer ?? activeSession.splitContainer
                return container.displaySession === activeSession
            }
        }
        ctx.tabs = tabs
        ctx.availableServers = availableServers
        ctx.selectTab = selectTab
        ctx.openServerTab = openServerTab
        ctx.toggleSFTP = toggleSFTP
        activateWithContext(ctx, showPanel: showPanel)
    }

    private static func paneCommand(
        _ session: SSHTerminalSession, in window: NSWindow, isDisplayed: @escaping () -> Bool
    ) -> (String, Bool) -> Bool {
        { [weak session, weak window] command, execute in
            guard let session, let window, window.isVisible, !window.isMiniaturized,
                  isDisplayed(), session.terminal.window === window,
                  !session.terminal.isHiddenOrHasHiddenAncestor else { return false }
            session.sendSinglePaneShellCommand(command, execute: execute)
            return true
        }
    }

    private func activateWithContext(_ nextContext: PresentationContext, showPanel: Bool) {
        if let keyWin = NSApp.keyWindow, keyWin !== panel {
            previousWindow = keyWin
            previousFirstResponder = keyWin.firstResponder
        } else if let termWin = nextContext.activeSession?.terminal.window {
            previousWindow = termWin
            previousFirstResponder = nextContext.activeSession?.terminal
        }
        commandError = nil
        context = nextContext
        mode = .browse
        variableValues = [:]
        quoteVariableValues = false
        allItems = buildCatalogItems()
        if !query.isEmpty {
            query = ""
        } else {
            refreshFilteredItems()
        }
        isPresented = true
        if showPanel {
            showFloatingPanel()
        }
    }

    func rebuildCatalogPreservingQuery() {
        allItems = buildCatalogItems()
        refreshFilteredItems()
    }

    func refreshFilteredItems() {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            filteredItems = allItems
            selectedIndex = 0
            return
        }

        var scored: [(item: TerminalPaletteItem, score: Int)] = []
        scored.reserveCapacity(allItems.count)
        for item in allItems {
            let titleScore = TerminalFuzzyMatcher.match(query: trimmed, in: item.title)?.score
            let fullHaystack = "\(item.title) \(item.subtitle) \(item.searchKeywords) \(item.category.badgeTitle)"
            let fullScore = TerminalFuzzyMatcher.match(query: trimmed, in: fullHaystack)?.score
            guard let best = max(titleScore.map { $0 + 55 } ?? Int.min, fullScore ?? Int.min) as Int?,
                  best > Int.min else {
                continue
            }
            scored.append((item, best + item.category.basePriorityBoost))
        }

        scored.sort { lhs, rhs in
            if lhs.score != rhs.score { return lhs.score > rhs.score }
            return lhs.item.title.localizedStandardCompare(rhs.item.title) == .orderedAscending
        }
        filteredItems = scored.map(\.item)
        selectedIndex = 0
    }

    // MARK: - Keyboard Navigation & Execution

    func moveSelection(by delta: Int) {
        guard !filteredItems.isEmpty else {
            selectedIndex = 0
            return
        }
        let count = filteredItems.count
        selectedIndex = ((selectedIndex + delta) % count + count) % count
    }

    func activateItem(_ item: TerminalPaletteItem, executeOverride: Bool? = nil) {
        if let snippet = item.snippet, snippet.requiresVariableInput {
            beginVariablePrompt(for: snippet)
            return
        }
        let shouldExecute = executeOverride ?? (item.snippet?.autoExecute ?? true)
        item.perform(shouldExecute)
    }

    func activateSelected(executeOverride: Bool? = nil) {
        guard let item = selectedItem else { return }
        activateItem(item, executeOverride: executeOverride)
    }

    func beginVariablePrompt(for snippet: TerminalSnippet) {
        var initial: [String: String] = [:]
        for variable in snippet.variables {
            initial[variable.name] = variable.defaultValue
        }
        variableValues = initial
        quoteVariableValues = false
        mode = .variablePrompt(snippet)
    }

    func confirmVariablePrompt(executeOverride: Bool? = nil) {
        guard case .variablePrompt(let snippet) = mode else { return }
        let rendered = snippet.render(values: variableValues, shellQuoteValues: quoteVariableValues)
        let shouldExecute = executeOverride ?? snippet.autoExecute
        dispatchCommandToTerminal(rendered, execute: shouldExecute)
    }

    func enterCreateSnippetMode() {
        draftTitle = ""
        draftCommand = ""
        draftCategory = "常用运维"
        draftAutoExecute = true
        draftScopeCurrentServerOnly = false
        mode = .createSnippet
    }

    @discardableResult
    func saveDraftSnippet(andRun: Bool = false) -> TerminalSnippet? {
        let trimmedCmd = draftCommand.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedCmd.isEmpty else { return nil }
        let scopeIDs: [UUID]
        if draftScopeCurrentServerOnly, let serverID = context.activeSession?.server.id {
            scopeIDs = [serverID]
        } else {
            scopeIDs = []
        }
        let created = snippetStore.add(
            title: draftTitle,
            commandTemplate: trimmedCmd,
            category: draftCategory,
            autoExecute: draftAutoExecute,
            serverScopeIDs: scopeIDs
        )
        mode = .browse
        rebuildCatalogPreservingQuery()
        if andRun {
            if created.requiresVariableInput {
                beginVariablePrompt(for: created)
            } else {
                dispatchCommandToTerminal(created.commandTemplate, execute: created.autoExecute)
            }
        }
        return created
    }

    func deleteSnippet(_ snippet: TerminalSnippet) {
        snippetStore.delete(id: snippet.id)
        rebuildCatalogPreservingQuery()
    }

    func dispatchCommandToTerminal(_ command: String, execute: Bool) {
        let cleaned = String(command.unicodeScalars.filter { $0 != "\r" && $0 != "\n" && $0 != "\0" })
        guard !cleaned.isEmpty else { return }
        guard context.sendCommand?(cleaned, execute) == true else {
            commandError = "当前窗口没有可用的目标终端。请打开终端后重新选择命令。"
            return
        }
        dismiss()
    }

    func handleEscape() {
        switch mode {
        case .variablePrompt, .createSnippet:
            mode = .browse
        case .browse:
            if !query.isEmpty {
                query = ""
            } else {
                dismiss()
            }
        }
    }

    func dismiss() {
        isPresented = false
        mode = .browse
        panel?.orderOut(nil)
        if let prevWin = previousWindow, prevWin.isVisible {
            prevWin.makeKeyAndOrderFront(nil)
            if let responder = previousFirstResponder {
                prevWin.makeFirstResponder(responder)
            } else if let shell = context.activeSession?.terminal {
                prevWin.makeFirstResponder(shell)
            }
        }
    }

    private func showFloatingPanel() {
        let panelSize = NSSize(width: 600, height: 430)
        let anchorScreen = previousWindow?.screen ?? NSScreen.main
        let visibleFrame = anchorScreen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let originX: CGFloat
        let originY: CGFloat
        if let hostFrame = previousWindow?.frame, hostFrame.width >= 480 {
            originX = round(hostFrame.midX - panelSize.width / 2)
            originY = round(min(visibleFrame.maxY - panelSize.height - 24, hostFrame.maxY - panelSize.height - 56))
        } else {
            originX = round(visibleFrame.midX - panelSize.width / 2)
            originY = round(visibleFrame.midY - panelSize.height / 2 + 80)
        }
        let targetRect = NSRect(origin: NSPoint(x: originX, y: max(visibleFrame.minY + 24, originY)), size: panelSize)

        let palettePanel: CommandPalettePanel
        if let existing = panel {
            palettePanel = existing
            palettePanel.setFrame(targetRect, display: true)
        } else {
            let created = CommandPalettePanel(contentRect: targetRect)
            created.onEscapePressed = { [weak self] in self?.handleEscape() }
            created.onDidResignKey = { [weak self] in
                guard let self, self.isPresented else { return }
                self.dismiss()
            }
            let hosting = NSHostingView(rootView: TerminalCommandPaletteView(controller: self).withAppLanguageEnvironment())
            hosting.frame = NSRect(origin: .zero, size: panelSize)
            hosting.autoresizingMask = [.width, .height]
            created.contentView = hosting
            panel = created
            palettePanel = created
        }
        palettePanel.makeKeyAndOrderFront(nil)
    }
}
