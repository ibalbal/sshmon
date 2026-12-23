import SSHMonCore
import SwiftUI

/// Explicit full-text confirmation sheet required for Tier C (`AI_APPROVAL_HIGH_RISK`) commands
/// and available when inspecting any Tier B approval.
struct CockpitApprovalDetailSheet: View {
    @Environment(MobileAppModel.self) private var model
    @Environment(AuthStore.self) private var authStore: AuthStore?
    @Environment(CockpitInboxStore.self) private var cockpitStore
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.dismiss) private var dismiss

    let item: CockpitApprovalItem

    @State private var confirmedHighRisk = false
    @State private var allowWorkspaceScope = false
    @State private var noteText = ""
    @State private var approveHaptic = 0
    @State private var denyHaptic = 0
    @State private var errorHaptic = 0

    private var isSubmitting: Bool {
        cockpitStore.submittingApprovalIDs.contains(item.id)
    }

    private var isExpired: Bool {
        item.isExpired()
    }

    private var isAuthenticated: Bool {
        authStore?.authBundle != nil
    }

    private var isMissingRequiredNonce: Bool {
        isAuthenticated && item.nonce.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var canApprove: Bool {
        !isSubmitting && !isExpired && !isMissingRequiredNonce && (!item.isHighRisk || confirmedHighRisk)
    }

    private var keyFingerprint: String {
        ApprovalDecisionSigner.currentDeviceKeyFingerprint(allowDemoFallback: !isAuthenticated, stateDirectory: model.dataRoot.mobileMeshDirectory)
            ?? (isAuthenticated ? "未检测到已注册节点密钥 (identity.json)" : "首次演示签名时自动生成")
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    headerBanner
                    metadataCard
                    commandCard
                    securityCard

                    if item.isHighRisk {
                        Toggle(isOn: $confirmedHighRisk) {
                            Text("我已阅读脱敏命令全文，确认在 @\(item.nodeName) 仅执行本次操作")
                                .font(MobileType.footnoteStrong)
                                .foregroundStyle(MobilePalette.text)
                        }
                        .tint(MobilePalette.coral)
                        .padding(14)
                        .serverCard(border: MobilePalette.coral.opacity(0.28))
                    } else {
                        Toggle(isOn: $allowWorkspaceScope) {
                            Text("本工作区后续同类低中危操作自动放行")
                                .font(MobileType.footnoteMedium)
                                .foregroundStyle(MobilePalette.text)
                        }
                        .tint(MobilePalette.accent)
                        .padding(14)
                        .serverCard()
                    }

                    VStack(alignment: .leading, spacing: 6) {
                        Text("备注 / 拒绝理由（可选）")
                            .font(MobileType.captionStrong)
                            .foregroundStyle(MobilePalette.secondary)
                        TextField("例如：请先运行单测后再推送", text: $noteText, axis: .vertical)
                            .lineLimit(2...4)
                            .textFieldStyle(.plain)
                            .padding(10)
                            .background(MobilePalette.elevated, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    }
                    .padding(14)
                    .serverCard()

                    if isMissingRequiredNonce {
                        Text("正在等待服务端同步完整审批凭证（nonce），同步完成后才可签名允许。")
                            .font(MobileType.footnote)
                            .foregroundStyle(MobilePalette.amber)
                            .padding(.horizontal, 4)
                    }

                    if !cockpitStore.lastError.isEmpty {
                        Text(cockpitStore.lastError)
                            .font(MobileType.footnote)
                            .foregroundStyle(MobilePalette.coral)
                            .padding(.horizontal, 4)
                    }
                }
                .padding(MobileMetrics.horizontalPadding)
            }
            .background(MobilePalette.groupedBackground.ignoresSafeArea())
            .safeAreaInset(edge: .bottom) {
                bottomButtons
            }
            .navigationTitle(item.isHighRisk ? "高危审批确认" : "审批详情")
            .navigationBarTitleDisplayMode(.inline)
            .onChange(of: item.id) { _, _ in
                confirmedHighRisk = false
                allowWorkspaceScope = false
                noteText = ""
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭", role: .cancel) { dismiss() }
                }
                if !item.sessionID.isEmpty || !item.nodeID.isEmpty {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button("看终端") {
                            dismiss()
                            model.openTerminalFromIdentifier(sessionID: item.sessionID, nodeID: item.nodeID)
                        }
                        .font(MobileType.subheadlineStrong)
                    }
                }
            }
        }
        .presentationDragIndicator(.visible)
        .sensoryFeedback(.success, trigger: approveHaptic)
        .sensoryFeedback(.warning, trigger: denyHaptic)
        .sensoryFeedback(.warning, trigger: confirmedHighRisk) { _, armed in armed }
        .sensoryFeedback(.error, trigger: errorHaptic)
    }

    private var headerBanner: some View {
        HStack(spacing: 10) {
            Image(systemName: item.isHighRisk ? "exclamationmark.triangle.fill" : "checkmark.shield.fill")
                .font(.system(size: 18, weight: .bold))
                .foregroundStyle(item.isHighRisk ? MobilePalette.coral : MobilePalette.amber)
            VStack(alignment: .leading, spacing: 2) {
                Text(item.isHighRisk ? "Tier C · 强制人工升级" : "Tier B · 作用域确认")
                    .font(MobileType.headline)
                    .foregroundStyle(item.isHighRisk ? MobilePalette.coral : MobilePalette.amber)
                Text(item.isHighRisk ? "已禁用锁屏直批，需在 App 内核对后使用 Ed25519 签名确认。" : "支持本次放行或工作区同类放行，并记录审计日志。")
                    .font(MobileType.caption)
                    .foregroundStyle(MobilePalette.secondary)
            }
            Spacer(minLength: 4)
            ApprovalCountdownPill(expiresAt: item.expiresAt)
        }
        .padding(14)
        .serverCard(border: (item.isHighRisk ? MobilePalette.coral : MobilePalette.amber).opacity(0.32))
    }

    private var metadataCard: some View {
        VStack(spacing: 8) {
            metaRow("目标节点", value: item.nodeName)
            metaRow("Agent / 工具", value: "\(item.agentDisplayName) · \(item.toolName)")
            if let branch = item.branch, !branch.isEmpty {
                metaRow("分支", value: branch, monospaced: true)
            }
            if let path = item.targetPath, !path.isEmpty {
                metaRow("目录", value: path, monospaced: true)
            }
            metaRow("风险等级", value: item.riskLevel.rawValue.uppercased(), monospaced: true)
            metaRow("审批 ID", value: String(item.id.prefix(20)), monospaced: true)
        }
        .padding(14)
        .serverCard()
    }

    private func metaRow(_ label: String, value: String, monospaced: Bool = false) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text(label)
                .font(MobileType.caption)
                .foregroundStyle(MobilePalette.secondary)
            Spacer(minLength: 12)
            Text(value)
                .font(monospaced ? MobileType.monoCaptionStrong : MobileType.captionStrong)
                .foregroundStyle(MobilePalette.text)
                .multilineTextAlignment(.trailing)
        }
    }

    private var commandCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("脱敏命令全文")
                .font(MobileType.captionStrong)
                .foregroundStyle(MobilePalette.secondary)
            ScrollView(.horizontal, showsIndicators: true) {
                Text(item.commandPreviewRedacted)
                    .font(MobileType.monoFootnote)
                    .foregroundStyle(MobilePalette.text)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(12)
            .background(MobilePalette.elevated, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
        .padding(14)
        .serverCard()
    }

    private var securityCard: some View {
        HStack(spacing: 10) {
            Image(systemName: "signature")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(MobilePalette.accentText)
            VStack(alignment: .leading, spacing: 2) {
                Text("Ed25519 设备签名 · 域 airtty-approval-v1")
                    .font(MobileType.captionStrong)
                    .foregroundStyle(MobilePalette.text)
                Text("设备指纹：\(keyFingerprint) · 生效范围：\(item.isHighRisk ? "仅本次 (once)" : (allowWorkspaceScope ? "工作区 (workspace)" : "仅本次 (once)"))")
                    .font(MobileType.monoMicro)
                    .foregroundStyle(MobilePalette.secondary)
                    .lineLimit(2)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .serverCard()
    }

    private var bottomButtons: some View {
        let stacked = dynamicTypeSize.isAccessibilitySize
        let layout = stacked ? AnyLayout(VStackLayout(spacing: 8)) : AnyLayout(HStackLayout(spacing: 10))
        return layout {
            Button(role: .destructive) {
                Task {
                    let ok = await model.submitCockpitApprovalDecision(item, allow: false, requestedScope: .once, reason: noteText)
                    if ok { denyHaptic += 1; dismiss() } else { errorHaptic += 1 }
                }
            } label: {
                Text("拒绝")
                    .font(MobileType.headline)
                    .frame(minWidth: 92, maxWidth: stacked ? .infinity : nil, minHeight: 46)
                    .background(MobilePalette.coral.opacity(0.14), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .foregroundStyle(MobilePalette.coral)
            }
            .buttonStyle(PressableButtonStyle())
            .disabled(isSubmitting)

            Button {
                let requested: CanonicalApprovalScope = (!item.isHighRisk && allowWorkspaceScope) ? .workspace : .once
                Task {
                    let ok = await model.submitCockpitApprovalDecision(item, allow: true, requestedScope: requested, reason: noteText)
                    if ok { approveHaptic += 1; dismiss() } else { errorHaptic += 1 }
                }
            } label: {
                HStack(spacing: 6) {
                    if isSubmitting { ProgressView().controlSize(.small).tint(MobilePalette.ctaForeground) }
                    Text(item.isHighRisk ? "签名确认并允许本次" : "签名允许")
                        .font(MobileType.headline)
                }
                .frame(maxWidth: .infinity, minHeight: 46)
                .background(
                    canApprove ? (item.isHighRisk ? MobilePalette.destructiveFill : MobilePalette.ctaFill) : MobilePalette.muted.opacity(0.35),
                    in: RoundedRectangle(cornerRadius: 12, style: .continuous)
                )
                .foregroundStyle(item.isHighRisk ? MobilePalette.destructiveForeground : MobilePalette.ctaForeground)
            }
            .buttonStyle(PressableButtonStyle())
            .disabled(!canApprove)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .liquidGlassChrome(in: RoundedRectangle(cornerRadius: 20, style: .continuous), interactive: false)
        .padding(.horizontal, MobileMetrics.horizontalPadding)
        .padding(.bottom, 6)
    }
}

/// Compact quick-reply sheet used by Tier B (`AI_APPROVAL`) cards' `[回复]` button.
struct CockpitQuickReplySheet: View {
    @Environment(MobileAppModel.self) private var model
    @Environment(\.dismiss) private var dismiss

    let item: CockpitApprovalItem
    @State private var replyText = ""

    var body: some View {
        NavigationStack {
            Form {
                Section("目标命令") {
                    Text("$ \(item.commandPreviewRedacted)")
                        .font(MobileType.monoFootnote)
                        .foregroundStyle(MobilePalette.secondary)
                }
                Section("回复内容（支持键盘听写）") {
                    TextField("输入补充指令或拒绝原因…", text: $replyText, axis: .vertical)
                        .lineLimit(3...6)
                }
                Section {
                    Button {
                        Task {
                            let ok = await model.submitCockpitApprovalDecision(item, allow: true, requestedScope: .once, reason: replyText)
                            if ok { dismiss() }
                        }
                    } label: {
                        Text("附说明允许本次")
                            .frame(maxWidth: .infinity)
                            .font(MobileType.subheadlineStrong)
                    }
                    .disabled(item.isHighRisk || replyText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

                    Button(role: .destructive) {
                        Task {
                            let ok = await model.submitCockpitApprovalDecision(item, allow: false, requestedScope: .once, reason: replyText)
                            if ok { dismiss() }
                        }
                    } label: {
                        Text("附说明拒绝并回传 Agent")
                            .frame(maxWidth: .infinity)
                            .font(MobileType.subheadlineStrong)
                    }
                    .disabled(replyText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .navigationTitle("快捷回复")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
            }
        }
        .presentationDetents([.medium])
        .presentationDragIndicator(.visible)
    }
}
