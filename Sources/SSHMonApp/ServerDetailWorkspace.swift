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

    var body: some View {
        GeometryReader { geometry in
            let monitorWidth = presentation.terminal == nil ? geometry.size.width : presentation.monitorWidth
            let normalWidth = state.preferences.width
            let compactWidth = ServerDetailLayout.monitorColumnWidth(normalWidth, terminalExpanded: true)
            let compression = presentation.terminal == nil ? 0 : min(1, max(0, (normalWidth - monitorWidth) / max(1, normalWidth - compactWidth)))
            HStack(spacing: 0) {
                PanelView(model: state, previewActions: previewActions, terminalExpanded: presentation.terminal != nil,
                          terminalCompression: compression)
                    .frame(width: monitorWidth)
                    .clipped()
                if let terminal = presentation.terminal {
                    MonitorColor.line.frame(width: 1)
                    SSHTerminalPane(session: terminal, connect: connectTerminal, collapse: collapseTerminal, showsPin: previewActions != nil)
                        .id(terminal.server.id)
                        .frame(width: max(0, geometry.size.width - monitorWidth - 1), height: geometry.size.height)
                        .opacity(presentation.terminalOpacity).clipped()
                        .allowsHitTesting(!presentation.isAnimating)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .clipShape(RoundedRectangle(cornerRadius: 15, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 15, style: .continuous)
            .strokeBorder(presentation.terminal == nil ? .clear : MonitorColor.border, lineWidth: 0.75))
        .preferredColorScheme(state.preferences.appearance.colorScheme)
    }
}
