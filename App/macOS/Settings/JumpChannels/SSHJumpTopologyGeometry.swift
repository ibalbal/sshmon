import SwiftUI
import SSHMonCore

/// Display model for one right-hand endpoint in the 1 → 1 → N jump topology diagram.
struct SSHJumpTopologyBranch: Identifiable, Equatable {
    let id: String
    let server: ServerDefinition?
    let label: String
    let isOnline: Bool
    let isOverflow: Bool
    let isPlaceholder: Bool
}

/// Deterministic coordinate system shared between `SSHJumpTopologyCanvas` (vector layer)
/// and `SSHJumpRouteVectorDiagram` (interactive SwiftUI overlays) so Bézier curves join
/// node sockets with subpixel accuracy at every window width.
struct SSHJumpTopologyGeometry {
    let size: CGSize
    let branchCount: Int

    var centerY: CGFloat { 62 }
    var rightPadding: CGFloat { 11 }
    var rightColWidth: CGFloat { min(156, max(120, size.width * 0.312)) }
    var rightNodeLeftX: CGFloat { max(size.width * 0.56, size.width - rightPadding - rightColWidth) }
    var leftX: CGFloat { max(38, min(58, size.width * 0.104)) }
    var centerX: CGFloat { leftX + (rightNodeLeftX - leftX) * 0.618 }
    var trunkStartX: CGFloat { leftX + 20 }
    var trunkEndX: CGFloat { centerX - 23 }
    var trunkPillX: CGFloat { ((leftX + 22) + (centerX - 29)) * 0.5 }
    var trunkMidX: CGFloat { (trunkStartX + trunkEndX) * 0.5 }
    var hubExitX: CGFloat { centerX + 23 }
    var branchEndX: CGFloat { rightNodeLeftX - 3 }

    func branchY(at index: Int) -> CGFloat {
        switch max(1, branchCount) {
        case 1:
            return centerY
        case 2:
            return index == 0 ? centerY - 21 : centerY + 21
        default:
            let offsets: [CGFloat] = [-34, 0, 34]
            return centerY + offsets[min(max(0, index), offsets.count - 1)]
        }
    }

    func branchCurve(at index: Int) -> (p0: CGPoint, cp1: CGPoint, cp2: CGPoint, p3: CGPoint) {
        let p0 = CGPoint(x: hubExitX, y: centerY)
        let p3 = CGPoint(x: branchEndX, y: branchY(at: index))
        let dx = max(12, p3.x - p0.x)
        let cp1 = CGPoint(x: p0.x + dx * 0.52, y: p0.y)
        let cp2 = CGPoint(x: p3.x - dx * 0.48, y: p3.y)
        return (p0, cp1, cp2, p3)
    }

    static func cubicPoint(p0: CGPoint, cp1: CGPoint, cp2: CGPoint, p3: CGPoint, t: CGFloat) -> CGPoint {
        let u = 1 - t
        let uu = u * u
        let tt = t * t
        let x = uu * u * p0.x + 3 * uu * t * cp1.x + 3 * u * tt * cp2.x + tt * t * p3.x
        let y = uu * u * p0.y + 3 * uu * t * cp1.y + 3 * u * tt * cp2.y + tt * t * p3.y
        return CGPoint(x: x, y: y)
    }
}

/// Clickable downstream server socket node on the right edge of the topology canvas.
struct SSHJumpTopologyTargetNode: View {
    let branch: SSHJumpTopologyBranch
    let channelReachable: Bool
    let onSelect: () -> Void

    @State private var hovered = false
    @Environment(\.colorScheme) private var colorScheme

    private var isLive: Bool {
        channelReachable && branch.isOnline && !branch.isPlaceholder
    }

    var body: some View {
        if branch.isPlaceholder {
            HStack(spacing: 5.5) {
                Circle()
                    .strokeBorder(SettingsPalette.tertiaryText.opacity(0.5), lineWidth: 1)
                    .frame(width: 6, height: 6)
                Text(verbatim: branch.label)
                    .font(.system(size: 10.5))
                    .foregroundStyle(SettingsPalette.tertiaryText)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            .padding(.horizontal, 8)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            .background(
                SettingsPalette.canvas.opacity(colorScheme == .dark ? 0.55 : 0.72),
                in: RoundedRectangle(cornerRadius: 6.5, style: .continuous)
            )
            .overlay {
                RoundedRectangle(cornerRadius: 6.5, style: .continuous)
                    .strokeBorder(SettingsPalette.divider, style: StrokeStyle(lineWidth: 0.6, dash: [3, 3]))
            }
        } else {
            Button(action: onSelect) {
                HStack(spacing: 5) {
                    ZStack {
                        if isLive {
                            Circle()
                                .fill(MonitorColor.mint.opacity(0.24))
                                .frame(width: 10, height: 10)
                        }
                        Circle()
                            .fill(
                                isLive
                                    ? MonitorColor.mint
                                    : SettingsPalette.tertiaryText.opacity(branch.isOverflow ? 0.55 : 0.45)
                            )
                            .frame(width: 5.5, height: 5.5)
                    }
                    .frame(width: 10, height: 10)

                    Text(verbatim: branch.label)
                        .font(.system(size: 10.5, weight: branch.isOverflow ? .regular : .medium))
                        .foregroundStyle(branch.isOverflow ? MonitorColor.secondary : MonitorColor.text)
                        .lineLimit(1)
                        .truncationMode(.tail)

                    Spacer(minLength: 0)

                    if hovered {
                        Image(systemName: "chevron.right")
                            .font(.system(size: 8, weight: .semibold))
                            .foregroundStyle(SettingsPalette.tertiaryText)
                    }
                }
                .padding(.horizontal, 6.5)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                .background(
                    hovered ? SettingsPalette.hover : SettingsPalette.canvas.opacity(colorScheme == .dark ? 0.62 : 0.78),
                    in: RoundedRectangle(cornerRadius: 6.5, style: .continuous)
                )
                .overlay {
                    RoundedRectangle(cornerRadius: 6.5, style: .continuous)
                        .strokeBorder(
                            hovered
                                ? (isLive ? MonitorColor.mint.opacity(0.45) : SettingsPalette.fieldBorder)
                                : SettingsPalette.divider,
                            lineWidth: 0.6
                        )
                }
                .contentShape(RoundedRectangle(cornerRadius: 6.5, style: .continuous))
            }
            .buttonStyle(.plain)
            .onHover { hovered = $0 }
        }
    }
}
