import SwiftUI
import SSHMonCore

/// Isolated `@Observable` slot rendering an actionable `"AI 待拍板 · 点击处理"` pill
/// in Monitor Dock, Floating Capsule, and Host Panels. Clicking focuses the exact
/// Workspace window, Floating Panel, tab, and split pane awaiting user confirmation.
struct AIApprovalActionBadge: View {
    var serverID: UUID?
    var fallbackFleetWide: Bool = false
    var compact: Bool = false
    var registry: TerminalApprovalRegistry = .shared

    private var resolvedEntry: TerminalApprovalRegistry.Entry? {
        if let serverID, let match = registry.firstEntry(for: serverID) {
            return match
        }
        if serverID == nil || fallbackFleetWide {
            return registry.firstEntry(for: nil)
        }
        return nil
    }

    var body: some View {
        if let entry = resolvedEntry {
            let pendingCount = (serverID != nil && !fallbackFleetWide)
                ? registry.count(for: serverID)
                : registry.count(for: nil)
            let labelText: String = {
                if compact {
                    return "AI 待拍板 · 点击处理"
                }
                return pendingCount > 1
                    ? "AI 待拍板 (\(pendingCount)) · 点击处理"
                    : "AI 待拍板 · 点击处理"
            }()
            let helpDetail = entry.topic.isEmpty
                ? "\(entry.serverTitle) · AI 终端等待授权确认，点击直接定位到对应窗口与分屏"
                : "\(entry.serverTitle) · 「\(entry.topic)」等待拍板确认，点击立即前往处理"

            Button {
                _ = registry.activate(for: entry.serverID)
            } label: {
                HStack(spacing: compact ? 3 : 4.5) {
                    Image(systemName: "hand.raised.fill")
                        .font(.system(size: compact ? 8 : 9, weight: .semibold))
                    Text(labelText)
                        .font(.system(size: compact ? 8.5 : 9.5, weight: .semibold))
                        .lineLimit(1)
                }
                .foregroundStyle(TerminalActivityPalette.warmAmber)
                .padding(.horizontal, compact ? 5.5 : 7.5)
                .padding(.vertical, compact ? 2 : 3.5)
                .background(
                    TerminalActivityPalette.warmAmber.opacity(0.16),
                    in: Capsule(style: .continuous)
                )
                .overlay {
                    Capsule(style: .continuous)
                        .strokeBorder(TerminalActivityPalette.warmAmber.opacity(0.42), lineWidth: 0.65)
                }
            }
            .buttonStyle(.plain)
            .fixedSize()
            .help(helpDetail)
            .accessibilityLabel("AI 待拍板 · 点击处理")
        }
    }
}
