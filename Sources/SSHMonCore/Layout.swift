import Foundation
import CoreGraphics

/// Keeps a restored panel visible after display removal or resolution changes.
public enum PanelLayout {
    public static func clampedFrame(_ frame: CGRect, visibleFrames: [CGRect], minimumSize: CGSize = CGSize(width: 280, height: 160)) -> CGRect {
        guard let first = visibleFrames.first else { return frame }
        let matching = visibleFrames.max { lhs, rhs in
            intersectionArea(frame, lhs) < intersectionArea(frame, rhs)
        } ?? first
        let screen = intersectionArea(frame, matching) > 0 ? matching : first
        let width = min(max(frame.width, minimumSize.width), screen.width)
        let height = min(max(frame.height, minimumSize.height), screen.height)
        return CGRect(x: min(max(frame.minX, screen.minX), screen.maxX - width),
                      y: min(max(frame.minY, screen.minY), screen.maxY - height),
                      width: width, height: height)
    }

    /// Allows a user-dragged window to extend partially beyond screen edges like
    /// standard macOS windows while keeping a grab strip reachable on screen.
    /// Falls back to full clamping if the window no longer intersects any screen
    /// (for example after disconnecting an external monitor).
    public static func reachableFrame(
        _ frame: CGRect,
        visibleFrames: [CGRect],
        minimumVisibleWidth: CGFloat = 80,
        minimumVisibleTop: CGFloat = 44
    ) -> CGRect {
        guard let first = visibleFrames.first else { return frame }
        let matching = visibleFrames.max { lhs, rhs in
            intersectionArea(frame, lhs) < intersectionArea(frame, rhs)
        } ?? first
        guard intersectionArea(frame, matching) > 0 else {
            return clampedFrame(frame, visibleFrames: visibleFrames, minimumSize: CGSize(width: 1, height: 1))
        }
        let screen = matching
        let keepX = min(minimumVisibleWidth, frame.width)
        let keepTop = min(minimumVisibleTop, frame.height)
        let minX = screen.minX - frame.width + keepX
        let maxX = screen.maxX - keepX
        let clampedX = min(max(frame.minX, minX), maxX)
        let minTopY = screen.minY + keepTop
        let maxTopY = screen.maxY
        let clampedTopY = min(max(frame.maxY, minTopY), maxTopY)
        return CGRect(x: clampedX, y: clampedTopY - frame.height, width: frame.width, height: frame.height)
    }

    private static func intersectionArea(_ a: CGRect, _ b: CGRect) -> CGFloat {
        let overlap = a.intersection(b)
        return overlap.isNull ? 0 : overlap.width * overlap.height
    }
}
