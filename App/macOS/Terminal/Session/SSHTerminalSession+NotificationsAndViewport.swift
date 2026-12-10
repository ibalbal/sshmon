import AppKit
import Foundation
import SwiftTerm

extension SSHTerminalSession {
    // MARK: - Tab Display Labels

    var tabActivitySubtitle: String {
        TerminalTitleResolver.tabActivitySubtitle(
            status: tabState.status,
            hasStarted: canvasState.hasStarted,
            activityState: tabActivityState,
            activeCommand: tabState.activeCommand,
            compactDirectoryLabel: compactDirectoryLabel
        )
    }

    var tabInlineContext: String? {
        switch status {
        case .idle, .connecting, .daemonRestarting, .failed, .ended:
            return nil
        case .preview, .connected:
            if !activeCommand.isEmpty { return activeCommand }
            let dir = compactDirectoryLabel
            return (!dir.isEmpty && dir != "~") ? dir : nil
        }
    }

    func tabDisplayLabel(
        ordinal: Int = 1,
        sameServerCount: Int = 1,
        isWorkspaceServer: Bool = true,
        hasMultipleServersInBar: Bool = false
    ) -> (badge: String?, primary: String, serverPrefix: String?, isMonospaced: Bool) {
        let isConfirmedInteractiveCLI = tabState.enteredInteractiveCLISession
            || activityMachine.enteredInteractiveCLISession
            || !terminal.getTerminal().keyboardEnhancementFlags.isEmpty
            || oscTitleHint != .none
        return TerminalTitleResolver.tabDisplayLabel(
            status: tabState.status,
            hasStarted: canvasState.hasStarted,
            instanceNumber: instanceNumber,
            tabServerTitle: tabServerTitle,
            activeCommand: tabState.activeCommand,
            foregroundMode: tabState.foregroundMode,
            inAlternateScreen: tabState.inAlternateScreen,
            isConfirmedInteractiveCLI: isConfirmedInteractiveCLI,
            compactDirectoryLabel: compactDirectoryLabel,
            ordinal: ordinal,
            sameServerCount: sameServerCount,
            isWorkspaceServer: isWorkspaceServer,
            hasMultipleServersInBar: hasMultipleServersInBar
        )
    }

    // MARK: - Attention, Notifications & Bell

    var isCurrentlyFocusedByUser: Bool {
        let appActive = isAppActiveOverrideForTesting ?? NSApp.isActive
        let keyWin = terminal.window?.isKeyWindow ?? false
        return appActive && isPresented && keyWin
    }

    func requestUserAttentionIfUnfocused() {
        guard !isCurrentlyFocusedByUser else { return }
        if let onRequestUserAttentionForTesting {
            onRequestUserAttentionForTesting(.informationalRequest)
        } else {
            _ = NSApp.requestUserAttention(.informationalRequest)
        }
    }

    func emitTerminalNotification(kind: TerminalNotificationPayload.Kind, title: String, body: String) {
        let rootTabID = owningSplitContainer?.primarySessionID ?? id
        let payload = TerminalNotificationPayload(
            kind: kind,
            hostID: server.id,
            tabID: rootTabID,
            paneID: id,
            hostName: server.displayName,
            title: title,
            body: body
        )
        onTerminalNotification?(payload)
    }

    func handleOSC777Notification(title: String, body: String) {
        let cleanTitle = cleanLabel(title).trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanBody = cleanLabel(body).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanTitle.isEmpty || !cleanBody.isEmpty else { return }
        if !isPresented && !hasUnreadOutput {
            hasUnreadOutput = true
        }
        requestUserAttentionIfUnfocused()
        emitTerminalNotification(
            kind: .osc777,
            title: cleanTitle.isEmpty ? "终端通知" : cleanTitle,
            body: cleanBody.isEmpty ? cleanLabel(server.displayName) : cleanBody
        )
    }

    func triggerBell() {
        if !isPresented && !hasUnreadOutput { hasUnreadOutput = true }
        if visualBellEnabled {
            terminal.triggerVisualBellFlash(duration: SSHShellView.visualBellDurationSeconds)
        }
        requestUserAttentionIfUnfocused()
        bellTask?.cancel()
        if !bellActive { bellActive = true }
        let token = UUID()
        bellToken = token
        bellTask = Task { @MainActor [weak self] in
            defer {
                if let self, self.bellToken == token { self.bellTask = nil }
            }
            do { try await Task.sleep(for: .milliseconds(220)) } catch { return }
            guard let self, !Task.isCancelled, self.bellToken == token else { return }
            self.bellActive = false
        }
    }

    func markRead() {
        if hasUnreadOutput { hasUnreadOutput = false }
        if hasCompletedUnreadTask { hasCompletedUnreadTask = false }
    }

    // MARK: - Viewport, Scrollback & Delegate Geometry

    func copyOutput() { terminal.copy(NSNull()) }
    func findInOutput() { terminal.findInOutput() }

    func returnToLatest() {
        terminal.returnToLatest()
        updateViewport(offset: 0, newOutput: false)
        terminal.requestFocusWhenAttached()
    }

    func updateViewport(offset: Int, newOutput: Bool) {
        if historyOffset != offset { historyOffset = offset }
        let pending = offset > 0 && (hasNewOutput || newOutput)
        if hasNewOutput != pending { hasNewOutput = pending }
        refreshStickyCommandBanner()
    }

    func clearScreen() {
        returnToLatest()
        if terminal.isAlternateScreen {
            if status == .connected && terminal.acceptsShellInput {
                terminal.send(source: terminal, data: [0x0C][...])
            }
            return
        }
        if status == .connected && terminal.acceptsShellInput {
            terminal.feed(text: "\u{1b}[3J")
            terminal.send(source: terminal, data: [0x0C][...])
        } else {
            terminal.feed(text: "\u{1b}[3J\u{1b}[2J\u{1b}[H")
        }
        refreshStickyCommandBanner()
    }

    func refreshDimensions() {
        columns = terminal.getTerminal().cols
        rows = terminal.getTerminal().rows
        if !terminal.geometrySuspended {
            terminal.syncPtyWindowSizeIfNeeded()
        }
        if let companions = _splitContainer?.companions {
            for companion in companions {
                companion.columns = companion.terminal.getTerminal().cols
                companion.rows = companion.terminal.getTerminal().rows
                if !companion.terminal.geometrySuspended {
                    companion.terminal.syncPtyWindowSizeIfNeeded()
                }
            }
        }
    }

    func sizeChanged(source: LocalProcessTerminalView, newCols: Int, newRows: Int) {
        columns = newCols
        rows = newRows
    }
}
