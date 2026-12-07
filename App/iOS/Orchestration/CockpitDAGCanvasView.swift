import SSHMonCore
import SwiftUI

/// Horizontally scrollable native SwiftUI `Canvas` DAG topology with `reduceMotion`-gated
/// running-edge dash pulse and solid non-glass content-layer node cards.
struct CockpitDAGCanvasView: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    let layout: DAGLayoutResult
    let nodesByID: [String: DAGNodeRecord]
    let selectedNodeID: String?
    let hasRunningEdge: Bool
    let onSelectNode: (String) -> Void

    var body: some View {
        let width = max(320, CGFloat(layout.contentSize.width))
        let height = max(140, CGFloat(layout.contentSize.height))
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("波次拓扑 · \(layout.waves.count) 波")
                    .font(MobileType.captionStrong)
                    .monospacedDigit()
                    .foregroundStyle(MobilePalette.secondary)
                Spacer()
                Text("轻点节点查看详情")
                    .font(MobileType.caption)
                    .foregroundStyle(MobilePalette.muted)
            }
            .padding(.horizontal, 4)

            ScrollView(.horizontal, showsIndicators: true) {
                ZStack(alignment: .topLeading) {
                    TimelineView(.animation(minimumInterval: 1.0 / 30.0, paused: reduceMotion || !hasRunningEdge)) { ctx in
                        let phase = reduceMotion
                            ? 0
                            : CGFloat((ctx.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 1.6)) / 1.6) * -18
                        Canvas { g, _ in
                            for edge in layout.edges {
                                var path = Path()
                                path.move(to: CGPoint(x: edge.start.x, y: edge.start.y))
                                path.addCurve(
                                    to: CGPoint(x: edge.end.x, y: edge.end.y),
                                    control1: CGPoint(x: edge.control1.x, y: edge.control1.y),
                                    control2: CGPoint(x: edge.control2.x, y: edge.control2.y)
                                )
                                let dstStatus = nodesByID[edge.to]?.status ?? .pending
                                let srcPassed = nodesByID[edge.from]?.status == .passed
                                let isActive = dstStatus == .running
                                let strokeColor = isActive
                                    ? MobilePalette.accentText
                                    : (srcPassed ? MobilePalette.pulse.opacity(0.75) : MobilePalette.strongLine)
                                if isActive && !reduceMotion {
                                    g.stroke(path, with: .color(strokeColor.opacity(0.28)), lineWidth: 2.5)
                                    g.stroke(
                                        path,
                                        with: .color(strokeColor),
                                        style: StrokeStyle(lineWidth: 2, lineCap: .round, dash: [6, 4], dashPhase: phase)
                                    )
                                } else {
                                    g.stroke(
                                        path,
                                        with: .color(strokeColor),
                                        style: StrokeStyle(lineWidth: isActive ? 2.2 : 1.5, lineCap: .round)
                                    )
                                }
                            }
                        }
                    }

                    ForEach(layout.nodes) { pos in
                        if let node = nodesByID[pos.nodeId] {
                            canvasNodeCard(node: node, isSelected: selectedNodeID == node.id)
                                .frame(width: pos.width, height: pos.height)
                                .position(x: pos.centerX, y: pos.centerY)
                        }
                    }
                }
                .frame(width: width, height: height)
            }
            .background(MobilePalette.elevated.opacity(0.65), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(MobilePalette.line, lineWidth: 0.75))
        }
    }

    private func canvasNodeCard(node: DAGNodeRecord, isSelected: Bool) -> some View {
        let meta = DAGStatusStyle.nodeMeta(node.status)
        let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
        return Button {
            onSelectNode(node.id)
        } label: {
            HStack(spacing: 0) {
                Rectangle().fill(meta.color).frame(width: 3)
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 4) {
                        Image(systemName: meta.icon)
                            .imageScale(.small)
                            .foregroundStyle(meta.color)
                        Text(verbatim: node.title.isEmpty ? node.id : node.title)
                            .font(MobileType.captionStrong)
                            .foregroundStyle(MobilePalette.text)
                            .lineLimit(1)
                    }
                    Text(verbatim: "@\(node.assignedNode ?? node.targetNode)")
                        .font(MobileType.monoMicro)
                        .foregroundStyle(MobilePalette.secondary)
                        .lineLimit(1)
                    if let diff = node.diffStat, !diff.isEmpty {
                        Text(verbatim: diff)
                            .font(MobileType.monoMicro)
                            .monospacedDigit()
                            .foregroundStyle(MobilePalette.accentText)
                            .lineLimit(1)
                    }
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 6)
                Spacer(minLength: 0)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(MobilePalette.surface, in: shape)
            .clipShape(shape)
            .overlay(shape.strokeBorder(isSelected ? MobilePalette.accent : MobilePalette.line, lineWidth: isSelected ? 1.6 : 0.75))
        }
        .buttonStyle(PressableButtonStyle())
        .accessibilityLabel(node.title.isEmpty ? node.id : node.title)
    }
}
