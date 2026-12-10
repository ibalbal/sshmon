import AppKit
import Foundation
import SSHMonCore

extension SSHTerminalSession {
    // MARK: - Keyboard Shortcuts, Input, Paste & Commands

    static func installTabShortcutHandler(
        for session: SSHTerminalSession,
        tabsProvider: @escaping () -> [SSHTerminalSession],
        addSameServerTab: @escaping () -> Void,
        openTabInCurrentDirectory: ((UUID) -> Void)? = nil,
        closeTab: @escaping (UUID) -> Void,
        selectTab: @escaping (UUID) -> Void
    ) {
        let sessionID = session.id
        if let openTabInCurrentDirectory {
            session.onOpenTabInCurrentDirectory = {
                openTabInCurrentDirectory(sessionID)
            }
        }
        session.onTabShortcut = { action in
            switch action {
            case .newSameServerTab:
                addSameServerTab()
            case .closeCurrentTab:
                closeTab(sessionID)
            case .stepTab(let delta):
                let list = tabsProvider()
                guard list.count > 1,
                      let currentIdx = list.firstIndex(where: { $0.id == sessionID }) else { return }
                let nextIdx = (currentIdx + delta % list.count + list.count) % list.count
                let target = list[nextIdx]
                target.splitContainer.markAllRead()
                selectTab(target.id)
            case .selectIndex(let oneBased):
                let list = tabsProvider()
                guard !list.isEmpty else { return }
                let targetIdx = oneBased == 9 ? (list.count - 1) : (oneBased - 1)
                guard list.indices.contains(targetIdx) else { return }
                let target = list[targetIdx]
                target.splitContainer.markAllRead()
                selectTab(target.id)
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
            SSHTerminalAppearance.savePreferredOptionAsMeta(optionAsMeta)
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
            SSHTerminalAppearance.savePreferredConfirmMultilinePaste(confirmMultilinePaste)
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
            SSHTerminalAppearance.savePreferredCopyOnSelect(copyOnSelect)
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
            SSHTerminalAppearance.savePreferredAllowMouseReporting(allowMouseReporting)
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
            SSHTerminalAppearance.savePreferredRightClickMouseReporting(allowRightClickMouseReporting)
            NotificationCenter.default.post(name: Self.preferencesDidChangeNotification, object: self)
        }
    }

    func resetTerminalState() {
        terminal.resetLocalTerminalState()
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

    func stageMultilinePaste(_ text: String) {
        guard !text.isEmpty else { return }
        let lines = text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .components(separatedBy: "\n")
        let nonEmpty = lines.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        let count = max(1, nonEmpty.count)
        let preview = nonEmpty.prefix(2).joined(separator: "  ↵  ")
        pendingMultilinePaste = PendingMultilinePaste(
            text: text,
            lineCount: count,
            preview: String(cleanLabel(preview).prefix(120))
        )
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
                SSHTerminalAppearance.savePreferredConfirmMultilinePaste(false)
                NotificationCenter.default.post(name: Self.preferencesDidChangeNotification, object: self)
            }
        }
        terminal.sendPasteTextDirectly(staged.text)
    }

    func cancelPendingMultilinePaste() {
        pendingMultilinePaste = nil
        terminal.window?.makeFirstResponder(terminal)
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
            recordSubmittedCommandLine("deploy@\(cleanLabel(server.displayName)):~$ \(sanitized)")
            terminal.feed(text: "\(sanitized)\r\n")
            return
        }
        if canSubmitShellCommand {
            submitShellCommand((sanitized, execute), scope: .interactive)
        } else {
            queueShellCommand((sanitized, execute))
            if status != .connecting { start(focusOnConnect: true) }
        }
    }

    var canSubmitShellCommand: Bool {
        status == .connected && terminal.acceptsShellInput && pendingShellStartup == nil
    }

    func queueShellCommand(_ command: QueuedShellCommand) {
        if pendingShellStartup != nil {
            pendingShellStartup?.command = command
        } else {
            queuedCommandAfterConnect = command
        }
    }

    func submitShellCommand(_ command: QueuedShellCommand, scope: SSHShellView.InputScope) {
        let payload = command.execute ? "\(command.command)\r" : command.command
        if command.execute { recordSubmittedCommandLine("$ \(command.command)") }
        terminal.sendBroadcastBytes(Array(payload.utf8)[...], scope: scope)
        terminal.window?.makeFirstResponder(terminal)
    }

    func completeShellStartupIfReady() {
        guard let startup = pendingShellStartup, let readiness = startup.readiness,
              startup.generation == connectionDriver.generation, status == .connected,
              terminal.acceptsShellInput else { return }
        pendingShellStartup = nil
        if readiness == .firstOutput, startup.automaticallyInject, shellIntegrationAutoInject,
           persistentSessionMode == .off, !hasReceivedNativeOSC133, !hasInjectedShellIntegration {
            injectShellIntegrationHook(silentToast: true)
        }
        if let command = startup.command { submitShellCommand(command, scope: .currentAttachment) }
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
        guard status == .connected && terminal.acceptsShellInput else { return }
        let escaped = "'" + path.replacingOccurrences(of: "'", with: "'\\''") + "' "
        terminal.sendSessionBytes(Array(escaped.utf8))
        terminal.window?.makeFirstResponder(terminal)
    }
}
