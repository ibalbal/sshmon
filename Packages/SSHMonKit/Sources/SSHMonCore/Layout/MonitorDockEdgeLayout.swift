import CoreGraphics

public struct MonitorDockEdgeLayout: Equatable, Sendable {
    public static let preferredDrawerSize = CGSize(width: 280, height: 528)

    public let handle: CGRect
    public let drawer: CGRect
    public var expandedFrame: CGRect { handle.union(drawer) }

    public init(edge: MonitorDockEdge, screen: CGRect) {
        let handleSize = CGSize(width: min(28, screen.width / 3), height: min(76, screen.height))
        let drawerSize = CGSize(width: min(Self.preferredDrawerSize.width, screen.width - handleSize.width),
                                height: min(Self.preferredDrawerSize.height, screen.height * 0.8))
        let handleX = edge == .right ? screen.maxX - handleSize.width : screen.minX
        handle = CGRect(x: handleX, y: screen.midY - handleSize.height / 2,
                        width: handleSize.width, height: handleSize.height)
        let seam = edge == .right ? handle.minX : handle.maxX
        drawer = CGRect(x: edge == .right ? seam - drawerSize.width : seam,
                        y: screen.midY - drawerSize.height / 2,
                        width: drawerSize.width, height: drawerSize.height)
    }

    public func adjacentPreviewFrame(size: CGSize, screen: CGRect) -> CGRect? {
        let inwardIsLeft = handle.midX > drawer.midX
        let gap: CGFloat = 8
        let height = min(size.height, screen.height)
        let x = inwardIsLeft ? drawer.minX - gap - size.width : drawer.maxX + gap
        let y = min(max(drawer.midY - height / 2, screen.minY), screen.maxY - height)
        let frame = CGRect(x: x, y: y, width: size.width, height: height)
        return screen.contains(frame) ? frame : nil
    }
}
