import SwiftUI

/// Keeps the two cards adjacent when each can hold a readable fingerprint column.
struct AirTTYFingerprintComparisonLayout: Layout {
    var minimumColumnWidth: CGFloat
    private let spacing: CGFloat = 12

    func sizeThatFits(
        proposal: ProposedViewSize,
        subviews: Subviews,
        cache: inout ()
    ) -> CGSize {
        let idealWidth = subviews.map { $0.sizeThatFits(.unspecified).width }.max() ?? 0
        let width = proposal.width.flatMap { $0.isFinite ? $0 : nil } ?? (idealWidth * 2 + spacing)
        let sideBySide = fitsColumns(width: width)
        let column = proposalForCard(width: width, sideBySide: sideBySide)
        let heights = subviews.map { $0.sizeThatFits(column).height }
        let height = sideBySide ? (heights.max() ?? 0) : heights.reduce(0, +) + spacing
        return CGSize(width: width, height: height)
    }

    func placeSubviews(
        in bounds: CGRect,
        proposal: ProposedViewSize,
        subviews: Subviews,
        cache: inout ()
    ) {
        let sideBySide = fitsColumns(width: bounds.width)
        let column = proposalForCard(width: bounds.width, sideBySide: sideBySide)
        var position = bounds.origin
        for subview in subviews {
            subview.place(at: position, anchor: .topLeading, proposal: column)
            if sideBySide {
                position.x += subview.sizeThatFits(column).width + spacing
            } else {
                position.y += subview.sizeThatFits(column).height + spacing
            }
        }
    }

    private func fitsColumns(width: CGFloat) -> Bool {
        width >= minimumColumnWidth * 2 + spacing
    }

    private func proposalForCard(width: CGFloat, sideBySide: Bool) -> ProposedViewSize {
        ProposedViewSize(width: sideBySide ? (width - spacing) / 2 : width, height: nil)
    }
}
