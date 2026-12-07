import Foundation
import SSHMonCore
import SwiftUI

/// Native audit sheet opened from the `自动批: N` footer chip, showing recent canonical
/// approval records (rule ID, tool, redacted command preview, risk, source, and timestamp).
struct WorkbenchAuditSheet: View {
    enum Filter: String, CaseIterable, Identifiable {
        case all = "全部"
        case autoApproved = "自动放行"
        case approved = "人工允许"
        case denied = "已拒绝"
        case expired = "已超时"
        var id: String { rawValue }
    }

    let entries: [CanonicalApprovalEnvelope]
    let autoApprovedCount: Int
    let isConnected: Bool
    let isDemo: Bool
    let isLoading: Bool
    let errorMessage: String?
    let onRefresh: () -> Void
    let onClose: () -> Void

    @State private var filter: Filter = .all

    private static let timeFormatter: DateFormatter = {
        let f = DateFormatter(); f.dateFormat = "MM-dd HH:mm:ss"; return f
    }()

    private var filteredEntries: [CanonicalApprovalEnvelope] {
        switch filter {
        case .all: entries
        case .autoApproved: entries.filter { $0.status == .autoApproved }
        case .approved: entries.filter { $0.status == .approved }
        case .denied: entries.filter { $0.status == .denied }
        case .expired: entries.filter { $0.status == .expired }
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            SettingsPalette.divider.frame(height: 0.75)
            if let errorMessage, !errorMessage.isEmpty {
                statusBanner(icon: "exclamationmark.triangle", text: errorMessage, tint: MonitorColor.coral)
            } else if isDemo {
                statusBanner(icon: "sparkles", text: "演示模式未连接本地 airtty-netd Broker。", tint: MonitorColor.secondary)
            } else if !isConnected {
                statusBanner(icon: "bolt.slash", text: "本地 airtty-netd Broker 暂未连接，启动后台服务后自动同步。", tint: MonitorColor.copper)
            }
            if filteredEntries.isEmpty {
                emptyState
            } else {
                ScrollView {
                    LazyVStack(spacing: 8) { ForEach(filteredEntries) { auditRow($0) } }
                        .padding(14)
                }
            }
        }
        .frame(width: 640, height: 460)
        .background(SettingsPalette.canvas)
    }

    private var header: some View {
        HStack(spacing: 10) {
            Image(systemName: "checkmark.shield.fill")
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(MonitorColor.mint)
            VStack(alignment: .leading, spacing: 1) {
                Text("自动审批与决策审计")
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(MonitorColor.text)
                Text("累计静默放行 \(autoApprovedCount) 次 · Go PolicyEngine 权威裁决")
                    .font(.system(size: 10.5))
                    .foregroundStyle(MonitorColor.secondary)
            }
            Spacer()
            Picker("筛选", selection: $filter) {
                ForEach(Filter.allCases) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.menu).labelsHidden().frame(width: 102)

            Button(action: onRefresh) {
                if isLoading { ProgressView().controlSize(.small).frame(width: 18, height: 18) }
                else { Image(systemName: "arrow.clockwise").font(.system(size: 11.5)) }
            }
            .buttonStyle(.bordered).controlSize(.small)
            .disabled(isDemo || isLoading).help("刷新审计记录")

            Button("完成", action: onClose)
                .buttonStyle(.borderedProminent).tint(MonitorColor.mint)
                .controlSize(.small).keyboardShortcut(.cancelAction)
        }
        .padding(.horizontal, 14).padding(.vertical, 10)
        .background(SettingsPalette.headerBar)
    }

    private func statusBanner(icon: String, text: String, tint: Color) -> some View {
        HStack(spacing: 6) {
            Image(systemName: icon).font(.system(size: 11)).foregroundStyle(tint)
            Text(text).font(.system(size: 11)).foregroundStyle(MonitorColor.secondary)
            Spacer()
        }
        .padding(.horizontal, 14).padding(.vertical, 7)
        .background(tint.opacity(0.08))
    }

    private var emptyState: some View {
        VStack(spacing: 8) {
            Spacer()
            Image(systemName: "shield.lefthalf.filled")
                .font(.system(size: 28, weight: .light))
                .foregroundStyle(SettingsPalette.tertiaryText)
            Text(entries.isEmpty ? "暂无审批审计记录" : "当前筛选条件下无记录")
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(MonitorColor.text)
            Text("Tier A 自动放行与 Tier B / Tier C 人工或超时决策均会脱敏记录于此。")
                .font(.system(size: 11)).foregroundStyle(MonitorColor.secondary)
                .multilineTextAlignment(.center).frame(maxWidth: 380)
            Spacer()
        }
        .padding(24)
    }

    private func auditRow(_ entry: CanonicalApprovalEnvelope) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                pill(statusLabel(entry.status), tint: statusColor(entry.status))
                pill(entry.riskLevel.rawValue.uppercased(), tint: riskColor(entry.riskLevel))
                Text(entry.toolName)
                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                    .foregroundStyle(MonitorColor.text)
                Text(entry.agentKind.rawValue)
                    .font(.system(size: 10)).foregroundStyle(MonitorColor.secondary)
                if let rule = entry.policyRuleId, !rule.isEmpty {
                    Text(rule)
                        .font(.system(size: 9.5, design: .monospaced))
                        .foregroundStyle(MonitorColor.secondary)
                        .padding(.horizontal, 5).padding(.vertical, 1)
                        .background(SettingsPalette.subtleFill, in: RoundedRectangle(cornerRadius: 4))
                }
                Spacer(minLength: 4)
                Text(Self.timeFormatter.string(from: entry.createdAt))
                    .font(.system(size: 10, design: .monospaced)).monospacedDigit()
                    .foregroundStyle(SettingsPalette.tertiaryText)
            }
            if let cmd = entry.commandPreviewRedacted, !cmd.isEmpty {
                Text("$ \(cmd)")
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(MonitorColor.text)
                    .lineLimit(2).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 8).padding(.vertical, 4)
                    .background(SettingsPalette.field, in: RoundedRectangle(cornerRadius: 5))
            }
            HStack(spacing: 8) {
                Text("来源：\(entry.decisionSource?.rawValue ?? "unknown")")
                    .font(.system(size: 10)).foregroundStyle(MonitorColor.secondary)
                if let path = entry.targetPath, !path.isEmpty {
                    Text(path).font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(SettingsPalette.tertiaryText)
                        .lineLimit(1).truncationMode(.middle)
                }
                Spacer()
            }
        }
        .padding(10)
        .background(SettingsPalette.card, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(SettingsPalette.cardBorder, lineWidth: 0.75)
        }
    }

    private func pill(_ title: String, tint: Color) -> some View {
        Text(title)
            .font(.system(size: 9.5, weight: .semibold)).foregroundStyle(tint)
            .padding(.horizontal, 6).padding(.vertical, 1.5)
            .background(tint.opacity(0.14), in: Capsule())
    }

    private func statusLabel(_ status: CanonicalApprovalStatus) -> String {
        switch status {
        case .autoApproved: "自动放行"
        case .approved: "人工允许"
        case .denied: "已拒绝"
        case .expired: "超时拒绝"
        case .superseded: "已替代"
        case .pending: "待处理"
        }
    }

    private func statusColor(_ status: CanonicalApprovalStatus) -> Color {
        switch status {
        case .autoApproved: MonitorColor.mint
        case .approved: MonitorColor.blue
        case .denied: MonitorColor.coral
        case .expired: MonitorColor.copper
        case .superseded, .pending: MonitorColor.secondary
        }
    }

    private func riskColor(_ risk: CanonicalRiskLevel) -> Color {
        switch risk {
        case .low: MonitorColor.mint
        case .medium: MonitorColor.blue
        case .high: MonitorColor.copper
        case .critical: MonitorColor.coral
        }
    }
}
