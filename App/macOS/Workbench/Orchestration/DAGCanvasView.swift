import SwiftUI
import SSHMonCore

/// Flagship native SwiftUI `Canvas` cross-machine DAG orchestration surface (zero WebView).
/// Uses `DAGLayoutEngine` cubic Bezier edges, flowing dashed animations on `.running` edges
/// (`!accessibilityReduceMotion`), solid `DAGNodeCardView` nodes (zero glass-on-glass),
/// trackpad pan/zoom + floating Liquid Glass control capsule, and arrow-key wave traversal.
struct DAGCanvasView: View {
    @Bindable var store: OrchestrationPanelState

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var scale: CGFloat = 1.0
    @State private var gestureScale: CGFloat = 1.0
    @State private var offset: CGSize = .zero
    @State private var dragDelta: CGSize = .zero
    @State private var viewportSize: CGSize = CGSize(width: 720, height: 420)

    private var effectiveScale: CGFloat {
        min(1.85, max(0.45, scale * gestureScale))
    }

    var body: some View {
        HStack(spacing: 0) {
            VStack(spacing: 0) {
                runToolbar
                SettingsPalette.divider.frame(height: 0.75)

                if let run = store.selectedRun {
                    if store.showLineagePanel && !run.lineage.isEmpty {
                        lineageStrip(run)
                        SettingsPalette.divider.frame(height: 0.75)
                    }
                    canvasArea(run)
                } else {
                    emptyPlaceholder
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .focusable()
            .onKeyPress(.leftArrow) { moveSelection(waveDelta: -1, rowDelta: 0); return .handled }
            .onKeyPress(.rightArrow) { moveSelection(waveDelta: 1, rowDelta: 0); return .handled }
            .onKeyPress(.upArrow) { moveSelection(waveDelta: 0, rowDelta: -1); return .handled }
            .onKeyPress(.downArrow) { moveSelection(waveDelta: 0, rowDelta: 1); return .handled }
            .onKeyPress(.return) { drillSelectedNode(); return .handled }

            if let run = store.selectedRun, let node = store.selectedNode {
                SettingsPalette.divider.frame(width: 0.75)
                DAGNodeInspectorView(
                    node: node,
                    run: run,
                    gate: store.gate(for: node, in: run),
                    isResolvingGate: store.gate(for: node, in: run).map { store.data.resolvingGateIDs.contains($0.id) } ?? false,
                    onResolveGate: { gate, allow, option, reason in
                        Task { _ = await store.resolveGate(gate, allow: allow, selectedOption: option, reason: reason) }
                    },
                    onDrillTerminal: { drillNode(node) },
                    onOpenHandoff: { store.openHandoffSheet() }
                )
                .frame(width: 300)
            }
        }
    }

    private var runToolbar: some View {
        HStack(spacing: 8) {
            Menu {
                ForEach(store.runs) { run in
                    Button {
                        store.selectedRunID = run.id
                        store.selectedNodeID = run.nodes.first?.id
                    } label: {
                        Text(verbatim: "\(run.id) · \(WorkbenchDAGStatusPalette.label(for: run.status))")
                    }
                }
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "point.3.connected.trianglepath.dotted")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(MonitorColor.mint)
                    Text(verbatim: store.selectedRun?.goal ?? "选择 DAG 运行")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(MonitorColor.text)
                        .lineLimit(1)
                    Image(systemName: "chevron.up.chevron.down")
                        .font(.system(size: 10))
                        .foregroundStyle(SettingsPalette.tertiaryText)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(SettingsPalette.elevatedControl, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                .overlay { RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(SettingsPalette.cardBorder, lineWidth: 0.75) }
            }
            .menuStyle(.borderlessButton)
            .disabled(store.runs.isEmpty)

            if let run = store.selectedRun {
                let passed = run.nodes.filter { $0.status == .passed }.count
                let tint = WorkbenchDAGStatusPalette.tint(for: run.status)
                Text(verbatim: "\(passed)/\(run.nodes.count) 通过")
                    .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                    .monospacedDigit()
                    .foregroundStyle(tint)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2.5)
                    .background(tint.opacity(0.14), in: Capsule())

                Spacer(minLength: 4)

                if !run.status.isTerminal {
                    Button("取消运行") {
                        Task { await store.cancelSelectedRun() }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            } else {
                Spacer()
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(SettingsPalette.toolbar)
    }

    private func lineageStrip(_ run: DAGRunRecord) -> some View {
        let ordered = store.orderedLineage(for: run)
        return ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                Label("Worktree 血缘", systemImage: "arrow.triangle.branch")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(MonitorColor.secondary)
                ForEach(ordered) { entry in
                    HStack(spacing: 4) {
                        if entry.depth > 0 {
                            Image(systemName: "arrow.turn.down.right")
                                .font(.system(size: 10))
                                .foregroundStyle(SettingsPalette.tertiaryText)
                        }
                        Text(verbatim: entry.branch)
                            .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                            .foregroundStyle(MonitorColor.text)
                        Text(verbatim: "@\(entry.nodeId)")
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(entry.nodeId == "This Mac" ? SettingsPalette.tierLocalIndigo : MonitorColor.mint)
                    }
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(SettingsPalette.subtleFill, in: Capsule())
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 5)
        }
        .background(SettingsPalette.sidebar)
    }

    @ViewBuilder
    private func canvasArea(_ run: DAGRunRecord) -> some View {
        switch store.currentLayout {
        case let .failure(error):
            VStack(spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 22))
                    .foregroundStyle(MonitorColor.coral)
                Text(verbatim: "DAG 拓扑校验失败：\(String(describing: error))")
                    .font(.system(size: 12))
                    .foregroundStyle(MonitorColor.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

        case let .success(layout):
            let nodesByID = Dictionary(run.nodes.map { ($0.id, $0) }, uniquingKeysWith: { _, latest in latest })
            let hasRunningEdge = layout.edges.contains { nodesByID[$0.to]?.status == .running }

            GeometryReader { geo in
                ZStack(alignment: .bottomTrailing) {
                    SettingsPalette.canvas

                    ZStack(alignment: .topLeading) {
                        DAGEdgeCanvasLayer(
                            layout: layout,
                            nodesByID: nodesByID,
                            animateRunning: hasRunningEdge && !reduceMotion
                        )
                        ForEach(layout.nodes) { pos in
                            if let record = nodesByID[pos.nodeId] {
                                DAGNodeCardView(
                                    node: record,
                                    waveIndex: pos.waveIndex,
                                    isSelected: store.selectedNode?.id == record.id,
                                    hasPendingGate: store.gate(for: record, in: run)?.status == .pending,
                                    onSelect: { store.selectedNodeID = record.id },
                                    onDrillTerminal: { drillNode(record) }
                                )
                                .frame(width: CGFloat(pos.width), height: CGFloat(pos.height))
                                .position(x: CGFloat(pos.centerX), y: CGFloat(pos.centerY))
                            }
                        }
                    }
                    .frame(
                        width: max(CGFloat(layout.contentSize.width), 320),
                        height: max(CGFloat(layout.contentSize.height), 220),
                        alignment: .topLeading
                    )
                    .scaleEffect(effectiveScale, anchor: .center)
                    .offset(x: offset.width + dragDelta.width, y: offset.height + dragDelta.height)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .contentShape(Rectangle())
                    .gesture(
                        DragGesture()
                            .onChanged { value in dragDelta = value.translation }
                            .onEnded { value in
                                offset.width += value.translation.width
                                offset.height += value.translation.height
                                dragDelta = .zero
                            }
                    )
                    .gesture(
                        MagnifyGesture()
                            .onChanged { value in gestureScale = value.magnification }
                            .onEnded { value in
                                scale = min(1.85, max(0.45, scale * value.magnification))
                                gestureScale = 1.0
                            }
                    )

                    zoomControlCapsule(layout: layout)
                        .padding(12)
                }
                .clipped()
                .onAppear {
                    viewportSize = geo.size
                    fitToView(layout: layout, in: geo.size)
                }
                .onChange(of: geo.size) { _, next in viewportSize = next }
            }
        }
    }

    private func zoomControlCapsule(layout: DAGLayoutResult) -> some View {
        HStack(spacing: 4) {
            Button { store.showLineagePanel.toggle() } label: {
                Image(systemName: "arrow.triangle.branch")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(store.showLineagePanel ? MonitorColor.mint : MonitorColor.secondary)
            }
            .buttonStyle(MonitorControlStyle(icon: true))
            .help(Text(verbatim: "显示 / 隐藏 Worktree 血缘"))
            .accessibilityLabel(Text(verbatim: "切换 Worktree 血缘栏"))

            SettingsPalette.divider.frame(width: 1, height: 14)

            Button { adjustZoom(by: -0.15) } label: {
                Image(systemName: "minus.magnifyingglass").font(.system(size: 11))
            }
            .buttonStyle(MonitorControlStyle(icon: true))
            .keyboardShortcut("-", modifiers: .command)
            .accessibilityLabel(Text(verbatim: "缩小画布"))

            Button {
                withAnimation(WorkbenchMotion.animation(.snappy, reduceMotion: reduceMotion)) { scale = 1.0; offset = .zero }
            } label: {
                Text(verbatim: "\(Int((effectiveScale * 100).rounded()))%")
                    .font(.system(size: 10.5, weight: .medium, design: .monospaced)).monospacedDigit().frame(minWidth: 38)
            }
            .buttonStyle(MonitorControlStyle()).keyboardShortcut("0", modifiers: .command).help(Text(verbatim: "重置为 100% (⌘0)"))

            Button { adjustZoom(by: 0.15) } label: { Image(systemName: "plus.magnifyingglass").font(.system(size: 11)) }
                .buttonStyle(MonitorControlStyle(icon: true)).keyboardShortcut("=", modifiers: .command).accessibilityLabel(Text(verbatim: "放大画布"))

            Button { fitToView(layout: layout, in: viewportSize) } label: { Image(systemName: "arrow.up.left.and.arrow.down.right").font(.system(size: 10.5)) }
                .buttonStyle(MonitorControlStyle(icon: true)).help(Text(verbatim: "自适应缩放")).accessibilityLabel(Text(verbatim: "自适应画布大小"))
        }
        .padding(.horizontal, 6).padding(.vertical, 4)
        .modifier(WorkbenchGlassSurface(cornerRadius: 10))
    }

    private var emptyPlaceholder: some View {
        VStack(spacing: 10) {
            Image(systemName: "point.3.connected.trianglepath.dotted").font(.system(size: 28, weight: .light)).foregroundStyle(MonitorColor.secondary)
            Text(verbatim: "暂无跨机 DAG 编排运行").font(.system(size: 13.5, weight: .semibold)).foregroundStyle(MonitorColor.text)
            Text(verbatim: "可通过 airtty-netd `/v1/runs` 或 Autopilot 目标栏发起跨机波次任务。").font(.system(size: 11.5)).foregroundStyle(MonitorColor.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func adjustZoom(by delta: CGFloat) {
        withAnimation(WorkbenchMotion.animation(.snappy, reduceMotion: reduceMotion)) { scale = min(1.85, max(0.45, scale + delta)) }
    }

    private func fitToView(layout: DAGLayoutResult, in size: CGSize) {
        guard layout.contentSize.width > 0, layout.contentSize.height > 0, size.width > 60, size.height > 60 else { return }
        let ratio = min((size.width - 40) / CGFloat(layout.contentSize.width), (size.height - 56) / CGFloat(layout.contentSize.height))
        withAnimation(WorkbenchMotion.optionalAnimation(.smooth, reduceMotion: reduceMotion)) { scale = min(1.05, max(0.48, ratio)); offset = .zero }
    }

    private func moveSelection(waveDelta: Int, rowDelta: Int) {
        guard case let .success(layout) = store.currentLayout, !layout.waves.isEmpty else { return }
        guard let currentID = store.selectedNode?.id, let pos = layout.node(id: currentID) else { store.selectedNodeID = layout.waves.first?.first; return }
        let column = layout.waves[min(max(0, pos.waveIndex + waveDelta), layout.waves.count - 1)]
        let targetRow = min(max(0, pos.rowIndex + rowDelta), max(0, column.count - 1))
        if column.indices.contains(targetRow) { store.selectedNodeID = column[targetRow] }
    }

    private func drillSelectedNode() { if let node = store.selectedNode { drillNode(node) } }
    private func drillNode(_ node: DAGNodeRecord) {
        store.workspaceSheetPresented = false
        store.onDrillNodeTerminal?(node.assignedNode ?? node.targetNode, node.branch)
    }
}
