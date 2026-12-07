import SwiftUI
import SSHMonCore

/// Optional read-only Structured Transcript companion drawer tab (D4 invariant: NEVER replaces
/// the native 120Hz PTY canvas, zero chat-input box, zero terminal paste execution).
struct StructuredTranscriptDrawerView: View {
    @Bindable var store: EcosystemWorkbenchStore
    let sessionId: String
    let nodeName: String
    let onOpenSandboxPlanner: () -> Void
    let onOpenTeamGovernance: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Namespace private var filterThumbNamespace
    @State private var copiedAll = false
    @State private var copiedEntryID: String?

    var body: some View {
        VStack(spacing: 0) {
            headerBar
            SettingsPalette.divider.frame(height: 0.75)

            filterPillStrip
            SettingsPalette.divider.frame(height: 0.5)

            if store.isMASBuild && !store.isDemo {
                EcosystemStatusBanner(
                    icon: "lock.shield",
                    text: "MAS 沙盒版仅展示只读状态说明；实时守护进程事件流请使用 Direct 版本。",
                    tint: MonitorColor.copper
                )
            }

            if store.transcriptTruncated {
                EcosystemStatusBanner(
                    icon: "scissors",
                    text: "环形缓冲区已裁剪早期事件（仅保留最近窗口，下一序列 #\(store.transcriptNextSeq)）。",
                    tint: MonitorColor.copper
                )
            }

            if let error = store.transcriptError, !error.isEmpty {
                EcosystemStatusBanner(
                    icon: "exclamationmark.triangle.fill",
                    text: error,
                    tint: MonitorColor.coral,
                    onDismiss: { store.transcriptError = nil }
                )
            }

            contentArea
        }
        .background(SettingsPalette.inspector)
    }

    private var headerBar: some View {
        let kind = store.activeTransportKind
        let tint = EcosystemPalette.transportTint(for: kind)
        return HStack(spacing: 6) {
            EcosystemTagPill(
                text: EcosystemPalette.transportLabel(for: kind),
                symbol: EcosystemPalette.transportSymbol(for: kind),
                tint: tint,
                monospaced: true
            )
            .help(Text(verbatim: "AirTTY Agent Protocol \(store.transportsResponse.protocolVersion)"))

            EcosystemTagPill(
                text: "只读",
                symbol: "eye",
                tint: MonitorColor.secondary
            )
            .help(Text(verbatim: "D4 只读伴生时间线：不替代原生终端输入"))

            Spacer(minLength: 4)

            Button(action: onOpenSandboxPlanner) {
                Image(systemName: "shippingbox.and.arrow.backward")
                    .font(.system(size: 11))
                    .foregroundStyle(MonitorColor.secondary)
            }
            .buttonStyle(MonitorControlStyle(icon: true))
            .help(Text(verbatim: "打开沙盒隔离计划与审计…"))
            .accessibilityLabel(Text(verbatim: "打开沙盒隔离计划与审计"))

            Button(action: onOpenTeamGovernance) {
                Image(systemName: "person.2.badge.key")
                    .font(.system(size: 11))
                    .foregroundStyle(MonitorColor.secondary)
            }
            .buttonStyle(MonitorControlStyle(icon: true))
            .help(Text(verbatim: "打开团队治理与审计哈希链…"))
            .accessibilityLabel(Text(verbatim: "打开团队治理与审计哈希链"))

            Button {
                let blocks = store.sanitizedCopyBlocksForVisible()
                guard !blocks.isEmpty else { return }
                EcosystemPalette.copyRedactedBlocksToPasteboard(blocks)
                copiedAll = true
                Task { @MainActor in
                    try? await Task.sleep(for: .seconds(1.5))
                    copiedAll = false
                }
            } label: {
                Image(systemName: copiedAll ? "checkmark" : "doc.on.doc")
                    .font(.system(size: 10.5))
                    .foregroundStyle(copiedAll ? MonitorColor.mint : MonitorColor.secondary)
            }
            .buttonStyle(MonitorControlStyle(icon: true))
            .disabled(store.filteredTranscriptEntries.isEmpty)
            .help(Text(verbatim: "安全复制已脱敏时间线（绝不发送到终端）"))
            .accessibilityLabel(Text(verbatim: "复制已脱敏时间线"))

            Button {
                Task { @MainActor in
                    await store.refreshTranscript(sessionId: sessionId)
                }
            } label: {
                if store.isLoadingTranscript {
                    ProgressView().controlSize(.mini).frame(width: 13, height: 13)
                } else {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 10.5))
                        .foregroundStyle(MonitorColor.secondary)
                }
            }
            .buttonStyle(MonitorControlStyle(icon: true))
            .disabled(store.isLoadingTranscript || (store.isMASBuild && !store.isDemo))
            .help(Text(verbatim: "刷新 \(nodeName) 当前会话时间线"))
            .accessibilityLabel(Text(verbatim: "刷新结构化时间线"))
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(SettingsPalette.toolbar)
    }

    private var filterPillStrip: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 4) {
                ForEach(TranscriptFilterCategory.allCases) { category in
                    let active = store.transcriptFilter == category
                    let count = store.transcriptCount(for: category)
                    Button {
                        withAnimation(WorkbenchMotion.animation(.snappy, reduceMotion: reduceMotion)) {
                            store.transcriptFilter = category
                        }
                    } label: {
                        HStack(spacing: 3.5) {
                            Text(verbatim: category.title)
                                .font(.system(size: 10.5, weight: active ? .semibold : .medium))
                            if count > 0 {
                                Text(verbatim: "\(count)")
                                    .font(.system(size: 10, weight: .semibold, design: .monospaced))
                                    .monospacedDigit()
                                    .foregroundStyle(active ? MonitorColor.text : SettingsPalette.tertiaryText)
                            }
                        }
                        .foregroundStyle(active ? MonitorColor.text : MonitorColor.secondary)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background {
                            if active {
                                Capsule()
                                    .fill(SettingsPalette.segmentThumb)
                                    .overlay { Capsule().strokeBorder(SettingsPalette.cardBorder, lineWidth: 0.6) }
                                    .modifier(EcosystemMatchedGeometryModifier(id: "transcriptFilterThumb", namespace: filterThumbNamespace, reduceMotion: reduceMotion))
                            }
                        }
                    }
                    .buttonStyle(WorkbenchPressableStyle(cornerRadius: 999, minHeight: 24))
                    .accessibilityAddTraits(active ? .isSelected : [])
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
        }
        .background(SettingsPalette.toolbar.opacity(0.6))
    }

    @ViewBuilder
    private var contentArea: some View {
        let items = store.filteredTranscriptEntries
        if items.isEmpty {
            VStack(spacing: 10) {
                Image(systemName: store.transcriptEntries.isEmpty ? "list.bullet.indent" : "line.3.horizontal.decrease.circle")
                    .font(.system(size: 24, weight: .light))
                    .foregroundStyle(MonitorColor.secondary)
                Text(verbatim: store.transcriptEntries.isEmpty ? "暂无结构化事件" : "当前筛选无匹配记录")
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(MonitorColor.text)
                Text(verbatim: store.transcriptEntries.isEmpty
                     ? "在左侧原生终端运行支持 ACP / app-server / stream-json 的 Agent 后，只读脱敏时间线将自动呈现于此。"
                     : "切换上方分类标签即可查看全部 \(store.transcriptEntries.count) 条已脱敏事件。")
                    .font(.system(size: 11))
                    .foregroundStyle(MonitorColor.secondary)
                    .multilineTextAlignment(.center)
                if !store.transcriptEntries.isEmpty {
                    Button {
                        withAnimation(WorkbenchMotion.animation(.snappy, reduceMotion: reduceMotion)) {
                            store.transcriptFilter = .all
                        }
                    } label: {
                        Text(verbatim: "显示全部")
                            .font(.system(size: 11, weight: .medium))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            }
            .padding(20)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 7) {
                    ForEach(items) { entry in
                        StructuredTranscriptRowView(
                            entry: entry,
                            nowMs: store.nowMs(),
                            isCopied: copiedEntryID == entry.id,
                            onCopyRedacted: {
                                let safe = store.sanitizedCopyText(for: entry)
                                EcosystemPalette.copyRedactedToPasteboard(safe)
                                copiedEntryID = entry.id
                                Task { @MainActor in
                                    try? await Task.sleep(for: .seconds(1.4))
                                    if copiedEntryID == entry.id { copiedEntryID = nil }
                                }
                            }
                        )
                    }

                    availableTransportsFooter
                }
                .padding(10)
            }
        }
    }

    @ViewBuilder
    private var availableTransportsFooter: some View {
        let caps = store.transportsResponse.transports
        if !caps.isEmpty {
            VStack(alignment: .leading, spacing: 5) {
                Text(verbatim: "已探测传输协议 (\(store.transportsResponse.protocolVersion))")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(SettingsPalette.tertiaryText)
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 5) {
                        ForEach(caps) { cap in
                            let tKind = cap.transportKind
                            EcosystemTagPill(
                                text: EcosystemPalette.transportLabel(for: tKind),
                                symbol: cap.available ? "checkmark.circle.fill" : "circle.dotted",
                                tint: cap.available ? EcosystemPalette.transportTint(for: tKind) : SettingsPalette.tertiaryText,
                                monospaced: true
                            )
                            .help(Text(verbatim: cap.notes))
                        }
                    }
                }
            }
            .padding(.top, 6)
            .padding(.horizontal, 2)
        }
    }
}
