import Foundation

/// An explicit drag owns the top-left anchor until the user resets it.
public struct FloatingDetailPlacement: Codable, Equatable, Sendable {
    public private(set) var topLeft: CGPoint?
    public init() {}
    public mutating func pin(_ frame: CGRect) {
        guard frame.minX.isFinite, frame.maxY.isFinite else { return }
        topLeft = CGPoint(x: frame.minX, y: frame.maxY)
    }
    public mutating func reset() { topLeft = nil }
    public func frame(size: CGSize, dock: CGRect, screens: [CGRect]) -> CGRect {
        guard let topLeft, topLeft.x.isFinite, topLeft.y.isFinite else {
            return MonitorDockLayout.previewFrame(anchor: dock, size: size, screens: screens)
        }
        return PanelLayout.clampedFrame(CGRect(x: topLeft.x, y: topLeft.y - size.height,
            width: size.width, height: size.height), visibleFrames: screens, minimumSize: CGSize(width: 1, height: 1))
    }
}
