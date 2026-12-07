import AppKit
import Foundation
import SSHMonCore

/// N3 Retirement compile shim (per-host independent floating monitor windows are retired).
///
/// Kept ONLY so sibling-owned files remain completely untouched during parallel M1a execution:
/// - `App/macOS/App/AppModel.swift` (lines 48, 296-314, 335-339)
/// - `App/macOS/App/ApplicationDelegate+MainMenu.swift` (lines 69-72, 135)
///
/// Allocates ZERO `NSWindow` / `NSHostingView` instances and retains NO `HostState`.
/// Delete this file immediately once those post-merge glue lines are removed.
@available(*, deprecated, message: "N3 retired per-host floating monitor windows; delete after removing AppModel.panels and MainMenu panel checks.")
@MainActor
final class FloatingPanelController: NSObject {
    @MainActor
    final class RetiredPanelProxy: NSObject {
        var frame: NSRect = .zero
        var isVisible: Bool { false }
        func setFrame(_ frame: NSRect, display: Bool) {}
    }

    let panel = RetiredPanelProxy()

    var hostStateProvider: ((UUID) -> HostState?)?
    var availableServersProvider: (() -> [ServerDefinition])?
    var createAdditionalTabProvider: ((UUID) -> SSHTerminalSession?)?
    var openServerTabProvider: ((UUID) -> SSHTerminalSession?)?
    var sftpSessionProvider: ((UUID) -> SSHSFTPSession?)?
    var activateTabProvider: ((UUID) -> Void)?
    var removeUnusedTabProvider: ((UUID) -> Void)?
    var onTerminalCollapsed: (() -> Void)?
    var onSFTPCollapsed: (() -> Void)?

    init(model: HostState) {
        super.init()
    }

    func applyPreferences() {}
    func resetPosition(show: Bool) {}
    func hide() {}
}
