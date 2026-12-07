import AppKit
import SwiftUI
import SSHMonCore

/// Shared semantic badges, WCAG AA colors, relative timestamp formatting, and safe redacted
/// clipboard helpers used across M5 Ecosystem views (zero fonts below 10pt, zero double glass).
enum EcosystemPalette {
    static func transportLabel(for kind: AgentTransportKind) -> String {
        switch kind {
        case .ptyHook: return "PTY + Hook"
        case .acp: return "ACP"
        case .codexAppServer: return "app-server"
        case .claudeStreamJSON: return "stream-json"
        case .unknown: return "Protocol v1"
        }
    }

    static func transportSymbol(for kind: AgentTransportKind) -> String {
        switch kind {
        case .ptyHook: return "terminal"
        case .acp: return "arrow.left.arrow.right.circle"
        case .codexAppServer: return "chevron.left.forwardslash.chevron.right"
        case .claudeStreamJSON: return "text.alignleft"
        case .unknown: return "waveform"
        }
    }

    static func transportTint(for kind: AgentTransportKind) -> Color {
        switch kind {
        case .ptyHook: return MonitorColor.secondary
        case .acp: return SettingsPalette.tierLocalIndigo
        case .codexAppServer: return SettingsPalette.tier2Teal
        case .claudeStreamJSON: return MonitorColor.blue
        case .unknown: return SettingsPalette.tertiaryText
        }
    }

    static func transcriptTint(for kind: StructuredTranscriptKind) -> Color {
        switch kind {
        case .turnStart, .turnStop: return SettingsPalette.tertiaryText
        case .thoughtSummary: return SettingsPalette.tierLocalIndigo
        case .assistantText: return MonitorColor.blue
        case .toolCall: return SettingsPalette.tier2Teal
        case .toolResult: return MonitorColor.mint
        case .approval: return MonitorColor.copper
        case .error: return MonitorColor.coral
        }
    }

    static func transcriptSymbol(for kind: StructuredTranscriptKind) -> String {
        switch kind {
        case .turnStart: return "play.circle"
        case .thoughtSummary: return "brain"
        case .assistantText: return "text.quote"
        case .toolCall: return "wrench.and.screwdriver"
        case .toolResult: return "checkmark.rectangle"
        case .approval: return "hand.raised.fill"
        case .turnStop: return "flag.checkered"
        case .error: return "exclamationmark.octagon.fill"
        }
    }

    static func transcriptLabel(for kind: StructuredTranscriptKind) -> String {
        switch kind {
        case .turnStart: return "回合开始"
        case .thoughtSummary: return "思考"
        case .assistantText: return "摘要"
        case .toolCall: return "工具调用"
        case .toolResult: return "工具结果"
        case .approval: return "审批"
        case .turnStop: return "回合结束"
        case .error: return "错误"
        }
    }

    static func roleTitle(for role: TeamRole) -> String {
        switch role {
        case .owner: return "Owner"
        case .admin: return "Admin"
        case .operator: return "Operator"
        case .approver: return "Approver"
        case .viewer: return "Viewer"
        }
    }

    static func roleSummary(for role: TeamRole) -> String {
        switch role {
        case .owner: return "全部团队管理与授权"
        case .admin: return "管理低阶成员/审计/连接器"
        case .operator: return "操作会话（不可审批门控）"
        case .approver: return "审批 Tier A/B 门控"
        case .viewer: return "只读查看团队与审计"
        }
    }

    static func roleTint(for role: TeamRole) -> Color {
        switch role {
        case .owner: return SettingsPalette.tierLocalIndigo
        case .admin: return MonitorColor.blue
        case .operator: return SettingsPalette.tier2Teal
        case .approver: return MonitorColor.copper
        case .viewer: return MonitorColor.secondary
        }
    }

    static func severityTint(for severity: SandboxGuardrailSeverity) -> Color {
        switch severity {
        case .info: return MonitorColor.blue
        case .warn: return MonitorColor.copper
        case .block: return MonitorColor.coral
        }
    }

    static func severitySymbol(for severity: SandboxGuardrailSeverity) -> String {
        switch severity {
        case .info: return "info.circle.fill"
        case .warn: return "exclamationmark.triangle.fill"
        case .block: return "xmark.octagon.fill"
        }
    }

    static func severityLabel(for severity: SandboxGuardrailSeverity) -> String {
        switch severity {
        case .info: return "信息"
        case .warn: return "提醒"
        case .block: return "已拦截"
        }
    }

    static func relativeTime(fromUnixMs unixMs: Int64, nowMs: Int64 = Int64(Date().timeIntervalSince1970 * 1000)) -> String {
        guard unixMs > 0 else { return "—" }
        let deltaSec = max(0, (nowMs - unixMs) / 1000)
        if deltaSec < 15 { return "刚刚" }
        if deltaSec < 60 { return "\(deltaSec)s 前" }
        let minutes = deltaSec / 60
        if minutes < 60 { return "\(minutes)m 前" }
        let hours = minutes / 60
        if hours < 24 { return "\(hours)h 前" }
        let days = hours / 24
        return "\(days)d 前"
    }

    static func shortHash(_ hash: String) -> String {
        guard hash.count > 14 else { return hash.isEmpty ? "—" : hash }
        return "\(hash.prefix(8))…\(hash.suffix(6))"
    }

    static let maxMultiEntryCopyBytes = 256 * 1_024

    /// Defense-in-depth clipboard copy for a single string: always sanitizes & redacts first.
    static func copyRedactedToPasteboard(_ raw: String) {
        let safe = StructuredTranscriptSanitizer.sanitize(raw, preserveNewlines: true)
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(safe, forType: .string)
    }

    /// Formats multi-entry transcript text by sanitizing each block independently (avoiding the
    /// single-entry 4 KiB truncation cap) and clamping the joined export safely to `maxTotalBytes`.
    static func formatRedactedBlocks(_ blocks: [String], maxTotalBytes: Int = maxMultiEntryCopyBytes) -> String {
        let cleaned = blocks
            .map { StructuredTranscriptSanitizer.sanitize($0, preserveNewlines: true) }
            .filter { !$0.isEmpty }
        let joined = cleaned.joined(separator: "\n\n")
        return StructuredTranscriptSanitizer.clampUTF8(joined, maxBytes: maxTotalBytes)
    }

    static func copyRedactedBlocksToPasteboard(_ blocks: [String], maxTotalBytes: Int = maxMultiEntryCopyBytes) {
        let payload = formatRedactedBlocks(blocks, maxTotalBytes: maxTotalBytes)
        guard !payload.isEmpty else { return }
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(payload, forType: .string)
    }
}

/// Applies `matchedGeometryEffect` strictly when `accessibilityReduceMotion == false`.
struct EcosystemMatchedGeometryModifier: ViewModifier {
    let id: String
    let namespace: Namespace.ID
    let reduceMotion: Bool

    @ViewBuilder
    func body(content: Content) -> some View {
        if reduceMotion {
            content
        } else {
            content.matchedGeometryEffect(id: id, in: namespace)
        }
    }
}

struct EcosystemStatusBanner: View {
    let icon: String
    let text: String
    let tint: Color
    var onDismiss: (() -> Void)? = nil

    var body: some View {
        HStack(spacing: 7) {
            Image(systemName: icon)
                .font(.system(size: 11, weight: .semibold))
            Text(verbatim: text)
                .font(.system(size: 11))
                .lineLimit(3)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 4)
            if let onDismiss {
                Button("忽略", action: onDismiss)
                    .buttonStyle(WorkbenchLinkButtonStyle(tint: MonitorColor.secondary))
                    .font(.system(size: 10.5, weight: .medium))
            }
        }
        .foregroundStyle(tint)
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(tint.opacity(0.10))
        .overlay(alignment: .bottom) {
            SettingsPalette.divider.frame(height: 0.5)
        }
    }
}

struct EcosystemTagPill: View {
    let text: String
    var symbol: String? = nil
    let tint: Color
    var monospaced: Bool = false

    var body: some View {
        HStack(spacing: 3.5) {
            if let symbol {
                Image(systemName: symbol)
                    .font(.system(size: 10, weight: .semibold))
            }
            Text(verbatim: text)
                .font(.system(size: 10, weight: .semibold, design: monospaced ? .monospaced : .default))
                .monospacedDigit()
                .lineLimit(1)
        }
        .foregroundStyle(tint)
        .padding(.horizontal, 6.5)
        .padding(.vertical, 2)
        .background(tint.opacity(0.13), in: Capsule())
    }
}
