import CoreGraphics
import Foundation

/// Screen coordinates keep a window drag stable as its local origin moves.
public struct FloatingDragInteraction: Equatable, Sendable {
    public private(set) var moving = false
    private var startPoint: CGPoint?
    private var startOrigin: CGPoint?
    public init() {}
    public mutating func begin(screenPoint: CGPoint, windowOrigin: CGPoint) {
        moving = false; startPoint = screenPoint; startOrigin = windowOrigin
    }
    public mutating func update(screenPoint: CGPoint) -> CGPoint? {
        guard let startPoint, let startOrigin else { return nil }
        let delta = CGPoint(x: screenPoint.x - startPoint.x, y: screenPoint.y - startPoint.y)
        if !moving, hypot(delta.x, delta.y) >= 4 { moving = true }
        return moving ? CGPoint(x: startOrigin.x + delta.x, y: startOrigin.y + delta.y) : nil
    }
    @discardableResult public mutating func finish() -> Bool {
        let wasMoving = moving
        moving = false; startPoint = nil; startOrigin = nil
        return wasMoving
    }
}
