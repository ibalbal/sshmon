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
        weak var activeWorkspace: WorkspaceWindowController?
        weak var activeSession: SSHTerminalSession?
        var tabs: [SSHTerminalSession] = []
        var availableServers: [ServerDefinition] = []
        var selectTab: ((UUID) -> Void)?
        var openServerTab: ((UUID) -> Void)?
        var toggleSFTP: (() -> Void)?
    }

    static let shared = TerminalCommandPaletteController()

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
    @ObservationIgnored var onExecutedCommandForTesting: ((String, Bool) -> Void)?

    init(snippetStore: TerminalSnippetStore = .shared) {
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
        preferredSession: SSHTerminalSession? = nil,
        activeWorkspace: WorkspaceWindowController? = nil,
        showPanel: Bool = true
    ) {
        let keyWin = NSApp.keyWindow
        let activeWorkbench = model.workbenchWindow(for: keyWin) ?? model.workbenchWindowController
        let workspace: WorkspaceWindowController? = activeWorkspace
            ?? (model.workbenchWindow(for: keyWin) == nil ? model.workspaceWindow(for: keyWin) : nil)
        let wbSession: SSHTerminalSession? = activeWorkbench.flatMap { wb in
            guard case .remote(let tabID, let paneID) = model.resolveWorkbenchStage(in: wb.state).terminal,
                  let remote = model.session(byTabID: tabID) else {
                return nil
            }
            return remote.splitContainer.session(for: paneID) ?? remote
        }
        let resolvedSession = preferredSession
            ?? workspace?.terminalSession?.splitContainer.displaySession
            ?? workspace?.terminalSession
            ?? wbSession
            ?? model.selectedID.flatMap { model.existingTerminalSession(for: $0) }
        let openTabs = workspace?.openTabs ?? model.terminalSessions

        var ctx = PresentationContext()
        ctx.model = model
        ctx.activeWorkspace = workspace
        ctx.activeSession = resolvedSession
        ctx.tabs = openTabs
        ctx.availableServers = model.orderedDockServers.isEmpty ? model.servers : model.orderedDockServers
        ctx.selectTab = { [weak workspace, weak activeWorkbench, weak model] tabID in
            if let workspace, workspace.hasOpenTab(tabID) {
                workspace.selectTab(tabID)
            } else if let model,
                      let local = model.workbenchState.localSessions.first(where: { $0.id == tabID }) {
                model.selectWorkbenchSession(nodeID: local.nodeID, sessionID: local.id, in: activeWorkbench)
            } else {
                model?.focusTerminalTarget(hostID: nil, tabID: tabID, paneID: nil)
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
            } else if let model, let hostID = resolvedSession?.server.id ?? activeWorkbench?.state.selectedNodeID ?? model.selectedID,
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
        selectTab: @escaping (UUID) -> Void,
        openServerTab: @escaping (UUID) -> Void,
        toggleSFTP: @escaping () -> Void,
        showPanel: Bool = true
    ) {
        var ctx = PresentationContext()
        ctx.activeSession = activeSession?.splitContainer.displaySession ?? activeSession
        ctx.tabs = tabs
        ctx.availableServers = availableServers
        ctx.selectTab = selectTab
        ctx.openServerTab = openServerTab
        ctx.toggleSFTP = toggleSFTP
        activateWithContext(ctx, showPanel: showPanel)
    }

    private func activateWithContext(_ nextContext: PresentationContext, showPanel: Bool) {
        if let keyWin = NSApp.keyWindow, keyWin !== panel {
            previousWindow = keyWin
            previousFirstResponder = keyWin.firstResponder
        } else if let termWin = nextContext.activeSession?.terminal.window {
            previousWindow = termWin
            previousFirstResponder = nextContext.activeSession?.terminal
        }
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
        dismiss()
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
                dismiss()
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
        let cleaned = command.trimmingCharacters(in: .newlines)
        guard !cleaned.isEmpty else { return }
        onExecutedCommandForTesting?(cleaned, execute)
        if let active = context.activeSession {
            active.sendShellCommand(cleaned, execute: execute)
            return
        }
        if let model = context.model,
           let hostID = context.activeWorkspace?.currentHostID ?? model.selectedID ?? model.orderedDockServers.first?.id {
            model.runTerminalCommand(for: hostID, command: cleaned, execute: execute)
        }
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
