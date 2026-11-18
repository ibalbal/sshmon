import Foundation

/// Turns trackpad points into terminal rows without the old 3/10/page jumps.
public struct TerminalScrollAccumulator: Sendable {
    private var remainder: Double = 0
    public init() {}
    public mutating func reset() { remainder = 0 }
    public mutating func consume(delta: Double, precise: Bool, rowHeight: Double, began: Bool = false) -> Int {
        guard delta.isFinite, rowHeight.isFinite, rowHeight > 0 else { return 0 }
        if began || delta * remainder < 0 { remainder = 0 }
        let rows = precise ? delta / rowHeight : delta * 3
        remainder += min(1_000, max(-1_000, rows))
        let whole = Int(remainder.rounded(.towardZero))
        remainder -= Double(whole)
        return whole
    }
}
