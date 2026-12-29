import AppKit
import Foundation
import SSHMonCore
import SSHMonSSHMac

/// Immutable target snapshot captured at Bar request start so command generation, software actions,
/// and terminal delivery stay strictly bound to the exact same tab, pane, session, and `TerminalWriteTarget`.
struct MacCopilotBoundTarget: Equatable, Sendable {
    let tabID: TerminalTabID?
    let paneID: TerminalPaneID
    let sessionID: UUID
    let remoteServerID: UUID?
    let writeTarget: TerminalWriteTarget?
    let hostScope: String
    let hostDisplayName: String
    let workingDirectory: String
    let capturedFullPromptInput: String
    let capturedPromptProvenEmpty: Bool
}

/// Unified read/control adapter bridging either a local `This Mac` (`LocalPTYSession`) pane or a remote
/// `SSHTerminalSession` pane into `MacCopilotCoordinator`.
@MainActor
struct MacCopilotPaneAttachment {
    let tabID: TerminalTabID?
    let paneID: TerminalPaneID
    let remoteServerID: UUID?
    let hostScope: String
    let hostDisplayName: String
    let isLocalMac: Bool
    let workingDirectory: String
    let core: () -> TerminalSessionCore?
    let writeTarget: () -> TerminalWriteTarget?
    let canAcceptInput: () -> Bool
    let buildHostProfile: ([String]) -> AirTTYCopilotHostProfile
    let focusTerminalFirstResponder: () -> Void
    let clearScreen: () -> Void
    let adjustFontSize: (CGFloat) -> Void
    let applyTheme: (TerminalColorTheme) -> Void

    static func forLocal(_ session: LocalPTYSession, tabID: TerminalTabID? = nil) -> MacCopilotPaneAttachment {
        let cwd = session.workingDirectory
        let isWritable: () -> Bool = {
            !session.isDemo
                && session.isRunning
                && session.sessionState?.canWrite == true
                && !session.isObserverReadOnly
        }
        return MacCopilotPaneAttachment(
            tabID: tabID,
            paneID: session.id,
            remoteServerID: nil,
            hostScope: "local",
            hostDisplayName: "This Mac",
            isLocalMac: true,
            workingDirectory: cwd,
            core: { session.core },
            writeTarget: { isWritable() ? session.writeTarget : nil },
            canAcceptInput: { isWritable() && session.writeTarget != nil },
            buildHostProfile: { history in
                AirTTYCopilotHostContextProbe.buildLocalMacProfile(
                    workingDirectory: session.workingDirectory,
                    history: history
                )
            },
            focusTerminalFirstResponder: {
                session.terminal.window?.makeFirstResponder(session.terminal)
            },
            clearScreen: { session.clearScreen() },
            adjustFontSize: { session.changeFont(by: $0) },
            applyTheme: { session.selectTheme($0) }
        )
    }

    static func forRemote(
        _ session: SSHTerminalSession,
        hostState: HostState?,
        tabID: TerminalTabID? = nil
    ) -> MacCopilotPaneAttachment {
        let pane = session
        let resolvedTabID = tabID ?? pane.owningSplitContainer?.id ?? pane.tabID
        let dir = pane.fullRemoteDirectory.isEmpty ? pane.remoteDirectory : pane.fullRemoteDirectory
        let cwd = dir.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "~" : dir
        let hostName = cleanLabel(pane.server.displayName)
        let scope = pane.server.id.uuidString
        let isWritable: () -> Bool = {
            !pane.isDemo
                && pane.status == .connected
                && pane.core?.state.canWrite == true
                && !pane.isObserverReadOnly
        }
        return MacCopilotPaneAttachment(
            tabID: resolvedTabID,
            paneID: pane.id,
            remoteServerID: pane.server.id,
            hostScope: scope,
            hostDisplayName: hostName,
            isLocalMac: false,
            workingDirectory: cwd,
            core: { pane.core },
            writeTarget: { isWritable() ? pane.writeTarget : nil },
            canAcceptInput: { isWritable() && pane.writeTarget != nil },
            buildHostProfile: { history in
                AirTTYCopilotHostContextProbe.buildRemoteProfile(
                    username: pane.server.username,
                    hostInfo: hostState?.snapshot?.host,
                    workingDirectory: pane.fullRemoteDirectory.isEmpty ? (pane.remoteDirectory.isEmpty ? cwd : pane.remoteDirectory) : pane.fullRemoteDirectory,
                    history: history
                )
            },
            focusTerminalFirstResponder: {
                pane.terminal.window?.makeFirstResponder(pane.terminal)
            },
            clearScreen: { pane.clearScreen() },
            adjustFontSize: { pane.changeFont(by: $0) },
            applyTheme: { pane.selectTheme($0) }
        )
    }
}
