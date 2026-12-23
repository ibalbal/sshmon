import SSHMonCore
import SwiftUI
import UIKit

/// iPad `.diffAndTerminal` companion: live native `MobileDiffReviewView` bound to the active session's
/// Autopilot patch with target-locked `TerminalSessionCore.deliver(.paste(...), to: target)` (§13.6.2).
struct TerminalSplitDiffCompanionPane<Session: MobileTerminalSessionDriving>: View {
    @Environment(CockpitInboxStore.self) private var cockpitStore: CockpitInboxStore?
    @Environment(MobileAppModel.self) private var model: MobileAppModel?
    let session: Session

    @State private var reviewStore: MobileDiffReviewStore?
    @State private var clipboardPatch: String?
    @State private var clipboardRejected = false
    @State private var clipboardOwner: UUID?
    @State private var sendSuccessHaptic = 0
    @State private var sendErrorHaptic = 0

    private var sessionPTYID: String {
        session.ptySessionID ?? ""
    }

    private var bindingIdentity: MobileDiffTerminalBridge.BindingIdentity {
        let fallback = "session:\(session.id.uuidString):\(sessionPTYID)"
        let workspace = clipboardOwner == session.id && clipboardPatch != nil ? fallback
            : MobileDiffTerminalBridge.workspaceID(for: matchingSummary, fallback: fallback)
        return MobileDiffTerminalBridge.BindingIdentity(
            sessionID: session.id,
            ptySessionID: sessionPTYID,
            workspaceID: "\(fallback):\(workspace)",
            patch: currentPatch
        )
    }

    private var matchingSummary: CockpitAutopilotSummary? {
        guard let summaries = cockpitStore?.autopilotSummaries else { return nil }
        return summaries.first {
            MobileDiffTerminalBridge.matches($0, sessionID: session.id, ptySessionID: sessionPTYID)
        }
    }

    private var isDemoMode: Bool { model?.fleetStore.isDemoMode ?? false }

    private var currentPatch: String? {
        (clipboardOwner == session.id ? clipboardPatch : nil)
            ?? MobileDiffTerminalBridge.patch(for: matchingSummary, isDemoMode: isDemoMode)
    }

    private var canSend: Bool {
        reviewStore?.workspaceID == bindingIdentity.workspaceID
            && (reviewStore?.openCount ?? 0) > 0
            && session.isConnectedAndControlConfirmed
            && session.writeTarget != nil
            && !session.isPTYInputLocked
            && reviewStore?.isDelivering == false
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider().overlay(MobilePalette.line)
            if let reviewStore, reviewStore.workspaceID == bindingIdentity.workspaceID {
                MobileDiffReviewView(store: reviewStore, showsSendButton: false)
            } else {
                emptyState
            }
        }
        .background(MobilePalette.background)
        .task(id: bindingIdentity) { await rebind(identity: bindingIdentity) }
        .sensoryFeedback(.success, trigger: sendSuccessHaptic)
        .sensoryFeedback(.error, trigger: sendErrorHaptic)
    }

    private var header: some View {
        HStack(spacing: 8) {
            Image(systemName: "doc.text.magnifyingglass")
                .font(MobileType.footnoteStrong)
                .foregroundStyle(MobilePalette.accentText)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text("Diff 审查")
                    .font(MobileType.headline)
                    .foregroundStyle(MobilePalette.text)
                if let summary = matchingSummary {
                    Text(verbatim: "\(summary.branch) · \(summary.diffStatText)")
                        .font(MobileType.monoMicro)
                        .monospacedDigit()
                        .foregroundStyle(MobilePalette.secondary)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 4)
            AgentQuotaPill(snapshot: matchingSummary?.quota)
            if let reviewStore, reviewStore.workspaceID == bindingIdentity.workspaceID {
                Button {
                    // Capture `writeTarget` synchronously at tap time before any async hop (06C-C #1, P2-0506-confirm-target).
                    guard !session.isPTYInputLocked, let capturedTarget = session.writeTarget else {
                        reviewStore.recordDeliveryOutcome(.noTerminal)
                        sendErrorHaptic += 1
                        return
                    }
                    let targetSession = session
                    Task {
                        await reviewStore.sendOpenNotesToAgent { text in
                            let result = await MobileDiffTerminalBridge.deliverResult(
                                text,
                                to: targetSession,
                                target: capturedTarget
                            )
                            return MobileDiffTerminalBridge.agentDeliveryResult(
                                for: result,
                                currentLink: targetSession.state.link
                            )
                        }
                        switch reviewStore.lastDeliveryOutcome {
                        case .sent: sendSuccessHaptic += 1
                        case .failed, .noTerminal, .targetChanged: sendErrorHaptic += 1
                        case .idle, .noOpenNotes: break
                        }
                    }
                } label: {
                    Label("发送给当前终端 (\(reviewStore.openCount))", systemImage: "paperplane.fill")
                        .font(MobileType.captionStrong)
                        .monospacedDigit()
                        .padding(.horizontal, 12)
                        .frame(minHeight: 34)
                        .background(MobilePalette.ctaFill, in: Capsule())
                        .foregroundStyle(MobilePalette.ctaForeground)
                        .frame(minHeight: MobileMetrics.minTapSize)
                        .contentShape(Rectangle())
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
              text.utf8.count <= MobileDiffReviewStore.maxPatchBytes else {
            clipboardRejected = true
            return
        }
        clipboardRejected = false
        clipboardOwner = session.id
        clipboardPatch = text
    }

    private func rebind(identity: MobileDiffTerminalBridge.BindingIdentity) async {
        reviewStore?.deliverToAgent = nil
        guard let patch = identity.patch, !patch.isEmpty else {
            reviewStore = nil
            return
        }
        let workspaceID = identity.workspaceID
        let store: MobileDiffReviewStore
        if let existing = reviewStore, existing.workspaceID == workspaceID {
            store = existing
        } else {
            store = MobileDiffReviewStore(
                workspaceID: workspaceID,
                backend: isDemoMode ? .memory : .jsonFile(workspaceID: workspaceID, directory: model?.dataRoot.mobileDirectory),
                renderMode: .unified
            )
            await store.loadPersistedComments()
        }
        guard await store.load(patch: patch), !Task.isCancelled, identity == bindingIdentity else {
            if !Task.isCancelled, identity == bindingIdentity {
                clipboardRejected = true
                reviewStore = nil
            }
            return
        }
        // Delivery uses synchronously captured `session.writeTarget` on tap; never read target lazily inside an async closure.
        store.deliverToAgent = nil
        reviewStore = store
    }
}

/// Embeds the shared SFTP browser beside a connected iPad terminal.
struct TerminalSplitSFTPCompanionPane<Session: MobileTerminalSessionDriving>: View {
    let session: Session
    var initialPath: String? = nil

    var body: some View {
        Group {
            if session.isConnectedAndControlConfirmed && !session.state.isHistoryOnly {
                MobileSFTPBrowserSheet(
                    title: session.title,
                    target: session.target,
                    credentialSource: session.credentialSource,
                    initialPath: initialPath,
                    isEmbedded: true
                )
                .id(session.id)
            } else {
                VStack(spacing: 12) {
                    if session.state.isHistoryOnly {
                        Image(systemName: "clock.arrow.circlepath")
                            .font(.title2)
                            .foregroundStyle(MobilePalette.secondary)
                            .accessibilityHidden(true)
                        Text("历史只读画面未连接远端 · 重新连接后可使用 SFTP")
                            .font(MobileType.footnoteMedium)
                            .foregroundStyle(MobilePalette.secondary)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 16)
                    } else {
                        ProgressView()
                        Text("等待终端连接后自动挂载 SFTP · \(session.title)")
                            .font(MobileType.footnoteMedium)
                            .foregroundStyle(MobilePalette.secondary)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 16)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .background(MobilePalette.background)
    }
}
