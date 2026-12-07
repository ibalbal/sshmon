import SwiftUI
import SSHMonCore

/// Optional compact `.popover(arrowEdge: .bottom)` (`348×416pt`) displayed in `WorkbenchTopBar`
/// when `OrchestrationEntryPlacement == .topbarPopover` (automatic Liquid Glass on macOS 26).
struct OrchestrationTopbarPopoverView: View {
    @Bindable var store: OrchestrationWorkbenchStore

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Image(systemName: "point.3.connected.trianglepath.dotted")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(MonitorColor.mint)
                Text(verbatim: "编排与触发")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(MonitorColor.text)
                Spacer()
                Button { store.toggleEntryPlacement() } label: {
                    Label("回侧边栏", systemImage: "sidebar.left")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(MonitorColor.secondary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 3)
                }
                .buttonStyle(WorkbenchPressableStyle(cornerRadius: 5, minHeight: 24))
                .help(Text(verbatim: "切回侧边栏底部（默认折叠）"))
            }

            SettingsPalette.divider.frame(height: 0.75)

            ScrollView(.vertical) {
                VStack(alignment: .leading, spacing: 10) {
                    if !store.pendingGates.isEmpty {
                        VStack(alignment: .leading, spacing: 5) {
                            Text(verbatim: "待拍板门控 (\(store.pendingGates.count))")
                                .font(.system(size: 10.5, weight: .semibold))
                                .monospacedDigit()
                                .foregroundStyle(MonitorColor.copper)
                            ForEach(store.pendingGates) { gate in
                                Button {
                                    store.selectedRunID = gate.runId
                                    store.selectedNodeID = gate.nodeId
                                    store.openWorkspace(.dagCanvas)
                                } label: {
                                    HStack(spacing: 6) {
                                        Image(systemName: "questionmark.diamond.fill")
                                            .font(.system(size: 11))
                                            .foregroundStyle(MonitorColor.copper)
                                        Text(verbatim: gate.question)
                                            .font(.system(size: 11))
                                            .foregroundStyle(MonitorColor.text)
                                            .lineLimit(2)
                                        Spacer(minLength: 2)
                                    }
                                    .padding(8)
                                    .modifier(WorkbenchSolidCard(cornerRadius: 8, borderColor: MonitorColor.copper.opacity(0.38)))
                                }
                                .buttonStyle(WorkbenchPressableStyle(cornerRadius: 8))
                            }
                        }
                    }

                    VStack(alignment: .leading, spacing: 5) {
                        Text(verbatim: "DAG 运行 (\(store.runs.count))")
                            .font(.system(size: 10.5, weight: .semibold))
                            .monospacedDigit()
                            .foregroundStyle(MonitorColor.secondary)

                        if store.runs.isEmpty {
                            Text(verbatim: store.isMASBuild ? "MAS 沙盒版暂不支持跨机 DAG 守护进程。" : "暂无编排运行记录。")
                                .font(.system(size: 11))
                                .foregroundStyle(SettingsPalette.tertiaryText)
                                .padding(.vertical, 12)
                        } else {
                            ForEach(store.runs.prefix(5)) { run in runProgressRow(run) }
                        }
                    }
                }
            }

            SettingsPalette.divider.frame(height: 0.75)

            HStack(spacing: 8) {
                Button { store.openWorkspace(.aiopsBots) } label: {
                    Label("AIOps…", systemImage: "stethoscope").font(.system(size: 11, weight: .medium))
                }
                .buttonStyle(.bordered).controlSize(.small)

                Button { store.openHandoffSheet() } label: {
                    Label("热交接…", systemImage: "arrow.left.arrow.right").font(.system(size: 11, weight: .medium))
                }
                .buttonStyle(.bordered).controlSize(.small)

                Spacer()

                Button { store.openWorkspace(.dagCanvas) } label: {
                    Text(verbatim: "打开 DAG 画布…")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(SettingsPalette.onAccent)
                }
                .buttonStyle(.borderedProminent).tint(MonitorColor.mint).controlSize(.small)
            }
        }
        .padding(12)
        .frame(width: 348, height: 416)
    }

    private func runProgressRow(_ run: DAGRunRecord) -> some View {
        let passed = run.nodes.filter { $0.status == .passed }.count
        let tint = WorkbenchDAGStatusPalette.tint(for: run.status)
        return Button {
            store.selectedRunID = run.id
            store.openWorkspace(.dagCanvas)
        } label: {
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 6) {
                    Text(verbatim: run.goal)
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(MonitorColor.text)
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    Text(verbatim: "\(passed)/\(run.nodes.count)")
                        .font(.system(size: 10, weight: .semibold, design: .monospaced))
                        .monospacedDigit()
                        .foregroundStyle(tint)
                }
                ProgressView(value: Double(passed), total: Double(max(1, run.nodes.count)))
                    .tint(tint)
                    .controlSize(.small)
                HStack {
                    Text(verbatim: WorkbenchDAGStatusPalette.label(for: run.status))
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(tint)
                    Spacer()
                    Text(verbatim: run.strategy.rawValue.uppercased())
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(SettingsPalette.tertiaryText)
                }
            }
            .padding(8)
            .modifier(WorkbenchSolidCard(cornerRadius: 8))
        }
        .buttonStyle(WorkbenchPressableStyle(cornerRadius: 8))
    }
}
