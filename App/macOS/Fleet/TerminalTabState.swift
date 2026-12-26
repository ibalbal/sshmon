import Foundation
import Observation
import SSHMonCore

/// Observable tab-level activity, title, unread badge, and directory state for an `SSHTerminalSession`.
/// Isolates `TerminalTabChip` and `SSHLightningStatusIndicator` from viewport scrolling, text selection, and layout geometry.
@MainActor
@Observable
final class TerminalTabState {
    @ObservationIgnored var onStatusChanged: (@MainActor (SSHTerminalSession.Status) -> Void)?
    var status: SSHTerminalSession.Status = .idle {
        didSet {
            guard status != oldValue else { return }
            onStatusChanged?(status)
        }
    }
    var message = ""
    var remoteDirectory = ""
    var fullRemoteDirectory = ""
    var bellActive = false
    var activeCommand = ""
    var inAlternateScreen = false
    var hasUnreadOutput = false
    var hasCompletedUnreadTask = false
    var activityState: SSHTerminalSession.TabActivityState = .unstarted
}
