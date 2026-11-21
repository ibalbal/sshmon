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

/// One window and one outer surface. Only the right column owns terminal input.
struct ServerDetailWorkspace: View {
    @ObservedObject var state: HostState
    @ObservedObject var presentation: ServerDetailPresentation
    var previewActions: PanelPreviewActions?
    let connectTerminal: () -> Void
    let collapseTerminal: () -> Void
    var toggleMonitorCollapsed: () -> Void = {}
    var selectTerminalTab: (UUID) -> Void = { _ in }
    var closeTerminalTab: (UUID) -> Void = { _ in }
    var addSameServerTab: () -> Void = {}
    var openServerTab: (UUID) -> Void = { _ in }

    private var activeState: HostState {
        presentation.hostState ?? state
    }

    var body: some View {
        GeometryReader { geometry in
            let monitorWidth = presentation.terminal == nil ? geometry.size.width : presentation.monitorWidth
            let normalWidth = activeState.preferences.width
            let compactWidth = ServerDetailLayout.monitorColumnWidth(normalWidth, terminalExpanded: true, monitorCollapsed: false)
            let compression = presentation.terminal == nil
                ? 0
                : min(1, max(0, (normalWidth - max(compactWidth, monitorWidth)) / max(1, normalWidth - compactWidth)))
            let panelLayoutWidth = presentation.terminal == nil ? monitorWidth : max(compactWidth, monitorWidth)
            let monitorCollapseOpacity = presentation.terminal == nil
                ? 1.0
                : min(1.0, max(0.0, Double(monitorWidth / max(1, compactWidth * 0.65))))
            let dividerWidth: CGFloat = (presentation.terminal != nil && monitorWidth > 0.5) ? 1 : 0

            HStack(spacing: 0) {
                if monitorWidth > 0.5 || presentation.terminal == nil {
                    PanelView(model: activeState, previewActions: previewActions, terminalExpanded: presentation.terminal != nil,
                              terminalCompression: compression)
                        .frame(width: panelLayoutWidth)
                        .opacity(monitorCollapseOpacity)
                        .frame(width: monitorWidth, alignment: .leading)
                        .clipped()
                }
                if let terminal = presentation.terminal {
                    if dividerWidth > 0 {
                        MonitorColor.line.frame(width: dividerWidth)
                    }
                    SSHTerminalPane(
                        session: terminal,
                        hostState: activeState,
                        tabs: presentation.openTabs.isEmpty ? [terminal] : presentation.openTabs,
                        availableServers: presentation.availableServers.isEmpty ? activeState.servers : presentation.availableServers,
                        monitorCollapsed: presentation.monitorCollapsed,
                        toggleMonitorCollapsed: toggleMonitorCollapsed,
                        selectTab: selectTerminalTab,
                        closeTab: closeTerminalTab,
                        addSameServerTab: addSameServerTab,
                        openServerTab: openServerTab,
                        connect: connectTerminal,
                        collapse: collapseTerminal,
                        showsPin: previewActions != nil
                    )
                    .frame(width: max(0, geometry.size.width - monitorWidth - dividerWidth), height: geometry.size.height)
                    .opacity(presentation.terminalOpacity)
                    .clipped()
                    .allowsHitTesting(!presentation.isAnimating)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .clipShape(RoundedRectangle(cornerRadius: 15, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 15, style: .continuous)
            .strokeBorder(presentation.terminal == nil ? .clear : MonitorColor.border, lineWidth: 0.75))
        .preferredColorScheme(activeState.preferences.appearance.colorScheme)
    }
}
