import Foundation
import Observation
import SSHMonCore
import SwiftTerm

/// Session-owned barrier protecting a split pane whose broadcast paste failed or was skipped:
/// suppresses follow-up broadcast input (including Enter) for that command even across window
/// close (`unbindSurface()`) and reopen, until the command terminator is consumed or direct
/// non-broadcast input / teardown clears it.
enum TerminalBroadcastPasteBarrier: Equatable, Sendable {
    case awaitingCommandEnd
    case awaitingTerminatorRelease(TerminalFunctionalKey?)

    static func consume(
        _ barrier: TerminalBroadcastPasteBarrier?,
        for input: TerminalInput
    ) -> (blocked: Bool, next: TerminalBroadcastPasteBarrier?) {
        guard let barrier else { return (false, nil) }
        switch barrier {
        case .awaitingCommandEnd:
            if let terminator = commandTerminator(for: input) {
                return (true, .awaitingTerminatorRelease(terminator))
            }
            return (true, .awaitingCommandEnd)
        case .awaitingTerminatorRelease(let expectedKey):
            if case .key(let event) = input, event.eventType == .release {
                if expectedKey == nil || event.key == expectedKey.map({ .functional($0) }) {
                    return (true, nil)
                }
            }
            return (false, nil)
        }
    }

    private static func commandTerminator(for input: TerminalInput) -> TerminalFunctionalKey?? {
        switch input {
        case .key(let event):
            guard event.eventType != .release else { return nil }
            if event.key == .functional(.enter) {
                return .some(.enter)
            }
            if event.modifiers.contains(.ctrl),
               case .unicode(let scalar) = event.key,
               scalar == 0x63 || scalar == 0x43 || scalar == 0x75 || scalar == 0x55 || scalar == 0x64 || scalar == 0x44 {
                return .some(nil)
            }
            return nil
        case .text(let text):
            return (text.contains("\r") || text.contains("\n")) ? .some(nil) : nil
        case .bytes(let data):
            return (data.contains(0x0D) || data.contains(0x0A) || data.contains(0x03)) ? .some(nil) : nil
        case .mouse, .focus:
            return nil
        }
    }
}

/// Single-owner contract for per-pane broadcast paste barrier storage (`SSHTerminalSession`).
/// `SSHShellView` holds only a weak reference and never owns or wipes this state on surface unbind.
@MainActor
protocol MacTerminalBroadcastBarrierOwning: AnyObject {
    var broadcastPasteBarrier: TerminalBroadcastPasteBarrier? { get set }
}

extension SSHTerminalSession {
    enum Status: Equatable, Sendable {
        case idle
        case preview
        case connecting
        case daemonRestarting
        case connected
        case ended
        case failed
    }

    typealias QueuedShellCommand = (command: String, execute: Bool)

    enum LifecycleNotice: Equatable, Sendable {
        case closeDenied(reason: String)
        case terminationUnconfirmed(message: String)
        case removalFailed(hostExitConfirmed: Bool)
        case targetChanged
    }

    enum TabActivityState: Equatable, Sendable {
        case unstarted
        case connecting
        case idlePrompt
        case runningCommand
        case waitingApproval
        case interactiveIdle
        case interactiveTUI
        case abnormal
    }

    typealias TerminalOSC52Policy = SSHMonCore.TerminalOSC52Policy

    struct PendingOSC52ClipboardRequest: Equatable, Sendable {
        let text: String
        let byteCount: Int
        let preview: String
    }

    struct PendingLocalhostForwardRequest: Equatable, Sendable {
        let originalURL: URL
        let remotePort: Int
        let displayURLText: String
    }

    struct EphemeralPortForward: Identifiable, Equatable, Sendable {
        var id: Int { remotePort }
        let ruleID: UUID
        let localPort: Int
        let remotePort: Int
        let localURL: URL
    }

    @MainActor
    @Observable
    final class CanvasViewState {
        var hasStarted: Bool
        var colorTheme: TerminalColorTheme

        init(hasStarted: Bool = false, colorTheme: TerminalColorTheme) {
            self.hasStarted = hasStarted
            self.colorTheme = colorTheme
        }
    }

    @MainActor
    @Observable
    final class ViewportDimensionsState {
        var columns = 80
        var rows = 24
    }

    /// Isolates transient scroll/overlay/reconnect/paste/toast UI state from tab strip & canvas structure.
    @MainActor
    @Observable
    final class ViewportOverlayState {
        var historyOffset = 0
        var isScrolledBack = false
        var hasNewOutput = false
        var canCopy = false
        var copiedBannerVisible = false
        var statusToastMessage: String?
        var reconnectStartedAt: ContinuousClock.Instant?
        var isAutoReconnecting: Bool { reconnectStartedAt != nil }
        var pendingMultilinePaste: PendingTerminalPaste?
        var pendingOSC52Clipboard: PendingOSC52ClipboardRequest?
        var pendingLocalhostForward: PendingLocalhostForwardRequest?
        var activeEphemeralForwards: [EphemeralPortForward] = []
        var stickyCommandBanner: TerminalStickyCommandBanner?
    }

    static let maxActiveCommandLength = TerminalSessionPresentation.maxActiveCommandLength
    static let preferencesDidChangeNotification = Notification.Name("SSHTerminalPreferencesDidChange")

    enum TabShortcutAction: Equatable {
        case newSameServerTab
        case closeCurrentTab
        case stepTab(Int)
        case selectIndex(Int)
    }

    static func buildInitialDirectoryCommand(_ directory: String) -> String? {
        TerminalSessionPresentation.buildInitialDirectoryCommand(directory)
    }

    static func shortenDirectory(_ raw: String, username: String = "") -> String {
        TerminalSessionPresentation.shortenDirectory(raw, username: username)
    }
}

extension SSHMonCore.TerminalOSC52Policy {
    var title: String {
        switch self {
        case .allow: return "允许直接写入 (Allow)"
        case .confirmToast: return "横幅确认后写入 (Toast Confirm)"
        case .block: return "禁止写入剪贴板 (Block)"
        }
    }
}
