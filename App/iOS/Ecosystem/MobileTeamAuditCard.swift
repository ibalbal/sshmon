import SSHMonCore
import SwiftUI

/// Tamper-evident SHA-256 hash-chained team audit timeline card with action filters,
/// pagination (`加载更多`), and one-click dual server + local `AuditChainLocalVerifier` verification.
struct MobileTeamAuditCard: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Namespace private var actionFilterNS

    let entries: [TeamAuditEntry]
    let nextBeforeSeq: Int64
    let selectedAction: String
    let verification: AuditDualVerificationState
    let isLoading: Bool
    let isLoadingMore: Bool
    let onSelectAction: (String) -> Void
    let onVerifyChain: () async -> Bool?
    let onLoadMore: () -> Void

    @State private var verifySuccessTrigger = 0
    @State private var verifyErrorTrigger = 0

    private static let actionFilters: [(value: String, label: LocalizedStringKey)] = [
        ("", "全部"),
        ("team.created", "创建团队"),
        ("member.added", "新增成员"),
        ("member.role_changed", "角色变更"),
        ("member.removed", "移除成员"),
        ("share.collab_updated", "共享策略"),
        ("connector.secret_updated", "连接器"),
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Label("防篡改审计链", systemImage: "link.badge.plus")
                    .font(MobileType.subheadlineStrong)
                    .foregroundStyle(MobilePalette.text)
                Spacer(minLength: 4)
                verificationStatusPill
            }

            Button {
                Task {
                    guard let ok = await onVerifyChain() else { return }
                    if ok {
                        verifySuccessTrigger += 1
                    } else {
                        verifyErrorTrigger += 1
                    }
                }
            } label: {
                HStack(spacing: 8) {
                    if case .verifying = verification {
                        ProgressView().tint(MobilePalette.ctaForeground)
                    } else {
                        Image(systemName: "checkmark.seal.fill")
                    }
                    Text("双校验 SHA-256 哈希链")
                        .font(MobileType.footnoteBold)
                }
                .frame(maxWidth: .infinity, minHeight: MobileMetrics.minTapSize)
                .background(MobilePalette.ctaFill, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .foregroundStyle(MobilePalette.ctaForeground)
            }
            .buttonStyle(PressableButtonStyle())
            .disabled(verification == .verifying)

            if case .broken(let seq, let detail) = verification {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "exclamationmark.octagon.fill")
                        .foregroundStyle(MobilePalette.coral)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("链断裂 #\(seq)")
                            .font(MobileType.footnoteBold)
                            .monospacedDigit()
                            .foregroundStyle(MobilePalette.coral)
                        Text(verbatim: detail)
                            .font(MobileType.caption)
                            .foregroundStyle(MobilePalette.secondary)
                    }
                    Spacer(minLength: 0)
                }
                .padding(10)
                .background(MobilePalette.coral.opacity(0.11), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            } else if case .verified(_, let headSeq, let headHash, let localFullChain) = verification, !headHash.isEmpty {
                HStack(spacing: 6) {
                    Image(systemName: localFullChain ? "lock.shield.fill" : "shield.lefthalf.filled")
                        .font(MobileType.caption)
                        .foregroundStyle(localFullChain ? MobilePalette.pulse : MobilePalette.amber)
                    Text(localFullChain ? "服务端与本地全链一致" : "服务端已全链校验（本地为近期分页）")
                        .font(MobileType.caption)
                        .foregroundStyle(MobilePalette.secondary)
                    Spacer(minLength: 4)
                    Text(verbatim: "#\(headSeq) · \(headHash.prefix(10))…")
                        .font(MobileType.monoMicro)
                        .monospacedDigit()
                        .foregroundStyle(MobilePalette.muted)
                }
            } else if case .unavailable(let detail) = verification {
                Text(verbatim: detail)
                    .font(MobileType.caption)
                    .foregroundStyle(MobilePalette.amber)
            }

            actionFilterStrip

            if isLoading && entries.isEmpty {
                ProgressView("正在加载审计记录…")
                    .frame(maxWidth: .infinity, minHeight: 88)
            } else if entries.isEmpty {
                Text("当前筛选条件下暂无审计记录。")
                    .font(MobileType.footnote)
                    .foregroundStyle(MobilePalette.secondary)
                    .frame(maxWidth: .infinity, alignment: .center)
                    .padding(.vertical, 20)
            } else {
                VStack(spacing: 0) {
                    ForEach(Array(entries.enumerated()), id: \.element.id) { idx, entry in
                        auditRow(entry)
                        if idx < entries.count - 1 {
                            Divider().overlay(MobilePalette.line)
                        }
                    }
                }
            }

            if nextBeforeSeq > 0 {
                Button(action: onLoadMore) {
                    HStack(spacing: 6) {
                        if isLoadingMore {
                            ProgressView().scaleEffect(0.85)
                        }
                        Text("加载更多")
                            .font(MobileType.footnoteStrong)
                    }
                    .frame(maxWidth: .infinity, minHeight: MobileMetrics.minTapSize)
                    .background(MobilePalette.elevated, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .foregroundStyle(MobilePalette.text)
                }
                .buttonStyle(PressableButtonStyle())
                .disabled(isLoadingMore)
            }
        }
        .padding(14)
        .serverCard(cornerRadius: 18)
        .sensoryFeedback(.selection, trigger: selectedAction)
        .sensoryFeedback(.success, trigger: verifySuccessTrigger)
        .sensoryFeedback(.error, trigger: verifyErrorTrigger)
    }

    @ViewBuilder
    private var verificationStatusPill: some View {
        switch verification {
        case .idle:
            Label("待校验", systemImage: "shield")
                .font(MobileType.monoMicro)
                .foregroundStyle(MobilePalette.secondary)
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(MobilePalette.elevated, in: Capsule())
        case .verifying:
            Label("校验中…", systemImage: "arrow.triangle.2.circlepath")
                .font(MobileType.monoMicro)
                .foregroundStyle(MobilePalette.accentText)
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(MobilePalette.accentSoft, in: Capsule())
        case .verified(let count, _, _, _):
            Label("已验证 \(count) 条", systemImage: "checkmark.circle.fill")
                .font(MobileType.monoMicro)
                .monospacedDigit()
                .foregroundStyle(MobilePalette.pulse)
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(MobilePalette.pulse.opacity(0.08), in: Capsule())
        case .broken(let seq, _):
            Label("链断裂 #\(seq)", systemImage: "xmark.octagon.fill")
                .font(MobileType.monoMicro)
                .monospacedDigit()
                .foregroundStyle(MobilePalette.coral)
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(MobilePalette.coral.opacity(0.08), in: Capsule())
        case .unavailable:
            Label("校验受限", systemImage: "exclamationmark.triangle.fill")
                .font(MobileType.monoMicro)
                .foregroundStyle(MobilePalette.amber)
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(MobilePalette.amber.opacity(0.08), in: Capsule())
        }
    }

    private var actionFilterStrip: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(Self.actionFilters, id: \.value) { item in
                    let isSelected = selectedAction == item.value
                    Button {
                        MobileMotion.withMotionAwareAnimation(MobileMotion.springSnappy, reduceMotion: reduceMotion) {
                            onSelectAction(item.value)
                        }
                    } label: {
                        Text(item.label)
                            .font(MobileType.captionStrong)
                            .padding(.horizontal, 10)
                            .frame(minHeight: 32)
                            .background {
                                if isSelected {
                                    if reduceMotion {
                                        Capsule().fill(MobilePalette.ctaFill)
                                    } else {
                                        Capsule()
                                            .fill(MobilePalette.ctaFill)
                                            .matchedGeometryEffect(id: "auditActionThumb", in: actionFilterNS)
                                    }
                                } else {
                                    Capsule().fill(MobilePalette.elevated)
                                }
                            }
                            .foregroundStyle(isSelected ? MobilePalette.ctaForeground : MobilePalette.text)
                            .frame(minWidth: MobileMetrics.minTapSize, minHeight: MobileMetrics.minTapSize)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(isSelected ? .isSelected : [])
                }
            }
        }
    }

    private func auditRow(_ entry: TeamAuditEntry) -> some View {
        let safeSummary = StructuredTranscriptSanitizer.sanitize(
            entry.summaryRedacted,
            preserveNewlines: false,
            maxBytes: 512
        )
        let actor = entry.actorUsername.isEmpty ? entry.actorUserId : entry.actorUsername
        let hashPreview = entry.entryHash.isEmpty ? "-" : "\(entry.entryHash.prefix(12))…"
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Text(verbatim: "#\(entry.seq)")
                    .font(MobileType.monoMicro)
                    .monospacedDigit()
                    .foregroundStyle(MobilePalette.accentText)
                Text(verbatim: entry.action)
                    .font(MobileType.monoMicro)
                    .foregroundStyle(MobilePalette.text)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1.5)
                    .background(MobilePalette.elevated, in: Capsule())
                    .lineLimit(1)
                Spacer(minLength: 4)
                if entry.createdAtUnixMs > 0 {
                    Text(verbatim: Self.formatTime(entry.createdAtUnixMs))
                        .font(MobileType.monoMicro)
                        .monospacedDigit()
                        .foregroundStyle(MobilePalette.muted)
                }
            }
            if !safeSummary.isEmpty {
                Text(verbatim: safeSummary)
                    .font(MobileType.footnote)
                    .foregroundStyle(MobilePalette.text)
                    .lineLimit(3)
            }
            HStack(spacing: 8) {
                if !actor.isEmpty {
                    Text(verbatim: "@\(actor)")
                        .font(MobileType.monoMicro)
                        .foregroundStyle(MobilePalette.secondary)
                }
                Spacer(minLength: 4)
                Text(verbatim: "sha256:\(hashPreview)")
                    .font(MobileType.monoMicro)
                    .monospacedDigit()
                    .foregroundStyle(MobilePalette.muted)
            }
        }
        .padding(.vertical, 10)
    }

    private static func formatTime(_ unixMs: Int64) -> String {
        timeFormatter.string(from: Date(timeIntervalSince1970: Double(unixMs) / 1000.0))
    }

    private static let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "MM-dd HH:mm"
        return f
    }()
}
