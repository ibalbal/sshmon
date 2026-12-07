import SwiftUI
import SSHMonCore

/// Resizable macOS sheet hosting `DAG 编排`, `AIOps Bot`, `定时 / Webhook`, and `节点评分`.
/// Uses `@Namespace` `matchedGeometryEffect` sliding tab pill gated on `accessibilityReduceMotion`.
struct OrchestrationWorkspaceSheet: View {
    @Bindable var store: OrchestrationWorkbenchStore
    var defaultRepoRoot: String
    let onClose: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Namespace private var tabNamespace

    var body: some View {
        VStack(spacing: 0) {
            headerBar
            SettingsPalette.divider.frame(height: 0.75)

            if let error = store.lastError, !error.isEmpty {
                statusStrip(error, icon: "exclamationmark.triangle.fill", tint: MonitorColor.coral) {
                    store.lastError = nil
                }
            } else if let notice = store.statusNotice, !notice.isEmpty {
                statusStrip(notice, icon: "checkmark.circle.fill", tint: MonitorColor.mint) {
                    store.statusNotice = nil
                }
            }

            if store.isMASBuild {
                statusStrip(
                    "Mac App Store 沙盒版仅展示只读预览；完整跨机 DAG / 热交接 / AIOps 巡检请使用 Direct 版本。",
                    icon: "lock.shield",
                    tint: MonitorColor.copper,
                    onDismiss: nil
                )
            }

            Group {
                switch store.activeDestination {
                case .dagCanvas:
                    DAGCanvasView(store: store)
                case .aiopsBots:
                    AIOpsBotsView(store: store, focusTriggersOnly: false)
                case .triggers:
                    AIOpsBotsView(store: store, focusTriggersOnly: true)
                case .nodeScoring:
                    HandoffSheetView(store: store, defaultRepoRoot: defaultRepoRoot, embeddedInWorkspace: true)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(SettingsPalette.canvas)
        .frame(minWidth: 880, idealWidth: 1020, minHeight: 560, idealHeight: 660)
        .task {
            if !store.hasLoaded {
                await store.refreshAll()
            }
        }
    }

    private var headerBar: some View {
        HStack(spacing: 10) {
            HStack(spacing: 6) {
                Image(systemName: "point.3.connected.trianglepath.dotted")
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(MonitorColor.mint)
                Text(verbatim: "编排与触发")
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(MonitorColor.text)
            }

            destinationSwitcher

            Spacer(minLength: 6)

            Button {
                store.toggleEntryPlacement()
            } label: {
                Label(
                    store.entryPlacement == .sidebarBottomCollapsed ? "入口：侧边栏" : "入口：顶部栏",
                    systemImage: store.entryPlacement == .sidebarBottomCollapsed ? "sidebar.left" : "menubar.arrow.up.rectangle"
                )
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(MonitorColor.secondary)
                .padding(.horizontal, 7)
                .padding(.vertical, 3.5)
                .background(SettingsPalette.elevatedControl, in: Capsule())
                .overlay { Capsule().strokeBorder(SettingsPalette.cardBorder, lineWidth: 0.75) }
            }
            .buttonStyle(WorkbenchPressableStyle(cornerRadius: 999, minHeight: 24))
            .help(Text(verbatim: "切换编排入口位置：侧边栏底部折叠 / 顶部栏 Popover (N4)"))

            Button {
                Task { await store.refreshAll() }
            } label: {
                if store.isLoading {
                    ProgressView().controlSize(.mini).frame(width: 14, height: 14)
                } else {
                    Image(systemName: "arrow.clockwise").font(.system(size: 11.5))
                }
            }
            .buttonStyle(MonitorControlStyle(icon: true))
            .disabled(store.isLoading || store.isMASBuild)
            .help(Text(verbatim: "刷新运行、节点评分与 Bot 状态"))
            .accessibilityLabel(Text(verbatim: "刷新编排状态"))

            Button("完成", action: onClose)
                .buttonStyle(.borderedProminent)
                .tint(MonitorColor.mint)
                .foregroundStyle(SettingsPalette.onAccent)
                .controlSize(.small)
                .keyboardShortcut(.cancelAction)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(SettingsPalette.headerBar)
    }

    private var destinationSwitcher: some View {
        HStack(spacing: 2) {
            ForEach(OrchestrationDestination.allCases) { tab in
                let active = store.activeDestination == tab
                Button {
                    withAnimation(WorkbenchMotion.animation(.snappy, reduceMotion: reduceMotion)) {
                        store.activeDestination = tab
                    }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: tab.symbolName)
                            .font(.system(size: 10.5, weight: active ? .semibold : .medium))
                        Text(verbatim: tab.title)
                            .font(.system(size: 11, weight: active ? .semibold : .medium))
                            .lineLimit(1)
                    }
                    .foregroundStyle(active ? MonitorColor.text : MonitorColor.secondary)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 4.5)
                    .background {
                        if active {
                            Capsule()
                                .fill(SettingsPalette.segmentThumb)
                                .matchedGeometryEffect(id: "orchTabThumb", in: tabNamespace)
                        }
                    }
                }
                .buttonStyle(.plain)
            }
        }
        .padding(3)
        .background(SettingsPalette.subtleFill, in: Capsule())
        .overlay { Capsule().strokeBorder(SettingsPalette.cardBorder, lineWidth: 0.75) }
    }

    private func statusStrip(
        _ text: String,
        icon: String,
        tint: Color,
        onDismiss: (() -> Void)?
    ) -> some View {
        HStack(spacing: 6) {
            Image(systemName: icon).font(.system(size: 11))
            Text(verbatim: text).font(.system(size: 11)).lineLimit(2)
            Spacer(minLength: 4)
            if let onDismiss {
                Button("忽略", action: onDismiss)
                    .buttonStyle(WorkbenchLinkButtonStyle(tint: MonitorColor.secondary))
                    .font(.system(size: 10.5, weight: .medium))
            }
        }
        .foregroundStyle(tint)
        .padding(.horizontal, 14)
        .padding(.vertical, 6)
        .background(tint.opacity(0.09))
        .overlay(alignment: .bottom) { SettingsPalette.divider.frame(height: 0.5) }
    }
}
