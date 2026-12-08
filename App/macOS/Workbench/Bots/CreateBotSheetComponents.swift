import SSHMonCore
import SwiftUI

/// Extracted selectable cards for `CreateBotSheet` so both SwiftUI views remain well under 350 lines.
struct CreateBotNodeCard: View {
    let node: WorkbenchNodeItem
    let isSelected: Bool
    let detectedCLIs: [DetectedAgentCLI]
    let isProbing: Bool
    let onSelect: () -> Void

    private var installedCount: Int { detectedCLIs.filter(\.isInstalled).count }

    private var badgeText: String {
        if isProbing { return "探测中…" }
        if !detectedCLIs.isEmpty { return "\(installedCount) 个 CLI" }
        return node.isOnline ? node.tier.badgeLabel : "离线"
    }

    var body: some View {
        Button(action: onSelect) {
            HStack(spacing: 8) {
                Circle()
                    .fill(node.isOnline ? MonitorColor.mint : AirTTYPalette.Ink.tertiary.opacity(0.6))
                    .frame(width: 7, height: 7)
                VStack(alignment: .leading, spacing: 1.5) {
                    Text(verbatim: node.name)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(MonitorColor.text)
                        .lineLimit(1)
                    Text(verbatim: node.subtitle.isEmpty ? node.tier.badgeLabel : node.subtitle)
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(AirTTYPalette.Ink.tertiary)
                        .lineLimit(1)
                }
                Text(verbatim: badgeText)
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(installedCount > 0 ? MonitorColor.mint : MonitorColor.secondary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(
                        (installedCount > 0 ? MonitorColor.mint : MonitorColor.secondary).opacity(0.12),
                        in: Capsule()
                    )
            }
            .padding(.horizontal, 10)
            .frame(minHeight: 40)
            .background(isSelected ? MonitorColor.mint.opacity(0.13) : SettingsPalette.card, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(isSelected ? MonitorColor.mint.opacity(0.62) : SettingsPalette.cardBorder, lineWidth: isSelected ? 1.15 : 0.75)
            }
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

struct CreateBotEngineChip: View {
    let engine: String
    let isSelected: Bool
    let info: DetectedAgentCLI?
    let hasProbed: Bool
    let isProbing: Bool
    let autoResolvedName: String
    let onSelect: () -> Void

    private var isInstalled: Bool { engine == "auto" ? true : (info?.isInstalled ?? false) }

    private var title: String {
        engine == "agy" ? "Antigravity (agy)" : WorkbenchBot.engineDisplayName(engine)
    }

    private var detail: String {
        if engine == "auto" { return "优先 \(autoResolvedName)" }
        if let info, info.isInstalled { return info.version ?? "已安装" }
        if isProbing { return "探测中…" }
        return hasProbed ? "未检测到" : "待检测"
    }

    var body: some View {
        Button(action: onSelect) {
            HStack(spacing: 6) {
                if engine == "auto" {
                    Image(systemName: "sparkles")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(isSelected ? MonitorColor.mint : MonitorColor.secondary)
                } else {
                    Circle()
                        .fill(isInstalled ? MonitorColor.mint : AirTTYPalette.Ink.tertiary.opacity(0.45))
                        .frame(width: 6.5, height: 6.5)
                }
                VStack(alignment: .leading, spacing: 1) {
                    Text(verbatim: title)
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle((engine == "auto" || isInstalled || !hasProbed) ? MonitorColor.text : MonitorColor.secondary)
                        .lineLimit(1)
                    Text(verbatim: detail)
                        .font(.system(size: 10, design: engine == "auto" ? .default : .monospaced))
                        .foregroundStyle(isInstalled && engine != "auto" ? MonitorColor.mint : AirTTYPalette.Ink.tertiary)
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 9)
            .frame(height: 36)
            .background(isSelected ? MonitorColor.mint.opacity(0.13) : SettingsPalette.card, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .strokeBorder(isSelected ? MonitorColor.mint.opacity(0.62) : SettingsPalette.cardBorder, lineWidth: isSelected ? 1.15 : 0.75)
            }
            .opacity((engine == "auto" || isInstalled || !hasProbed || isSelected) ? 1.0 : 0.72)
        }
        .buttonStyle(.plain)
    }
}
