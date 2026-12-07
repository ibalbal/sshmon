import SwiftUI
import SSHMonCore

/// Single read-only structured transcript card (solid content layer, zero glass, defense-in-depth
/// `StructuredTranscriptSanitizer` rendering, collapsible tool call/result body, safe copy only).
struct StructuredTranscriptRowView: View {
    let entry: StructuredTranscriptEntry
    let nowMs: Int64
    let isCopied: Bool
    let onCopyRedacted: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isExpanded: Bool

    private var isCollapsibleTool: Bool {
        entry.kind == .toolCall || entry.kind == .toolResult
    }

    init(
        entry: StructuredTranscriptEntry,
        nowMs: Int64,
        isCopied: Bool,
        onCopyRedacted: @escaping () -> Void
    ) {
        self.entry = entry
        self.nowMs = nowMs
        self.isCopied = isCopied
        self.onCopyRedacted = onCopyRedacted
        _isExpanded = State(initialValue: entry.kind != .toolResult)
    }

    var body: some View {
        let safe = entry.sanitized()
        let tint = EcosystemPalette.transcriptTint(for: safe.kind)
        let titleText = safe.title.isEmpty ? EcosystemPalette.transcriptLabel(for: safe.kind) : safe.title

        HStack(spacing: 0) {
            RoundedRectangle(cornerRadius: 2, style: .continuous)
                .fill(tint.opacity(0.85))
                .frame(width: 2.5)
                .padding(.vertical, 6)

            VStack(alignment: .leading, spacing: 5) {
                topMetaRow(safe: safe, tint: tint)

                if isCollapsibleTool {
                    Button {
                        withAnimation(WorkbenchMotion.animation(.snappy, reduceMotion: reduceMotion)) {
                            isExpanded.toggle()
                        }
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: "chevron.right")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(SettingsPalette.tertiaryText)
                                .rotationEffect(.degrees(isExpanded ? 90 : 0))
                                .frame(width: 12, height: 12)
                            Text(verbatim: titleText)
                                .font(.system(size: 11.5, weight: .semibold))
                                .foregroundStyle(MonitorColor.text)
                                .lineLimit(2)
                                .multilineTextAlignment(.leading)
                            Spacer(minLength: 4)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityValue(Text(verbatim: isExpanded ? "已展开" : "已折叠"))
                } else {
                    Text(verbatim: titleText)
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(MonitorColor.text)
                        .fixedSize(horizontal: false, vertical: true)
                }

                if !safe.bodyRedacted.isEmpty && (!isCollapsibleTool || isExpanded) {
                    bodyBlock(text: safe.bodyRedacted, isMono: isCollapsibleTool || safe.kind == .error)
                        .transition(.opacity)
                }
            }
            .padding(.leading, 8)
            .padding(.trailing, 8)
            .padding(.vertical, 8)
        }
        .padding(.leading, 4)
        .modifier(WorkbenchSolidCard(
            cornerRadius: 10,
            borderColor: safe.kind == .error ? MonitorColor.coral.opacity(0.42) : SettingsPalette.cardBorder
        ))
    }

    private func topMetaRow(safe: StructuredTranscriptEntry, tint: Color) -> some View {
        HStack(spacing: 5) {
            EcosystemTagPill(
                text: EcosystemPalette.transcriptLabel(for: safe.kind),
                symbol: EcosystemPalette.transcriptSymbol(for: safe.kind),
                tint: tint
            )

            if let tool = safe.toolName, !tool.isEmpty {
                Text(verbatim: tool)
                    .font(.system(size: 10, weight: .medium, design: .monospaced))
                    .foregroundStyle(MonitorColor.secondary)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1.5)
                    .background(SettingsPalette.subtleFill, in: RoundedRectangle(cornerRadius: 4, style: .continuous))
                    .lineLimit(1)
            }

            if !safe.status.isEmpty {
                Text(verbatim: safe.status)
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(statusTint(safe.status))
                    .lineLimit(1)
            }

            Spacer(minLength: 4)

            Text(verbatim: "#\(safe.seq)")
                .font(.system(size: 10, weight: .medium, design: .monospaced))
                .monospacedDigit()
                .foregroundStyle(SettingsPalette.tertiaryText)

            Text(verbatim: EcosystemPalette.relativeTime(fromUnixMs: safe.occurredAtUnixMs, nowMs: nowMs))
                .font(.system(size: 10))
                .monospacedDigit()
                .foregroundStyle(SettingsPalette.tertiaryText)

            Button(action: onCopyRedacted) {
                Image(systemName: isCopied ? "checkmark" : "doc.on.doc")
                    .font(.system(size: 10))
                    .foregroundStyle(isCopied ? MonitorColor.mint : SettingsPalette.tertiaryText)
            }
            .buttonStyle(MonitorControlStyle(icon: true))
            .help(Text(verbatim: "复制此条脱敏文本（只读）"))
            .accessibilityLabel(Text(verbatim: "复制第 \(safe.seq) 条脱敏事件"))
        }
    }

    private func bodyBlock(text: String, isMono: Bool) -> some View {
        let innerRadius = WorkbenchMotion.concentricRadius(outer: 10, padding: 4, minimum: 6)
        return Text(verbatim: text)
            .font(isMono ? .system(size: 10.5, design: .monospaced) : .system(size: 11))
            .foregroundStyle(MonitorColor.secondary)
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
            .padding(7)
            .background(SettingsPalette.field, in: RoundedRectangle(cornerRadius: innerRadius, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: innerRadius, style: .continuous)
                    .strokeBorder(SettingsPalette.fieldBorder, lineWidth: 0.6)
            }
    }

    private func statusTint(_ status: String) -> Color {
        switch status.lowercased() {
        case "ok", "approved", "completed", "passed": return MonitorColor.mint
        case "running": return MonitorColor.blue
        case "warn", "pending": return MonitorColor.copper
        case "error", "failed", "denied": return MonitorColor.coral
        default: return SettingsPalette.tertiaryText
        }
    }
}
