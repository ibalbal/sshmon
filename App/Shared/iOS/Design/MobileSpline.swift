import SwiftUI

// MARK: - Catmull-Rom Spline Sparklines (Apple Stocks / Weather Curve Quality)

public enum MobileSpline {
    public static func build(
        coords: [CGPoint],
        canvasHeight: CGFloat
    ) -> (line: Path, area: Path, last: CGPoint)? {
        guard let first = coords.first, let last = coords.last else { return nil }
        if coords.count == 1 {
            let p = Path(ellipseIn: CGRect(x: first.x - 2, y: first.y - 2, width: 4, height: 4))
            return (p, Path(), first)
        }
        var line = Path()
        line.move(to: first)
        for i in 0..<(coords.count - 1) {
            let p0 = coords[max(0, i - 1)]
            let p1 = coords[i]
            let p2 = coords[i + 1]
            let p3 = coords[min(coords.count - 1, i + 2)]
            let cp1 = CGPoint(x: p1.x + (p2.x - p0.x) / 6.0, y: p1.y + (p2.y - p0.y) / 6.0)
            let cp2 = CGPoint(x: p2.x - (p3.x - p1.x) / 6.0, y: p2.y - (p3.y - p1.y) / 6.0)
            line.addCurve(to: p2, control1: cp1, control2: cp2)
        }
        var area = line
        area.addLine(to: CGPoint(x: last.x, y: canvasHeight))
        area.addLine(to: CGPoint(x: first.x, y: canvasHeight))
        area.closeSubpath()
        return (line, area, last)
    }
}
