import Foundation
import Observation
import SSHMonCore

/// Observable tab-level activity, title, unread badge, directory, and RTT state for an `SSHTerminalSession`.
/// Isolates `TerminalTabChip` and `SSHLightningStatusIndicator` from viewport scrolling, text selection, and layout geometry.
@MainActor
@Observable
final class TerminalTabState {
    var status: SSHTerminalSession.Status = .idle
    var message = ""
    var remoteDirectory = ""
    var fullRemoteDirectory = ""
    var oscPromptDirectory = ""
    var bellActive = false
    var activeCommand = ""
    var isStreamingOutput = false
    var inAlternateScreen = false
    var hasUnreadOutput = false
    var hasCompletedUnreadTask = false
    var enteredInteractiveCLISession = false
    var foregroundMode: SSHTerminalSession.ForegroundContextMode = .shellPrompt
    var oscTitleHint: SSHTerminalSession.OSCTitleActivityHint = .none
    var oscProgressBusy = false
    var activityState: SSHTerminalSession.TabActivityState = .unstarted
    var latencyMilliseconds: Int?
    var meshLinkType: MeshLinkType = .disconnected
}
