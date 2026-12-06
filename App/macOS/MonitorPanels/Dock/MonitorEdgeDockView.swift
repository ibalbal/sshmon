import Observation
import SwiftUI
import SSHMonCore

@MainActor
@Observable
final class MonitorEdgeDockPresentation {
    var side = MonitorDockEdge.right
    var handleSize = CGSize(width: 28, height: 76)
    var drawerSize = MonitorDockEdgeLayout.preferredDrawerSize
    var mountsDrawer = false
    var expanded = false
}

private struct MonitorEdgeDockHandle: View {
    let model: AppModel
    let presentation: MonitorEdgeDockPresentation
    let onPress: () -> Void
    @State private var hovered = false

    private var shape: UnevenRoundedRectangle {
        let radius: CGFloat = 11
        let right = presentation.side == .right
        return UnevenRoundedRectangle(topLeadingRadius: right ? radius : 0,
                                     bottomLeadingRadius: right ? radius : 0,
                                     bottomTrailingRadius: right ? 0 : radius,
                                     topTrailingRadius: right ? 0 : radius)
    }

    var body: some View {
        Button(action: onPress) {
            VStack(spacing: 8) {
                Image(systemName: presentation.side == .right ? "chevron.left" : "chevron.right")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(hovered || presentation.expanded ? MonitorColor.mint : MonitorColor.secondary)
                Text(model.servers.count, format: .number)
                    .font(.system(size: 10, weight: .semibold, design: .monospaced))
                    .foregroundStyle(MonitorColor.text)
                    .lineLimit(1)
                    .minimumScaleFactor(0.6)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(MonitorColor.background, in: shape)
            .overlay { shape.strokeBorder(MonitorColor.border) }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
        .preferredColorScheme(model.appAppearance.colorScheme)
        .accessibilityLabel(Text("打开侧边服务器列表"))
        .accessibilityValue(Text("\(model.servers.count) 台"))
    }
}

struct MonitorEdgeDockSurface: View {
    let model: AppModel
    let session: MonitorDockSession
    let presentation: MonitorEdgeDockPresentation
    let onReveal: () -> Void
    let onCollapse: () -> Void

    var body: some View {
        GeometryReader { viewport in
            let right = presentation.side == .right
            let handleWidth = min(presentation.handleSize.width, viewport.size.width)
            let listWidth = max(0, viewport.size.width - handleWidth)
            let handle = MonitorEdgeDockHandle(model: model, presentation: presentation, onPress: onReveal)
                .frame(width: handleWidth, height: min(presentation.handleSize.height, viewport.size.height))

            HStack(spacing: 0) {
                if !right { handle }
                if presentation.mountsDrawer {
                    MonitorDockView(model: model, session: session, onSearch: onReveal, onCollapse: onCollapse)
                        .frame(width: presentation.drawerSize.width, height: presentation.drawerSize.height)
                        .frame(width: listWidth, height: viewport.size.height, alignment: right ? .leading : .trailing)
                        .clipped()
                        .allowsHitTesting(presentation.expanded)
                        .accessibilityHidden(!presentation.expanded)
                }
                if right { handle }
            }
            .frame(width: viewport.size.width, height: viewport.size.height)
        }
    }
}
