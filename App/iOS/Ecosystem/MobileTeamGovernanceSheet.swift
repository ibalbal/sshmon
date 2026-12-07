import SSHMonCore
import SwiftUI

/// M5 Team Governance, SHA-256 Audit Chain, Multi-Region Relay & Connectors sheet
/// presented from `MobileSettingsView`.
struct MobileTeamGovernanceSheet: View {
    @Environment(MobileAppModel.self) private var model
    @Environment(AuthStore.self) private var authStore
    @Environment(FleetStore.self) private var fleetStore
    @Environment(MobileEcosystemStore.self) private var ecosystemStore
    @Environment(\.dismiss) private var dismiss

    @State private var teamSelectHaptic = 0
    @State private var collabTarget: ShareCollabSheetTarget?

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    if !ecosystemStore.feedbackMessage.isEmpty {
                        MobileEcosystemNoticeBanner(
                            icon: "checkmark.circle.fill",
                            tint: MobilePalette.pulse,
                            verbatimTitle: ecosystemStore.feedbackMessage
                        )
                    }
                    if ecosystemStore.isServerPreM5 {
                        MobileEcosystemNoticeBanner(
                            icon: "arrow.up.circle.fill",
                            tint: MobilePalette.accentText,
                            title: "当前服务端为 M5 之前版本（HTTP 404）",
                            detail: String(localized: "请升级服务端以启用团队 RBAC、SHA-256 审计链、多区域中继与连接器状态。")
                        )
                    }
                    if ecosystemStore.requiresTeamLicense {
                        MobileEcosystemNoticeBanner(
                            icon: "key.card.fill",
                            tint: MobilePalette.amber,
                            title: "需要团队版许可证（HTTP 402）",
                            detail: ecosystemStore.licenseHintMessage
                        )
                    }
                    if !ecosystemStore.lastError.isEmpty {
                        MobileEcosystemNoticeBanner(
                            icon: "exclamationmark.triangle.fill",
                            tint: MobilePalette.coral,
                            title: "加载失败",
                            detail: ecosystemStore.lastError
                        )
                    }

                    if ecosystemStore.isLoadingGovernance && ecosystemStore.teams.isEmpty && ecosystemStore.relays.isEmpty {
                        ProgressView("正在同步团队与中继…")
                            .frame(maxWidth: .infinity, minHeight: 160)
                    } else {
                        teamPickerAndRoleSection
                        if ecosystemStore.selectedTeam != nil {
                            MobileTeamMembersCard(members: ecosystemStore.members)
                            MobileTeamAuditCard(
                                entries: ecosystemStore.auditEntries,
                                nextBeforeSeq: ecosystemStore.auditNextBeforeSeq,
                                selectedAction: ecosystemStore.auditActionFilter,
                                verification: ecosystemStore.auditVerification,
                                isLoading: ecosystemStore.isLoadingAudit,
                                isLoadingMore: ecosystemStore.isLoadingMoreAudit,
                                onSelectAction: { action in
                                    ecosystemStore.auditActionFilter = action
                                    Task {
                                        await ecosystemStore.refreshAudit(
                                            authBundle: authStore.authBundle, apiClient: model.apiClient
                                        )
                                    }
                                },
                                onVerifyChain: {
                                    await ecosystemStore.runDualAuditVerification(
                                        authBundle: authStore.authBundle, apiClient: model.apiClient
                                    )
                                },
                                onLoadMore: {
                                    Task {
                                        await ecosystemStore.loadMoreAudit(
                                            authBundle: authStore.authBundle, apiClient: model.apiClient
                                        )
                                    }
                                }
                            )
                        }

                        MobileRelayRegionListView(
                            relays: ecosystemStore.relays,
                            preferredRegionCode: ecosystemStore.preferredRelayRegionCode
                        ) { ecosystemStore.selectPreferredRelayRegion($0) }

                        if ecosystemStore.selectedTeam != nil {
                            MobileConnectorsStatusCard(connectors: ecosystemStore.connectors)
                        }
                        if !ecosystemStore.sharePoliciesByID.isEmpty {
                            MobileSharedPoliciesCard(
                                policies: ecosystemStore.sharePoliciesByID.values.sorted { $0.shareId < $1.shareId },
                                revokedIDs: ecosystemStore.revokedShareIDs,
                                isOwner: ecosystemStore.selectedTeam?.myRole == .owner || (fleetStore.isDemoMode && authStore.authBundle == nil)
                            ) { collabTarget = $0 }
                        }
                    }
                }
                .padding(.horizontal, MobileMetrics.horizontalPadding)
                .padding(.top, 10)
                .padding(.bottom, 32)
            }
            .background(MobilePalette.groupedBackground.ignoresSafeArea())
            .refreshable { await model.refreshEcosystemGovernance() }
            .navigationTitle("团队治理与中继")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭", role: .cancel) { dismiss() }
                }
            }
            .sensoryFeedback(.selection, trigger: teamSelectHaptic)
            .task {
                ecosystemStore.lastError = ""
                if let bundle = authStore.authBundle {
                    ecosystemStore.activateAccountScope(MobileSnippetSyncService.accountKey(for: bundle))
                }
                if ecosystemStore.teams.isEmpty && ecosystemStore.relays.isEmpty {
                    await model.refreshEcosystemGovernance()
                }
            }
            .sheet(item: $collabTarget) { target in
                MobileShareCollabSheet(target: target)
                    .environment(model).environment(authStore).environment(ecosystemStore)
                    .preferredColorScheme(model.appearanceMode.colorScheme)
            }
        }
        .presentationDragIndicator(.visible)
    }

    private var teamPickerAndRoleSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("当前团队与角色")
                .font(MobileType.captionStrong)
                .foregroundStyle(MobilePalette.secondary)
                .padding(.leading, 4)

            if ecosystemStore.teams.isEmpty {
                ContentUnavailableView(
                    "暂无已加入的团队",
                    systemImage: "person.3",
                    description: Text(
                        ecosystemStore.isServerPreM5
                            ? "服务端升级至 M5 后即可查看团队成员与防篡改审计链。"
                            : "登录团队账号或由团队管理员添加后，下拉刷新即可同步。"
                    )
                )
                .padding(.vertical, 12)
                .serverCard(cornerRadius: 18)
            } else if let team = ecosystemStore.selectedTeam {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 10) {
                        Menu {
                            ForEach(ecosystemStore.teams) { item in
                                Button {
                                    teamSelectHaptic += 1
                                    Task {
                                        await ecosystemStore.selectTeam(
                                            item.id, authBundle: authStore.authBundle, apiClient: model.apiClient
                                        )
                                    }
                                } label: {
                                    Label(item.name, systemImage: item.id == team.id ? "checkmark" : "person.3")
                                }
                            }
                        } label: {
                            HStack(spacing: 6) {
                                Text(verbatim: team.name)
                                    .font(MobileType.headline)
                                    .foregroundStyle(MobilePalette.text)
                                    .lineLimit(1)
                                if ecosystemStore.teams.count > 1 {
                                    Image(systemName: "chevron.up.chevron.down")
                                        .font(MobileType.captionStrong)
                                        .foregroundStyle(MobilePalette.secondary)
                                }
                            }
                            .frame(minHeight: MobileMetrics.minTapSize)
                            .contentShape(Rectangle())
                        }
                        .accessibilityLabel("切换团队")

                        Spacer(minLength: 8)
                        MobileTeamRolePill(role: team.myRole)
                    }

                    HStack(spacing: 8) {
                        Text(verbatim: team.slug).font(MobileType.monoMicro).foregroundStyle(MobilePalette.secondary)
                        Text(verbatim: "·").foregroundStyle(MobilePalette.muted)
                        Text("\(team.memberCount) 名成员")
                            .font(MobileType.monoMicro).monospacedDigit().foregroundStyle(MobilePalette.secondary)
                    }
                    Text(roleCapabilityHint(team.myRole))
                        .font(MobileType.caption)
                        .foregroundStyle(MobilePalette.secondary)
                }
                .padding(14)
                .serverCard(cornerRadius: 18)
            }
        }
    }

    private func roleCapabilityHint(_ role: TeamRole) -> LocalizedStringKey {
        switch role {
        case .owner: return "权限：管理成员、导出审计、配置连接器、审批 Tier A/B（Tier C 仅限所有者 Ed25519）。"
        case .admin: return "权限：管理下级成员、导出审计、配置连接器与审批决策门。"
        case .operator: return "权限：可操作会话；不可审批决策门或管理团队成员。"
        case .approver: return "权限：可审批 Tier A/B 决策门；不可操作会话或管理成员。"
        case .viewer: return "权限：仅只读查看团队状态、审计链与连接器状态。"
        }
    }
}
