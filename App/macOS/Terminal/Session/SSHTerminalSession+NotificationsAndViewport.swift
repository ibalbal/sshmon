import AppKit
import Foundation
import SSHMonCore
import SwiftTerm

extension SSHTerminalSession {
    // MARK: - Tab Display Labels

    var tabActivitySubtitle: String {
        TerminalSessionPresentation.tabActivitySubtitle(
            status: tabState.status,
            hasStarted: canvasState.hasStarted,
            isHistoryOnly: isHistoryOnly,
            isObserverReadOnly: isObserverReadOnly,
            controllerDeviceName: controllerDeviceName,
            activityState: tabActivityState,
            activeCommand: tabState.activeCommand,
            compactDirectoryLabel: compactDirectoryLabel
        )
    }

    var tabInlineContext: String? {
        if isHistoryOnly {
            if !activeCommand.isEmpty { return activeCommand }
            let dir = compactDirectoryLabel
            return (!dir.isEmpty && dir != "~") ? dir : "上次画面"
        }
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
        TerminalSessionPresentation.tabDisplayLabel(
            status: tabState.status,
            hasStarted: canvasState.hasStarted,
            isHistoryOnly: isHistoryOnly,
            instanceNumber: instanceNumber,
            tabServerTitle: tabServerTitle,
            activeCommand: tabState.activeCommand,
            inAlternateScreen: tabState.inAlternateScreen,
            activityState: tabState.activityState,
            compactDirectoryLabel: compactDirectoryLabel,
            ordinal: ordinal,
            sameServerCount: sameServerCount,
            isWorkspaceServer: isWorkspaceServer,
            hasMultipleServersInBar: hasMultipleServersInBar
        )
    }

    // MARK: - Attention, Notifications & Bell

    var isCurrentlyFocusedByUser: Bool {
        let keyWin = terminal.window?.isKeyWindow ?? false
        return NSApp.isActive && isPresented && keyWin
    }

    func requestUserAttentionIfUnfocused() {
        guard !isCurrentlyFocusedByUser else { return }
        _ = NSApp.requestUserAttention(.informationalRequest)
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

    // MARK: - Viewport, Scrollback & Dimensions

    func copyOutput() { terminal.copy(NSNull()) }
    func findInOutput() { terminal.findInOutput() }

    func returnToLatest() {
        terminal.returnToLatest()
        updateViewport(offset: 0, newOutput: false)
        terminal.requestFocusWhenAttached()
    }

    func updateViewport(offset: Int, newOutput: Bool) {
        if historyOffset != offset { historyOffset = offset }
        let scrolled = offset > 0
        if overlayState.isScrolledBack != scrolled { overlayState.isScrolledBack = scrolled }
        let pending = scrolled && (hasNewOutput || newOutput)
        if hasNewOutput != pending { hasNewOutput = pending }
        refreshStickyCommandBanner()
    }

    func clearScreen() {
        returnToLatest()
        guard let activeCore = core else { return }
        if !terminal.isAlternateScreen {
            activeCore.clearScrollback()
        }
        if (status == .connected || status == .preview), activeCore.state.canWrite {
            activeCore.send(.bytes(Data([0x0C])))
        }
        refreshStickyCommandBanner()
    }

    func refreshDimensions() {
        let layout = terminal.currentLayout
        if columns != layout.columns { columns = layout.columns }
        if rows != layout.rows { rows = layout.rows }
        if let companions = _splitContainer?.companions {
            for companion in companions {
                let compLayout = companion.terminal.currentLayout
                if companion.columns != compLayout.columns { companion.columns = compLayout.columns }
                if companion.rows != compLayout.rows { companion.rows = compLayout.rows }
            }
        }
    }
}
