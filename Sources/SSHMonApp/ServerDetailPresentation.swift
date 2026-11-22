import AppKit
import Combine
import SSHMonCore

/// One clock drives the native window, the metric column, the shell reveal and
/// the SFTP pane reveal. It can reverse from its current position without
/// rebuilding the terminal or SFTP session.
@MainActor
final class ServerDetailPresentation: ObservableObject {
    @Published private(set) var hostState: HostState?
    @Published private(set) var monitorWidth: CGFloat = 320
    @Published private(set) var monitorCollapsed = false
    @Published private(set) var terminal: SSHTerminalSession?
    @Published private(set) var sftp: SSHSFTPSession?
    @Published private(set) var sftpWidth: CGFloat = 0
    @Published private(set) var openTabs: [SSHTerminalSession] = []
    @Published private(set) var availableServers: [ServerDefinition] = []
    @Published private(set) var terminalOpacity: Double = 0
    @Published private(set) var sftpOpacity: Double = 0
    @Published private(set) var isAnimating = false

    private var timer: Timer?
    private var finishAction: (() -> Void)?
    private weak var frozenTerminal: SSHShellView?
    private var startedAt: TimeInterval?

    func syncWorkspaceContext(
        hostState: HostState?,
        openTabs: [SSHTerminalSession],
        availableServers: [ServerDefinition],
        monitorCollapsed: Bool,
        sftp: SSHSFTPSession? = nil
    ) {
        if self.hostState !== hostState { self.hostState = hostState }
        if !Self.sameSessions(self.openTabs, openTabs) { self.openTabs = openTabs }
        if self.availableServers != availableServers { self.availableServers = availableServers }
        if self.monitorCollapsed != monitorCollapsed { self.monitorCollapsed = monitorCollapsed }
        if let sftp, self.sftp !== sftp { self.sftp = sftp }
    }

    private static func sameSessions(_ lhs: [SSHTerminalSession], _ rhs: [SSHTerminalSession]) -> Bool {
        guard lhs.count == rhs.count else { return false }
        for (a, b) in zip(lhs, rhs) where a !== b { return false }
        return true
    }

    func prepare(
        terminal: SSHTerminalSession?,
        monitorWidth: CGFloat,
        hostState: HostState? = nil,
        openTabs: [SSHTerminalSession] = [],
        availableServers: [ServerDefinition] = [],
        monitorCollapsed: Bool = false,
        sftp: SSHSFTPSession? = nil,
        sftpWidth: CGFloat = 0
    ) {
        cancel()
        self.hostState = hostState
        self.terminal = terminal
        self.sftp = sftp
        self.openTabs = openTabs
        self.availableServers = availableServers
        self.monitorCollapsed = monitorCollapsed
        self.monitorWidth = monitorWidth
        self.sftpWidth = sftp == nil ? 0 : sftpWidth
        self.terminalOpacity = terminal == nil ? 0 : 1
        self.sftpOpacity = sftp == nil ? 0 : 1
    }

    func transition(
        window: NSWindow,
        frame target: CGRect,
        monitorWidth targetWidth: CGFloat,
        terminal targetTerminal: SSHTerminalSession?,
        sftp targetSFTP: SSHSFTPSession? = nil,
        sftpWidth targetSFTPWidth: CGFloat = 0,
        minimumSize: CGSize,
        maximumSize: CGSize,
        animated: Bool,
        completion: (() -> Void)? = nil
    ) {
        cancel()
        let startFrame = window.frame
        let startWidth = monitorWidth
        let startSFTPWidth = sftpWidth
        let startTerminalOpacity = terminalOpacity
        let startSFTPOpacity = sftpOpacity

        if let targetTerminal { terminal = targetTerminal }
        if let targetSFTP { sftp = targetSFTP }

        let endTerminalOpacity: Double = targetTerminal == nil ? 0 : 1
        let endSFTPOpacity: Double = targetSFTP == nil ? 0 : 1
        let resolvedTargetSFTPWidth: CGFloat = targetSFTP == nil ? 0 : targetSFTPWidth

        let complete = { [weak self, weak window] in
            guard let self, let window else { return }
            self.monitorWidth = targetWidth
            self.sftpWidth = resolvedTargetSFTPWidth
            self.terminalOpacity = endTerminalOpacity
            self.sftpOpacity = endSFTPOpacity
            self.terminal = targetTerminal
            self.sftp = targetSFTP
            // Relax constraints BEFORE setting the frame so AppKit does not clamp
            // an expanding workspace window to the previous narrow maxSize.
            window.minSize = NSSize(width: 1, height: 1)
            window.maxSize = NSSize(width: max(maximumSize.width, target.width),
                                    height: max(maximumSize.height, target.height))
            window.setFrame(target, display: true)
            window.maxSize = maximumSize
            window.minSize = minimumSize
            self.releaseGeometry()
            window.contentView?.layoutSubtreeIfNeeded()
            targetTerminal?.refreshDimensions()
            completion?()
        }

        let geometryChanged = startFrame != target
            || abs(startWidth - targetWidth) > 0.5
            || abs(startSFTPWidth - resolvedTargetSFTPWidth) > 0.5
        let shouldAnimate = animated
            && window.isVisible
            && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
            && geometryChanged
        guard shouldAnimate else { complete(); return }

        window.minSize = NSSize(width: 1, height: 1)
        window.maxSize = NSSize(width: max(maximumSize.width, startFrame.width, target.width),
                                height: max(maximumSize.height, startFrame.height, target.height))
        frozenTerminal = terminal?.terminal
        frozenTerminal?.beginGeometryTransition()
        isAnimating = true
        finishAction = complete
        startedAt = nil
        let duration = 0.28
        let timer = Timer(timeInterval: 1.0 / 60, repeats: true) { [weak self, weak window] animationTimer in
            guard self != nil, window != nil else { animationTimer.invalidate(); return }
            MainActor.assumeIsolated {
                guard let self, let window else { return }
                let now = ProcessInfo.processInfo.systemUptime
                if self.startedAt == nil { self.startedAt = now }
                let progress = min(1, (now - (self.startedAt ?? now)) / duration)
                let eased = progress < 0.5 ? 4 * progress * progress * progress : 1 - pow(-2 * progress + 2, 3) / 2
                self.monitorWidth = startWidth + (targetWidth - startWidth) * eased
                self.sftpWidth = startSFTPWidth + (resolvedTargetSFTPWidth - startSFTPWidth) * eased
                self.terminalOpacity = startTerminalOpacity + (endTerminalOpacity - startTerminalOpacity) * eased
                self.sftpOpacity = startSFTPOpacity + (endSFTPOpacity - startSFTPOpacity) * eased
                window.setFrame(CGRect(
                    x: startFrame.minX + (target.minX - startFrame.minX) * eased,
                    y: startFrame.minY + (target.minY - startFrame.minY) * eased,
                    width: startFrame.width + (target.width - startFrame.width) * eased,
                    height: startFrame.height + (target.height - startFrame.height) * eased), display: true)
                if progress >= 1 { self.finish() }
            }
        }
        self.timer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    func finish() {
        timer?.invalidate(); timer = nil
        let action = finishAction; finishAction = nil
        isAnimating = false
        action?()
    }

    func cancel() {
        timer?.invalidate(); timer = nil; finishAction = nil
        isAnimating = false
        releaseGeometry()
    }

    func applyInteractiveColumnWidths(monitorWidth nextMonitor: CGFloat? = nil, sftpWidth nextSFTP: CGFloat? = nil) {
        cancel()
        if let nextMonitor {
            monitorWidth = nextMonitor
        }
        if let nextSFTP, sftp != nil {
            sftpWidth = nextSFTP
        }
    }

    private func releaseGeometry() {
        frozenTerminal?.endGeometryTransition()
        frozenTerminal?.superview?.needsLayout = true
        frozenTerminal = nil
    }
}
