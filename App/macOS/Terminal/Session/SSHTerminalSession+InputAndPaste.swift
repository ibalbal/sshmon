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

    func toggleOptionAsMeta() {
        optionAsMeta.toggle()
        terminal.optionAsMetaKey = optionAsMeta
        if let companions = _splitContainer?.companions {
            for companion in companions where companion.optionAsMeta != optionAsMeta {
                companion.optionAsMeta = optionAsMeta
                companion.terminal.optionAsMetaKey = optionAsMeta
            }
        }
        if !isDemo {
            SSHTerminalAppearance.savePreferredOptionAsMeta(optionAsMeta, defaults: appearanceStore.defaults)
            NotificationCenter.default.post(name: Self.preferencesDidChangeNotification, object: self)
        }
    }

    func toggleConfirmMultilinePaste() {
        confirmMultilinePaste.toggle()
        terminal.confirmMultilinePasteEnabled = confirmMultilinePaste
        if !confirmMultilinePaste { pendingMultilinePaste = nil }
        if let companions = _splitContainer?.companions {
            for companion in companions where companion.confirmMultilinePaste != confirmMultilinePaste {
                companion.confirmMultilinePaste = confirmMultilinePaste
                companion.terminal.confirmMultilinePasteEnabled = confirmMultilinePaste
                if !confirmMultilinePaste { companion.pendingMultilinePaste = nil }
            }
        }
        if !isDemo {
            SSHTerminalAppearance.savePreferredConfirmMultilinePaste(confirmMultilinePaste, defaults: appearanceStore.defaults)
            NotificationCenter.default.post(name: Self.preferencesDidChangeNotification, object: self)
        }
    }

    func toggleCopyOnSelect() {
        copyOnSelect.toggle()
        terminal.copyOnSelectEnabled = copyOnSelect
        if let companions = _splitContainer?.companions {
            for companion in companions where companion.copyOnSelect != copyOnSelect {
                companion.copyOnSelect = copyOnSelect
                companion.terminal.copyOnSelectEnabled = copyOnSelect
            }
        }
        if !isDemo {
            SSHTerminalAppearance.savePreferredCopyOnSelect(copyOnSelect, defaults: appearanceStore.defaults)
            NotificationCenter.default.post(name: Self.preferencesDidChangeNotification, object: self)
        }
    }

    func toggleAllowOSC52Clipboard() {
        let next: TerminalOSC52Policy = (osc52Policy == .block) ? .allow : .block
        setOSC52Policy(next)
    }

    func toggleAllowMouseReporting() {
        allowMouseReporting.toggle()
        terminal.allowMouseReporting = allowMouseReporting
        if let companions = _splitContainer?.companions {
            for companion in companions where companion.allowMouseReporting != allowMouseReporting {
                companion.allowMouseReporting = allowMouseReporting
                companion.terminal.allowMouseReporting = allowMouseReporting
            }
        }
        if !isDemo {
            SSHTerminalAppearance.savePreferredAllowMouseReporting(allowMouseReporting, defaults: appearanceStore.defaults)
            NotificationCenter.default.post(name: Self.preferencesDidChangeNotification, object: self)
        }
    }

    func toggleAllowRightClickMouseReporting() {
        allowRightClickMouseReporting.toggle()
        terminal.allowRightClickMouseReporting = allowRightClickMouseReporting
        if let companions = _splitContainer?.companions {
            for companion in companions where companion.allowRightClickMouseReporting != allowRightClickMouseReporting {
                companion.allowRightClickMouseReporting = allowRightClickMouseReporting
                companion.terminal.allowRightClickMouseReporting = allowRightClickMouseReporting
            }
        }
        if !isDemo {
            SSHTerminalAppearance.savePreferredRightClickMouseReporting(allowRightClickMouseReporting, defaults: appearanceStore.defaults)
            NotificationCenter.default.post(name: Self.preferencesDidChangeNotification, object: self)
        }
    }

    func resetTerminalState() {
        terminal.resetTerminalModesPreservingHistory()
        terminal.window?.makeFirstResponder(terminal)
    }

    func flashCopiedBanner() {
        copiedBannerTask?.cancel()
        if !copiedBannerVisible { copiedBannerVisible = true }
        let token = UUID()
        copiedBannerToken = token
        copiedBannerTask = Task { @MainActor [weak self] in
            defer {
                if let self, self.copiedBannerToken == token { self.copiedBannerTask = nil }
            }
            do { try await Task.sleep(for: .milliseconds(1_200)) } catch { return }
            guard let self, !Task.isCancelled, self.copiedBannerToken == token else { return }
            if self.copiedBannerVisible { self.copiedBannerVisible = false }
        }
    }

    func stageMultilinePaste(_ pending: PendingTerminalPaste) {
        pendingMultilinePaste = pending
    }

    func confirmPendingMultilinePaste(disableFuturePrompts: Bool = false) {
        guard let staged = pendingMultilinePaste else { return }
        pendingMultilinePaste = nil
        if disableFuturePrompts && confirmMultilinePaste {
            confirmMultilinePaste = false
            terminal.confirmMultilinePasteEnabled = false
            if let companions = _splitContainer?.companions {
                for companion in companions where companion.confirmMultilinePaste {
                    companion.confirmMultilinePaste = false
                    companion.terminal.confirmMultilinePasteEnabled = false
                    companion.pendingMultilinePaste = nil
                }
            }
            if !isDemo {
                SSHTerminalAppearance.savePreferredConfirmMultilinePaste(false, defaults: appearanceStore.defaults)
                NotificationCenter.default.post(name: Self.preferencesDidChangeNotification, object: self)
            }
        }
        Task { @MainActor [weak self] in
            _ = await self?.terminal.confirmPendingMultilinePaste(staged)
        }
    }

    func cancelPendingMultilinePaste() {
        pendingMultilinePaste = nil
        terminal.window?.makeFirstResponder(terminal)
    }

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
