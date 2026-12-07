import SwiftUI

/// Isolated `CockpitInboxStore` observer for iPad's `.diffAndTerminal` 2-up split workspace
/// so inbox updates never re-evaluate `TerminalSessionPage`.
struct TerminalSplitDiffCompanionPane: View {
    @Environment(CockpitInboxStore.self) private var cockpitStore: CockpitInboxStore?
    let session: MobileTerminalSessionController

    private var matchingSummary: CockpitAutopilotSummary? {
        guard let summaries = cockpitStore?.autopilotSummaries else { return nil }
        return summaries.first(where: {
            $0.sessionID == session.id.uuidString
                || (!session.ptySessionID.isEmpty && $0.sessionID == session.ptySessionID)
                || $0.nodeName.caseInsensitiveCompare(session.title) == .orderedSame
        }) ?? summaries.first
    }

    var body: some View {
        ScrollView(showsIndicators: false) {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 8) {
                    Image(systemName: "doc.text.magnifyingglass")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(MobilePalette.accentText)
                    Text("变更摘要 (Diff)")
                        .font(MobileType.headline)
                        .foregroundStyle(MobilePalette.text)
                    Spacer()
                    if let summary = matchingSummary {
                        Text(summary.diffStatText)
                            .font(MobileType.monoMicro)
                            .foregroundStyle(MobilePalette.accentText)
                    }
                }

                if let summary = matchingSummary {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(summary.goal)
                            .font(MobileType.subheadlineStrong)
                            .foregroundStyle(MobilePalette.text)
                        Text("\(summary.branch) · \(summary.subtasksPassed)/\(summary.subtasksTotal) 子任务 · 自愈 \(summary.selfHealCount) 次")
                            .font(MobileType.monoMicro)
                            .foregroundStyle(MobilePalette.secondary)
                        if !summary.diffSummaryRedacted.isEmpty {
                            Text(summary.diffSummaryRedacted)
                                .font(MobileType.footnote)
                                .foregroundStyle(MobilePalette.text)
                                .padding(10)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(MobilePalette.elevated, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                        }
                    }
                    .padding(12)
                    .serverCard()

                    if !summary.filesChanged.isEmpty {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("涉及文件 (\(summary.filesChanged.count))")
                                .font(MobileType.captionStrong)
                                .foregroundStyle(MobilePalette.secondary)
                            ForEach(summary.filesChanged, id: \.self) { file in
                                Text(file)
                                    .font(MobileType.monoCaption)
                                    .foregroundStyle(MobilePalette.text)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(.vertical, 3)
                            }
                        }
                        .padding(12)
                        .serverCard()
                    }
                } else {
                    ContentUnavailableView(
                        "暂无可审查 Diff",
                        systemImage: "doc.text",
                        description: Text("运行 Autopilot 或完成 Agent 回合后，脱敏变更摘要将显示于此。")
                    )
                    .padding(.top, 28)
                }
            }
            .padding(14)
        }
        .background(MobilePalette.background)
    }
}

/// Companion SFTP file browser trigger pane for iPad's `.sftpAndTerminal` 2-up split workspace.
struct TerminalSplitSFTPCompanionPane: View {
    let session: MobileTerminalSessionController

    var body: some View {
        VStack(spacing: 14) {
            Image(systemName: "folder.badge.gearshape")
                .font(.system(size: 30, weight: .medium))
                .foregroundStyle(MobilePalette.accentText)
            Text("SFTP 文件伴侣 · \(session.title)")
                .font(MobileType.headline)
                .foregroundStyle(MobilePalette.text)
                .lineLimit(1)
            Text("支持 256 KiB 分片并发传输与断点续传，与右侧 120Hz 终端共享当前节点。")
                .font(MobileType.caption)
                .foregroundStyle(MobilePalette.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 16)
            Button {
                session.requestedSFTPInitialPath = nil
                session.isShowingSFTPSheet = true
            } label: {
                Label("打开 SFTP 文件浏览", systemImage: "folder")
                    .font(MobileType.footnoteBold)
                    .padding(.horizontal, 16)
                    .frame(minHeight: 40)
                    .background(MobilePalette.ctaFill, in: Capsule())
                    .foregroundStyle(MobilePalette.ctaForeground)
            }
            .buttonStyle(PressableButtonStyle())
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(MobilePalette.background)
    }
}
