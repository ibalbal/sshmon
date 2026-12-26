import SSHMonCore
import SwiftUI

/// Composes local and remote Workbench panes over the shared non-generic `TerminalSplitTreeView`
/// so `TerminalStageLeafHost` / `TerminalEmulatorSurface` stays at one invariant structural
/// identity across local ↔ remote switches and single ↔ split ↔ nested-split layouts.
struct WorkbenchUnifiedSplitTreeView: View {
    let node: TerminalSplitTree.Node
    let configuration: WorkbenchTerminalStageHost.Configuration
    let colorScheme: ColorScheme
    let isDark: Bool
    let primaryText: Color
    let secondary: Color
    let pillBackground: Color
    let lineSeparator: Color
    let reduceMotion: Bool

    private var activeDividerMint: Color {
        switch configuration {
        case .remote: MonitorColor.mint
        case .local: .accentColor
        }
    }

    private var activeDividerSeparator: Color {
        switch configuration {
        case .remote: lineSeparator
        case .local: Color(nsColor: .separatorColor)
        }
    }

    private func beginSplitDrag(
        splitID: UUID,
        initialRatio: Double,
        dragSpan: CGFloat
    ) -> SplitDividerDragSession {
        switch configuration {
        case .remote(let cfg):
            TerminalSplitTreeView<EmptyView>.makeSplitDragSession(
                splitContainer: cfg.session.splitContainer,
                splitID: splitID,
                initialRatio: initialRatio,
                dragSpan: dragSpan
            )
        case .local(let tab, _):
            TerminalSplitTreeView<EmptyView>.makeSplitDragSession(
                splitContainer: tab,
                splitID: splitID,
                initialRatio: initialRatio,
                dragSpan: dragSpan
            )
        }
    }

    private func resetRatio(splitID: UUID) {
        switch configuration {
        case .remote(let cfg):
            TerminalSplitTreeView<EmptyView>.resetSplitRatio(
                splitContainer: cfg.session.splitContainer,
                splitID: splitID
            )
        case .local(let tab, _):
            TerminalSplitTreeView<EmptyView>.resetSplitRatio(
                splitContainer: tab,
                splitID: splitID
            )
        }
    }

    var body: some View {
        TerminalSplitTreeView(
            node: node,
            mint: activeDividerMint,
            lineSeparator: activeDividerSeparator,
            onBeginSplitDrag: beginSplitDrag,
            onResetRatio: resetRatio
        ) { paneID in
            leafContent(for: paneID)
        }
    }

    @ViewBuilder
    private func leafContent(for paneID: TerminalPaneID) -> some View {
        let resolved: (terminal: SSHShellView, canvasColor: Color, interactive: Bool)? = {
            switch configuration {
            case .remote(let cfg):
                guard let pane = cfg.session.splitContainer.session(for: paneID) else { return nil }
                let bg = Color(nsColor: SSHTerminalAppearance.swiftUICanvasColor(
                    theme: cfg.session.canvasState.colorTheme,
                    appIsDark: colorScheme == .dark
                ))
                return (pane.terminal, bg, pane.canvasState.hasStarted)
            case .local(let tab, _):
                guard let pane = tab.session(for: paneID) else { return nil }
                return (pane.terminal, WorkbenchLocalTerminalPane.canvasColor(for: pane, colorScheme: colorScheme), true)
            }
        }()

        if let resolved {
            TerminalStageLeafHost(
                paneID: paneID,
                terminal: resolved.terminal,
                canvasColor: resolved.canvasColor,
                isCanvasInteractive: resolved.interactive,
                topChrome: { leafTopChrome(for: paneID) },
                canvasOverlay: { leafCanvasOverlay(for: paneID, canvasColor: resolved.canvasColor) }
            )
            .overlay(alignment: .top) { splitTopAccent(for: paneID) }
            .overlay { splitBorderAccent(for: paneID) }
            .clipped()
            .accessibilityIdentifier(WorkbenchStageAccessibility.terminalIdentifier(for: paneID))
        }
    }

    @ViewBuilder
    private func leafTopChrome(for paneID: TerminalPaneID) -> some View {
        switch configuration {
        case .remote(let cfg):
            if let pane = cfg.session.splitContainer.session(for: paneID) {
                SSHLeafTopChrome(
                    paneSession: pane,
                    splitContainer: cfg.session.splitContainer,
                    isDark: isDark,
                    primaryText: primaryText,
                    secondary: secondary,
                    mint: MonitorColor.mint,
                    lineSeparator: lineSeparator
                )
            }
        case .local(let tab, let restart):
            if let pane = tab.session(for: paneID) {
                VStack(spacing: 0) {
                    LocalTerminalHostChrome(host: pane.host, splitContainer: tab)
                    WorkbenchLocalTerminalTopChrome(activeSession: pane) {
                        restart(pane.id)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func leafCanvasOverlay(for paneID: TerminalPaneID, canvasColor: Color) -> some View {
        switch configuration {
        case .remote(let cfg):
            if let pane = cfg.session.splitContainer.session(for: paneID) {
                SSHLeafCanvasOverlay(
                    paneSession: pane,
                    splitContainer: cfg.session.splitContainer,
                    hostState: cfg.hostState,
                    canvasColor: canvasColor,
                    isDark: isDark,
                    primaryText: primaryText,
                    secondary: secondary,
                    mint: MonitorColor.mint,
                    pillBackground: pillBackground,
                    lineSeparator: lineSeparator,
                    reduceMotion: reduceMotion,
                    connectPane: cfg.connectPane
                )
            }
        case .local(let tab, _):
            if let pane = tab.session(for: paneID) {
                WorkbenchLocalTerminalCanvasOverlays(activeSession: pane)
            }
        }
    }

    @ViewBuilder
    private func splitTopAccent(for paneID: TerminalPaneID) -> some View {
        if case .remote(let cfg) = configuration, cfg.session.splitContainer.hasSplits {
            let isFocused = (cfg.session.splitContainer.focusedSessionID == paneID)
            let isBroadcast = cfg.session.splitContainer.isBroadcastInputEnabled
            let accent = isBroadcast ? TerminalActivityPalette.broadcastAmber : MonitorColor.mint
            Rectangle()
                .fill((isFocused || isBroadcast) ? accent.opacity(isDark ? 0.78 : 0.86) : Color.clear)
                .frame(height: isBroadcast ? 2.0 : 1.5)
                .allowsHitTesting(false)
        }
    }

    @ViewBuilder
    private func splitBorderAccent(for paneID: TerminalPaneID) -> some View {
        switch configuration {
        case .remote(let cfg):
            if cfg.session.splitContainer.hasSplits {
                let isFocused = (cfg.session.splitContainer.focusedSessionID == paneID)
                let isBroadcast = cfg.session.splitContainer.isBroadcastInputEnabled
                Rectangle()
                    .strokeBorder(
                        isBroadcast
                            ? TerminalActivityPalette.broadcastAmber.opacity(isDark ? 0.55 : 0.65)
                            : (isFocused ? MonitorColor.mint.opacity(isDark ? 0.24 : 0.30) : Color.clear),
                        lineWidth: isBroadcast ? 1.25 : 0.75
                    )
                    .allowsHitTesting(false)
            }
        case .local(let tab, _):
            if tab.hasSplits && tab.focusedSessionID == paneID {
                Rectangle()
                    .strokeBorder(Color.accentColor, lineWidth: 1.5)
                    .allowsHitTesting(false)
            }
        }
    }
}
