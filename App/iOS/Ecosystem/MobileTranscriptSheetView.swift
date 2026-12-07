import SSHMonCore
import SwiftUI
import UIKit

/// Strictly read-only Structured Transcript sheet (Master Plan D4: native 120Hz terminal remains primary;
/// zero fake chat composer). Displays sanitized entries from `StructuredTranscriptSanitizer`.
struct MobileTranscriptSheetView: View {
    @Environment(MobileAppModel.self) private var model
    @Environment(AuthStore.self) private var authStore
    @Environment(FleetStore.self) private var fleetStore
    @Environment(MobileEcosystemStore.self) private var ecosystemStore
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dismiss) private var dismiss
    @Namespace private var filterThumbNS

    let target: TranscriptSheetTarget
    @State private var copyFeedbackTrigger = 0
    @State private var copiedBannerText = ""
    @State private var copiedClearTask: Task<Void, Never>?

    private var response: StructuredTranscriptResponse? { ecosystemStore.transcriptsBySessionID[target.sessionId] }
    private var filteredEntries: [StructuredTranscriptEntry] { ecosystemStore.filteredTranscriptEntries(for: target.sessionId) }

    private var transportBadgeText: String {
        switch AgentTransportKind(rawValue: response?.transport ?? "") ?? .ptyHook {
        case .ptyHook: return "PTY + Hook"
        case .acp: return "ACP"
        case .codexAppServer: return "app-server"
        case .claudeStreamJSON: return "stream-json"
        case .unknown:
            let raw = response?.transport ?? ""
            return raw.isEmpty ? "PTY + Hook" : raw
        }
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 12) {
                    headerMetaCard
                    filterChipBar
                    if ecosystemStore.transcriptIsPreM5 {
                        MobileEcosystemNoticeBanner(
                            icon: "info.circle.fill", tint: MobilePalette.accentText,
                            title: "当前服务端尚未开启结构化记录代理",
                            detail: String(localized: "原生终端会话不受影响；升级服务端或接入支持 M5 协议的节点后可下拉刷新。")
                        )
                    }
                    if !ecosystemStore.lastError.isEmpty {
                        MobileEcosystemNoticeBanner(
                            icon: "exclamationmark.triangle.fill", tint: MobilePalette.coral,
                            title: "记录同步失败", detail: ecosystemStore.lastError
                        )
                    }
                    if response?.truncated == true {
                        MobileEcosystemNoticeBanner(
                            icon: "clock.arrow.circlepath", tint: MobilePalette.amber,
                            title: "环形缓冲区已截断较早记录",
                            detail: String(localized: "仅保留最近的结构化脱敏事件；完整终端输出请返回原生终端查看。")
                        )
                    }
                    if !copiedBannerText.isEmpty {
                        MobileEcosystemNoticeBanner(
                            icon: "checkmark.circle.fill", tint: MobilePalette.pulse,
                            verbatimTitle: copiedBannerText
                        )
                        .motionAwareTransition(.opacity)
                    }
                    if ecosystemStore.isLoadingTranscript && filteredEntries.isEmpty {
                        ProgressView("正在加载只读记录…").frame(maxWidth: .infinity, minHeight: 140)
                    } else if filteredEntries.isEmpty {
                        ContentUnavailableView(
                            "暂无匹配的结构化记录", systemImage: "doc.text.magnifyingglass",
                            description: Text("切换筛选条件或下拉刷新；此视图仅提供只读脱敏浏览，不包含聊天输入框。")
                        ).padding(.top, 24)
                    } else {
                        ForEach(filteredEntries) { entry in
                            MobileTranscriptRowView(entry: entry) { safeText in
                                copyRedacted(
                                    StructuredTranscriptSanitizer.sanitize(safeText, preserveNewlines: true),
                                    banner: String(localized: "已复制脱敏片段")
                                )
                            }
                        }
                    }
                }
                .padding(.horizontal, MobileMetrics.horizontalPadding)
                .padding(.top, 10)
                .padding(.bottom, 24)
            }
            .background(MobilePalette.groupedBackground.ignoresSafeArea())
            .refreshable {
                await ecosystemStore.refreshTranscript(
                    sessionId: target.sessionId, authBundle: authStore.authBundle,
                    isDemoMode: fleetStore.isDemoMode && authStore.authBundle == nil, apiClient: model.apiClient
                )
            }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                bottomReadOnlyBar
                    .padding(.horizontal, MobileMetrics.horizontalPadding)
                    .padding(.vertical, 8)
            }
            .navigationTitle("只读结构化记录")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("关闭", role: .cancel) { dismiss() } }
            }
            .sensoryFeedback(.selection, trigger: ecosystemStore.transcriptFilter)
            .sensoryFeedback(.selection, trigger: copyFeedbackTrigger)
            .task(id: target.sessionId) {
                ecosystemStore.lastError = ""
                await ecosystemStore.refreshTranscript(
                    sessionId: target.sessionId, authBundle: authStore.authBundle,
                    isDemoMode: fleetStore.isDemoMode && authStore.authBundle == nil, apiClient: model.apiClient
                )
            }
            .onDisappear { copiedClearTask?.cancel(); copiedClearTask = nil }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
    }

    private var headerMetaCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: target.title).font(MobileType.subheadlineStrong).foregroundStyle(MobilePalette.text).lineLimit(1)
                    Text(verbatim: "@\(target.nodeName) · \(target.sessionId)").font(MobileType.monoMicro).foregroundStyle(MobilePalette.secondary).lineLimit(1)
                }
                Spacer(minLength: 4)
                Text("\(response?.entries.count ?? 0) 条")
                    .font(MobileType.monoCaptionStrong).monospacedDigit().foregroundStyle(MobilePalette.text)
                    .padding(.horizontal, 8).padding(.vertical, 3).background(MobilePalette.elevated, in: Capsule())
            }
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    Label { Text(verbatim: transportBadgeText) } icon: { Image(systemName: "waveform.path.ecg") }
                        .font(MobileType.monoMicro).foregroundStyle(MobilePalette.accentText)
                        .padding(.horizontal, 8).padding(.vertical, 4).background(MobilePalette.accentSoft, in: Capsule())
                    Label("只读", systemImage: "lock.fill")
                        .font(MobileType.monoMicro).foregroundStyle(MobilePalette.secondary)
                        .padding(.horizontal, 8).padding(.vertical, 4).background(MobilePalette.elevated, in: Capsule())
                    Label("本地脱敏", systemImage: "checkmark.shield.fill")
                        .font(MobileType.monoMicro).foregroundStyle(MobilePalette.pulse)
                        .padding(.horizontal, 8).padding(.vertical, 4).background(MobilePalette.pulse.opacity(0.08), in: Capsule())
                    if let shareId = target.shareId {
                        let policy = ecosystemStore.sharePoliciesByID[shareId]
                        MobileShareCollabPill(
                            mode: policy?.mode ?? .readonlySpectate,
                            isRevoked: ecosystemStore.revokedShareIDs.contains(shareId)
                        )
                    }
                }
            }
        }
        .padding(12)
        .serverCard(cornerRadius: 18)
    }

    private var filterChipBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(TranscriptFilterMode.allCases) { mode in
                    let isSelected = ecosystemStore.transcriptFilter == mode
                    let count = (response?.entries ?? []).filter { mode.matches($0.kind) }.count
                    Button {
                        MobileMotion.withMotionAwareAnimation(MobileMotion.springSnappy, reduceMotion: reduceMotion) {
                            ecosystemStore.transcriptFilter = mode
                        }
                    } label: {
                        HStack(spacing: 4) {
                            Text(filterTitle(for: mode))
                            if count > 0 {
                                Text(verbatim: "\(count)").font(MobileType.monoMicro).monospacedDigit()
                            }
                        }
                        .font(MobileType.captionStrong)
                        .padding(.horizontal, 12).frame(minHeight: 34)
                        .background {
                            if isSelected {
                                if reduceMotion {
                                    Capsule().fill(MobilePalette.ctaFill)
                                } else {
                                    Capsule().fill(MobilePalette.ctaFill)
                                        .matchedGeometryEffect(id: "transcriptFilterThumb", in: filterThumbNS)
                                }
                            } else {
                                Capsule().fill(MobilePalette.surface)
                            }
                        }
                        .foregroundStyle(isSelected ? MobilePalette.ctaForeground : MobilePalette.text)
                        .frame(minWidth: MobileMetrics.minTapSize, minHeight: MobileMetrics.minTapSize)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(isSelected ? .isSelected : [])
                }
            }
        }
    }

    private var bottomReadOnlyBar: some View {
        HStack(spacing: 10) {
            Image(systemName: "eye.fill").font(MobileType.footnoteStrong).foregroundStyle(MobilePalette.secondary).accessibilityHidden(true)
            Text("只读浏览 · 交互请返回原生终端")
                .font(MobileType.caption).foregroundStyle(MobilePalette.secondary).lineLimit(1).minimumScaleFactor(0.85)
            Spacer(minLength: 4)
            Button {
                let text = ecosystemStore.redactedCopyText(for: target.sessionId)
                guard !text.isEmpty else { return }
                copyRedacted(text, banner: String(localized: "已复制 \(filteredEntries.count) 条脱敏记录"))
            } label: {
                Label("复制脱敏记录", systemImage: "doc.on.doc")
                    .font(MobileType.footnoteStrong).padding(.horizontal, 14)
                    .frame(minHeight: MobileMetrics.minTapSize)
                    .background(MobilePalette.ctaFill, in: Capsule())
                    .foregroundStyle(MobilePalette.ctaForeground)
            }
            .buttonStyle(PressableButtonStyle())
            .disabled(filteredEntries.isEmpty)
            .opacity(filteredEntries.isEmpty ? 0.45 : 1.0)
        }
        .padding(.horizontal, 12).padding(.vertical, 6)
        .liquidGlassChrome(in: RoundedRectangle(cornerRadius: 20, style: .continuous), interactive: false)
    }

    private func filterTitle(for mode: TranscriptFilterMode) -> LocalizedStringKey {
        switch mode {
        case .all: return "全部"
        case .thought: return "思考"
        case .tool: return "工具"
        case .approval: return "审批"
        case .error: return "错误"
        }
    }

    private func copyRedacted(_ sanitizedText: String, banner: String) {
        UIPasteboard.general.string = sanitizedText
        copyFeedbackTrigger += 1
        copiedBannerText = banner
        AccessibilityNotification.Announcement(banner).post()
        copiedClearTask?.cancel()
        copiedClearTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(2.5))
            guard !Task.isCancelled else { return }
            copiedBannerText = ""
        }
    }
}

/// Compact 44×44pt toolbar button placed in `TerminalTopStrip` to open the read-only transcript sheet.
struct TerminalTranscriptToolbarButton: View {
    @Environment(MobileAppModel.self) private var model
    var session: MobileTerminalSessionController

    var body: some View {
        Button {
            let sid = session.ptySessionID.isEmpty ? session.id.uuidString : session.ptySessionID
            model.openTranscriptSheet(
                sessionId: sid,
                title: session.dynamicTitle.isEmpty ? session.title : session.dynamicTitle,
                nodeName: session.title,
                shareId: session.shareCollabID
            )
        } label: {
            Image(systemName: "list.bullet.rectangle.portrait")
                .font(MobileType.subheadlineStrong).foregroundStyle(MobilePalette.text)
                .frame(width: 34, height: 34)
                .frame(minWidth: MobileMetrics.minTapSize, minHeight: MobileMetrics.minTapSize)
                .contentShape(Rectangle())
        }
        .buttonStyle(PressableButtonStyle())
        .accessibilityLabel("只读结构化记录")
    }
}
