import SwiftUI
import SSHMonCore

struct ServerDetailColumnsStage: View {
    var activeState: HostState
    var presentation: ServerDetailPresentation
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

    init(activeState: HostState, presentation: ServerDetailPresentation, previewActions: PanelPreviewActions?,
         isStandardWindow: Bool, connectTerminal: @escaping () -> Void, collapseTerminal: @escaping () -> Void,
         toggleSFTP: @escaping () -> Void, collapseSFTP: @escaping () -> Void, toggleMonitorCollapsed: @escaping () -> Void,
         selectTerminalTab: @escaping (UUID) -> Void, closeTerminalTab: @escaping (UUID) -> Void,
         addSameServerTab: @escaping () -> Void, openTabInCurrentDirectory: @escaping (UUID) -> Void,
         openServerTab: @escaping (UUID) -> Void, onColumnWidthsAdjusted: ((CGFloat?, CGFloat?) -> Void)?) {
        self.activeState = activeState; self.presentation = presentation; self.previewActions = previewActions
        self.isStandardWindow = isStandardWindow; self.connectTerminal = connectTerminal; self.collapseTerminal = collapseTerminal
        self.toggleSFTP = toggleSFTP; self.collapseSFTP = collapseSFTP; self.toggleMonitorCollapsed = toggleMonitorCollapsed
        self.selectTerminalTab = selectTerminalTab; self.closeTerminalTab = closeTerminalTab; self.addSameServerTab = addSameServerTab
        self.openTabInCurrentDirectory = openTabInCurrentDirectory; self.openServerTab = openServerTab
        self.onColumnWidthsAdjusted = onColumnWidthsAdjusted
    }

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
                availableWidth: availableWidth, showMonitor: showMonitor, hasTerminal: hasTerminal, hasSFTP: hasSFTP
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
                            isAnimating: presentation.isAnimating,
                            onDragStart: {
                                activeDividerIndex = index
                                dragStartMonitorWidth = widths.monitor
                                dragStartSFTPWidth = widths.sftp
                                if let panes = presentation.terminal?.splitContainer.panes {
                                    for pane in panes { pane.terminal.isInteractiveDividerResizing = true }
                                }
                            },
                            onDragDelta: { deltaX in
                                handleDividerDrag(
                                    left: leftCol, right: rightCol, deltaX: deltaX, availableWidth: availableWidth,
                                    showMonitor: showMonitor, hasTerminal: hasTerminal, hasSFTP: hasSFTP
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
                                    for pane in panes { pane.terminal.isInteractiveDividerResizing = false }
                                }
                                let defaultMon = ServerDetailLayout.monitorColumnWidth(
                                    activeState.preferences.width, terminalExpanded: hasTerminal,
                                    monitorCollapsed: presentation.monitorCollapsed, sftpExpanded: hasSFTP
                                )
                                let defaultSFTP = hasSFTP ? ServerDetailLayout.defaultSFTPWidth : 0
                                presentation.applyInteractiveColumnWidths(
                                    monitorWidth: showMonitor ? defaultMon : nil,
                                    sftpWidth: hasSFTP ? defaultSFTP : nil
                                )
                                if let panes = presentation.terminal?.splitContainer.panes {
                                    for pane in panes { pane.terminal.flushPendingWindowSizeIfNeeded() }
                                }
                                presentation.terminal?.refreshDimensions()
                                onColumnWidthsAdjusted?(
                                    showMonitor ? defaultMon : nil,
                                    hasSFTP ? defaultSFTP : nil
                                )
                            }
                        )
                        .allowsHitTesting(!presentation.isAnimating)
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
                                    if hasSFTP || !isStandardWindow { collapseTerminal() }
                                } else if let previewActions {
                                    previewActions.openTerminal()
                                } else {
                                    activeState.openTerminal?()
                                }
                            },
                            onToggleSFTP: {
                                if hasSFTP {
                                    if hasTerminal || !isStandardWindow { toggleSFTP() }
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
                                sendPathToTerminal: { path in presentation.terminal?.insertEscapedPath(path) },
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
        left: WorkspaceColumn, right: WorkspaceColumn, deltaX: CGFloat, availableWidth: CGFloat,
        showMonitor: Bool, hasTerminal: Bool, hasSFTP: Bool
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
        availableWidth: CGFloat, showMonitor: Bool, hasTerminal: Bool, hasSFTP: Bool
    ) -> (monitor: CGFloat, terminal: CGFloat, sftp: CGFloat) {
        switch (showMonitor, hasTerminal, hasSFTP) {
        case (true, false, false): return (availableWidth, 0, 0)
        case (false, false, true): return (0, 0, availableWidth)
        case (true, false, true):
            let mon = min(availableWidth, max(0, presentation.monitorWidth))
            return (mon, 0, max(0, availableWidth - mon))
        case (false, true, false): return (0, availableWidth, 0)
        case (true, true, false):
            let mon = min(availableWidth, max(0, presentation.monitorWidth))
            return (mon, max(0, availableWidth - mon), 0)
        case (false, true, true):
            let desiredSFTP = max(0, presentation.sftpWidth)
            let sftp = availableWidth >= ServerDetailLayout.minimumTerminalWidth
                ? min(desiredSFTP, availableWidth - ServerDetailLayout.minimumTerminalWidth)
                : min(desiredSFTP, availableWidth * 0.4)
            return (0, max(0, availableWidth - sftp), sftp)
        case (true, true, true):
            let mon = min(availableWidth, max(0, presentation.monitorWidth))
            let afterMonitor = max(0, availableWidth - mon)
            let desiredSFTP = max(0, presentation.sftpWidth)
            let sftp = afterMonitor >= ServerDetailLayout.minimumTerminalWidth
                ? min(desiredSFTP, afterMonitor - ServerDetailLayout.minimumTerminalWidth)
                : min(desiredSFTP, afterMonitor * 0.35)
            return (mon, max(0, afterMonitor - sftp), sftp)
        case (false, false, false): return (0, 0, 0)
        }
    }

    private func swapTwoVisibleColumns(_ visible: [WorkspaceColumn]) {
        guard visible.count == 2 else { return }
        let first = visible[0], second = visible[1]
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
        activeState.updatePreferences { prefs in prefs.workspaceColumnOrder = normalized }
    }
}
