import SSHMonCore
import SwiftUI

/// Single tab pill inside `TerminalTopStrip`, strictly programming against `MobileTerminalSessionDriving`.
struct TerminalSessionTabItem<Session: MobileTerminalSessionDriving>: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.locale) private var locale

    let session: Session
    let isSelected: Bool
    let presentation: TerminalSessionHeaderPresentation
    let onSelect: () -> Void
    let onRename: () -> Void
    let onCopyAddress: () -> Void
    let onOpenInRightSplit: (() -> Void)?
    let onDetach: (() -> Void)?
    let onClose: () -> Void
    let onForget: () -> Void

    private var statusSymbol: (name: String, tint: Color) {
        if session.state.isHistoryOnly {
            return ("clock.arrow.circlepath", MobilePalette.secondary)
        }
        if session.isAwaitingDeferredAttach {
            return ("archivebox", MobilePalette.secondary)
        }
        if session.state.activity == .waitingApproval {
            return ("hand.raised.fill", MobilePalette.amber)
        }
        switch session.state.link {
        case .attached:
            return (session.state.canWrite ? "circle.fill" : "eye.fill",
                    session.state.canWrite ? MobilePalette.pulse : MobilePalette.secondary)
        case .connecting, .reconnecting, .daemonRestarting:
            return ("arrow.triangle.2.circlepath", MobilePalette.amber)
        case .restored:
            return ("archivebox", MobilePalette.secondary)
        case .ended(let exitCode, let error):
            let isConfirmedExit = exitCode != nil && error == nil
            return (isConfirmedExit ? "checkmark.circle" : "wifi.slash",
                    isConfirmedExit ? MobilePalette.secondary : MobilePalette.coral)
        }
    }

    var body: some View {
        let indicator = statusSymbol
        let routeSummary = session.state.isHistoryOnly ? nil : session.routeSource.summary(languageCode: locale.identifier)

        Button(action: onSelect) {
            HStack(spacing: 6) {
                Image(systemName: indicator.name)
                    .font(indicator.name == "circle.fill" ? .system(size: 7) : MobileType.micro)
                    .foregroundStyle(indicator.tint)
                    .accessibilityHidden(true)

                Text(verbatim: session.title)
                    .font(isSelected ? MobileType.footnoteStrong : MobileType.footnoteMedium)
                    .foregroundStyle(isSelected ? MobilePalette.text : MobilePalette.secondary)
                    .lineLimit(1)

                if session.state.activity == .waitingApproval {
                    Text("待审批")
                        .font(MobileType.monoMicro)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1.5)
                        .background(MobilePalette.amber.opacity(0.20), in: Capsule())
                        .foregroundStyle(MobilePalette.amber)
                } else if isSelected, horizontalSizeClass == .regular, let routeSummary {
                    Text(verbatim: routeSummary)
                        .font(MobileType.caption)
                        .monospacedDigit()
                        .foregroundStyle(MobilePalette.secondary)
                }
            }
            .padding(.horizontal, 12)
            .frame(height: 34)
            .background {
                if isSelected {
                    Capsule()
                        .fill(colorScheme == .dark ? Color.white.opacity(0.14) : Color.black.opacity(0.08))
                        .overlay(
                            Capsule().strokeBorder(
                                colorScheme == .dark ? Color.white.opacity(0.14) : Color.black.opacity(0.06),
                                lineWidth: 0.5
                            )
                        )
                }
            }
            .frame(minHeight: MobileMetrics.minTapSize)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .accessibilityValue(Text(verbatim: routeSummary ?? ""))
        .contextMenu {
            if session.directoryActions.contains(.rename) {
                Button(action: onRename) {
                    Label("重命名", systemImage: "pencil")
                }
            }
            Button(action: onCopyAddress) {
                Label("复制主机地址", systemImage: "doc.on.doc")
            }
            if let onOpenInRightSplit {
                Button(action: onOpenInRightSplit) {
                    Label("置于右侧分屏", systemImage: "rectangle.split.2x1")
                }
            }
            if let onDetach {
                Button(action: onDetach) {
                    Label("分离（保留后台运行）", systemImage: "rectangle.portrait.and.arrow.right")
                }
            }
            Divider()
            Button(role: presentation.requiresCloseConfirmation ? .destructive : nil, action: onClose) {
                Label(presentation.closeMenuTitle, systemImage: "xmark.circle")
            }
            if presentation.canForget {
                Button(role: .destructive, action: onForget) {
                    Label(presentation.forgetMenuTitle, systemImage: "trash")
                }
            }
        }
    }
}
