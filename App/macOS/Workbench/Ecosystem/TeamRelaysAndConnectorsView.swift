import SwiftUI
import SSHMonCore

/// Multi-region relay recommendation matrix (`healthy DESC, weight DESC, rttMsHint ASC`)
/// and read-only bi-directional Slack / Linear triage connector status cards (zero raw secrets).
struct TeamRelaysAndConnectorsView: View {
    @Bindable var store: EcosystemPanelState

    private var sortedRelays: [RelayRegionInfo] {
        RelayRegionInfo.sortRecommended(store.relays)
    }

    private var maxRTT: Double {
        Double(max(200, sortedRelays.map(\.rttMsHint).max() ?? 200))
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                relaysSection
                connectorsSection
            }
            .padding(16)
        }
    }

    private var relaysSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(verbatim: "多区域加密中继推荐顺序 (healthy → weight → RTT)")
                    .font(.system(size: 11.5, weight: .semibold)).foregroundStyle(MonitorColor.text)
                Spacer()
                Text(verbatim: "\(sortedRelays.count) 个区域")
                    .font(.system(size: 10.5, design: .monospaced)).monospacedDigit()
                    .foregroundStyle(SettingsPalette.tertiaryText)
            }

            if sortedRelays.isEmpty {
                Text(verbatim: "暂无可用中继区域探测数据。")
                    .font(.system(size: 11)).foregroundStyle(MonitorColor.secondary)
                    .padding(18).frame(maxWidth: .infinity)
                    .modifier(WorkbenchSolidCard(cornerRadius: 11))
            } else {
                VStack(spacing: 7) {
                    ForEach(Array(sortedRelays.enumerated()), id: \.element.id) { index, relay in
                        relayRow(relay, rank: index + 1)
                    }
                }
            }
        }
    }

    private func relayRow(_ relay: RelayRegionInfo, rank: Int) -> some View {
        let rttTint: Color = if !relay.healthy || relay.rttMsHint > 140 {
            MonitorColor.coral
        } else if relay.rttMsHint >= 60 {
            MonitorColor.copper
        } else {
            MonitorColor.mint
        }
        let rawRatio = maxRTT > 0 ? Double(relay.rttMsHint) / maxRTT : 0.06
        let ratio = rawRatio.isFinite ? min(1.0, max(0.06, rawRatio)) : 0.06

        return HStack(spacing: 12) {
            Text(verbatim: "#\(rank)")
                .font(.system(size: 10.5, weight: .bold, design: .monospaced)).monospacedDigit()
                .foregroundStyle(rank == 1 && relay.healthy ? MonitorColor.mint : SettingsPalette.tertiaryText)
                .frame(width: 22, alignment: .leading)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(verbatim: relay.displayName.isEmpty ? relay.regionCode : relay.displayName)
                        .font(.system(size: 12, weight: .semibold)).foregroundStyle(MonitorColor.text)
                    Text(verbatim: relay.regionCode)
                        .font(.system(size: 10, design: .monospaced)).foregroundStyle(SettingsPalette.tertiaryText)
                    EcosystemTagPill(
                        text: relay.healthy ? "healthy" : "降级 / 异常",
                        symbol: relay.healthy ? "checkmark.circle.fill" : "exclamationmark.triangle.fill",
                        tint: relay.healthy ? MonitorColor.mint : MonitorColor.coral
                    )
                }
                if !relay.endpointUrl.isEmpty {
                    Text(verbatim: relay.endpointUrl)
                        .font(.system(size: 10, design: .monospaced)).foregroundStyle(SettingsPalette.tertiaryText)
                        .lineLimit(1).truncationMode(.middle)
                }
            }

            Spacer(minLength: 8)

            metricChip("会话", value: "\(relay.activeSessions)")
            metricChip("权重", value: "\(relay.weight)")

            VStack(alignment: .trailing, spacing: 3) {
                Text(verbatim: "\(relay.rttMsHint) ms")
                    .font(.system(size: 11, weight: .semibold, design: .monospaced)).monospacedDigit()
                    .foregroundStyle(rttTint)
                GeometryReader { proxy in
                    ZStack(alignment: .leading) {
                        Capsule().fill(SettingsPalette.subtleFill)
                        Capsule().fill(rttTint).frame(width: proxy.size.width * ratio)
                    }
                }
                .frame(width: 78, height: 5)
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 10)
        .modifier(WorkbenchSolidCard(
            cornerRadius: 11,
            borderColor: relay.healthy ? SettingsPalette.cardBorder : MonitorColor.coral.opacity(0.35)
        ))
    }

    private func metricChip(_ label: String, value: String) -> some View {
        VStack(alignment: .trailing, spacing: 1) {
            Text(verbatim: label).font(.system(size: 10)).foregroundStyle(SettingsPalette.tertiaryText)
            Text(verbatim: value)
                .font(.system(size: 11, weight: .semibold, design: .monospaced)).monospacedDigit()
                .foregroundStyle(MonitorColor.text)
        }
        .frame(minWidth: 42, alignment: .trailing)
    }

    private var connectorsSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Text(verbatim: "只读分诊 Webhook 连接器 (Slack / Linear)")
                    .font(.system(size: 11.5, weight: .semibold)).foregroundStyle(MonitorColor.text)
                Spacer()
                EcosystemTagPill(text: "永不绕过 Ed25519 Tier C 审批", symbol: "lock.shield.fill", tint: MonitorColor.copper)
            }

            HStack(spacing: 6) {
                Image(systemName: "info.circle.fill").font(.system(size: 11)).foregroundStyle(MonitorColor.blue)
                Text(verbatim: "连接器仅支持告警与工单只读分诊；签名密钥仅写入服务端加密存储，客户端永不回显或缓存明文密钥，且永不绕过 Ed25519 Tier C 审批。")
                    .font(.system(size: 10.5)).foregroundStyle(MonitorColor.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(9).frame(maxWidth: .infinity, alignment: .leading)
            .background(MonitorColor.blue.opacity(0.08), in: RoundedRectangle(cornerRadius: 9, style: .continuous))

            LazyVGrid(columns: [GridItem(.flexible(), spacing: 10), GridItem(.flexible(), spacing: 10)], spacing: 10) {
                ForEach(ConnectorProvider.allCases, id: \.rawValue) { provider in
                    let status = store.connectors.first { $0.provider == provider }
                        ?? ConnectorStatus(provider: provider, configured: false, teamId: store.selectedTeamId ?? "")
                    connectorCard(provider: provider, status: status)
                }
            }
        }
    }

    private func connectorCard(provider: ConnectorProvider, status: ConnectorStatus) -> some View {
        let title = provider == .slack ? "Slack" : "Linear"
        let symbol = provider == .slack ? "number.square.fill" : "square.stack.3d.up.fill"
        let desc = provider == .slack
            ? "接收脱敏只读分诊事件与斜杠查询（HMAC 验签 + 300s 防重放）"
            : "同步 Issue 只读上下文与排障摘要（严禁远程执行高危命令）"
        let tint = status.configured ? MonitorColor.mint : SettingsPalette.tertiaryText

        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 7) {
                Image(systemName: symbol).font(.system(size: 14)).foregroundStyle(status.configured ? MonitorColor.blue : MonitorColor.secondary)
                Text(verbatim: title).font(.system(size: 12.5, weight: .semibold)).foregroundStyle(MonitorColor.text)
                Spacer()
                EcosystemTagPill(
                    text: status.configured ? "已配置 · 只读" : "未配置",
                    symbol: status.configured ? "checkmark.circle.fill" : "circle.dotted",
                    tint: tint
                )
            }
            Text(verbatim: desc)
                .font(.system(size: 10.5)).foregroundStyle(MonitorColor.secondary)
                .fixedSize(horizontal: false, vertical: true)

            HStack {
                Text(verbatim: status.lastStatus.isEmpty ? "状态：等待首次 Webhook 事件" : "状态：\(status.lastStatus)")
                    .font(.system(size: 10, design: .monospaced)).foregroundStyle(SettingsPalette.tertiaryText)
                    .lineLimit(1)
                Spacer()
                if status.lastEventAtUnixMs > 0 {
                    Text(verbatim: EcosystemPalette.relativeTime(fromUnixMs: status.lastEventAtUnixMs, nowMs: store.data.nowMs()))
                        .font(.system(size: 10)).monospacedDigit().foregroundStyle(SettingsPalette.tertiaryText)
                }
            }

            HStack(spacing: 5) {
                Image(systemName: "key.slash").font(.system(size: 10)).foregroundStyle(SettingsPalette.tertiaryText)
                Text(verbatim: "密钥状态：\(status.configured ? "服务端密文托管（客户端零缓存）" : "未设置")")
                    .font(.system(size: 10)).foregroundStyle(SettingsPalette.tertiaryText)
            }
        }
        .padding(12).frame(maxWidth: .infinity, alignment: .topLeading)
        .modifier(WorkbenchSolidCard(cornerRadius: 12))
    }
}
