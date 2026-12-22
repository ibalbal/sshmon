import SSHMonCore
import SwiftUI

/// Reusable badge displaying the active collaborative share mode (`只读围观` / `协作审批` / `已撤销`).
/// Always pairs an SF Symbol with high-contrast text (WCAG AA, never color-only).
struct MobileShareCollabPill: View {
    let mode: ShareCollabMode
    var isRevoked: Bool = false
    var onTap: (() -> Void)?

    private var meta: (icon: String, label: LocalizedStringKey, tint: Color, a11yValue: String) {
        if isRevoked {
            return (
                "xmark.shield.fill",
                "已撤销",
                MobilePalette.coral,
                String(localized: "共享已撤销或过期，终端输入与审批已锁定")
            )
        }
        switch mode {
        case .readonlySpectate:
            return (
                "eye.fill",
                "只读围观",
                MobilePalette.amber,
                String(localized: "只读围观模式，已禁用终端输入与审批操作")
            )
        case .collabApprove:
            return (
                "checkmark.shield.fill",
                "协作审批",
                MobilePalette.cyan,
                String(localized: "协作审批模式，禁止终端输入，高危操作仅限所有者")
            )
        }
    }

    var body: some View {
        let m = meta
        let pill = Label(m.label, systemImage: m.icon)
            .font(MobileType.monoMicro)
            .foregroundStyle(m.tint)
            .padding(.horizontal, 8)
            .padding(.vertical, 3.5)
            .background(m.tint.opacity(0.08), in: Capsule())
            .overlay {
                Capsule().strokeBorder(m.tint.opacity(0.28), lineWidth: 0.65)
            }

        if let onTap {
            Button(action: onTap) {
                pill
                    .frame(minHeight: MobileMetrics.minTapSize)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("共享协作模式")
            .accessibilityValue(m.a11yValue)
        } else {
            pill
                .accessibilityElement(children: .combine)
                .accessibilityValue(m.a11yValue)
        }
    }
}

/// Inline lock strip shown above a shared terminal session, programming against `MobileTerminalSessionDriving`.
struct MobileShareReadOnlyLockBanner<Session: MobileTerminalSessionDriving>: View {
    @Environment(MobileAppModel.self) private var model
    @Environment(MobileEcosystemStore.self) private var ecosystemStore

    let session: Session

    var body: some View {
        if let shareId = session.shareCollabID, !shareId.isEmpty {
            let isRevoked = ecosystemStore.revokedShareIDs.contains(shareId)
            let policy = ecosystemStore.sharePoliciesByID[shareId] ?? session.shareCollabPolicy
            let mode = policy?.mode ?? .readonlySpectate
            HStack(spacing: 8) {
                MobileShareCollabPill(mode: mode, isRevoked: isRevoked) {
                    model.openShareCollabSheet(shareId: shareId, title: session.title, isOwner: false)
                }

                Text(
                    isRevoked
                        ? "共享已撤销 · 已断开输入与审批权限"
                        : (mode == .readonlySpectate
                            ? "已锁定终端输入与审批"
                            : "已锁定终端输入 · 高危操作仅限所有者")
                )
                .font(MobileType.caption)
                .foregroundStyle(MobilePalette.secondary)
                .lineLimit(1)
                .minimumScaleFactor(0.85)

                Spacer(minLength: 4)
            }
            .padding(.horizontal, 12)
            .frame(minHeight: MobileMetrics.minTapSize)
            .background(MobilePalette.surface)
            .overlay(alignment: .bottom) {
                Rectangle().fill(MobilePalette.line).frame(height: 0.5)
            }
        }
    }
}
