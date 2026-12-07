import SSHMonCore
import SwiftUI

/// Extracted helper sections for `MobileTeamGovernanceSheet` keeping every SwiftUI view file `<= 310L`.
struct MobileTeamMembersCard: View {
    let members: [TeamMemberRecord]

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("团队成员 · \(members.count)")
                .font(MobileType.captionStrong)
                .monospacedDigit()
                .foregroundStyle(MobilePalette.secondary)
                .padding(.leading, 4)

            VStack(spacing: 0) {
                if members.isEmpty {
                    Text("暂无成员记录。")
                        .font(MobileType.footnote)
                        .foregroundStyle(MobilePalette.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(14)
                } else {
                    ForEach(Array(members.enumerated()), id: \.element.id) { idx, member in
                        HStack(spacing: 10) {
                            Image(systemName: "person.crop.circle.fill")
                                .font(MobileType.title3)
                                .foregroundStyle(MobilePalette.secondary)
                                .accessibilityHidden(true)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(verbatim: member.username.isEmpty ? member.userId : member.username)
                                    .font(MobileType.subheadlineStrong)
                                    .foregroundStyle(MobilePalette.text)
                                    .lineLimit(1)
                                Text(verbatim: member.userId)
                                    .font(MobileType.monoMicro)
                                    .foregroundStyle(MobilePalette.muted)
                                    .lineLimit(1)
                            }
                            Spacer(minLength: 8)
                            MobileTeamRolePill(role: member.role)
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 9)
                        .frame(minHeight: MobileMetrics.minTapSize)

                        if idx < members.count - 1 {
                            Divider().overlay(MobilePalette.line).padding(.leading, 48)
                        }
                    }
                }
            }
            .serverCard(cornerRadius: 18)
        }
    }
}

struct MobileTeamRolePill: View {
    let role: TeamRole

    private var tint: Color {
        switch role {
        case .owner: return MobilePalette.badgePurple
        case .admin: return MobilePalette.accentText
        case .operator: return MobilePalette.cyan
        case .approver: return MobilePalette.amber
        case .viewer: return MobilePalette.secondary
        }
    }

    var body: some View {
        Text(verbatim: role.rawValue)
            .font(MobileType.monoMicro)
            .foregroundStyle(tint)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(tint.opacity(0.13), in: Capsule())
    }
}

struct MobileSharedPoliciesCard: View {
    let policies: [ShareCollabPolicy]
    let revokedIDs: Set<String>
    let isOwner: Bool
    let onSelect: (ShareCollabSheetTarget) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("协作共享策略")
                .font(MobileType.captionStrong)
                .foregroundStyle(MobilePalette.secondary)
                .padding(.leading, 4)

            VStack(spacing: 0) {
                ForEach(Array(policies.enumerated()), id: \.element.shareId) { idx, policy in
                    Button {
                        onSelect(ShareCollabSheetTarget(shareId: policy.shareId, title: policy.shareId, isOwner: isOwner))
                    } label: {
                        HStack(spacing: 10) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(verbatim: policy.shareId)
                                    .font(MobileType.monoFootnoteStrong)
                                    .foregroundStyle(MobilePalette.text)
                                    .lineLimit(1)
                                Text(policy.mode == .collabApprove ? "Tier A/B 按策略委托 · Tier C 永久锁定" : "仅只读围观 · 禁止输入与审批")
                                    .font(MobileType.caption)
                                    .foregroundStyle(MobilePalette.secondary)
                                    .lineLimit(1)
                            }
                            Spacer(minLength: 8)
                            MobileShareCollabPill(mode: policy.mode, isRevoked: revokedIDs.contains(policy.shareId))
                            Image(systemName: "chevron.right")
                                .font(MobileType.captionStrong)
                                .foregroundStyle(MobilePalette.muted)
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 10)
                        .frame(minHeight: MobileMetrics.minTapSize)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)

                    if idx < policies.count - 1 {
                        Divider().overlay(MobilePalette.line).padding(.leading, 14)
                    }
                }
            }
            .serverCard(cornerRadius: 18)
        }
    }
}

/// Shared inline status notice card reused across M5 transcript, governance & collab sheets.
struct MobileEcosystemNoticeBanner: View {
    let icon: String
    let tint: Color
    let localizedTitle: LocalizedStringKey?
    let verbatimTitle: String?
    var detail: String?

    init(icon: String, tint: Color, title: LocalizedStringKey, detail: String? = nil) {
        self.icon = icon; self.tint = tint; self.localizedTitle = title; self.verbatimTitle = nil; self.detail = detail
    }

    init(icon: String, tint: Color, verbatimTitle: String, detail: String? = nil) {
        self.icon = icon; self.tint = tint; self.localizedTitle = nil; self.verbatimTitle = verbatimTitle; self.detail = detail
    }

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: icon)
                .font(MobileType.subheadlineStrong)
                .foregroundStyle(tint)
                .padding(.top, 1)
            VStack(alignment: .leading, spacing: 2) {
                if let verbatimTitle {
                    Text(verbatim: verbatimTitle)
                        .font(MobileType.footnoteStrong)
                        .foregroundStyle(MobilePalette.text)
                } else if let localizedTitle {
                    Text(localizedTitle)
                        .font(MobileType.footnoteStrong)
                        .foregroundStyle(MobilePalette.text)
                }
                if let detail, !detail.isEmpty {
                    Text(verbatim: detail)
                        .font(MobileType.caption)
                        .foregroundStyle(MobilePalette.secondary)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(12)
        .background(tint.opacity(0.08), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(tint.opacity(0.24), lineWidth: 0.75)
        }
    }
}
