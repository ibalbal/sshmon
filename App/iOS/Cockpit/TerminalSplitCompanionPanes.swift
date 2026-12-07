import SSHMonCore
import SwiftUI
import UIKit

/// iPad `.diffAndTerminal` companion: live native `MobileDiffReviewView` bound to the active session's
/// Autopilot patch (sample patch in demo mode) with `[发送给当前终端]` injection into the sibling terminal pane.
/// Isolated `CockpitInboxStore` observer so inbox updates never re-evaluate `TerminalSessionPage`.
struct TerminalSplitDiffCompanionPane: View {
    @Environment(CockpitInboxStore.self) private var cockpitStore: CockpitInboxStore?
    @Environment(MobileAppModel.self) private var model: MobileAppModel?
    let session: MobileTerminalSessionController

    @State private var reviewStore: MobileDiffReviewStore?
    @State private var clipboardPatch: String?
    @State private var clipboardRejected = false

    private var matchingSummary: CockpitAutopilotSummary? {
        guard let summaries = cockpitStore?.autopilotSummaries else { return nil }
        return summaries.first(where: {
            $0.sessionID == session.id.uuidString
                || (!session.ptySessionID.isEmpty && $0.sessionID == session.ptySessionID)
                || $0.nodeName.caseInsensitiveCompare(session.title) == .orderedSame
        }) ?? summaries.first
    }

    private var isDemoMode: Bool { model?.fleetStore.isDemoMode ?? false }

    private var currentPatch: String? {
        clipboardPatch ?? MobileDiffTerminalBridge.patch(for: matchingSummary, isDemoMode: isDemoMode)
    }

    private var canSend: Bool {
        (reviewStore?.openCount ?? 0) > 0 && session.phase == .connected
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider().overlay(MobilePalette.line)
            if let reviewStore {
                MobileDiffReviewView(store: reviewStore, showsSendButton: false)
            } else {
                emptyState
            }
        }
        .background(MobilePalette.background)
        .onChange(of: currentPatch, initial: true) { _, patch in rebind(patch: patch) }
    }

    private var header: some View {
        HStack(spacing: 8) {
            Image(systemName: "doc.text.magnifyingglass")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(MobilePalette.accentText)
            VStack(alignment: .leading, spacing: 2) {
                Text("Diff 审查")
                    .font(MobileType.headline)
                    .foregroundStyle(MobilePalette.text)
                if let summary = matchingSummary {
                    Text(verbatim: "\(summary.branch) · \(summary.diffStatText)")
                        .font(MobileType.monoMicro)
                        .foregroundStyle(MobilePalette.secondary)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 4)
            AgentQuotaPill(snapshot: cockpitStore?.quotaSnapshot(for: session) ?? matchingSummary?.quota)
            if let reviewStore {
                Button {
                    reviewStore.sendOpenNotesToAgent()
                } label: {
                    Label("发送给当前终端 (\(reviewStore.openCount))", systemImage: "paperplane.fill")
                        .font(MobileType.captionStrong)
                        .padding(.horizontal, 10)
                        .frame(minHeight: 30)
                        .background(MobilePalette.ctaFill, in: Capsule())
                        .foregroundStyle(MobilePalette.ctaForeground)
                }
                .buttonStyle(PressableButtonStyle())
                .disabled(!canSend)
                .opacity(canSend ? 1 : 0.5)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
    }

    private var emptyState: some View {
        ContentUnavailableView {
            Label("暂无可审查 Diff", systemImage: "doc.text")
        } description: {
            if clipboardRejected {
                Text("剪贴板内容不是有效的 git diff。")
            } else {
                Text("Autopilot 回合附带补丁后将在此原生渲染；也可在终端执行 git diff 并复制输出后载入。")
            }
        } actions: {
            Button {
                loadFromClipboard()
            } label: {
                Label("从剪贴板载入 Diff", systemImage: "doc.on.clipboard")
                    .font(MobileType.footnoteBold)
            }
            .buttonStyle(.bordered)
        }
        .frame(maxHeight: .infinity)
    }

    private func loadFromClipboard() {
        guard let text = UIPasteboard.general.string, !text.isEmpty,
              !UnifiedDiffParser.parse(text).isEmpty else {
            clipboardRejected = true
            return
        }
        clipboardRejected = false
        clipboardPatch = text
    }

    private func rebind(patch: String?) {
        guard let patch, !patch.isEmpty else {
            reviewStore = nil
            return
        }
        let fallbackID = "session:\(session.ptySessionID.isEmpty ? session.id.uuidString : session.ptySessionID)"
        let workspaceID = clipboardPatch == nil
            ? MobileDiffTerminalBridge.workspaceID(for: matchingSummary, fallback: fallbackID)
            : fallbackID
        let store: MobileDiffReviewStore
        if let existing = reviewStore, existing.workspaceID == workspaceID {
            store = existing
        } else {
            store = MobileDiffReviewStore(
                workspaceID: workspaceID,
                backend: isDemoMode ? .memory : .defaultJSONFile(workspaceID: workspaceID),
                renderMode: .unified
            )
            Task { await store.loadPersistedComments() }
        }
        store.deliverToAgent = { [weak session] text in
            MobileDiffTerminalBridge.deliver(text, to: session)
        }
        store.load(patch: patch)
        reviewStore = store
    }
}

/// iPad `.sftpAndTerminal` companion: embeds the live SFTP browser (same `MobileSFTPFDClient` route,
/// transfer queue, and preview stack as the sheet) beside the terminal once the session is connected.
struct TerminalSplitSFTPCompanionPane: View {
    let session: MobileTerminalSessionController

    var body: some View {
        Group {
            if session.phase == .connected {
                MobileSFTPBrowserSheet(
                    title: session.title,
                    transport: session.transport,
                    sshConfig: session.sshConfig,
                    peerNodeID: session.peerNodeID,
                    initialPath: session.requestedSFTPInitialPath,
                    isEmbedded: true
                )
                .id(session.id)
            } else {
                VStack(spacing: 12) {
                    ProgressView()
                    Text("等待终端连接后自动挂载 SFTP · \(session.title)")
                        .font(MobileType.footnoteMedium)
                        .foregroundStyle(MobilePalette.secondary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 16)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .background(MobilePalette.background)
    }
}
