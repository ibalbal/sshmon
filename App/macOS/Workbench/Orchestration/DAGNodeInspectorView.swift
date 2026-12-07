import SwiftUI
import SSHMonCore

/// Right-hand node inspector panel paired with `DAGCanvasView` displaying status, diff stat,
/// changed files, attempt count, redacted summary, inline `DecisionGateCardView`, and terminal drill-in.
struct DAGNodeInspectorView: View {
    let node: DAGNodeRecord
    let run: DAGRunRecord
    let gate: DecisionGateRecord?
    let isResolvingGate: Bool
    let onResolveGate: (_ gate: DecisionGateRecord, _ allow: Bool, _ option: String, _ reason: String?) -> Void
    let onDrillTerminal: () -> Void
    let onOpenHandoff: () -> Void

    var body: some View {
        let tint = WorkbenchDAGStatusPalette.tint(for: node.status)
        ScrollView(.vertical) {
            VStack(alignment: .leading, spacing: 11) {
                HStack(spacing: 6) {
                    Image(systemName: WorkbenchDAGStatusPalette.symbol(for: node.status))
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(tint)
                    Text(verbatim: node.title.isEmpty ? node.id : node.title)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(MonitorColor.text)
                }

                VStack(alignment: .leading, spacing: 5) {
                    metaRow("状态", WorkbenchDAGStatusPalette.label(for: node.status), tint: tint)
                    metaRow("执行节点", node.assignedNode ?? node.targetNode, monospaced: true)
                    if let agent = node.agentKind, !agent.isEmpty { metaRow("Agent", agent, monospaced: true) }
                    if let branch = node.branch, !branch.isEmpty { metaRow("分支", branch, monospaced: true) }
                    if let diff = node.diffStat, !diff.isEmpty { metaRow("Diff", diff, tint: MonitorColor.blue, monospaced: true) }
                    metaRow("尝试次数", "\(node.attempt) / \(max(1, run.maxRetries))", monospaced: true)
                }
                .padding(10)
                .modifier(WorkbenchSolidCard(cornerRadius: 10))

                if let summary = node.summary, !summary.isEmpty {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(verbatim: "脱敏摘要")
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(MonitorColor.secondary)
                        Text(verbatim: summary)
                            .font(.system(size: 11.5))
                            .foregroundStyle(MonitorColor.text)
                            .fixedSize(horizontal: false, vertical: true)
                            .textSelection(.enabled)
                    }
                }

                if !node.filesChanged.isEmpty {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(verbatim: "变更文件 (\(node.filesChanged.count))")
                            .font(.system(size: 10.5, weight: .semibold))
                            .monospacedDigit()
                            .foregroundStyle(MonitorColor.secondary)
                        ForEach(node.filesChanged.prefix(6), id: \.self) { path in
                            Text(verbatim: path)
                                .font(.system(size: 10, design: .monospaced))
                                .foregroundStyle(MonitorColor.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                    }
                }

                if let error = node.error, !error.isEmpty {
                    Text(verbatim: error)
                        .font(.system(size: 10.5))
                        .foregroundStyle(MonitorColor.coral)
                        .padding(8)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(MonitorColor.coral.opacity(0.10), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                }

                if let gate {
                    DecisionGateCardView(gate: gate, isResolving: isResolvingGate) { allow, option, reason in
                        onResolveGate(gate, allow, option, reason)
                    }
                    .id(gate.id)
                }

                HStack(spacing: 8) {
                    Button(action: onDrillTerminal) {
                        Label("钻入终端", systemImage: "terminal")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(SettingsPalette.onAccent)
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(MonitorColor.mint)
                    .controlSize(.small)

                    Button(action: onOpenHandoff) {
                        Label("热交接…", systemImage: "arrow.left.arrow.right")
                            .font(.system(size: 11, weight: .medium))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            }
            .padding(12)
        }
        .background(SettingsPalette.inspector)
    }

    private func metaRow(_ label: String, _ value: String, tint: Color = MonitorColor.text, monospaced: Bool = false) -> some View {
        HStack {
            Text(verbatim: label).font(.system(size: 10.5)).foregroundStyle(MonitorColor.secondary)
            Spacer()
            Text(verbatim: value)
                .font(.system(size: 10.5, weight: .medium, design: monospaced ? .monospaced : .default))
                .monospacedDigit()
                .foregroundStyle(tint)
                .lineLimit(1)
                .truncationMode(.middle)
        }
    }
}
