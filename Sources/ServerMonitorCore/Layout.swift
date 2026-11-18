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

    private static func intersectionArea(_ a: CGRect, _ b: CGRect) -> CGFloat {
        let overlap = a.intersection(b)
        return overlap.isNull ? 0 : overlap.width * overlap.height
    }
}
