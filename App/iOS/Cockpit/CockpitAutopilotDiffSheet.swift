import SSHMonCore
import SwiftUI
import SwiftTerm

/// Writes sanitized review notes into a target-locked terminal session via `TerminalSessionCore.deliver`
/// without pressing Enter (§13.6.2, Q4), so the user can inspect the injected prompt before submitting.
enum MobileDiffTerminalBridge {
    struct BindingIdentity: Hashable {
        let sessionID: UUID
        let ptySessionID: String?
        let workspaceID: String
        let patch: String?
    }

    @MainActor
    static func deliverResult(
        _ text: String,
        to session: (any MobileTerminalSessionDriving)?
    ) async -> TerminalDeliveryResult {
        guard let session else { return .rejected(.notAttached) }
        guard !session.isPTYInputLocked else { return .rejected(.notWritable) }
        guard let target = session.writeTarget else {
            return .rejected(session.state.canWrite ? .notAttached : .notWritable)
        }
        return await deliverResult(text, to: session, target: target)
    }

    @MainActor
    static func deliverResult(
        _ text: String,
        to session: (any MobileTerminalSessionDriving)?,
        target: TerminalWriteTarget
    ) async -> TerminalDeliveryResult {
        guard let session else { return .rejected(.notAttached) }
        guard !session.isPTYInputLocked else { return .rejected(.notWritable) }
        return await session.deliver(.paste(text, requireBracketedForMultiline: true), to: target)
    }

    @MainActor
    static func deliver(_ text: String, to session: (any MobileTerminalSessionDriving)?) async -> Bool {
        if case .written(let bytes) = await deliverResult(text, to: session) {
            return bytes > 0
        }
        return false
    }

    static func agentDeliveryResult(
        for result: TerminalDeliveryResult,
        currentLink: TerminalSessionState.Link
    ) -> MobileDiffReviewStore.AgentDeliveryResult {
        switch result {
        case .written(let bytes) where bytes > 0:
            return .written
        case .rejected(.staleGeneration), .rejected(.wrongSession):
            return .targetChanged
        case .rejected(.notAttached):
            if case .attached = currentLink { return .targetChanged }
            return .failed
        case .written, .rejected, .indeterminate:
            return .failed
        }
    }

    static func matches(_ summary: CockpitAutopilotSummary, sessionID: UUID, ptySessionID: String?) -> Bool {
        guard let sid = summary.sessionID, !sid.isEmpty else { return false }
        if sid.caseInsensitiveCompare(sessionID.uuidString) == .orderedSame { return true }
        guard let ptySessionID, !ptySessionID.isEmpty else { return false }
        return sid == ptySessionID
    }

    /// Resolves the patch to render: real server patch first, then the demo sample in demo mode.
    static func patch(for summary: CockpitAutopilotSummary?, isDemoMode: Bool) -> String? {
        if let patch = summary?.diffPatch, !patch.isEmpty,
           patch.utf8.count <= MobileDiffReviewStore.maxPatchBytes { return patch }
        return isDemoMode ? MobileDiffSampleData.sftpResumePatch : nil
    }

    static func workspaceID(for summary: CockpitAutopilotSummary?, fallback: String) -> String {
        guard let summary else { return fallback }
        return "autopilot:\(summary.id)"
    }
}

/// Acceptance Diff modal launched from `[看Diff]` or an `AUTOPILOT_SUMMARY` push: renders the real parsed
/// patch natively (sample patch in demo mode) with inline comments that can be sent to the run's terminal.
struct CockpitAutopilotDiffSheet: View {
    @Environment(MobileAppModel.self) private var model
    @Environment(CockpitInboxStore.self) private var cockpitStore
    @Environment(\.dismiss) private var dismiss

    let summary: CockpitAutopilotSummary

    @State private var reviewStore: MobileDiffReviewStore?
    @State private var confirmHaptic = 0

    private var boundSession: MobileTerminalSessionController? {
        guard let sid = summary.sessionID, !sid.isEmpty else { return nil }
        return model.terminalStore.sessions.first {
            $0.id.uuidString == sid || ($0.ptySessionID.map { !$0.isEmpty && $0 == sid } ?? false)
        }
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                overview
                if let reviewStore {
                    MobileDiffReviewView(
                        store: reviewStore,
                        showsSendButton: boundSession?.isPTYInputLocked == false,
                        onSendOpenNotes: { sendOpenNotesLockedToBoundSession() }
                    )
                } else {
                    redactedFallback
                }
            }
            .background(MobilePalette.background)
            .navigationTitle("合并 Diff 审查")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭", role: .cancel) { dismiss() }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("钻终端") {
                        dismiss()
                        model.openTerminalFromIdentifier(sessionID: summary.sessionID, nodeID: summary.nodeID)
                    }
                }
            }
            .safeAreaInset(edge: .bottom) { confirmBar }
            .task(id: summary.id) { await prepareStore() }
        }
        .presentationDragIndicator(.visible)
        .sensoryFeedback(.success, trigger: confirmHaptic)
    }

    private var overview: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(verbatim: summary.goal)
                .font(MobileType.subheadlineStrong)
                .foregroundStyle(MobilePalette.text)
                .lineLimit(2)
            HStack(spacing: 6) {
                Text(verbatim: "\(summary.branch) · @\(summary.nodeName)")
                    .lineLimit(1)
                Text("\(summary.subtasksPassed)/\(summary.subtasksTotal) 子任务")
                if summary.testsTotal > 0 {
                    Text(verbatim: "\(summary.testsPassed)/\(summary.testsTotal) ✓")
                }
                Spacer(minLength: 0)
                AgentQuotaPill(snapshot: summary.quota)
            }
            .font(MobileType.monoMicro)
            .monospacedDigit()
            .foregroundStyle(MobilePalette.secondary)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var redactedFallback: some View {
        List {
            if !summary.diffSummaryRedacted.isEmpty {
                Section("脱敏变更摘要") {
                    Text(verbatim: summary.diffSummaryRedacted)
                        .font(MobileType.footnote)
                }
            }
            if !summary.filesChanged.isEmpty {
                Section("涉及文件 (\(summary.filesChanged.count))") {
                    ForEach(summary.filesChanged, id: \.self) { file in
                        Text(verbatim: file).font(MobileType.monoCaption)
                    }
                }
            }
            if !summary.keyDecisions.isEmpty {
                Section("关键决策与审计") {
                    ForEach(summary.keyDecisions, id: \.self) { note in
                        Label { Text(verbatim: note) } icon: { Image(systemName: "checkmark.circle") }
                            .font(MobileType.footnote)
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
    }

    @ViewBuilder
    private var confirmBar: some View {
        if summary.status != .delivered && summary.status != .running {
            Button {
                confirmHaptic += 1
                cockpitStore.confirmAutopilotDelivery(runID: summary.id)
                dismiss()
            } label: {
                Text("确认交付 \(summary.branch)")
                    .font(MobileType.headline)
                    .frame(maxWidth: .infinity, minHeight: 46)
                    .background(MobilePalette.pulse, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .foregroundStyle(MobilePalette.onPulse)
            }
            .buttonStyle(PressableButtonStyle())
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .liquidGlassChrome(in: RoundedRectangle(cornerRadius: 20, style: .continuous), interactive: false)
            .padding(.horizontal, MobileMetrics.horizontalPadding)
            .padding(.bottom, 6)
        }
    }

    private func sendOpenNotesLockedToBoundSession() {
        guard let reviewStore else { return }
        // Capture bound session and writeTarget synchronously on tap before launching Task (06C-C #1).
        guard let session = boundSession, !session.isPTYInputLocked, let capturedTarget = session.writeTarget else {
            reviewStore.recordDeliveryOutcome(.noTerminal)
            return
        }
        Task {
            await reviewStore.sendOpenNotesToAgent { text in
                let result = await MobileDiffTerminalBridge.deliverResult(text, to: session, target: capturedTarget)
                return MobileDiffTerminalBridge.agentDeliveryResult(for: result, currentLink: session.state.link)
            }
        }
    }

    private func prepareStore() async {
        let isDemo = model.fleetStore.isDemoMode
        guard let patch = MobileDiffTerminalBridge.patch(for: summary, isDemoMode: isDemo) else {
            reviewStore = nil
            return
        }
        let workspaceID = MobileDiffTerminalBridge.workspaceID(for: summary, fallback: MobileDiffSampleData.workspaceID)
        let store = reviewStore ?? MobileDiffReviewStore(
            workspaceID: workspaceID,
            backend: isDemo ? .memory : .jsonFile(workspaceID: workspaceID, directory: model.dataRoot.mobileDirectory)
        )
        store.deliverToAgent = nil
        await store.load(patch: patch)
        reviewStore = store
        await store.loadPersistedComments()
    }
}
