import SSHMonCore
import SwiftUI

/// Full read-only AIOps triage detail sheet displaying redacted evidence logs, suspected root cause,
/// and remediation commands locked behind explicit Ed25519 approval (zero silent execution).
struct CockpitAIOpsDetailSheet: View {
    @Environment(MobileAppModel.self) private var model
    @Environment(AuthStore.self) private var authStore
    @Environment(TerminalStore.self) private var terminalStore
    @Environment(CockpitInboxStore.self) private var cockpitStore
    @Environment(CockpitOrchestrationStore.self) private var orchestrationStore
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dismiss) private var dismiss

    let card: AIOpsDiagnosticCard

    @State private var showEvidenceLogs = true
    @State private var pendingFix: AIOpsFixSuggestion?
    @State private var pasteSuccessHaptic = 0
    @State private var pasteErrorHaptic = 0

    private var confidencePercent: Int {
        Int((min(1.0, max(0.0, card.confidence)) * 100.0).rounded())
    }

    private var durationText: String {
        String(format: "%.1fs", Double(max(0, card.durationMs)) / 1000.0)
    }

    private var matchingConnectedSession: MobileTerminalSessionController? {
        let target = card.nodeId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !target.isEmpty else { return nil }
        return terminalStore.sessions.first { sess in
            guard sess.phase == .connected else { return false }
            return sess.peerNodeID == target
                || sess.title.localizedCaseInsensitiveCompare(target) == .orderedSame
        }
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    readOnlyBanner
                    summarySection
                    if !card.suspectedRootCause.isEmpty { rootCauseSection }
                    if !card.evidenceLogs.isEmpty { evidenceSection }
                    if !card.suggestedFixCommands.isEmpty { fixSuggestionsSection }
                    if !orchestrationStore.lastError.isEmpty {
                        Text(orchestrationStore.lastError)
                            .font(MobileType.footnote)
                            .foregroundStyle(MobilePalette.coral)
                            .padding(.horizontal, 4)
                    }
                }
                .padding(MobileMetrics.horizontalPadding)
                .padding(.bottom, 20)
            }
            .background(MobilePalette.groupedBackground.ignoresSafeArea())
            .navigationTitle("AIOps 诊断报告")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭", role: .cancel) { dismiss() }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("打开终端") {
                        dismiss()
                        model.openTerminalFromIdentifier(sessionID: nil, nodeID: card.nodeId)
                    }
                }
            }
            .safeAreaInset(edge: .bottom) { footerBar }
            .confirmationDialog(
                "需 Ed25519 审批并在终端执行",
                isPresented: Binding(get: { pendingFix != nil }, set: { if !$0 { pendingFix = nil } }),
                titleVisibility: .visible,
                presenting: pendingFix
            ) { fix in
                if let session = matchingConnectedSession {
                    Button("Ed25519 签名并粘贴至 \(session.title)") {
                        Task {
                            let ok = await orchestrationStore.signAndPasteAIOpsFix(
                                card: card,
                                suggestion: fix,
                                to: session,
                                authBundle: authStore.authBundle,
                                deviceNodeID: model.currentActorDeviceID
                            )
                            if ok {
                                pasteSuccessHaptic += 1
                                terminalStore.selectedSessionID = session.id
                                dismiss()
                                model.isPresentingTerminal = true
                            } else {
                                pasteErrorHaptic += 1
                            }
                        }
                    }
                }
                Button("送入审批详情核对") {
                    let approval = orchestrationStore.makeApprovalItemForAIOpsFix(card: card, suggestion: fix)
                    dismiss()
                    cockpitStore.selectedApprovalForDetail = approval
                }
                Button("取消", role: .cancel) { pendingFix = nil }
            } message: { fix in
                let preview = CockpitOrchestrationStore.sanitizeAIOpsFixCommand(fix.command)
                    ?? String(localized: "[已拦截含换行或非法控制字符的命令]")
                Text("不会静默执行：签名通过后仅以括号粘贴写入终端缓冲区，不自动回车。\n\n$ \(preview)")
            }
            .sensoryFeedback(.success, trigger: pasteSuccessHaptic)
            .sensoryFeedback(.error, trigger: pasteErrorHaptic)
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
    }

    private var readOnlyBanner: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Label("AI · 只读受限巡检", systemImage: "lock.shield.fill")
                    .font(MobileType.captionStrong)
                    .foregroundStyle(MobilePalette.cyan)
                Spacer()
                Text("置信度 \(confidencePercent)%")
                    .font(MobileType.monoCaptionStrong)
                    .monospacedDigit()
                    .foregroundStyle(confidencePercent >= 80 ? MobilePalette.pulse : MobilePalette.amber)
            }
            ProgressView(value: min(1.0, max(0.0, card.confidence)))
                .tint(confidencePercent >= 80 ? MobilePalette.pulse : MobilePalette.amber)
            HStack(spacing: 10) {
                Text(verbatim: "@\(card.nodeId)")
                if !card.metricKind.isEmpty { Text(verbatim: "· \(card.metricKind)") }
                Spacer()
                Text("\(card.toolRoundsUsed)/\(AIOpsBotConfig.maxToolRoundsCap) 轮 · \(durationText)")
            }
            .font(MobileType.monoMicro)
            .monospacedDigit()
            .foregroundStyle(MobilePalette.secondary)
        }
        .padding(14)
        .serverCard(cornerRadius: 18, border: MobilePalette.cyan.opacity(0.28))
    }

    private var summarySection: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("现象摘要").font(MobileType.captionStrong).foregroundStyle(MobilePalette.secondary)
            Text(verbatim: card.summaryRedacted).font(MobileType.subheadline).foregroundStyle(MobilePalette.text).textSelection(.enabled)
        }
        .padding(14).frame(maxWidth: .infinity, alignment: .leading).serverCard(cornerRadius: 16)
    }

    private var rootCauseSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label("疑似根因", systemImage: "sparkle.magnifyingglass").font(MobileType.captionStrong).foregroundStyle(MobilePalette.amber)
            Text(verbatim: card.suspectedRootCause).font(MobileType.subheadline).foregroundStyle(MobilePalette.text).textSelection(.enabled)
        }
        .padding(14).frame(maxWidth: .infinity, alignment: .leading).serverCard(cornerRadius: 16)
    }

    private var evidenceSection: some View {
        DisclosureGroup(
            isExpanded: Binding(
                get: { showEvidenceLogs },
                set: { next in
                    MobileMotion.withMotionAwareAnimation(.snappy(duration: 0.22), reduceMotion: reduceMotion) {
                        showEvidenceLogs = next
                    }
                }
            )
        ) {
            VStack(alignment: .leading, spacing: 6) {
                ForEach(Array(card.evidenceLogs.enumerated()), id: \.offset) { _, line in
                    Text(verbatim: line)
                        .font(MobileType.monoMicro)
                        .foregroundStyle(MobilePalette.text)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 5)
                        .background(MobilePalette.elevated, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                }
            }
            .padding(.top, 8)
        } label: {
            HStack {
                Text("关键日志证据（已脱敏）")
                    .font(MobileType.captionStrong)
                    .foregroundStyle(MobilePalette.secondary)
                Spacer()
                Text("\(card.evidenceLogs.count) 条")
                    .font(MobileType.monoMicro)
                    .monospacedDigit()
                    .foregroundStyle(MobilePalette.muted)
            }
            .frame(minHeight: 32)
        }
        .padding(14)
        .serverCard(cornerRadius: 16)
    }

    private var fixSuggestionsSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("建议修复命令")
                .font(MobileType.captionStrong)
                .foregroundStyle(MobilePalette.secondary)
                .padding(.leading, 4)
            ForEach(Array(card.suggestedFixCommands.enumerated()), id: \.offset) { _, fix in
                suggestionCard(fix)
            }
        }
    }

    private func suggestionCard(_ fix: AIOpsFixSuggestion) -> some View {
        let riskTint = riskColor(fix.riskLevel)
        let sanitizedCommand = CockpitOrchestrationStore.sanitizeAIOpsFixCommand(fix.command)
        let isReadOnly = sanitizedCommand.map(AIOpsReadOnlyCommandValidator.isAllowed) ?? false
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Text(fix.riskLevel.rawValue.uppercased())
                    .font(MobileType.monoMicro)
                    .foregroundStyle(riskTint)
                    .padding(.horizontal, 7).padding(.vertical, 2)
                    .background(riskTint.opacity(0.14), in: Capsule())
                Text(isReadOnly ? "只读白名单" : "变更命令")
                    .font(MobileType.monoMicro)
                    .foregroundStyle(isReadOnly ? MobilePalette.pulse : MobilePalette.amber)
                    .padding(.horizontal, 7).padding(.vertical, 2)
                    .background((isReadOnly ? MobilePalette.pulse : MobilePalette.amber).opacity(0.12), in: Capsule())
                Spacer()
                if fix.requiresEd25519Approval {
                    Image(systemName: "lock.fill")
                        .imageScale(.small)
                        .foregroundStyle(MobilePalette.amber)
                }
            }
            ScrollView(.horizontal, showsIndicators: false) {
                Text(verbatim: "$ \(sanitizedCommand ?? String(localized: "[已拦截含换行或非法控制字符的命令]"))")
                    .font(MobileType.monoFootnote)
                    .foregroundStyle(sanitizedCommand == nil ? MobilePalette.coral : MobilePalette.text)
                    .textSelection(.enabled)
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(MobilePalette.elevated, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            if !fix.rationale.isEmpty {
                Text(verbatim: fix.rationale)
                    .font(MobileType.caption)
                    .foregroundStyle(MobilePalette.secondary)
            }
            Button {
                pendingFix = fix
            } label: {
                Label("需 Ed25519 审批并在终端执行", systemImage: "lock.shield.fill")
                    .font(MobileType.footnoteBold)
                    .frame(maxWidth: .infinity, minHeight: MobileMetrics.minTapSize)
                    .background(MobilePalette.elevated, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(riskTint.opacity(0.45), lineWidth: 1))
                    .foregroundStyle(MobilePalette.text)
            }
            .buttonStyle(PressableButtonStyle())
            .disabled(!fix.requiresEd25519Approval || sanitizedCommand == nil)
        }
        .padding(12)
        .serverCard(cornerRadius: 16)
    }

    private var footerBar: some View {
        HStack(spacing: 8) {
            Image(systemName: "checkmark.shield")
                .foregroundStyle(MobilePalette.cyan)
            Text("只读 Bot 严禁静默变更；每条建议命令均强制 Ed25519 签名。")
                .font(MobileType.caption)
                .foregroundStyle(MobilePalette.secondary)
                .lineLimit(2)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .liquidGlassChrome(in: RoundedRectangle(cornerRadius: 18, style: .continuous), interactive: false)
        .padding(.horizontal, MobileMetrics.horizontalPadding)
        .padding(.bottom, 6)
    }

    private func riskColor(_ level: CanonicalRiskLevel) -> Color {
        switch level {
        case .low: return MobilePalette.pulse
        case .medium: return MobilePalette.amber
        case .high, .critical: return MobilePalette.coral
        }
    }
}
