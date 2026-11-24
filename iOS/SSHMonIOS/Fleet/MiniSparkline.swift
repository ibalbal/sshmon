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

struct MiniSparklineShape: Shape {
    var vector: AnimatableVector

    var animatableData: AnimatableVector {
        get { vector }
        set { vector = newValue }
    }

    func path(in rect: CGRect) -> Path {
        var path = Path()
        let values = vector.values
        guard values.count >= 2, rect.width > 1, rect.height > 1 else { return path }

        let insetY: CGFloat = 1.5
        let usableH = max(1, rect.height - insetY * 2)
        let stepX = rect.width / CGFloat(values.count - 1)

        for (index, raw) in values.enumerated() {
            let clamped = min(100, max(0, raw))
            let x = CGFloat(index) * stepX
            let y = insetY + usableH * CGFloat(1.0 - clamped / 100.0)
            let point = CGPoint(x: x, y: y)
            if index == 0 {
                path.move(to: point)
            } else {
                path.addLine(to: point)
            }
        }
        return path
    }
}

/// Compact 56×18pt real-sample CPU sparkline with animatable `Shape` interpolation.
struct MiniSparkline: View {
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
                MiniSparklineShape(vector: AnimatableVector(values: realValues))
                    .stroke(
                        tint,
                        style: StrokeStyle(
                            lineWidth: MobileMetrics.sparklineLineWidth,
                            lineCap: .round,
                            lineJoin: .round
                        )
                    )
                    .motionAware(MobileMotion.value, value: realValues)
            } else {
                Color.clear
            }
        }
        .frame(width: MobileMetrics.sparklineWidth, height: MobileMetrics.sparklineHeight)
        .accessibilityHidden(true)
    }
}
