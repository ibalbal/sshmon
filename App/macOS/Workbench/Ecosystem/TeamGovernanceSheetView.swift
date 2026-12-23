import SwiftUI
import SSHMonCore

/// Resizable macOS sheet hosting Team Governance & 5-role RBAC, SHA-256 tamper-evident audit chain,
/// Multi-Region Relays & read-only Slack/Linear connectors, and Share Collab Policy (N8 Tier C guard).
struct TeamGovernanceSheetView: View {
    @Bindable var store: EcosystemPanelState
    let onClose: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Namespace private var sectionNamespace

    var body: some View {
        VStack(spacing: 0) {
            headerBar
            SettingsPalette.divider.frame(height: 0.75)

            if store.teamLicenseRequired {
                EcosystemStatusBanner(
                    icon: "crown.fill",
                    text: "需要 Team / Enterprise 许可证（HTTP 402）：升级授权后可添加多席位团队成员与企业治理功能。",
                    tint: MonitorColor.copper
                )
            }
            if let error = store.governanceError, !error.isEmpty {
                EcosystemStatusBanner(icon: "exclamationmark.triangle.fill", text: error, tint: MonitorColor.coral) {
                    store.governanceError = nil
                }
            } else if let notice = store.governanceNotice, !notice.isEmpty {
                EcosystemStatusBanner(icon: "checkmark.circle.fill", text: notice, tint: MonitorColor.mint) {
                    store.governanceNotice = nil
                }
            }

            if !store.teams.isEmpty {
                teamSwitcherBar
                SettingsPalette.divider.frame(height: 0.5)
            }

            Group {
                switch store.activeGovernanceSection {
                case .members: membersSection
                case .audit: TeamAuditSectionView(store: store)
                case .relays: TeamRelaysAndConnectorsView(store: store)
                case .collab: ShareCollabPolicyCardView(store: store)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(SettingsPalette.canvas)
        .frame(minWidth: 780, idealWidth: 900, minHeight: 560, idealHeight: 650)
        .task {
            if !store.hasLoadedGovernance { await store.refreshGovernance() }
        }
    }

    private var headerBar: some View {
        HStack(spacing: 10) {
            HStack(spacing: 6) {
                Image(systemName: "person.2.badge.key")
                    .font(.system(size: 13.5, weight: .semibold)).foregroundStyle(MonitorColor.mint)
                Text(verbatim: "团队治理与审计")
                    .font(.system(size: 13.5, weight: .semibold)).foregroundStyle(MonitorColor.text)
            }

            sectionSwitcher
            Spacer(minLength: 6)

            Button {
                Task { @MainActor in await store.refreshGovernance() }
            } label: {
                if store.isLoadingTeam {
                    ProgressView().controlSize(.mini).frame(width: 14, height: 14)
                } else {
                    Image(systemName: "arrow.clockwise").font(.system(size: 11.5))
                }
            }
            .buttonStyle(MonitorControlStyle(icon: true))
            .disabled(store.isLoadingTeam)
            .help(Text(verbatim: "刷新团队成员、审计日志与中继区域"))
            .accessibilityLabel(Text(verbatim: "刷新团队治理"))

            Button("完成", action: onClose)
                .buttonStyle(.borderedProminent).tint(MonitorColor.mint)
                .foregroundStyle(SettingsPalette.onAccent).controlSize(.small)
                .keyboardShortcut(.cancelAction)
        }
        .padding(.horizontal, 14).padding(.vertical, 10)
        .background(SettingsPalette.headerBar)
    }

    private var sectionSwitcher: some View {
        HStack(spacing: 2) {
            ForEach(TeamGovernanceSection.allCases) { sec in
                let active = store.activeGovernanceSection == sec
                Button {
                    withAnimation(WorkbenchMotion.animation(.snappy, reduceMotion: reduceMotion)) {
                        store.activeGovernanceSection = sec
                    }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: sec.symbolName).font(.system(size: 10.5, weight: active ? .semibold : .medium))
                        Text(verbatim: sec.title).font(.system(size: 11, weight: active ? .semibold : .medium)).lineLimit(1)
                    }
                    .foregroundStyle(active ? MonitorColor.text : MonitorColor.secondary)
                    .padding(.horizontal, 9).padding(.vertical, 4.5)
                    .background {
                        if active {
                            Capsule().fill(SettingsPalette.segmentThumb)
                                .modifier(EcosystemMatchedGeometryModifier(id: "govSectionThumb", namespace: sectionNamespace, reduceMotion: reduceMotion))
                        }
                    }
                }
                .buttonStyle(WorkbenchPressableStyle(cornerRadius: 999, minHeight: 24))
            }
        }
        .padding(3)
        .background(SettingsPalette.subtleFill, in: Capsule())
        .overlay { Capsule().strokeBorder(SettingsPalette.cardBorder, lineWidth: 0.75) }
    }

    private var teamSwitcherBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 7) {
                Text(verbatim: "当前团队")
                    .font(.system(size: 10.5, weight: .semibold)).foregroundStyle(SettingsPalette.tertiaryText)
                ForEach(store.teams) { team in
                    let active = store.selectedTeamId == team.id
                    let roleTint = EcosystemPalette.roleTint(for: team.myRole)
                    Button {
                        guard !active else { return }
                        Task { @MainActor in await store.selectTeam(team.id) }
                    } label: {
                        HStack(spacing: 5) {
                            Text(verbatim: team.name).font(.system(size: 11, weight: active ? .semibold : .medium))
                                .foregroundStyle(MonitorColor.text)
                            Text(verbatim: "@\(team.slug)").font(.system(size: 10, design: .monospaced))
                                .foregroundStyle(SettingsPalette.tertiaryText)
                            EcosystemTagPill(text: EcosystemPalette.roleTitle(for: team.myRole), tint: roleTint)
                            Text(verbatim: "\(team.memberCount)")
                                .font(.system(size: 10, design: .monospaced)).monospacedDigit()
                                .foregroundStyle(SettingsPalette.tertiaryText)
                        }
                        .padding(.horizontal, 9).padding(.vertical, 4.5)
                        .background(active ? SettingsPalette.segmentThumb : SettingsPalette.subtleFill, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                        .overlay {
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .strokeBorder(active ? MonitorColor.mint.opacity(0.55) : SettingsPalette.cardBorder, lineWidth: 0.75)
                        }
                    }
                    .buttonStyle(WorkbenchPressableStyle(cornerRadius: 8, minHeight: 26))
                }
            }
            .padding(.horizontal, 14).padding(.vertical, 7)
        }
        .background(SettingsPalette.toolbar.opacity(0.75))
    }

    private var membersSection: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                roleLegendBar

                if store.myRole.canManageMembers && store.selectedTeam != nil {
                    inviteMemberBar
                }

                if store.teams.isEmpty {
                    emptyTeamsView
                } else if store.members.isEmpty {
                    Text(verbatim: store.isLoadingTeam ? "正在加载团队成员…" : "当前团队暂无成员记录。")
                        .font(.system(size: 11.5)).foregroundStyle(MonitorColor.secondary)
                        .frame(maxWidth: .infinity, alignment: .center).padding(28)
                } else {
                    VStack(spacing: 6) {
                        ForEach(store.members) { member in
                            memberRow(member)
                        }
                    }
                }
            }
            .padding(16)
        }
    }

    private var roleLegendBar: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(verbatim: "5 级 RBAC 权限矩阵（Tier C 审批永不委托，仅限拥有者 Ed25519 设备 · N8）")
                    .font(.system(size: 10.5, weight: .semibold)).foregroundStyle(MonitorColor.secondary)
                Spacer()
                Text(verbatim: "我的角色：\(EcosystemPalette.roleTitle(for: store.myRole))")
                    .font(.system(size: 10.5, weight: .semibold)).foregroundStyle(EcosystemPalette.roleTint(for: store.myRole))
            }
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 156), spacing: 6)], spacing: 6) {
                ForEach(TeamRole.allCases.reversed(), id: \.rawValue) { role in
                    HStack(spacing: 5) {
                        EcosystemTagPill(text: EcosystemPalette.roleTitle(for: role), tint: EcosystemPalette.roleTint(for: role))
                        Text(verbatim: EcosystemPalette.roleSummary(for: role))
                            .font(.system(size: 10)).foregroundStyle(MonitorColor.secondary).lineLimit(1)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
        .padding(10)
        .modifier(WorkbenchSolidCard(cornerRadius: 12))
    }

    private var inviteMemberBar: some View {
        HStack(spacing: 8) {
            TextField("输入用户名添加成员（如 dev-ops）", text: $store.inviteUsernameInput)
                .textFieldStyle(.plain).font(.system(size: 11.5, design: .monospaced))
                .padding(.horizontal, 9).padding(.vertical, 6)
                .background(SettingsPalette.field, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay { RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(SettingsPalette.fieldBorder, lineWidth: 0.75) }

            Picker("角色", selection: $store.inviteRoleInput) {
                ForEach(store.grantableRoles, id: \.self) { role in
                    Text(verbatim: EcosystemPalette.roleTitle(for: role)).tag(role)
                }
            }
            .labelsHidden().frame(width: 112).controlSize(.small)

            Button {
                Task { @MainActor in _ = await store.inviteMember() }
            } label: {
                Text(verbatim: "添加成员").font(.system(size: 11, weight: .semibold)).foregroundStyle(SettingsPalette.onAccent)
            }
            .buttonStyle(.borderedProminent).tint(MonitorColor.mint).controlSize(.small)
            .disabled(store.isMutatingMember || store.inviteUsernameInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
        .padding(10)
        .modifier(WorkbenchSolidCard(cornerRadius: 12))
    }

    private func memberRow(_ member: TeamMemberRecord) -> some View {
        let roleTint = EcosystemPalette.roleTint(for: member.role)
        let soleOwner = store.isSoleOwner(member)
        let allowedTargets = TeamRole.allCases.reversed().filter {
            $0 == member.role || store.canChangeRole(for: member, to: $0)
        }
        let canEdit = allowedTargets.count > 1 && !soleOwner
        return HStack(spacing: 10) {
            Image(systemName: member.role == .owner ? "crown.fill" : "person.crop.circle.fill")
                .font(.system(size: 14)).foregroundStyle(roleTint).frame(width: 22)
            VStack(alignment: .leading, spacing: 1.5) {
                HStack(spacing: 6) {
                    Text(verbatim: "@\(member.username.isEmpty ? member.userId : member.username)")
                        .font(.system(size: 12, weight: .semibold, design: .monospaced)).foregroundStyle(MonitorColor.text)
                    EcosystemTagPill(text: EcosystemPalette.roleTitle(for: member.role), tint: roleTint)
                    if soleOwner {
                        EcosystemTagPill(text: "唯一 Owner 保护", symbol: "lock.fill", tint: SettingsPalette.tierLocalIndigo)
                    }
                    if member.role == .operator {
                        Text(verbatim: "不可审批门控").font(.system(size: 10)).foregroundStyle(SettingsPalette.tertiaryText)
                    }
                }
                Text(verbatim: "加入于 \(EcosystemPalette.relativeTime(fromUnixMs: member.createdAtUnixMs, nowMs: store.data.nowMs())) · ID \(member.userId)")
                    .font(.system(size: 10, design: .monospaced)).monospacedDigit().foregroundStyle(SettingsPalette.tertiaryText)
            }
            Spacer(minLength: 6)

            if canEdit {
                Menu {
                    ForEach(allowedTargets, id: \.self) { targetRole in
                        Button {
                            guard targetRole != member.role else { return }
                            Task { @MainActor in _ = await store.updateMemberRole(member, to: targetRole) }
                        } label: {
                            Text(verbatim: targetRole == member.role ? "✓ \(EcosystemPalette.roleTitle(for: targetRole))" : EcosystemPalette.roleTitle(for: targetRole))
                        }
                    }
                } label: {
                    Text(verbatim: "调整角色").font(.system(size: 10.5, weight: .medium))
                }
                .controlSize(.small).disabled(store.isMutatingMember)
            }

            if store.canRemoveMember(member) {
                Button(role: .destructive) {
                    Task { @MainActor in _ = await store.removeMember(member) }
                } label: {
                    Image(systemName: "trash").font(.system(size: 11)).foregroundStyle(MonitorColor.coral)
                }
                .buttonStyle(MonitorControlStyle(icon: true))
                .disabled(store.isMutatingMember)
                .help(Text(verbatim: "移除成员 @\(member.username)"))
                .accessibilityLabel(Text(verbatim: "移除成员 \(member.username)"))
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 9)
        .modifier(WorkbenchSolidCard(cornerRadius: 10))
    }

    private var emptyTeamsView: some View {
        VStack(spacing: 10) {
            Image(systemName: "person.2.slash").font(.system(size: 26, weight: .light)).foregroundStyle(MonitorColor.secondary)
            Text(verbatim: "暂无可用团队").font(.system(size: 13, weight: .semibold)).foregroundStyle(MonitorColor.text)
            Text(verbatim: "登录 AirTTY 组网账号并加入或创建团队后，可在此管理 RBAC 角色、校验 SHA-256 审计哈希链与协作共享策略。")
                .font(.system(size: 11)).foregroundStyle(MonitorColor.secondary).multilineTextAlignment(.center)
                .frame(maxWidth: 420)
        }
        .frame(maxWidth: .infinity).padding(36)
    }
}
