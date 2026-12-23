import SwiftUI
import SSHMonCore

/// Tamper-evident team audit log viewer with action/actor filtering and one-click dual
/// local SHA-256 (`AuditChainLocalVerifier`) + server (`/audit/verify`) integrity check.
struct TeamAuditSectionView: View {
    @Bindable var store: EcosystemPanelState
    @State private var copiedHeadHash = false

    var body: some View {
        VStack(spacing: 0) {
            verificationCard
                .padding(.horizontal, 16)
                .padding(.top, 14)
                .padding(.bottom, 10)

            filterBar
                .padding(.horizontal, 16)
                .padding(.bottom, 10)

            SettingsPalette.divider.frame(height: 0.5)

            auditList
        }
        .onChange(of: store.selectedTeamId) { _, _ in
            copiedHeadHash = false
        }
    }

    private var verificationCard: some View {
        let status = store.dualAuditStatus
        let (pillText, pillIcon, pillTint, pillInk): (String, String, Color, Color) = switch status {
        case .unverified:
            ("待校验", "shield.lefthalf.filled", MonitorColor.secondary, MonitorColor.text)
        case let .verified(count, _):
            ("已验证 \(count) 条", "checkmark.seal.fill", MonitorColor.mint, SettingsPalette.onAccent)
        case let .localOnlyVerified(count, _):
            ("仅本地已验证 \(count) 条", "checkmark.shield", MonitorColor.copper, SettingsPalette.onCopper)
        case let .serverOnlyVerified(count, _):
            ("服务端已验证 \(count) 条", "checkmark.shield.fill", MonitorColor.blue, SettingsPalette.onBlue)
        case let .broken(seq, _):
            ("链断裂 #\(seq)", "xmark.octagon.fill", MonitorColor.coral, SettingsPalette.onCoral)
        }
        let headHash = store.localAuditVerification?.headHash.isEmpty == false
            ? (store.localAuditVerification?.headHash ?? "")
            : (store.serverAuditVerification?.headHash ?? "")

        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                HStack(spacing: 5) {
                    Image(systemName: pillIcon).font(.system(size: 11, weight: .semibold))
                    Text(verbatim: pillText).font(.system(size: 11, weight: .bold)).monospacedDigit()
                }
                .foregroundStyle(status == .unverified ? MonitorColor.text : pillInk)
                .padding(.horizontal, 10).padding(.vertical, 4)
                .background(status == .unverified ? SettingsPalette.subtleFill : pillTint, in: Capsule())

                Text(verbatim: "本地 + 服务端双校验 SHA-256 哈希链")
                    .font(.system(size: 11.5, weight: .semibold)).foregroundStyle(MonitorColor.text)

                Spacer(minLength: 6)

                Button {
                    Task { @MainActor in await store.verifyAuditChain() }
                } label: {
                    HStack(spacing: 5) {
                        if store.isVerifyingAudit { ProgressView().controlSize(.mini) }
                        else { Image(systemName: "checkmark.shield.fill").font(.system(size: 11)) }
                        Text(verbatim: "立即双校验").font(.system(size: 11, weight: .semibold))
                    }
                    .foregroundStyle(SettingsPalette.onAccent)
                }
                .buttonStyle(.borderedProminent).tint(MonitorColor.mint).controlSize(.small)
                .disabled(store.isVerifyingAudit || store.selectedTeamId == nil)
            }

            HStack(spacing: 10) {
                subCheckBadge("本地 SHA-256", result: store.localAuditVerification)
                subCheckBadge("服务端校验", result: store.serverAuditVerification)
                Spacer(minLength: 4)
                if !headHash.isEmpty {
                    HStack(spacing: 5) {
                        Text(verbatim: "HEAD \(EcosystemPalette.shortHash(headHash))")
                            .font(.system(size: 10, design: .monospaced)).monospacedDigit()
                            .foregroundStyle(MonitorColor.secondary)
                        Button {
                            EcosystemPalette.copyRedactedToPasteboard(headHash)
                            copiedHeadHash = true
                            Task { @MainActor in
                                try? await Task.sleep(for: .seconds(1.5))
                                copiedHeadHash = false
                            }
                        } label: {
                            Image(systemName: copiedHeadHash ? "checkmark" : "doc.on.doc")
                                .font(.system(size: 10))
                                .foregroundStyle(copiedHeadHash ? MonitorColor.mint : SettingsPalette.tertiaryText)
                        }
                        .buttonStyle(MonitorControlStyle(icon: true))
                        .help(Text(verbatim: "复制完整 HEAD SHA-256 哈希"))
                        .accessibilityLabel(Text(verbatim: "复制链头哈希"))
                    }
                }
            }

            if case let .broken(seq, detail) = status {
                Text(verbatim: "首次异常位置 #\(seq)：\(detail)")
                    .font(.system(size: 10.5, design: .monospaced)).monospacedDigit()
                    .foregroundStyle(MonitorColor.coral)
            }
        }
        .padding(11)
        .modifier(WorkbenchSolidCard(
            cornerRadius: 12,
            borderColor: status == .unverified ? SettingsPalette.cardBorder : pillTint.opacity(0.42)
        ))
    }

    private func subCheckBadge(_ label: String, result: AuditChainVerification?) -> some View {
        let tint: Color
        let text: String
        let icon: String
        if let result {
            tint = result.valid ? MonitorColor.mint : MonitorColor.coral
            text = result.valid ? "\(label): OK (\(result.checkedCount))" : "\(label): 断裂 #\(max(1, result.firstBrokenSeq))"
            icon = result.valid ? "checkmark.circle.fill" : "exclamationmark.triangle.fill"
        } else {
            tint = SettingsPalette.tertiaryText
            text = "\(label): 未执行"
            icon = "circle.dotted"
        }
        return EcosystemTagPill(text: text, symbol: icon, tint: tint, monospaced: true)
    }

    private var filterBar: some View {
        HStack(spacing: 8) {
            HStack(spacing: 5) {
                Image(systemName: "line.3.horizontal.decrease").font(.system(size: 10.5)).foregroundStyle(SettingsPalette.tertiaryText)
                TextField("按 action 筛选（如 member.added）", text: $store.auditActionFilter)
                    .textFieldStyle(.plain).font(.system(size: 11, design: .monospaced))
            }
            .padding(.horizontal, 8).padding(.vertical, 5)
            .background(SettingsPalette.field, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
            .overlay { RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(SettingsPalette.fieldBorder, lineWidth: 0.7) }

            if !store.availableAuditActions.isEmpty {
                Menu {
                    Button("全部动作") { store.auditActionFilter = "" }
                    Divider()
                    ForEach(store.availableAuditActions, id: \.self) { action in
                        Button(action) { store.auditActionFilter = action }
                    }
                } label: {
                    Image(systemName: "chevron.down.circle").font(.system(size: 11)).foregroundStyle(MonitorColor.secondary)
                }
                .menuStyle(.borderlessButton).fixedSize()
                .help(Text(verbatim: "快速选择 action 筛选"))
            }

            HStack(spacing: 5) {
                Image(systemName: "person").font(.system(size: 10.5)).foregroundStyle(SettingsPalette.tertiaryText)
                TextField("按操作人筛选（@user / id）", text: $store.auditActorFilter)
                    .textFieldStyle(.plain).font(.system(size: 11, design: .monospaced))
            }
            .padding(.horizontal, 8).padding(.vertical, 5)
            .frame(maxWidth: 210)
            .background(SettingsPalette.field, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
            .overlay { RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(SettingsPalette.fieldBorder, lineWidth: 0.7) }

            Button {
                Task { @MainActor in await store.reloadAuditEntries() }
            } label: {
                if store.isLoadingAudit { ProgressView().controlSize(.mini) }
                else { Text(verbatim: "查询").font(.system(size: 11, weight: .medium)) }
            }
            .buttonStyle(.bordered).controlSize(.small)
            .disabled(store.isLoadingAudit || store.selectedTeamId == nil)
        }
    }

    private var auditList: some View {
        let rows = store.filteredAuditEntries
        return ScrollView {
            if rows.isEmpty {
                Text(verbatim: store.auditEntries.isEmpty ? "暂无审计日志记录。" : "当前筛选条件无匹配日志。")
                    .font(.system(size: 11.5)).foregroundStyle(MonitorColor.secondary)
                    .frame(maxWidth: .infinity).padding(32)
            } else {
                LazyVStack(alignment: .leading, spacing: 6) {
                    ForEach(rows) { entry in
                        auditRow(entry)
                    }
                }
                .padding(16)
            }
        }
    }

    private func auditRow(_ entry: TeamAuditEntry) -> some View {
        let safeSummary = StructuredTranscriptSanitizer.sanitize(entry.summaryRedacted, preserveNewlines: false, maxBytes: 512)
        let brokenSeq: Int64? = if case let .broken(seq, _) = store.dualAuditStatus { seq } else { nil }
        let isBrokenRow = brokenSeq == entry.seq
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Text(verbatim: "#\(entry.seq)")
                    .font(.system(size: 10.5, weight: .bold, design: .monospaced)).monospacedDigit()
                    .foregroundStyle(isBrokenRow ? MonitorColor.coral : MonitorColor.mint)
                EcosystemTagPill(text: entry.action, tint: isBrokenRow ? MonitorColor.coral : MonitorColor.blue, monospaced: true)
                Text(verbatim: "@\(entry.actorUsername.isEmpty ? entry.actorUserId : entry.actorUsername)")
                    .font(.system(size: 10.5, weight: .medium, design: .monospaced)).foregroundStyle(MonitorColor.text)
                if !entry.targetType.isEmpty {
                    Text(verbatim: "\(entry.targetType):\(entry.targetId)")
                        .font(.system(size: 10, design: .monospaced)).foregroundStyle(SettingsPalette.tertiaryText)
                        .lineLimit(1).truncationMode(.middle)
                }
                Spacer(minLength: 4)
                Text(verbatim: EcosystemPalette.relativeTime(fromUnixMs: entry.createdAtUnixMs, nowMs: store.data.nowMs()))
                    .font(.system(size: 10)).monospacedDigit().foregroundStyle(SettingsPalette.tertiaryText)
            }
            if !safeSummary.isEmpty {
                Text(verbatim: safeSummary)
                    .font(.system(size: 11)).foregroundStyle(MonitorColor.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Text(verbatim: "\(EcosystemPalette.shortHash(entry.prevHash)) → \(EcosystemPalette.shortHash(entry.entryHash))")
                .font(.system(size: 10, design: .monospaced)).monospacedDigit()
                .foregroundStyle(SettingsPalette.tertiaryText)
        }
        .padding(.horizontal, 11).padding(.vertical, 8)
        .modifier(WorkbenchSolidCard(
            cornerRadius: 9,
            borderColor: isBrokenRow ? MonitorColor.coral.opacity(0.6) : SettingsPalette.cardBorder
        ))
    }
}
