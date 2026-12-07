import SwiftUI
import SSHMonCore

/// N4-compliant default-collapsed `编排与触发` section pinned cleanly at the bottom of `WorkbenchSidebarView`.
/// Strictly `<= 2` hierarchy levels (1 quiet header row + 1 subordinate level when expanded).
struct OrchestrationSidebarSectionView: View {
    @Bindable var store: OrchestrationWorkbenchStore
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let badgeCount = store.sidebarBadgeCount
        let hasPendingGate = !store.pendingGates.isEmpty
        let accent: Color = hasPendingGate ? MonitorColor.copper : (store.runningDAGCount > 0 ? MonitorColor.blue : MonitorColor.secondary)

        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 4) {
                Button {
                    withAnimation(WorkbenchMotion.animation(.snappy, reduceMotion: reduceMotion)) {
                        store.sidebarSectionExpanded.toggle()
                    }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "chevron.right")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(SettingsPalette.tertiaryText)
                            .rotationEffect(.degrees(store.sidebarSectionExpanded ? 90 : 0))
                            .frame(width: 12, height: 12)

                        Image(systemName: "point.3.connected.trianglepath.dotted")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(accent)

                        Text(verbatim: "编排与触发")
                            .font(.system(size: 11.5, weight: badgeCount > 0 ? .semibold : .medium))
                            .foregroundStyle(badgeCount > 0 ? MonitorColor.text : MonitorColor.secondary)
                            .lineLimit(1)

                        Spacer(minLength: 4)

                        if badgeCount > 0 {
                            Text(verbatim: "\(badgeCount)")
                                .font(.system(size: 10, weight: .semibold, design: .monospaced))
                                .monospacedDigit()
                                .foregroundStyle(accent)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 1.5)
                                .background(accent.opacity(0.15), in: Capsule())
                        }
                    }
                    .padding(.horizontal, 7)
                    .padding(.vertical, 5)
                }
                .buttonStyle(WorkbenchPressableStyle(cornerRadius: 6, minHeight: 26))
                .accessibilityLabel(Text(verbatim: "编排与触发"))
                .accessibilityValue(Text(verbatim: store.sidebarSectionExpanded ? "已展开，\(badgeCount) 项活跃" : "已折叠，\(badgeCount) 项活跃"))

                Menu {
                    Button {
                        store.openWorkspace(.dagCanvas)
                    } label: {
                        Label("打开 DAG 编排画布…", systemImage: "point.3.connected.trianglepath.dotted")
                    }
                    Button {
                        store.openHandoffSheet()
                    } label: {
                        Label("跨机热交接…", systemImage: "arrow.left.arrow.right")
                    }
                    Divider()
                    Button {
                        store.toggleEntryPlacement()
                    } label: {
                        Label("移至顶部栏弹出面板 (Popover)", systemImage: "menubar.arrow.up.rectangle")
                    }
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(SettingsPalette.tertiaryText)
                        .frame(width: 24, height: 24)
                        .contentShape(Rectangle())
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .help(Text(verbatim: "编排入口位置与快捷操作"))
                .accessibilityLabel(Text(verbatim: "编排入口选项"))
            }

            if store.sidebarSectionExpanded {
                VStack(alignment: .leading, spacing: 2) {
                    subordinateRow(
                        title: "DAG 运行画布…",
                        icon: "point.3.connected.trianglepath.dotted",
                        tint: store.runningDAGCount > 0 ? MonitorColor.blue : MonitorColor.secondary,
                        count: store.runningDAGCount + store.pendingGates.count
                    ) { store.openWorkspace(.dagCanvas) }

                    subordinateRow(
                        title: "AIOps 巡检 Bot…",
                        icon: "stethoscope",
                        tint: store.allowReadOnlyTriageAgent ? MonitorColor.mint : MonitorColor.secondary,
                        count: store.diagnosticCards.count
                    ) { store.openWorkspace(.aiopsBots) }

                    subordinateRow(
                        title: "定时 / Webhook 触发…",
                        icon: "clock.arrow.circlepath",
                        tint: MonitorColor.secondary,
                        count: store.bots.filter(\.autoTriggerEnabled).count
                    ) { store.openWorkspace(.triggers) }

                    subordinateRow(
                        title: "节点评分与热交接…",
                        icon: "arrow.left.arrow.right",
                        tint: store.handoffSuggestion != nil ? MonitorColor.copper : MonitorColor.secondary,
                        count: store.activePressureWarnings.count
                    ) { store.openHandoffSheet() }
                }
                .padding(.leading, 18)
                .padding(.top, 1)
                .transition(WorkbenchMotion.slideTransition(edge: .top, reduceMotion: reduceMotion))
            }
        }
        .contextMenu {
            Button("打开 DAG 编排画布…") { store.openWorkspace(.dagCanvas) }
            Button("打开 AIOps 只读巡检…") { store.openWorkspace(.aiopsBots) }
            Divider()
            Button("切换到顶部栏弹出面板 (Popover)") { store.toggleEntryPlacement() }
        }
    }

    private func subordinateRow(
        title: String,
        icon: String,
        tint: Color,
        count: Int,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Image(systemName: icon)
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(tint)
                    .frame(width: 14)
                Text(verbatim: title)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(MonitorColor.text)
                    .lineLimit(1)
                Spacer(minLength: 4)
                if count > 0 {
                    Text(verbatim: "\(count)")
                        .font(.system(size: 10, weight: .medium, design: .monospaced))
                        .monospacedDigit()
                        .foregroundStyle(tint)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(tint.opacity(0.13), in: Capsule())
                }
            }
            .padding(.horizontal, 7)
            .padding(.vertical, 4)
        }
        .buttonStyle(WorkbenchPressableStyle(cornerRadius: 6, minHeight: 24))
    }
}
