import SwiftUI

/// Buttons side by side in equal widths, or below each other when a label doesn't fit on one line there.
struct StackingButtons: Layout {
    private static let spacing: CGFloat = 16

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache _: inout ()) -> CGSize {
        let idealWidth = subviews.map { $0.sizeThatFits(.unspecified).width }.reduce(0, +) + Self.spacing * CGFloat(max(subviews.count - 1, 0))
        let width = proposal.replacingUnspecifiedDimensions(by: CGSize(width: idealWidth, height: 0)).width
        return CGSize(width: width, height: frames(width: width, subviews: subviews).map(\.maxY).max() ?? 0)
    }

    func placeSubviews(in bounds: CGRect, proposal _: ProposedViewSize, subviews: Subviews, cache _: inout ()) {
        for (subview, frame) in zip(subviews, frames(width: bounds.width, subviews: subviews)) {
            subview.place(
                at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY), proposal: ProposedViewSize(frame.size)
            )
        }
    }

    private func frames(width: CGFloat, subviews: Subviews) -> [CGRect] {
        let count = CGFloat(max(subviews.count, 1))
        let share = max((width - Self.spacing * (count - 1)) / count, 0)
        let isStacked = subviews.contains { $0.sizeThatFits(.unspecified).width > share }
        let buttonWidth = isStacked ? width : share
        let heights = subviews.map { $0.sizeThatFits(ProposedViewSize(width: buttonWidth, height: nil)).height }
        let rowHeight = heights.max() ?? 0
        var origin = CGPoint.zero
        return heights.map { height in
            let frame = CGRect(origin: origin, size: CGSize(width: buttonWidth, height: isStacked ? height : rowHeight))
            if isStacked {
                origin.y += height + Self.spacing
            } else {
                origin.x += share + Self.spacing
            }
            return frame
        }
    }
}
