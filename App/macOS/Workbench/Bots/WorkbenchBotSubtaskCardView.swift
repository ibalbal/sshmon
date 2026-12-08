import AppKit
import SSHMonCore
import SwiftUI

/// Compact synced child CLI / tool execution card inside `WorkbenchBotConversationView`.
/// Displays `[主·This Mac · claude]` or `[子终端·prod-api · codex]`, optional `手动终端同步` badge,
/// status icon, command, exit code, collapsible redacted output excerpt, and `[查看 CLI]` / `[分屏]` buttons.
struct WorkbenchBotSubtaskCardView: View {
    let message: WorkbenchBotMessage
    let nodeName: String
    let isPrimaryNode: Bool
    let canSplit: Bool
    let onViewTerminal: () -> Void
    let onSplitTerminal: () -> Void

    @State private var excerptExpanded = false
    @State private var copiedRecently = false

    private var sourceTag: String {
        let prefix = isPrimaryNode ? "主·\(nodeName)" : "子终端·\(nodeName)"
        if let eng = message.engine, !eng.isEmpty, eng != "auto" {
            return "\(prefix) · \(eng)"
        }
        return "\(prefix) · shell"
    }

    private var borderTint: Color {
        switch message.status {
        case .failed: return MonitorColor.coral.opacity(0.45)
        case .running: return MonitorColor.mint.opacity(0.42)
        case .paused: return MonitorColor.copper.opacity(0.42)
        default: return SettingsPalette.cardBorder
        }
    }

    var body: some View {
        let excerpt = message.outputExcerpt?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let isLongExcerpt = excerpt.count > 180 || excerpt.filter({ $0 == "\n" }).count >= 3

        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                statusGlyph

                Text(verbatim: sourceTag)
                    .font(.system(size: 10, weight: .semibold, design: .monospaced))
                    .foregroundStyle(isPrimaryNode ? MonitorColor.secondary : MonitorColor.blue)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1.5)
                    .background(
                        (isPrimaryNode ? SettingsPalette.subtleFill : MonitorColor.blue.opacity(0.12)),
                        in: RoundedRectangle(cornerRadius: 4, style: .continuous)
                    )
                    .layoutPriority(0.8)

                if message.isManualTerminalSync {
                    Text("手动终端同步")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(AirTTYPalette.Signal.tier2Teal)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1.5)
                        .background(AirTTYPalette.Signal.tier2Teal.opacity(0.13), in: Capsule())
                }

                Text(verbatim: message.title ?? message.toolName ?? "子任务执行")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(MonitorColor.text)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .layoutPriority(0.5)

                if let code = message.exitCode {
                    Text(verbatim: "exit \(code)")
                        .font(.system(size: 10, weight: .medium, design: .monospaced))
                        .foregroundStyle(code == 0 ? MonitorColor.mint : MonitorColor.coral)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background((code == 0 ? MonitorColor.mint : MonitorColor.coral).opacity(0.12), in: RoundedRectangle(cornerRadius: 4))
                }

                Spacer(minLength: 4)

                actionChip("查看 CLI", icon: "terminal", action: onViewTerminal)
                if canSplit {
                    actionChip("分屏", icon: "rectangle.split.2x1", action: onSplitTerminal)
                }
            }

            if let cmd = message.command, !cmd.isEmpty {
                Text(verbatim: "$ \(cmd)")
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(MonitorColor.secondary)
                    .lineLimit(2)
                    .textSelection(.enabled)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(SettingsPalette.field, in: RoundedRectangle(cornerRadius: 5, style: .continuous))
            }

            if !excerpt.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    Text(verbatim: excerpt)
                        .font(.system(size: 10.5, design: .monospaced))
                        .lineSpacing(2)
                        .foregroundStyle(MonitorColor.text)
                        .lineLimit(excerptExpanded ? nil : 3)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    HStack(spacing: 8) {
                        if isLongExcerpt {
                            Button(excerptExpanded ? "收起输出" : "展开完整摘要") {
                                excerptExpanded.toggle()
                            }
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundStyle(MonitorColor.mint)
                            .buttonStyle(.plain)
                            .frame(minHeight: 20)
                        }
                        Spacer()
                        Button {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(excerpt, forType: .string)
                            copiedRecently = true
                            Task { @MainActor in
                                try? await Task.sleep(for: .seconds(1.2))
                                copiedRecently = false
                            }
                        } label: {
                            Image(systemName: copiedRecently ? "checkmark" : "doc.on.doc")
                                .font(.system(size: 10, weight: .medium))
                                .foregroundStyle(copiedRecently ? MonitorColor.mint : AirTTYPalette.Ink.tertiary)
                                .frame(width: 20, height: 20)
                        }
                        .buttonStyle(.plain)
                        .help("复制输出摘要")
                    }
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 6)
                .background(SettingsPalette.subtleFill, in: RoundedRectangle(cornerRadius: 5, style: .continuous))
            }
        }
        .padding(10)
        .modifier(WorkbenchSolidCard(cornerRadius: 8, borderColor: borderTint))
        .padding(.leading, 34)
    }

    @ViewBuilder
    private var statusGlyph: some View {
        switch message.status {
        case .running:
            ProgressView().controlSize(.mini).frame(width: 12, height: 12)
        case .completed:
            Image(systemName: "checkmark.circle.fill").font(.system(size: 11.5)).foregroundStyle(MonitorColor.mint)
        case .failed:
            Image(systemName: "xmark.circle.fill").font(.system(size: 11.5)).foregroundStyle(MonitorColor.coral)
        case .paused:
            Image(systemName: "pause.circle.fill").font(.system(size: 11.5)).foregroundStyle(MonitorColor.copper)
        case .pending:
            Image(systemName: "circle.dotted").font(.system(size: 11.5)).foregroundStyle(AirTTYPalette.Ink.tertiary)
        }
    }

    private func actionChip(_ title: String, icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 3) {
                Image(systemName: icon).font(.system(size: 10, weight: .medium))
                Text(verbatim: title)
                    .font(.system(size: 10.5, weight: .medium))
                    .lineLimit(1)
            }
            .fixedSize(horizontal: true, vertical: false)
            .foregroundStyle(MonitorColor.secondary)
            .padding(.horizontal, 6)
            .frame(height: 22)
            .background(SettingsPalette.subtleFill, in: RoundedRectangle(cornerRadius: 5, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .strokeBorder(SettingsPalette.cardBorder, lineWidth: 0.6)
            }
        }
        .buttonStyle(.plain)
    }
}
