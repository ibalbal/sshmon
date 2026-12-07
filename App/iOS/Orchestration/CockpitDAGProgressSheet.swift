import SSHMonCore
import SwiftUI

/// Expandable `.medium`/`.large` cross-machine DAG orchestration sheet backed by `DAGLayoutEngine`.
/// Renders cubic Bezier dependency edges on native SwiftUI `Canvas` with `reduceMotion`-gated
/// running-edge pulses and solid non-glass content-layer node cards.
struct CockpitDAGProgressSheet: View {
    @Environment(MobileAppModel.self) private var model
    @Environment(CockpitOrchestrationStore.self) private var orchestrationStore
    @Environment(\.dismiss) private var dismiss

    let run: DAGRunRecord

    @State private var selectedNodeID: String?
    @State private var selectionHaptic = 0
    @State private var transcriptTarget: TranscriptSheetTarget?

    private static let layoutConfig = DAGLayoutConfiguration(
        nodeWidth: 164,
        nodeHeight: 68,
        horizontalSpacing: 46,
        verticalSpacing: 16,
        canvasPadding: 16
    )

    private var layoutResult: DAGLayoutResult? {
        if case .success(let layout) = DAGLayoutEngine.compute(records: run.nodes, configuration: Self.layoutConfig) {
            return layout
        }
        return nil
    }

    private var nodesByID: [String: DAGNodeRecord] {
        Dictionary(run.nodes.map { ($0.id, $0) }, uniquingKeysWith: { _, latest in latest })
    }

    private var hasRunningEdge: Bool {
        run.nodes.contains { $0.status == .running }
    }

    private var selectedNode: DAGNodeRecord? {
        if let id = selectedNodeID, let node = nodesByID[id] { return node }
        return run.nodes.first(where: { $0.status == .waitingGate })
            ?? run.nodes.first(where: { $0.status == .running })
            ?? run.nodes.first
    }

    private var stats: (passed: Int, total: Int, fraction: Double) {
        DAGStatusStyle.progress(for: run)
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    headerCard
                    if !run.lineage.isEmpty { lineageStrip }
                    if let layout = layoutResult, !layout.nodes.isEmpty {
                        CockpitDAGCanvasView(
                            layout: layout,
                            nodesByID: nodesByID,
                            selectedNodeID: selectedNode?.id,
                            hasRunningEdge: hasRunningEdge
                        ) { nodeID in
                            selectedNodeID = nodeID
                            selectionHaptic += 1
                        }
                    }
                    if let node = selectedNode {
                        selectedNodeInspector(node)
                    }
                    if let layout = layoutResult, !layout.waves.isEmpty {
                        waveSummaryList(layout: layout)
                    }
                }
                .padding(MobileMetrics.horizontalPadding)
                .padding(.bottom, 20)
            }
            .background(MobilePalette.groupedBackground.ignoresSafeArea())
            .navigationTitle("DAG 编排进度")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭", role: .cancel) { dismiss() }
                }
            }
            .onAppear {
                if selectedNodeID == nil { selectedNodeID = selectedNode?.id }
            }
            .sensoryFeedback(.selection, trigger: selectionHaptic)
            .sheet(item: $transcriptTarget) { target in
                MobileTranscriptSheetView(target: target)
                    .environment(model).environment(model.authStore)
                    .environment(model.fleetStore).environment(model.ecosystemStore)
                    .preferredColorScheme(model.appearanceMode.colorScheme)
            }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
    }

    private var headerCard: some View {
        let meta = DAGStatusStyle.runMeta(run.status)
        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: meta.icon)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(meta.color)
                Text(meta.label)
                    .font(MobileType.subheadlineStrong)
                    .foregroundStyle(meta.color)
                Spacer()
                Text("\(stats.passed)/\(stats.total) 已通过")
                    .font(MobileType.monoCaptionStrong)
                    .monospacedDigit()
                    .foregroundStyle(MobilePalette.text)
            }
            Text(verbatim: run.goal)
                .font(MobileType.headline)
                .foregroundStyle(MobilePalette.text)
            ProgressView(value: stats.fraction)
                .tint(meta.color)
            if let summary = run.summary, !summary.isEmpty {
                Text(verbatim: summary)
                    .font(MobileType.caption)
                    .monospacedDigit()
                    .foregroundStyle(MobilePalette.secondary)
            }
        }
        .padding(14)
        .serverCard(cornerRadius: 18)
    }

    private var lineageStrip: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Worktree 血缘链")
                .font(MobileType.captionStrong)
                .foregroundStyle(MobilePalette.secondary)
                .padding(.leading, 4)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(run.lineage) { entry in
                        HStack(spacing: 4) {
                            if entry.depth > 0 {
                                Image(systemName: "arrow.turn.down.right")
                                    .imageScale(.small)
                                    .foregroundStyle(MobilePalette.muted)
                            }
                            Image(systemName: "arrow.triangle.branch")
                                .imageScale(.small)
                                .foregroundStyle(MobilePalette.cyan)
                            Text(verbatim: entry.branch.isEmpty ? entry.workspaceId : entry.branch)
                                .font(MobileType.monoMicro)
                                .foregroundStyle(MobilePalette.text)
                            if !entry.nodeId.isEmpty {
                                Text(verbatim: "@\(entry.nodeId)")
                                    .font(MobileType.monoMicro)
                                    .foregroundStyle(MobilePalette.secondary)
                            }
                        }
                        .padding(.horizontal, 9)
                        .padding(.vertical, 5)
                        .background(MobilePalette.surface, in: Capsule())
                        .overlay(Capsule().strokeBorder(MobilePalette.line, lineWidth: 0.75))
                    }
                }
            }
        }
    }

    private func selectedNodeInspector(_ node: DAGNodeRecord) -> some View {
        let meta = DAGStatusStyle.nodeMeta(node.status)
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: meta.icon).foregroundStyle(meta.color)
                Text(verbatim: node.title.isEmpty ? node.id : node.title)
                    .font(MobileType.subheadlineStrong)
                    .foregroundStyle(MobilePalette.text)
                Spacer()
                Text(meta.label)
                    .font(MobileType.monoMicro)
                    .foregroundStyle(meta.color)
                    .padding(.horizontal, 7).padding(.vertical, 2)
                    .background(meta.color.opacity(0.12), in: Capsule())
            }
            HStack(spacing: 8) {
                Text(verbatim: "@\(node.assignedNode ?? node.targetNode)")
                if let branch = node.branch, !branch.isEmpty { Text(verbatim: "· \(branch)") }
                if node.attempt > 0 { Text("第 \(node.attempt) 次尝试") }
            }
            .font(MobileType.monoMicro).monospacedDigit().foregroundStyle(MobilePalette.secondary)
            if let summary = node.summary, !summary.isEmpty {
                Text(verbatim: summary).font(MobileType.footnote).foregroundStyle(MobilePalette.text)
            }
            if let err = node.error, !err.isEmpty {
                Text(verbatim: err).font(MobileType.footnote).foregroundStyle(MobilePalette.coral)
            }
            HStack(spacing: 10) {
                Button {
                    let targetNode = node.assignedNode ?? node.targetNode
                    dismiss()
                    model.openTerminalFromIdentifier(sessionID: nil, nodeID: targetNode)
                } label: {
                    Label("打开终端", systemImage: "terminal")
                        .font(MobileType.footnoteBold)
                        .frame(maxWidth: .infinity, minHeight: MobileMetrics.minTapSize)
                        .background(MobilePalette.elevated, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                        .foregroundStyle(MobilePalette.text)
                }
                .buttonStyle(PressableButtonStyle())

                Button {
                    let targetNode = node.assignedNode ?? node.targetNode
                    let sid = "\(run.id)-\(node.id)"
                    if model.fleetStore.isDemoMode && model.authStore.authBundle == nil
                        && model.ecosystemStore.transcriptsBySessionID[sid] == nil {
                        model.ecosystemStore.applyTranscriptResponse(MobileEcosystemStore.makeDemoTranscript(sessionId: sid))
                    }
                    model.ecosystemStore.lastError = ""
                    model.ecosystemStore.transcriptFilter = .all
                    transcriptTarget = TranscriptSheetTarget(
                        sessionId: sid,
                        title: node.title.isEmpty ? node.id : node.title,
                        nodeName: targetNode,
                        shareId: model.resolvedShareID(forSessionID: sid)
                    )
                } label: {
                    Label("只读记录", systemImage: "list.bullet.rectangle.portrait")
                        .font(MobileType.footnoteBold)
                        .frame(maxWidth: .infinity, minHeight: MobileMetrics.minTapSize)
                        .background(MobilePalette.elevated, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                        .foregroundStyle(MobilePalette.text)
                }
                .buttonStyle(PressableButtonStyle())

                if let gateId = node.gateId, orchestrationStore.pendingGates.contains(where: { $0.id == gateId }) {
                    Button {
                        orchestrationStore.presentGate(id: gateId)
                        model.selectedTab = .inbox
                        dismiss()
                    } label: {
                        Label("处理决策门", systemImage: "questionmark.diamond.fill")
                            .font(MobileType.footnoteBold)
                            .frame(maxWidth: .infinity, minHeight: MobileMetrics.minTapSize)
                            .background(MobilePalette.ctaFill, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                            .foregroundStyle(MobilePalette.ctaForeground)
                    }
                    .buttonStyle(PressableButtonStyle())
                }
            }
        }
        .padding(14)
        .serverCard(cornerRadius: 18)
    }

    private func waveSummaryList(layout: DAGLayoutResult) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("按波次清单")
                .font(MobileType.captionStrong)
                .foregroundStyle(MobilePalette.secondary)
                .padding(.leading, 4)
            VStack(spacing: 0) {
                ForEach(Array(layout.waves.enumerated()), id: \.offset) { waveIdx, ids in
                    ForEach(ids, id: \.self) { id in
                        if let node = nodesByID[id] {
                            let meta = DAGStatusStyle.nodeMeta(node.status)
                            Button {
                                selectedNodeID = node.id
                                selectionHaptic += 1
                            } label: {
                                HStack(spacing: 10) {
                                    Text("W\(waveIdx)")
                                        .font(MobileType.monoMicro).monospacedDigit()
                                        .foregroundStyle(MobilePalette.muted)
                                        .frame(width: 24, alignment: .leading)
                                    Image(systemName: meta.icon).foregroundStyle(meta.color)
                                    Text(verbatim: node.title.isEmpty ? node.id : node.title)
                                        .font(MobileType.footnoteStrong).foregroundStyle(MobilePalette.text).lineLimit(1)
                                    Spacer()
                                    Text(verbatim: "@\(node.assignedNode ?? node.targetNode)")
                                        .font(MobileType.monoMicro).foregroundStyle(MobilePalette.secondary).lineLimit(1)
                                }
                                .padding(.horizontal, 12)
                                .frame(minHeight: MobileMetrics.minTapSize)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            if !(waveIdx == layout.waves.count - 1 && id == ids.last) {
                                Divider().overlay(MobilePalette.line).padding(.leading, 44)
                            }
                        }
                    }
                }
            }
            .serverCard(cornerRadius: 16)
        }
    }
}
