import SwiftUI
import SSHMonCore

/// Interactive solid content-layer card rendered on top of `DAGCanvasView` at deterministic
/// `DAGLayoutEngine` coordinates. Strictly ZERO Liquid Glass on node bodies (HIG two-layer rule).
struct DAGNodeCardView: View {
    let node: DAGNodeRecord
    let waveIndex: Int
    let isSelected: Bool
    let hasPendingGate: Bool
    let onSelect: () -> Void
    let onDrillTerminal: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorSchemeContrast) private var contrast
    @State private var isHovered = false
    @State private var pulseActive = false

    private var statusTint: Color {
        WorkbenchDAGStatusPalette.tint(for: node.status)
    }

    private var nodeDisplayHost: String {
        if let assigned = node.assignedNode, !assigned.isEmpty { return assigned }
        return node.targetNode == "auto" ? "自动选点" : node.targetNode
    }

    private var hostTint: Color {
        if nodeDisplayHost == "This Mac" || nodeDisplayHost == "local-mac" {
            return SettingsPalette.tierLocalIndigo
        }
        if nodeDisplayHost == "自动选点" {
            return MonitorColor.secondary
        }
        return MonitorColor.mint
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
        let borderColor: Color = isSelected
            ? statusTint
            : (isHovered ? statusTint.opacity(0.65) : SettingsPalette.cardBorder)
        let borderWidth: CGFloat = isSelected ? 1.8 : (contrast == .increased ? 1.2 : 0.85)

        Button(action: onSelect) {
            HStack(spacing: 0) {
                Rectangle()
                    .fill(statusTint)
                    .frame(width: 3.5)

                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: 5) {
                        Image(systemName: WorkbenchDAGStatusPalette.symbol(for: node.status))
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(statusTint)

                        Text(verbatim: node.title.isEmpty ? node.id : node.title)
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundStyle(MonitorColor.text)
                            .lineLimit(1)

                        Spacer(minLength: 2)

                        if node.requireGpu {
                            Text(verbatim: "GPU")
                                .font(.system(size: 10, weight: .bold, design: .monospaced))
                                .foregroundStyle(MonitorColor.blue)
                                .padding(.horizontal, 4)
                                .padding(.vertical, 1)
                                .background(MonitorColor.blue.opacity(0.14), in: RoundedRectangle(cornerRadius: 4))
                        }
                    }

                    HStack(spacing: 5) {
                        HStack(spacing: 3) {
                            Image(systemName: nodeDisplayHost == "This Mac" ? "laptopcomputer" : "point.3.connected.trianglepath.dotted")
                                .font(.system(size: 10, weight: .medium))
                            Text(verbatim: nodeDisplayHost)
                                .font(.system(size: 10, weight: .medium, design: .monospaced))
                                .lineLimit(1)
                        }
                        .foregroundStyle(hostTint)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1.5)
                        .background(hostTint.opacity(0.13), in: Capsule())

                        if let agent = node.agentKind, !agent.isEmpty {
                            Text(verbatim: agent)
                                .font(.system(size: 10, weight: .semibold, design: .monospaced))
                                .foregroundStyle(MonitorColor.secondary)
                                .lineLimit(1)
                        }
                        Spacer(minLength: 0)
                    }

                    HStack(spacing: 6) {
                        Text(verbatim: WorkbenchDAGStatusPalette.label(for: node.status))
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(statusTint)

                        if hasPendingGate {
                            Label("门控", systemImage: "lock.shield.fill")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(MonitorColor.copper)
                        } else if let diff = node.diffStat, !diff.isEmpty {
                            Text(verbatim: diff)
                                .font(.system(size: 10, design: .monospaced))
                                .monospacedDigit()
                                .foregroundStyle(SettingsPalette.tertiaryText)
                                .lineLimit(1)
                        }

                        Spacer(minLength: 2)

                        if node.attempt > 1 {
                            Text(verbatim: "×\(node.attempt)")
                                .font(.system(size: 10, weight: .semibold, design: .monospaced))
                                .monospacedDigit()
                                .foregroundStyle(MonitorColor.copper)
                        }
                    }
                }
                .padding(.horizontal, 9)
                .padding(.vertical, 7)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(SettingsPalette.card)
            .clipShape(shape)
            .overlay {
                shape.strokeBorder(borderColor, lineWidth: borderWidth)
            }
            .overlay {
                if node.status == .running && !reduceMotion {
                    shape
                        .stroke(MonitorColor.blue.opacity(pulseActive ? 0.55 : 0.14), lineWidth: pulseActive ? 2.5 : 1)
                        .padding(-2)
                }
            }
            .shadow(color: Color.black.opacity(isSelected ? 0.22 : 0.09), radius: isSelected ? 7 : 3, y: 2)
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .onTapGesture(count: 2) { onDrillTerminal() }
        .onAppear { startBreathingIfNeeded() }
        .onChange(of: node.status) { _, _ in startBreathingIfNeeded() }
        .onChange(of: reduceMotion) { _, _ in startBreathingIfNeeded() }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: "\(node.title.isEmpty ? node.id : node.title)，第 \(waveIndex + 1) 波次"))
        .accessibilityValue(Text(verbatim: "\(WorkbenchDAGStatusPalette.label(for: node.status))，节点 \(nodeDisplayHost)，尝试 \(node.attempt) 次"))
        .accessibilityHint(Text(verbatim: "点击查看详情，双击钻入终端"))
    }

    private func startBreathingIfNeeded() {
        guard node.status == .running, !reduceMotion else {
            pulseActive = false
            return
        }
        pulseActive = false
        withAnimation(.easeInOut(duration: 1.4).repeatForever(autoreverses: true)) {
            pulseActive = true
        }
    }
}
