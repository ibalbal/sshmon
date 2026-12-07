import SSHMonCore
import SwiftUI

/// Recommended multi-region relay region selector sorted via `RelayRegionInfo.sortRecommended`.
/// Shows health badge, `activeSessions`, and `rttMsHint` with `.monospacedDigit()`.
struct MobileRelayRegionListView: View {
    let relays: [RelayRegionInfo]
    let preferredRegionCode: String?
    let onSelectRegion: (String?) -> Void

    @State private var selectionHaptic = 0

    private var sortedRelays: [RelayRegionInfo] {
        RelayRegionInfo.sortRecommended(relays)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Text("多区域中继节点")
                    .font(MobileType.captionStrong)
                    .foregroundStyle(MobilePalette.secondary)
                Spacer(minLength: 4)
                if !sortedRelays.isEmpty {
                    let healthy = sortedRelays.filter(\.healthy).count
                    Text("\(healthy)/\(sortedRelays.count) 健康")
                        .font(MobileType.monoMicro)
                        .monospacedDigit()
                        .foregroundStyle(healthy > 0 ? MobilePalette.pulse : MobilePalette.amber)
                }
            }
            .padding(.horizontal, 4)

            VStack(spacing: 0) {
                Button {
                    guard preferredRegionCode != nil else { return }
                    onSelectRegion(nil)
                    selectionHaptic += 1
                } label: {
                    HStack(spacing: 10) {
                        Image(systemName: "sparkles")
                            .font(MobileType.subheadlineStrong)
                            .foregroundStyle(preferredRegionCode == nil ? MobilePalette.accentText : MobilePalette.secondary)
                            .frame(width: 24)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("自动选择最优区域")
                                .font(MobileType.subheadlineStrong)
                                .foregroundStyle(MobilePalette.text)
                            Text("按健康度、权重与延迟自动排序推荐")
                                .font(MobileType.caption)
                                .foregroundStyle(MobilePalette.secondary)
                        }
                        Spacer(minLength: 8)
                        Image(systemName: preferredRegionCode == nil ? "checkmark.circle.fill" : "circle")
                            .foregroundStyle(preferredRegionCode == nil ? MobilePalette.accentText : MobilePalette.muted)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    .frame(minHeight: MobileMetrics.minTapSize)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(preferredRegionCode == nil ? .isSelected : [])

                if sortedRelays.isEmpty {
                    Divider().overlay(MobilePalette.line).padding(.leading, 48)
                    Text("暂无可用中继区域信息。")
                        .font(MobileType.footnote)
                        .foregroundStyle(MobilePalette.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(14)
                } else {
                    ForEach(sortedRelays) { relay in
                        Divider().overlay(MobilePalette.line).padding(.leading, 48)
                        relayRow(relay)
                    }
                }
            }
            .serverCard(cornerRadius: 18)
        }
        .sensoryFeedback(.selection, trigger: selectionHaptic)
    }

    private func relayRow(_ relay: RelayRegionInfo) -> some View {
        let isSelected = preferredRegionCode == relay.regionCode
        let statusTint = relay.healthy ? MobilePalette.pulse : MobilePalette.coral
        let title = relay.displayName.isEmpty ? relay.regionCode : relay.displayName
        return Button {
            guard !isSelected else { return }
            onSelectRegion(relay.regionCode)
            selectionHaptic += 1
        } label: {
            HStack(spacing: 10) {
                Image(systemName: relay.healthy ? "dot.radiowaves.left.and.right" : "exclamationmark.triangle.fill")
                    .font(MobileType.subheadlineStrong)
                    .foregroundStyle(statusTint)
                    .frame(width: 24)
                    .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(verbatim: title)
                            .font(MobileType.subheadlineStrong)
                            .foregroundStyle(MobilePalette.text)
                            .lineLimit(1)
                        Text(relay.healthy ? "健康" : "异常")
                            .font(MobileType.monoMicro)
                            .foregroundStyle(statusTint)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1.5)
                            .background(statusTint.opacity(0.08), in: Capsule())
                    }

                    HStack(spacing: 8) {
                        Text(verbatim: relay.regionCode)
                            .foregroundStyle(MobilePalette.secondary)
                        Text("会话 \(relay.activeSessions)")
                            .foregroundStyle(MobilePalette.secondary)
                        Text(verbatim: "\(relay.rttMsHint) ms")
                            .foregroundStyle(rttColor(relay.rttMsHint, healthy: relay.healthy))
                    }
                    .font(MobileType.monoMicro)
                    .monospacedDigit()
                    .lineLimit(1)
                }

                Spacer(minLength: 8)

                Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(isSelected ? MobilePalette.accentText : MobilePalette.muted)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .frame(minHeight: MobileMetrics.minTapSize)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private func rttColor(_ rtt: Int, healthy: Bool) -> Color {
        guard healthy else { return MobilePalette.muted }
        if rtt <= 60 { return MobilePalette.pulse }
        if rtt <= 150 { return MobilePalette.amber }
        return MobilePalette.coral
    }
}

/// Read-only Slack & Linear webhook connector status card (zero secrets ever displayed).
struct MobileConnectorsStatusCard: View {
    let connectors: [ConnectorStatus]

    private var normalized: [ConnectorStatus] {
        ConnectorProvider.allCases.map { provider in
            connectors.first(where: { $0.provider == provider })
                ?? ConnectorStatus(provider: provider, configured: false)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("只读连接器状态")
                .font(MobileType.captionStrong)
                .foregroundStyle(MobilePalette.secondary)
                .padding(.leading, 4)

            VStack(alignment: .leading, spacing: 10) {
                ForEach(Array(normalized.enumerated()), id: \.element.provider) { idx, item in
                    HStack(spacing: 10) {
                        Image(systemName: item.provider == .slack ? "number.square.fill" : "checklist")
                            .font(MobileType.headline)
                            .foregroundStyle(item.configured ? MobilePalette.accentText : MobilePalette.muted)
                            .frame(width: 26)
                            .accessibilityHidden(true)

                        VStack(alignment: .leading, spacing: 2) {
                            Text(verbatim: item.provider == .slack ? "Slack" : "Linear")
                                .font(MobileType.subheadlineStrong)
                                .foregroundStyle(MobilePalette.text)
                            Text(connectorSubtitle(item))
                                .font(MobileType.monoMicro)
                                .monospacedDigit()
                                .foregroundStyle(MobilePalette.secondary)
                                .lineLimit(1)
                        }

                        Spacer(minLength: 8)

                        Label(
                            item.configured ? "已配置" : "未配置",
                            systemImage: item.configured ? "checkmark.circle.fill" : "circle.dotted"
                        )
                        .font(MobileType.monoMicro)
                        .foregroundStyle(item.configured ? MobilePalette.pulse : MobilePalette.muted)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3.5)
                        .background(
                            (item.configured ? MobilePalette.pulse : MobilePalette.muted).opacity(0.08),
                            in: Capsule()
                        )
                    }
                    .frame(minHeight: MobileMetrics.minTapSize)

                    if idx < normalized.count - 1 {
                        Divider().overlay(MobilePalette.line).padding(.leading, 36)
                    }
                }

                HStack(spacing: 6) {
                    Image(systemName: "lock.shield.fill")
                        .font(MobileType.caption)
                        .foregroundStyle(MobilePalette.amber)
                    Text("仅展示非敏感状态 · 永不绕过 Ed25519 Tier C 审批")
                        .font(MobileType.caption)
                        .foregroundStyle(MobilePalette.secondary)
                }
                .padding(.top, 2)
            }
            .padding(14)
            .serverCard(cornerRadius: 18)
        }
    }

    private func connectorSubtitle(_ item: ConnectorStatus) -> String {
        guard item.configured else { return String(localized: "需管理员在服务端配置签名密钥") }
        let cleanStatus = StructuredTranscriptSanitizer.sanitize(item.lastStatus, preserveNewlines: false, maxBytes: 32)
        if cleanStatus.isEmpty {
            return String(localized: "密钥已受服务端加密保护")
        }
        return String(localized: "最近状态：\(cleanStatus)")
    }
}

/// Compact settings bento card opening `MobileTeamGovernanceSheet` from `MobileSettingsView`.
struct MobileSettingsTeamGovernanceCard: View {
    @Environment(MobileEcosystemStore.self) private var ecosystemStore
    let onTap: () -> Void

    private var subtitleText: String {
        if ecosystemStore.isServerPreM5 {
            return String(localized: "服务端待升级至 M5")
        }
        if let team = ecosystemStore.selectedTeam {
            let relayLabel = ecosystemStore.preferredRelayRegionCode ?? String(localized: "自动中继")
            return "\(team.name) · \(relayLabel)"
        }
        return String(localized: "RBAC 审计链 · 多区域中继 · 连接器")
    }

    var body: some View {
        Button(action: onTap) {
            HStack(spacing: 12) {
                MobileSettingsMonochromeWell(systemName: "person.3.sequence")

                VStack(alignment: .leading, spacing: 3) {
                    Text("团队治理与中继")
                        .font(MobileType.subheadlineStrong)
                        .foregroundStyle(MobilePalette.text)
                        .lineLimit(1)
                    Text(verbatim: subtitleText)
                        .font(MobileType.monoMicro)
                        .foregroundStyle(MobilePalette.secondary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.85)
                }

                Spacer(minLength: 8)

                if ecosystemStore.healthyRelayCount > 0 {
                    Text("\(ecosystemStore.healthyRelayCount) 区")
                        .font(MobileType.monoMicro)
                        .monospacedDigit()
                        .foregroundStyle(MobilePalette.pulse)
                }

                Image(systemName: "chevron.right")
                    .font(MobileType.captionStrong)
                    .foregroundStyle(MobilePalette.muted)
            }
            .frame(maxWidth: .infinity, minHeight: MobileMetrics.minTapSize, alignment: .leading)
            .padding(14)
            .serverCard()
        }
        .buttonStyle(BentoCardPressStyle())
    }
}
