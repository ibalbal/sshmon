import SwiftUI
import SSHMonShared

/// VectorArithmetic wrapper enabling smooth SwiftUI Shape interpolation across real telemetry samples.
struct AnimatableVector: VectorArithmetic {
    var values: [Double]

    static var zero: AnimatableVector { AnimatableVector(values: []) }

    var magnitudeSquared: Double {
        values.reduce(0) { $0 + $1 * $1 }
    }

    mutating func scale(by rhs: Double) {
        for index in values.indices {
            values[index] *= rhs
        }
    }

    static func + (lhs: AnimatableVector, rhs: AnimatableVector) -> AnimatableVector {
        let count = max(lhs.values.count, rhs.values.count)
        guard count > 0 else { return .zero }
        let a = padded(lhs.values, to: count)
        let b = padded(rhs.values, to: count)
        return AnimatableVector(values: zip(a, b).map(+))
    }

    static func - (lhs: AnimatableVector, rhs: AnimatableVector) -> AnimatableVector {
        let count = max(lhs.values.count, rhs.values.count)
        guard count > 0 else { return .zero }
        let a = padded(lhs.values, to: count)
        let b = padded(rhs.values, to: count)
        return AnimatableVector(values: zip(a, b).map(-))
    }

    private static func padded(_ array: [Double], to count: Int) -> [Double] {
        guard array.count < count else { return array }
        let fill = array.last ?? 0
        return array + Array(repeating: fill, count: count - array.count)
    }
}

private enum SparklineGeometry {
    static func points(from values: [Double], in rect: CGRect, rightInset: CGFloat = 3) -> [CGPoint] {
        guard values.count >= 2, rect.width > 4, rect.height > 4 else { return [] }
        let topInset: CGFloat = 3.0
        let bottomInset: CGFloat = 2.0
        let usableH = max(1, rect.height - topInset - bottomInset)
        let usableW = max(1, rect.width - rightInset - 1)
        let stepX = usableW / CGFloat(values.count - 1)

        return values.enumerated().map { index, raw in
            let clamped = min(100, max(0, raw))
            let x = 1 + CGFloat(index) * stepX
            let y = topInset + usableH * CGFloat(1.0 - clamped / 100.0)
            return CGPoint(x: x, y: y)
        }
    }

    static func smoothLinePath(points: [CGPoint]) -> Path {
        var path = Path()
        guard let first = points.first else { return path }
        path.move(to: first)
        guard points.count > 1 else { return path }
        if points.count == 2 {
            path.addLine(to: points[1])
            return path
        }

        for i in 0..<(points.count - 1) {
            let p0 = points[max(0, i - 1)]
            let p1 = points[i]
            let p2 = points[i + 1]
            let p3 = points[min(points.count - 1, i + 2)]
            let cp1 = CGPoint(
                x: p1.x + (p2.x - p0.x) / 6.0,
                y: p1.y + (p2.y - p0.y) / 6.0
            )
            let cp2 = CGPoint(
                x: p2.x - (p3.x - p1.x) / 6.0,
                y: p2.y - (p3.y - p1.y) / 6.0
            )
            path.addCurve(to: p2, control1: cp1, control2: cp2)
        }
        return path
    }
}

struct MiniSparklineShape: Shape {
    var vector: AnimatableVector

    var animatableData: AnimatableVector {
        get { vector }
        set { vector = newValue }
    }

    func path(in rect: CGRect) -> Path {
        let pts = SparklineGeometry.points(from: vector.values, in: rect)
        return SparklineGeometry.smoothLinePath(points: pts)
    }
}

struct MiniSparklineAreaShape: Shape {
    var vector: AnimatableVector

    var animatableData: AnimatableVector {
        get { vector }
        set { vector = newValue }
    }

    func path(in rect: CGRect) -> Path {
        let pts = SparklineGeometry.points(from: vector.values, in: rect)
        guard let first = pts.first, let last = pts.last else { return Path() }
        var area = SparklineGeometry.smoothLinePath(points: pts)
        area.addLine(to: CGPoint(x: last.x, y: rect.height))
        area.addLine(to: CGPoint(x: first.x, y: rect.height))
        area.closeSubpath()
        return area
    }
}

/// Smooth 68×24pt Apple Stocks-inspired real-sample sparkline with soft vertical gradient fill and live endpoint dot.
struct MiniSparkline: View {
    @Environment(\.colorScheme) private var colorScheme
    let points: [SnapshotPoint]
    let tint: Color

    private var realValues: [Double] {
        Array(
            points
                .compactMap { point -> Double? in
                    guard let value = point.value, value.isFinite else { return nil }
                    return min(100, max(0, value))
                }
                .suffix(MobileMetrics.sparklineMaxPoints)
        )
    }

    var body: some View {
        Group {
            if realValues.count >= 2 {
                let vector = AnimatableVector(values: realValues)
                ZStack {
                    MiniSparklineAreaShape(vector: vector)
                        .fill(
                            LinearGradient(
                                colors: [
                                    tint.opacity(colorScheme == .dark ? 0.30 : 0.18),
                                    tint.opacity(0.0),
                                ],
                                startPoint: .top,
                                endPoint: .bottom
                            )
                        )

                    MiniSparklineShape(vector: vector)
                        .stroke(
                            tint,
                            style: StrokeStyle(
                                lineWidth: MobileMetrics.sparklineLineWidth,
                                lineCap: .round,
                                lineJoin: .round
                            )
                        )

                    if let lastValue = realValues.last {
                        GeometryReader { proxy in
                            let topInset: CGFloat = 3.0
                            let bottomInset: CGFloat = 2.0
                            let usableH = max(1, proxy.size.height - topInset - bottomInset)
                            let y = topInset + usableH * CGFloat(1.0 - lastValue / 100.0)
                            let x = max(2, proxy.size.width - 3)
                            Circle()
                                .fill(tint)
                                .frame(width: 4.5, height: 4.5)
                                .shadow(color: tint.opacity(0.5), radius: 2.5)
                                .position(x: x, y: y)
                        }
                    }
                }
                .motionAware(MobileMotion.value, value: realValues)
            } else {
                Color.clear
            }
        }
        .frame(width: MobileMetrics.sparklineWidth, height: MobileMetrics.sparklineHeight)
        .accessibilityHidden(true)
    }
}
