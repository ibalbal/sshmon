import AppKit
import SwiftUI
import SSHMonCore

enum MonitorScreenGeometry {
    static var visibleFrames: [CGRect] {
        let frames = NSScreen.screens.map(\.visibleFrame)
        return frames.isEmpty ? [CGRect(x: 0, y: 0, width: 1440, height: 875)] : frames
    }
    @MainActor static func visibleFrame(for window: NSWindow) -> CGRect {
        window.screen?.visibleFrame ?? NSScreen.main?.visibleFrame ?? visibleFrames[0]
    }
}

/// One window and one outer surface hosting up to three user-orderable columns:
/// Server Monitor, SSH Terminal, and SFTP File Manager.
struct ServerDetailWorkspace: View {
    var state: HostState
    @ObservedObject var presentation: ServerDetailPresentation
    var previewActions: PanelPreviewActions?
    var isStandardWindow: Bool = false
    let connectTerminal: () -> Void
    let collapseTerminal: () -> Void
    var toggleSFTP: () -> Void = {}
    var collapseSFTP: () -> Void = {}
    var toggleMonitorCollapsed: () -> Void = {}
    var selectTerminalTab: (UUID) -> Void = { _ in }
    var closeTerminalTab: (UUID) -> Void = { _ in }
    var addSameServerTab: () -> Void = {}
    var openTabInCurrentDirectory: (UUID) -> Void = { _ in }
    var openServerTab: (UUID) -> Void = { _ in }
    var onColumnWidthsAdjusted: ((CGFloat?, CGFloat?) -> Void)? = nil

    private var activeState: HostState {
        presentation.hostState ?? state
    }

    var body: some View {
        ServerDetailColumnsStage(
            activeState: activeState,
            presentation: presentation,
            previewActions: previewActions,
            isStandardWindow: isStandardWindow,
            connectTerminal: connectTerminal,
            collapseTerminal: collapseTerminal,
            toggleSFTP: toggleSFTP,
            collapseSFTP: collapseSFTP,
            toggleMonitorCollapsed: toggleMonitorCollapsed,
            selectTerminalTab: selectTerminalTab,
            closeTerminalTab: closeTerminalTab,
            addSameServerTab: addSameServerTab,
            openTabInCurrentDirectory: openTabInCurrentDirectory,
            openServerTab: openServerTab,
            onColumnWidthsAdjusted: onColumnWidthsAdjusted
        )
    }
}

private struct ServerDetailColumnsStage: View {
    var activeState: HostState
    @ObservedObject var presentation: ServerDetailPresentation
    var previewActions: PanelPreviewActions?
    var isStandardWindow: Bool
    let connectTerminal: () -> Void
    let collapseTerminal: () -> Void
    var toggleSFTP: () -> Void
    var collapseSFTP: () -> Void
    var toggleMonitorCollapsed: () -> Void
    var selectTerminalTab: (UUID) -> Void
    var closeTerminalTab: (UUID) -> Void
    var addSameServerTab: () -> Void
    var openTabInCurrentDirectory: (UUID) -> Void
    var openServerTab: (UUID) -> Void
    var onColumnWidthsAdjusted: ((CGFloat?, CGFloat?) -> Void)?

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var activeDividerIndex: Int?
    @State private var dragStartMonitorWidth: CGFloat = 0
    @State private var dragStartSFTPWidth: CGFloat = 0

    var body: some View {
        GeometryReader { geometry in
            let hasTerminal = presentation.terminal != nil
            let hasSFTP = presentation.sftp != nil
            let workspaceExpanded = hasTerminal || hasSFTP
            let showMonitor = presentation.monitorWidth > 0.5 || !workspaceExpanded

            let activeSet: Set<WorkspaceColumn> = {
                var s = Set<WorkspaceColumn>()
                if showMonitor { s.insert(.monitor) }
                if hasTerminal { s.insert(.terminal) }
                if hasSFTP { s.insert(.sftp) }
                return s
            }()
            let columnOrder = WorkspaceColumn.normalizedOrder(activeState.preferences.workspaceColumnOrder)
            let visibleColumns = WorkspaceColumn.visibleOrder(from: columnOrder, active: activeSet)

            let dividerCount = max(0, visibleColumns.count - 1)
            let availableWidth = max(0, geometry.size.width - CGFloat(dividerCount))

            let widths = computeColumnWidths(
                availableWidth: availableWidth,
                showMonitor: showMonitor,
                hasTerminal: hasTerminal,
                hasSFTP: hasSFTP
            )

            let normalWidth = activeState.preferences.width
            let compactWidth = ServerDetailLayout.monitorColumnWidth(normalWidth, terminalExpanded: true, monitorCollapsed: false)
            let compression = !hasTerminal
                ? 0
                : min(1, max(0, (normalWidth - max(compactWidth, widths.monitor)) / max(1, normalWidth - compactWidth)))
            let panelLayoutWidth = !hasTerminal ? max(normalWidth, widths.monitor) : max(compactWidth, widths.monitor)
            let monitorCollapseOpacity = !workspaceExpanded
                ? 1.0
                : min(1.0, max(0.0, Double(widths.monitor / max(1, compactWidth * 0.65))))

            HStack(spacing: 0) {
                ForEach(Array(visibleColumns.enumerated()), id: \.element) { index, column in
                    if index > 0 {
                        let leftCol = visibleColumns[index - 1]
                        let rightCol = column
                        WorkspaceColumnResizerLine(
                            isDragging: activeDividerIndex == index,
                            onDragStart: {
                                activeDividerIndex = index
                                dragStartMonitorWidth = widths.monitor
                                dragStartSFTPWidth = widths.sftp
                                if let panes = presentation.terminal?.splitContainer.panes {
                                    for pane in panes {
                                        pane.terminal.isInteractiveDividerResizing = true
                                    }
                                }
                            },
                            onDragDelta: { deltaX in
                                handleDividerDrag(
                                    left: leftCol,
                                    right: rightCol,
                                    deltaX: deltaX,
                                    availableWidth: availableWidth,
                                    showMonitor: showMonitor,
                                    hasTerminal: hasTerminal,
                                    hasSFTP: hasSFTP
                                )
                            },
                            onDragEnd: {
                                activeDividerIndex = nil
                                if let panes = presentation.terminal?.splitContainer.panes {
                                    for pane in panes {
                                        pane.terminal.isInteractiveDividerResizing = false
                                        pane.terminal.flushPendingWindowSizeIfNeeded()
                                    }
                                }
                                presentation.terminal?.refreshDimensions()
                                onColumnWidthsAdjusted?(
                                    showMonitor ? presentation.monitorWidth : nil,
                                    hasSFTP ? presentation.sftpWidth : nil
                                )
                            },
                            onDoubleClickReset: {
                                if let panes = presentation.terminal?.splitContainer.panes {
                                    for pane in panes {
                                        pane.terminal.isInteractiveDividerResizing = false
                                    }
                                }
                                let defaultMon = ServerDetailLayout.monitorColumnWidth(
                                    activeState.preferences.width,
                                    terminalExpanded: hasTerminal,
                                    monitorCollapsed: presentation.monitorCollapsed,
                                    sftpExpanded: hasSFTP
                                )
                                let defaultSFTP = hasSFTP ? ServerDetailLayout.defaultSFTPWidth : 0
                                presentation.applyInteractiveColumnWidths(
                                    monitorWidth: showMonitor ? defaultMon : nil,
                                    sftpWidth: hasSFTP ? defaultSFTP : nil
                                )
                                if let panes = presentation.terminal?.splitContainer.panes {
                                    for pane in panes {
                                        pane.terminal.flushPendingWindowSizeIfNeeded()
                                    }
                                }
                                presentation.terminal?.refreshDimensions()
                                onColumnWidthsAdjusted?(
                                    showMonitor ? defaultMon : nil,
                                    hasSFTP ? defaultSFTP : nil
                                )
                            }
                        )
                        .zIndex(5)
                    }
                    let isLeftmostColumn = (index == 0)
                    switch column {
                    case .monitor:
                        PanelView(
                            model: activeState,
                            previewActions: previewActions,
                            isStandardWindow: isStandardWindow,
                            showsTrafficLightInset: isStandardWindow && isLeftmostColumn,
                            terminalExpanded: hasTerminal,
                            sftpExpanded: hasSFTP,
                            terminalCompression: compression,
                            visibleColumns: visibleColumns,
                            swapVisibleColumns: { swapTwoVisibleColumns(visibleColumns) },
                            setColumnPreset: { preset in applyColumnPreset(preset) },
                            onToggleTerminal: {
                                if hasTerminal {
                                    if hasSFTP || !isStandardWindow {
                                        collapseTerminal()
                                    }
                                } else if let previewActions {
                                    previewActions.openTerminal()
                                } else {
                                    activeState.openTerminal?()
                                }
                            },
                            onToggleSFTP: {
                                if hasSFTP {
                                    if hasTerminal || !isStandardWindow {
                                        toggleSFTP()
                                    }
                                } else if let previewActions {
                                    previewActions.openSFTP()
                                } else {
                                    toggleSFTP()
                                }
                            }
                        )
                        .frame(width: panelLayoutWidth)
                        .opacity(monitorCollapseOpacity)
                        .frame(width: widths.monitor, alignment: .leading)
                        .clipped()

                    case .terminal:
                        if let terminal = presentation.terminal {
                            WorkspaceTerminalColumnHost(
                                session: terminal,
                                hostState: activeState,
                                tabs: presentation.openTabs.isEmpty ? [terminal] : presentation.openTabs,
                                availableServers: presentation.availableServers.isEmpty ? activeState.servers : presentation.availableServers,
                                monitorCollapsed: presentation.monitorCollapsed,
                                sftpExpanded: hasSFTP,
                                visibleColumns: visibleColumns,
                                showsPin: previewActions != nil,
                                isStandardWindow: isStandardWindow,
                                showsTrafficLightInset: isStandardWindow && isLeftmostColumn,
                                toggleMonitorCollapsed: toggleMonitorCollapsed,
                                toggleSFTP: toggleSFTP,
                                selectTab: selectTerminalTab,
                                closeTab: closeTerminalTab,
                                addSameServerTab: addSameServerTab,
                                openTabInCurrentDirectory: openTabInCurrentDirectory,
                                openServerTab: openServerTab,
                                connect: connectTerminal,
                                collapse: collapseTerminal
                            )
                            .equatable()
                            .frame(width: widths.terminal, height: geometry.size.height)
                            .opacity(presentation.terminalOpacity)
                            .clipped()
                            .allowsHitTesting(!presentation.isAnimating)
                        }

                    case .sftp:
                        if let sftp = presentation.sftp {
                            SSHSFTPPane(
                                session: sftp,
                                hostState: activeState,
                                visibleColumns: visibleColumns,
                                terminalOpen: hasTerminal,
                                showsTrafficLightInset: isStandardWindow && isLeftmostColumn,
                                openTerminal: {
                                    if let previewActions { previewActions.openTerminal() }
                                    else { activeState.openTerminal?() }
                                },
                                sendPathToTerminal: { path in
                                    presentation.terminal?.insertEscapedPath(path)
                                },
                                collapse: collapseSFTP
                            )
                            .frame(width: widths.sftp, height: geometry.size.height)
                            .opacity(presentation.sftpOpacity)
                            .clipped()
                            .allowsHitTesting(!presentation.isAnimating)
                        }
                    }
                }
            }
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.22), value: columnOrder)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .clipShape(RoundedRectangle(cornerRadius: isStandardWindow ? 0 : 15, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: isStandardWindow ? 0 : 15, style: .continuous)
                .strokeBorder((isStandardWindow || (presentation.terminal == nil && presentation.sftp == nil)) ? .clear : MonitorColor.border, lineWidth: 0.75)
        )
        .preferredColorScheme(activeState.preferences.appearance.colorScheme)
    }

    private func handleDividerDrag(
        left: WorkspaceColumn,
        right: WorkspaceColumn,
        deltaX: CGFloat,
        availableWidth: CGFloat,
        showMonitor: Bool,
        hasTerminal: Bool,
        hasSFTP: Bool
    ) {
        let minMon: CGFloat = 210
        let maxMon: CGFloat = 440
        let minSFTP = ServerDetailLayout.minimumSFTPWidth
        let minTerm = ServerDetailLayout.minimumTerminalWidth

        switch (left, right) {
        case (.monitor, .terminal):
            let maxAllowed = min(maxMon, max(minMon, availableWidth - (hasSFTP ? dragStartSFTPWidth : 0) - minTerm))
            let nextMon = min(maxAllowed, max(minMon, dragStartMonitorWidth + deltaX))
            presentation.applyInteractiveColumnWidths(monitorWidth: nextMon)

        case (.terminal, .monitor):
            let maxAllowed = min(maxMon, max(minMon, availableWidth - (hasSFTP ? dragStartSFTPWidth : 0) - minTerm))
            let nextMon = min(maxAllowed, max(minMon, dragStartMonitorWidth - deltaX))
            presentation.applyInteractiveColumnWidths(monitorWidth: nextMon)

        case (.terminal, .sftp):
            let monUsed = showMonitor ? dragStartMonitorWidth : 0
            let maxAllowed = max(minSFTP, availableWidth - monUsed - minTerm)
            let nextSFTP = min(maxAllowed, max(minSFTP, dragStartSFTPWidth - deltaX))
            presentation.applyInteractiveColumnWidths(sftpWidth: nextSFTP)

        case (.sftp, .terminal):
            let monUsed = showMonitor ? dragStartMonitorWidth : 0
            let maxAllowed = max(minSFTP, availableWidth - monUsed - minTerm)
            let nextSFTP = min(maxAllowed, max(minSFTP, dragStartSFTPWidth + deltaX))
            presentation.applyInteractiveColumnWidths(sftpWidth: nextSFTP)

        case (.monitor, .sftp):
            if hasTerminal {
                let pairTotal = dragStartMonitorWidth + dragStartSFTPWidth
                let nextMon = min(min(maxMon, pairTotal - minSFTP), max(minMon, dragStartMonitorWidth + deltaX))
                let nextSFTP = max(minSFTP, pairTotal - nextMon)
                presentation.applyInteractiveColumnWidths(monitorWidth: nextMon, sftpWidth: nextSFTP)
            } else {
                let maxAllowedMon = min(maxMon, max(minMon, availableWidth - minSFTP))
                let nextMon = min(maxAllowedMon, max(minMon, dragStartMonitorWidth + deltaX))
                let nextSFTP = max(minSFTP, availableWidth - nextMon)
                presentation.applyInteractiveColumnWidths(monitorWidth: nextMon, sftpWidth: nextSFTP)
            }

        case (.sftp, .monitor):
            if hasTerminal {
                let pairTotal = dragStartMonitorWidth + dragStartSFTPWidth
                let nextSFTP = min(pairTotal - minMon, max(minSFTP, dragStartSFTPWidth + deltaX))
                let nextMon = min(maxMon, max(minMon, pairTotal - nextSFTP))
                presentation.applyInteractiveColumnWidths(monitorWidth: nextMon, sftpWidth: nextSFTP)
            } else {
                let maxAllowedMon = min(maxMon, max(minMon, availableWidth - minSFTP))
                let nextMon = min(maxAllowedMon, max(minMon, dragStartMonitorWidth - deltaX))
                let nextSFTP = max(minSFTP, availableWidth - nextMon)
                presentation.applyInteractiveColumnWidths(monitorWidth: nextMon, sftpWidth: nextSFTP)
            }

        default:
            break
        }
    }

    private func computeColumnWidths(
        availableWidth: CGFloat,
        showMonitor: Bool,
        hasTerminal: Bool,
        hasSFTP: Bool
    ) -> (monitor: CGFloat, terminal: CGFloat, sftp: CGFloat) {
        switch (showMonitor, hasTerminal, hasSFTP) {
        case (true, false, false):
            return (availableWidth, 0, 0)

        case (false, false, true):
            return (0, 0, availableWidth)

        case (true, false, true):
            let mon = min(availableWidth, max(0, presentation.monitorWidth))
            let sftp = max(0, availableWidth - mon)
            return (mon, 0, sftp)

        case (false, true, false):
            return (0, availableWidth, 0)

        case (true, true, false):
            let mon = min(availableWidth, max(0, presentation.monitorWidth))
            let term = max(0, availableWidth - mon)
            return (mon, term, 0)

        case (false, true, true):
            let desiredSFTP = max(0, presentation.sftpWidth)
            let sftp: CGFloat
            if availableWidth >= ServerDetailLayout.minimumTerminalWidth {
                sftp = min(desiredSFTP, availableWidth - ServerDetailLayout.minimumTerminalWidth)
            } else {
                sftp = min(desiredSFTP, availableWidth * 0.4)
            }
            return (0, max(0, availableWidth - sftp), sftp)

        case (true, true, true):
            let mon = min(availableWidth, max(0, presentation.monitorWidth))
            let afterMonitor = max(0, availableWidth - mon)
            let desiredSFTP = max(0, presentation.sftpWidth)
            let sftp: CGFloat
            if afterMonitor >= ServerDetailLayout.minimumTerminalWidth {
                sftp = min(desiredSFTP, afterMonitor - ServerDetailLayout.minimumTerminalWidth)
            } else {
                sftp = min(desiredSFTP, afterMonitor * 0.35)
            }
            let term = max(0, afterMonitor - sftp)
            return (mon, term, sftp)

        case (false, false, false):
            return (0, 0, 0)
        }
    }

    private func swapTwoVisibleColumns(_ visible: [WorkspaceColumn]) {
        guard visible.count == 2 else { return }
        let first = visible[0]
        let second = visible[1]
        activeState.updatePreferences { prefs in
            var order = WorkspaceColumn.normalizedOrder(prefs.workspaceColumnOrder)
            if let i = order.firstIndex(of: first), let j = order.firstIndex(of: second) {
                order.swapAt(i, j)
                prefs.workspaceColumnOrder = order
            }
        }
    }

    private func applyColumnPreset(_ preset: [WorkspaceColumn]) {
        let normalized = WorkspaceColumn.normalizedOrder(preset)
        activeState.updatePreferences { prefs in
            prefs.workspaceColumnOrder = normalized
        }
    }
}

/// Isolates `SSHTerminalPane` from 1Hz `HostState` metric publications in `ServerDetailColumnsStage`
/// so neither `TerminalGlass` nor `TerminalEmulator` re-evaluates unless workspace structure or tab identity changes.
private struct WorkspaceTerminalColumnHost: View, Equatable {
    let session: SSHTerminalSession
    let hostState: HostState
    let tabs: [SSHTerminalSession]
    let availableServers: [ServerDefinition]
    let monitorCollapsed: Bool
    let sftpExpanded: Bool
    let visibleColumns: [WorkspaceColumn]
    let showsPin: Bool
    let isStandardWindow: Bool
    let showsTrafficLightInset: Bool
    let toggleMonitorCollapsed: () -> Void
    let toggleSFTP: () -> Void
    let selectTab: (UUID) -> Void
    let closeTab: (UUID) -> Void
    let addSameServerTab: () -> Void
    let openTabInCurrentDirectory: (UUID) -> Void
    let openServerTab: (UUID) -> Void
    let connect: () -> Void
    let collapse: () -> Void

    nonisolated static func == (lhs: WorkspaceTerminalColumnHost, rhs: WorkspaceTerminalColumnHost) -> Bool {
        guard lhs.session === rhs.session,
              lhs.hostState === rhs.hostState,
              lhs.tabs.count == rhs.tabs.count,
              lhs.availableServers == rhs.availableServers,
              lhs.monitorCollapsed == rhs.monitorCollapsed,
              lhs.sftpExpanded == rhs.sftpExpanded,
              lhs.visibleColumns == rhs.visibleColumns,
              lhs.showsPin == rhs.showsPin,
              lhs.isStandardWindow == rhs.isStandardWindow,
              lhs.showsTrafficLightInset == rhs.showsTrafficLightInset else {
            return false
        }
        for (a, b) in zip(lhs.tabs, rhs.tabs) where a !== b {
            return false
        }
        return true
    }

    var body: some View {
        SSHTerminalPane(
            session: session,
            hostState: hostState,
            tabs: tabs,
            availableServers: availableServers,
            monitorCollapsed: monitorCollapsed,
            sftpExpanded: sftpExpanded,
            visibleColumns: visibleColumns,
            toggleMonitorCollapsed: toggleMonitorCollapsed,
            toggleSFTP: toggleSFTP,
            selectTab: selectTab,
            closeTab: closeTab,
            addSameServerTab: addSameServerTab,
            openTabInCurrentDirectory: openTabInCurrentDirectory,
            openServerTab: openServerTab,
            connect: connect,
            collapse: collapse,
            showsPin: showsPin,
            isStandardWindow: isStandardWindow,
            showsTrafficLightInset: showsTrafficLightInset
        )
    }
}

/// 1pt visual separator line with a 7pt interactive AppKit resize handle overlay
/// (conforming to `FloatingDragExcluding` so dragging the divider never moves the window).
private struct WorkspaceColumnResizerLine: View {
    let isDragging: Bool
    let onDragStart: () -> Void
    let onDragDelta: (CGFloat) -> Void
    let onDragEnd: () -> Void
    let onDoubleClickReset: () -> Void

    @State private var hovered = false

    var body: some View {
        Rectangle()
            .fill((isDragging || hovered) ? MonitorColor.mint.opacity(isDragging ? 0.85 : 0.48) : MonitorColor.line)
            .frame(width: 1)
            .overlay {
                DividerDragHandleRepresentable(
                    onHoverChanged: { hovered = $0 },
                    onDragStart: onDragStart,
                    onDragDelta: onDragDelta,
                    onDragEnd: onDragEnd,
                    onDoubleClick: onDoubleClickReset
                )
                .frame(width: 7)
            }
            .help("按住左右拖动调整分栏宽度（双击恢复默认比例）")
    }
}

private struct DividerDragHandleRepresentable: NSViewRepresentable {
    let onHoverChanged: (Bool) -> Void
    let onDragStart: () -> Void
    let onDragDelta: (CGFloat) -> Void
    let onDragEnd: () -> Void
    let onDoubleClick: () -> Void

    func makeNSView(context: Context) -> DividerGrabNSView {
        let view = DividerGrabNSView()
        view.onHoverChanged = onHoverChanged
        view.onDragStart = onDragStart
        view.onDragDelta = onDragDelta
        view.onDragEnd = onDragEnd
        view.onDoubleClick = onDoubleClick
        return view
    }

    func updateNSView(_ nsView: DividerGrabNSView, context: Context) {
        nsView.onHoverChanged = onHoverChanged
        nsView.onDragStart = onDragStart
        nsView.onDragDelta = onDragDelta
        nsView.onDragEnd = onDragEnd
        nsView.onDoubleClick = onDoubleClick
    }
}

final class DividerGrabNSView: NSView, FloatingDragExcluding {
    var onHoverChanged: ((Bool) -> Void)?
    var onDragStart: (() -> Void)?
    var onDragDelta: ((CGFloat) -> Void)?
    var onDragEnd: (() -> Void)?
    var onDoubleClick: (() -> Void)?

    private var tracking: NSTrackingArea?
    private var startScreenX: CGFloat?

    var isDragging: Bool { startScreenX != nil }

    override var mouseDownCanMoveWindow: Bool { false }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .resizeLeftRight)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(
            rect: .zero,
            options: [.inVisibleRect, .mouseEnteredAndExited, .cursorUpdate, .activeAlways],
            owner: self
        )
        addTrackingArea(area)
        tracking = area
    }

    override func cursorUpdate(with event: NSEvent) {
        NSCursor.resizeLeftRight.set()
    }

    override func mouseEntered(with event: NSEvent) {
        super.mouseEntered(with: event)
        onHoverChanged?(true)
        NSCursor.resizeLeftRight.set()
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        if startScreenX == nil {
            onHoverChanged?(false)
            NSCursor.arrow.set()
        }
    }

    override func mouseDown(with event: NSEvent) {
        if event.clickCount >= 2 {
            startScreenX = nil
            onDoubleClick?()
            return
        }
        startScreenX = NSEvent.mouseLocation.x
        NSCursor.resizeLeftRight.set()
        onDragStart?()
    }

    override func mouseDragged(with event: NSEvent) {
        guard let startX = startScreenX else { return }
        let delta = NSEvent.mouseLocation.x - startX
        NSCursor.resizeLeftRight.set()
        onDragDelta?(delta)
    }

    override func mouseUp(with event: NSEvent) {
        guard startScreenX != nil else { return }
        startScreenX = nil
        onDragEnd?()
        let local = convert(event.locationInWindow, from: nil)
        if !bounds.contains(local) {
            onHoverChanged?(false)
            NSCursor.arrow.set()
        }
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        if newWindow == nil {
            if startScreenX != nil {
                startScreenX = nil
                onDragEnd?()
            }
            onHoverChanged?(false)
            NSCursor.arrow.set()
        }
    }
}
