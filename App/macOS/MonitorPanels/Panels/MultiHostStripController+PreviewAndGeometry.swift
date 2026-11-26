import AppKit
import QuartzCore
import SwiftUI
import SSHMonCore

extension MultiHostStripController {
    // MARK: - NSWindowDelegate & Outside Click Handling

    func windowDidMove(_ notification: Notification) {
        guard !sizing, (notification.object as? NSWindow) === panel else { return }
        positionPreview()
        updateDemoPositionTitle()
        if !session.interaction.dragging { persist() }
    }

    func windowDidBecomeKey(_ notification: Notification) {
        if (notification.object as? NSWindow) === preview { session.keepOpen() }
    }

    func windowDidResignKey(_ notification: Notification) {
        if (notification.object as? NSWindow) === preview {
            presentedTerminal?.inputFocused = false
            session.refreshTerminalFocus()
        }
    }

    func windowWillStartLiveResize(_ notification: Notification) {
        if (notification.object as? NSWindow) === preview { presentation.finish() }
    }

    func windowDidEndLiveResize(_ notification: Notification) {
        guard (notification.object as? NSWindow) === preview else { return }
        detailPlacement.pin(preview.frame); persistDetailPlacement()
        previewHeight = preview.frame.height
        if let id = session.previewID {
            let monW = model.states[id]?.preferences.width ?? 320
            if session.terminalExpanded {
                terminalWidth = ServerDetailLayout.terminalWidthBudget(
                    windowWidth: preview.frame.width,
                    monitorWidth: monW,
                    monitorCollapsed: session.monitorCollapsed,
                    sftpExpanded: session.sftpExpanded,
                    sftpWidth: sftpWidth
                )
            } else if session.sftpExpanded {
                sftpWidth = ServerDetailLayout.sftpWidthBudget(
                    windowWidth: preview.frame.width,
                    monitorWidth: monW,
                    monitorCollapsed: session.monitorCollapsed
                )
            }
        }
        presentedTerminal?.refreshDimensions()
    }

    static func bridgeCorridor(between a: CGRect, and b: CGRect) -> CGRect? {
        let unionX = min(a.minX, b.minX)...max(a.maxX, b.maxX)
        let unionY = min(a.minY, b.minY)...max(a.maxY, b.maxY)
        if b.minY >= a.maxY - 2 && b.minY - a.maxY <= 20 {
            return CGRect(x: unionX.lowerBound, y: a.maxY - 2, width: unionX.upperBound - unionX.lowerBound, height: b.minY - a.maxY + 4)
        }
        if a.minY >= b.maxY - 2 && a.minY - b.maxY <= 20 {
            return CGRect(x: unionX.lowerBound, y: b.maxY - 2, width: unionX.upperBound - unionX.lowerBound, height: a.minY - b.maxY + 4)
        }
        if b.minX >= a.maxX - 2 && b.minX - a.maxX <= 20 {
            return CGRect(x: a.maxX - 2, y: unionY.lowerBound, width: b.minX - a.maxX + 4, height: unionY.upperBound - unionY.lowerBound)
        }
        if a.minX >= b.maxX - 2 && a.minX - b.maxX <= 20 {
            return CGRect(x: b.maxX - 2, y: unionY.lowerBound, width: a.minX - b.maxX + 4, height: unionY.upperBound - unionY.lowerBound)
        }
        return nil
    }

    func applicationActivated(processIdentifier: pid_t) {
        guard !keepsPreviewPersistent else {
            preview.hidesOnDeactivate = false
            return
        }
        if processIdentifier != ProcessInfo.processInfo.processIdentifier { session.dismiss() }
    }

    func closeIfOutside(event: NSEvent? = nil) {
        guard session.previewID != nil, !keepsPreviewPersistent, !session.interaction.menuOpen, !draggingPreview else { return }
        if let window = event?.window, window === panel || window === preview || window.level == .modalPanel { return }
        let point = NSEvent.mouseLocation
        if !panel.frame.contains(point) && !(preview.isVisible && preview.frame.contains(point)) { session.dismiss() }
    }

    // MARK: - Preview Rendering & Geometry

    func resize() {
        guard !stopped else { return }
        let screen = MonitorScreenGeometry.visibleFrame(for: panel)
        var size = MonitorDockLayout.size(expanded: session.preferences.expanded, hostCount: session.preferences.expanded ? session.visibleServers.count : hostIDs.count, screen: screen.size)
        if session.preferences.expanded && session.alertsOnly { size.height = min(600, screen.height - 32, size.height + 24) }
        let frame = CGRect(x: panel.frame.maxX - size.width, y: panel.frame.minY, width: size.width, height: size.height)
        sizing = true
        panel.setFrame(PanelLayout.clampedFrame(frame, visibleFrames: MonitorScreenGeometry.visibleFrames, minimumSize: CGSize(width: 1, height: 1)), display: true)
        sizing = false; positionPreview()
    }

    func renderPreview() {
        let currentExpansion = (terminal: session.terminalExpanded, sftp: session.sftpExpanded)
        let modeChanged = previousExpansionState != currentExpansion
        let previousTerminal = presentedTerminal
        let previousSFTP = presentedSFTP
        presentedTerminal?.isPresented = false
        presentedTerminal?.inputFocused = false
        presentedSFTP?.isPresented = false
        if preview.firstResponder is any FloatingDragExcluding { preview.makeFirstResponder(nil) }
        let wasExpanded = previousTerminal != nil || previousSFTP != nil
        presentedTerminal = nil
        presentedSFTP = nil

        guard !stopped, panel.isVisible, let id = session.previewID, let state = model.states[id] else {
            presentation.prepare(terminal: nil, monitorWidth: 320, sftp: nil, sftpWidth: 0)
            preview.orderOut(nil); preview.contentView = nil; renderedHostID = nil
            layoutWasExpanded = false; previousExpansionState = (false, false); narrowFrameBeforeExpansion = nil
            model.refreshDetailVisibility()
            return
        }

        let sameHost = renderedHostID == id && preview.contentView != nil
        let reuseExpandedWorkspace = preview.contentView != nil && session.workspaceExpanded && wasExpanded
        let switching = !sameHost && preview.isVisible && preview.contentView != nil && !session.workspaceExpanded && !wasExpanded

        let visibleTabs: [SSHTerminalSession]
        let terminal: SSHTerminalSession?
        if session.terminalExpanded {
            panelsCollapseSharedHost(id)
            session.ensureHostTabsVisible(id, preferredTabID: session.activeTerminalTabID)
            visibleTabs = session.resolvedVisibleTabs()
            if let activeID = session.activeTerminalTabID,
               let matched = visibleTabs.first(where: { $0.id == activeID && $0.server.id == id }) {
                terminal = matched
            } else {
                terminal = model.prepareSharedTerminal(for: id)
            }
        } else {
            visibleTabs = []
            terminal = nil
        }

        let sftp: SSHSFTPSession?
        if session.sftpExpanded {
            sftp = model.prepareSharedSFTP(for: id)
        } else {
            sftp = nil
        }

        presentedTerminal = terminal
        presentedSFTP = sftp
        terminal?.isPresented = true
        sftp?.isPresented = true
        if let terminal {
            SSHTerminalSession.installTabShortcutHandler(
                for: terminal,
                tabsProvider: { [weak self] in self?.session.resolvedVisibleTabs() ?? [] },
                addSameServerTab: { [weak self] in self?.session.addSameServerTerminalTab() },
                openTabInCurrentDirectory: { [weak self] tabID in self?.session.openTabInCurrentDirectory(from: tabID) },
                closeTab: { [weak self] tabID in self?.session.closeTerminalTab(tabID) },
                selectTab: { [weak self] tabID in self?.session.selectTerminalTab(tabID) }
            )
        }

        let effectiveCollapsed = session.workspaceExpanded && session.monitorCollapsed
        if sameHost || reuseExpandedWorkspace, let container = preview.contentView {
            for child in container.subviews.dropLast() { child.removeFromSuperview() }
            container.subviews.last?.alphaValue = 1
            presentation.syncWorkspaceContext(
                hostState: state,
                openTabs: visibleTabs,
                availableServers: model.orderedDockServers,
                monitorCollapsed: effectiveCollapsed,
                sftp: sftp
            )
            renderedHostID = id
        } else {
            presentation.prepare(
                terminal: terminal,
                monitorWidth: ServerDetailLayout.monitorColumnWidth(
                    state.preferences.width,
                    terminalExpanded: session.terminalExpanded,
                    monitorCollapsed: effectiveCollapsed,
                    sftpExpanded: session.sftpExpanded
                ),
                hostState: state,
                openTabs: visibleTabs,
                availableServers: model.orderedDockServers,
                monitorCollapsed: effectiveCollapsed,
                sftp: sftp,
                sftpWidth: ServerDetailLayout.sftpColumnWidth(sftpWidth, sftpExpanded: session.sftpExpanded)
            )
            let actions = PanelPreviewActions(
                detach: { [weak self] in
                    guard let self, let currentID = self.session.previewID else { return }
                    self.session.detach(currentID)
                },
                dismiss: { [weak self] in self?.session.dismiss() },
                openTerminal: { [weak self] in self?.toggleTerminal() },
                openSFTP: { [weak self] in self?.toggleSFTP() },
                resetPosition: { [weak self] in self?.resetPreviewPosition() }
            )
            let content = ServerDetailWorkspace(
                state: state,
                presentation: presentation,
                previewActions: actions,
                connectTerminal: { [weak self] in
                    guard let self else { return }
                    self.presentedTerminal?.activate(in: self.preview, focus: true)
                },
                collapseTerminal: { [weak self] in self?.session.closeTerminalPane() },
                toggleSFTP: { [weak self] in self?.toggleSFTP() },
                collapseSFTP: { [weak self] in self?.session.closeSFTPPane() },
                toggleMonitorCollapsed: { [weak self] in self?.session.toggleMonitorCollapsed() },
                selectTerminalTab: { [weak self] tabID in self?.session.selectTerminalTab(tabID) },
                closeTerminalTab: { [weak self] tabID in self?.session.closeTerminalTab(tabID) },
                addSameServerTab: { [weak self] in self?.session.addSameServerTerminalTab() },
                openTabInCurrentDirectory: { [weak self] tabID in self?.session.openTabInCurrentDirectory(from: tabID) },
                openServerTab: { [weak self] serverID in self?.session.openServerTerminalTab(serverID) },
                onColumnWidthsAdjusted: { [weak self] _, nextSFTP in
                    guard let self else { return }
                    if let nextSFTP, nextSFTP >= ServerDetailLayout.minimumSFTPWidth {
                        self.sftpWidth = nextSFTP
                    }
                }
            )
            let hosting = floatingHostingView(rootView: content
                .onHover { [weak self] entered in self?.session.pointer(preview: entered) }
                .simultaneousGesture(TapGesture().onEnded { [weak self] in self?.session.keepOpen() }),
                drag: { [weak self] moving in
                    guard let self else { return }
                    self.draggingPreview = moving
                    self.session.drag(moving, dismissPreview: false)
                    if moving { self.presentation.cancel(); self.session.keepOpen() }
                    else {
                        self.detailPlacement.pin(self.preview.frame); self.persistDetailPlacement()
                        self.narrowFrameBeforeExpansion = nil
                        self.positionPreview()
                    }
                })
            hosting.sizingOptions = []
            let reduced = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
            let duration = reduced ? 0.12 : 0.34
            let container: DockTrackingHostView = {
                if let existing = preview.contentView as? DockTrackingHostView {
                    return existing
                }
                let created = DockTrackingHostView(frame: NSRect(x: 0, y: 0, width: state.preferences.width, height: 680))
                created.onMousePresenceChanged = { [weak self] entered in
                    self?.handleSurfaceTrackingChanged(isDock: false, entered: entered)
                }
                return created
            }()
            container.wantsLayer = true
            let previous = container.subviews.last
            for child in container.subviews where !switching || child !== previous { child.removeFromSuperview() }
            previous?.alphaValue = 1
            hosting.frame = container.bounds
            hosting.autoresizingMask = [.width, .height]
            hosting.alphaValue = switching ? 0 : 1
            container.addSubview(hosting)
            if preview.contentView !== container { preview.contentView = container }
            if switching {
                NSAnimationContext.runAnimationGroup { context in
                    context.duration = duration
                    context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                    hosting.animator().alphaValue = 1
                }
                Task { @MainActor [weak previous] in
                    try? await Task.sleep(for: .seconds(duration))
                    previous?.removeFromSuperview()
                }
            }
            renderedHostID = id
        }

        preview.hidesOnDeactivate = false
        if session.workspaceExpanded {
            preview.isFloatingPanel = false
            preview.level = .normal
        } else {
            preview.isFloatingPanel = true
            preview.level = NSWindow.Level(rawValue: panel.level.rawValue + 1)
        }
        preview.appearance = model.appAppearance.nativeAppearance
        preview.alphaValue = state.preferences.opacity
        preview.ignoresMouseEvents = false
        positionPreview(animated: modeChanged)
        if !preview.isVisible || !session.workspaceExpanded || modeChanged {
            preview.orderFrontRegardless()
        }
        sftp?.activate()
        model.refreshDetailVisibility()
        DispatchQueue.main.async { [weak self] in
            self?.preview.contentView?.layoutSubtreeIfNeeded()
            self?.presentedTerminal?.refreshDimensions()
        }
    }

    func panelsCollapseSharedHost(_ id: UUID) {
        _ = model.prepareSharedTerminal(for: id)
    }

    func positionPreview(animated: Bool = false, resetAnchor: Bool = false) {
        guard session.previewID != nil, !presentation.isAnimating || animated else { return }
        let screen = MonitorScreenGeometry.visibleFrame(for: panel)
        let width = session.previewID.flatMap { model.states[$0]?.preferences.width } ?? 340
        let expanded = session.workspaceExpanded
        let effectiveCollapsed = expanded && session.monitorCollapsed
        let size = ServerDetailLayout.size(
            monitorWidth: width,
            terminalExpanded: session.terminalExpanded,
            monitorCollapsed: effectiveCollapsed,
            terminalWidth: terminalWidth,
            sftpExpanded: session.sftpExpanded,
            sftpWidth: sftpWidth,
            height: previewHeight,
            screen: screen.size
        )
        let columnWidth = ServerDetailLayout.monitorColumnWidth(
            width,
            terminalExpanded: session.terminalExpanded,
            monitorCollapsed: effectiveCollapsed,
            sftpExpanded: session.sftpExpanded
        )
        let targetSFTPWidth = ServerDetailLayout.sftpColumnWidth(sftpWidth, sftpExpanded: session.sftpExpanded)

        if expanded && !layoutWasExpanded && preview.isVisible && narrowFrameBeforeExpansion == nil {
            narrowFrameBeforeExpansion = preview.frame
        }
        let manual = detailPlacement.topLeft != nil
        let keepPosition = !resetAnchor && preview.isVisible && (expanded || layoutWasExpanded)
        var frame = keepPosition
            ? ServerDetailLayout.resizedFrame(preview.frame, size: size, screens: MonitorScreenGeometry.visibleFrames)
            : MonitorDockLayout.previewFrame(anchor: panel.frame, size: size, screens: MonitorScreenGeometry.visibleFrames)
        if !manual && !resetAnchor, !expanded, layoutWasExpanded, let narrow = narrowFrameBeforeExpansion {
            frame = ServerDetailLayout.resizedFrame(narrow, size: size, screens: MonitorScreenGeometry.visibleFrames)
        }
        if manual {
            frame = detailPlacement.frame(size: size, dock: panel.frame, screens: MonitorScreenGeometry.visibleFrames)
        }
        if !manual && expanded && frame.intersects(panel.frame) {
            frame = MonitorDockLayout.previewFrame(anchor: panel.frame, size: size, screens: MonitorScreenGeometry.visibleFrames)
        }
        if session.terminalExpanded, let presentedTerminal, !presentedTerminal.hasStarted || !animated {
            presentedTerminal.prepareViewport(windowSize: frame.size, monitorWidth: columnWidth, sftpWidth: targetSFTPWidth)
        }
        let minWidth = ServerDetailLayout.minimumWindowWidth(
            monitorWidth: width,
            terminalExpanded: session.terminalExpanded,
            monitorCollapsed: effectiveCollapsed,
            sftpExpanded: session.sftpExpanded
        )
        presentation.transition(
            window: preview,
            frame: frame,
            monitorWidth: columnWidth,
            terminal: presentedTerminal,
            sftp: presentedSFTP,
            sftpWidth: targetSFTPWidth,
            minimumSize: NSSize(width: minWidth, height: 280),
            maximumSize: NSSize(width: expanded ? screen.width : width, height: screen.height),
            animated: animated
        ) { [weak self] in
            guard let self else { return }
            if !self.session.workspaceExpanded { self.narrowFrameBeforeExpansion = nil }
        }
        layoutWasExpanded = expanded
        previousExpansionState = (session.terminalExpanded, session.sftpExpanded)
    }

    func updateDemoPositionTitle() {
        if model.isDemo {
            let top = (NSScreen.screens.first?.frame.maxY ?? 900) - panel.frame.maxY
            panel.title = "多服务器监控坞 · 演示位置 x\(Int(panel.frame.minX)) top\(Int(top))"
        }
    }

    func persist() {
        if !model.isDemo { UserDefaults.standard.set(NSStringFromRect(panel.frame), forKey: "dock.frame.v2") }
    }
}
