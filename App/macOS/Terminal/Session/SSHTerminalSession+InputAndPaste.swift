import AppKit
import Foundation
import SSHMonCore

extension SSHTerminalSession {
    // MARK: - Keyboard Shortcuts, Input, Target-Bound Paste & Commands

    static func installTabShortcutHandler(
        for session: SSHTerminalSession,
        tabsProvider: @escaping () -> [SSHTerminalSession],
        addSameServerTab: @escaping () -> Void,
        openTabInCurrentDirectory: ((TerminalTabID) -> Void)? = nil,
        closeTab: @escaping (TerminalTabID) -> Void,
        selectTab: @escaping (TerminalTabID) -> Void
    ) {
        let tabID = session.tabID
        if let openTabInCurrentDirectory {
            session.onOpenTabInCurrentDirectory = {
                openTabInCurrentDirectory(tabID)
            }
        }
        session.onTabShortcut = { action in
            switch action {
            case .newSameServerTab:
                addSameServerTab()
            case .closeCurrentTab:
                closeTab(tabID)
            case .stepTab(let delta):
                let list = tabsProvider()
                guard list.count > 1,
                      let currentIdx = list.firstIndex(where: { $0.tabID == tabID }) else { return }
                let nextIdx = (currentIdx + delta % list.count + list.count) % list.count
                let target = list[nextIdx]
                target.splitContainer.markAllRead()
                selectTab(target.tabID)
            case .selectIndex(let oneBased):
                let list = tabsProvider()
                guard !list.isEmpty else { return }
                let targetIdx = oneBased == 9 ? (list.count - 1) : (oneBased - 1)
                guard list.indices.contains(targetIdx) else { return }
                let target = list[targetIdx]
                target.splitContainer.markAllRead()
                selectTab(target.tabID)
            }
        }
    }

    func toggleOptionAsMeta() { host.toggleOptionAsMeta() }

    func toggleConfirmMultilinePaste() { host.toggleConfirmMultilinePaste() }

    func toggleCopyOnSelect() { host.toggleCopyOnSelect() }

    func toggleAllowOSC52Clipboard() {
        let next: TerminalOSC52Policy = (osc52Policy == .block) ? .allow : .block
        setOSC52Policy(next)
    }

    func toggleAllowMouseReporting() { host.toggleAllowMouseReporting() }

    func toggleAllowRightClickMouseReporting() { host.toggleAllowRightClickMouseReporting() }

    func resetTerminalState() { host.resetTerminalState() }

    func flashCopiedBanner() { host.flashCopiedBanner() }

    func stageMultilinePaste(_ pending: PendingTerminalPaste) { host.stageMultilinePaste(pending) }

    func confirmPendingMultilinePaste(disableFuturePrompts: Bool = false) {
        host.confirmPendingMultilinePaste(disableFuturePrompts: disableFuturePrompts)
    }

    func cancelPendingMultilinePaste() { host.cancelPendingMultilinePaste() }

    func queueInitialDirectory(_ directory: String) {
        let trimmed = directory.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != "~" else { return }
        queuedInitialDirectory = trimmed
        if let activeCore = core, status == .connected, activeCore.state.canWrite,
           let target = activeCore.writeTarget,
           startupSettledAttachmentIdentity == activeCore.currentAttachmentIdentity,
           let cdCmd = TerminalSessionPresentation.buildInitialDirectoryCommand(trimmed) {
            queuedInitialDirectory = nil
            Task { @MainActor in
                _ = await activeCore.deliver(.text("\(cdCmd)\r"), to: target)
            }
        }
    }

    func sendShellCommand(_ rawCommand: String, execute: Bool = true) {
        let hostContainer = owningSplitContainer ?? _splitContainer
        if let container = hostContainer, container.isBroadcastInputEnabled && container.hasSplits {
            container.broadcastShellCommand(rawCommand, execute: execute)
            return
        }
        if let active = hostContainer?.displaySession, active !== self {
            active.sendSinglePaneShellCommand(rawCommand, execute: execute)
            return
        }
        sendSinglePaneShellCommand(rawCommand, execute: execute)
    }

    func sendSinglePaneShellCommand(_ rawCommand: String, execute: Bool = true) {
        let sanitized = String(rawCommand.unicodeScalars.filter { $0 != "\r" && $0 != "\n" && $0 != "\0" })
        guard !sanitized.isEmpty else { return }
        if isDemo {
            showPreview()
            if let summary = TerminalSessionPresentation.summarizeSubmittedCommand(sanitized) {
                activeCommand = summary
            }
            if let activeCore = core,
               activeCore.state.canWrite,
               let target = activeCore.writeTarget,
               startupSettledAttachmentIdentity == activeCore.currentAttachmentIdentity {
                let payload = execute ? "\(sanitized)\r" : sanitized
                Task { @MainActor in
                    _ = await activeCore.deliver(.text(payload), to: target)
                }
            } else {
                queuedCommandAfterConnect = (sanitized, execute)
            }
            return
        }
        if canSubmitShellCommand, let activeCore = core, let target = activeCore.writeTarget {
            let payload = execute ? "\(sanitized)\r" : sanitized
            Task { @MainActor in
                _ = await activeCore.deliver(.text(payload), to: target)
            }
            terminal.window?.makeFirstResponder(terminal)
        } else {
            queuedCommandAfterConnect = (sanitized, execute)
            if status != .connecting { start(focusOnConnect: true) }
        }
    }

    var canSubmitShellCommand: Bool {
        status == .connected
            && terminal.acceptsShellInput
            && writeTarget != nil
            && startupSettledAttachmentIdentity == currentAttachmentIdentity
    }

    func insertEscapedPath(_ path: String) {
        let hostContainer = owningSplitContainer ?? _splitContainer
        if let container = hostContainer {
            let active = container.displaySession
            if active !== self {
                active.insertEscapedPath(path)
                return
            }
        }
        guard status == .connected, terminal.acceptsShellInput, let activeCore = core else { return }
        let escaped = SSHShellView.shellEscapePath(path) + " "
        activeCore.send(.text(escaped))
        terminal.window?.makeFirstResponder(terminal)
    }
}
