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
    @ObservedObject var state: HostState
    @ObservedObject var presentation: ServerDetailPresentation
    var previewActions: PanelPreviewActions?
    let connectTerminal: () -> Void
    let collapseTerminal: () -> Void
    var toggleSFTP: () -> Void = {}
    var collapseSFTP: () -> Void = {}
    var toggleMonitorCollapsed: () -> Void = {}
    var selectTerminalTab: (UUID) -> Void = { _ in }
    var closeTerminalTab: (UUID) -> Void = { _ in }
    var addSameServerTab: () -> Void = {}
    var openServerTab: (UUID) -> Void = { _ in }

    private var activeState: HostState {
        presentation.hostState ?? state
    }

    var body: some View {
        ServerDetailColumnsStage(
            activeState: activeState,
            presentation: presentation,
            previewActions: previewActions,
            connectTerminal: connectTerminal,
            collapseTerminal: collapseTerminal,
            toggleSFTP: toggleSFTP,
            collapseSFTP: collapseSFTP,
            toggleMonitorCollapsed: toggleMonitorCollapsed,
            selectTerminalTab: selectTerminalTab,
            closeTerminalTab: closeTerminalTab,
            addSameServerTab: addSameServerTab,
            openServerTab: openServerTab
        )
    }
}

private struct ServerDetailColumnsStage: View {
    @ObservedObject var activeState: HostState
    @ObservedObject var presentation: ServerDetailPresentation
    var previewActions: PanelPreviewActions?
    let connectTerminal: () -> Void
    let collapseTerminal: () -> Void
    var toggleSFTP: () -> Void
    var collapseSFTP: () -> Void
    var toggleMonitorCollapsed: () -> Void
    var selectTerminalTab: (UUID) -> Void
    var closeTerminalTab: (UUID) -> Void
    var addSameServerTab: () -> Void
    var openServerTab: (UUID) -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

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
                        MonitorColor.line.frame(width: 1)
                    }
                    switch column {
                    case .monitor:
                        PanelView(
                            model: activeState,
                            previewActions: previewActions,
                            terminalExpanded: hasTerminal,
                            sftpExpanded: hasSFTP,
                            terminalCompression: compression,
                            visibleColumns: visibleColumns,
                            moveColumn: { delta in moveColumn(.monitor, by: delta, visible: activeSet) },
                            setColumnPlacement: { place in moveColumnToPlacement(.monitor, placement: place) },
                            setColumnPreset: { preset in applyColumnPreset(preset) }
                        )
                        .frame(width: panelLayoutWidth)
                        .opacity(monitorCollapseOpacity)
                        .frame(width: widths.monitor, alignment: .leading)
                        .clipped()

                    case .terminal:
                        if let terminal = presentation.terminal {
                            SSHTerminalPane(
                                session: terminal,
                                hostState: activeState,
                                tabs: presentation.openTabs.isEmpty ? [terminal] : presentation.openTabs,
                                availableServers: presentation.availableServers.isEmpty ? activeState.servers : presentation.availableServers,
                                monitorCollapsed: presentation.monitorCollapsed,
                                sftpExpanded: hasSFTP,
                                visibleColumns: visibleColumns,
                                columnOrder: columnOrder,
                                toggleMonitorCollapsed: toggleMonitorCollapsed,
                                toggleSFTP: toggleSFTP,
                                moveColumn: { delta in moveColumn(.terminal, by: delta, visible: activeSet) },
                                setColumnPlacement: { place in moveColumnToPlacement(.terminal, placement: place) },
                                setColumnPreset: { preset in applyColumnPreset(preset) },
                                selectTab: selectTerminalTab,
                                closeTab: closeTerminalTab,
                                addSameServerTab: addSameServerTab,
                                openServerTab: openServerTab,
                                connect: connectTerminal,
                                collapse: collapseTerminal,
                                showsPin: previewActions != nil
                            )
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
                                columnOrder: columnOrder,
                                terminalOpen: hasTerminal,
                                openTerminal: {
                                    if let previewActions { previewActions.openTerminal() }
                                    else { activeState.openTerminal?() }
                                },
                                sendPathToTerminal: { path in
                                    presentation.terminal?.insertEscapedPath(path)
                                },
                                moveColumn: { delta in moveColumn(.sftp, by: delta, visible: activeSet) },
                                setColumnPlacement: { place in moveColumnToPlacement(.sftp, placement: place) },
                                setColumnPreset: { preset in applyColumnPreset(preset) },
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
        .clipShape(RoundedRectangle(cornerRadius: 15, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 15, style: .continuous)
                .strokeBorder((presentation.terminal == nil && presentation.sftp == nil) ? .clear : MonitorColor.border, lineWidth: 0.75)
        )
        .preferredColorScheme(activeState.preferences.appearance.colorScheme)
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

    private func moveColumn(_ column: WorkspaceColumn, by delta: Int, visible: Set<WorkspaceColumn>) {
        activeState.updatePreferences { prefs in
            prefs.workspaceColumnOrder = WorkspaceColumn.moving(
                column,
                by: delta,
                in: prefs.workspaceColumnOrder,
                visible: visible
            )
        }
    }

    private func moveColumnToPlacement(_ column: WorkspaceColumn, placement: WorkspaceColumnPlacement) {
        activeState.updatePreferences { prefs in
            prefs.workspaceColumnOrder = WorkspaceColumn.movingToPlacement(
                column,
                placement: placement,
                in: prefs.workspaceColumnOrder
            )
        }
    }

    private func applyColumnPreset(_ preset: [WorkspaceColumn]) {
        let normalized = WorkspaceColumn.normalizedOrder(preset)
        activeState.updatePreferences { prefs in
            prefs.workspaceColumnOrder = normalized
        }
    }
}
