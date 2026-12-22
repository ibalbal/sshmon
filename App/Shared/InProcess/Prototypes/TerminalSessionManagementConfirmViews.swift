import SSHMonCore
import SwiftUI

struct TerminalSessionManagementMacAlertCard: View {
    let spec: TerminalSessionManagementDialogSpec
    let onAction: (TerminalSessionManagementDialogSpec.ActionKind) -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast

    private var stackedButtons: [TerminalSessionManagementDialogSpec.Action] {
        let defaultActions = spec.actions.filter { $0.role == .defaultAction }
        let destructiveActions = spec.actions.filter { $0.role == .destructive }
        let cancelActions = spec.actions.filter { $0.role == .cancel }
        return defaultActions + destructiveActions + cancelActions
    }

    var body: some View {
        VStack(alignment: .center, spacing: 12) {
            Text(verbatim: spec.title)
                .airttyConnectionPromptFont(.headline, weight: .semibold)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityAddTraits(.isHeader)

            Text(verbatim: spec.message)
                .airttyConnectionPromptFont(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)

            if spec.actions.count >= 3 {
                VStack(spacing: 8) {
                    ForEach(stackedButtons) { action in
                        alertButton(action, fullWidth: true)
                    }
                }
                .padding(.top, 4)
            } else {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 10) {
                        ForEach(spec.actions) { action in
                            alertButton(action, fullWidth: true)
                        }
                    }
                    VStack(spacing: 8) {
                        ForEach(stackedButtons) { action in
                            alertButton(action, fullWidth: true)
                        }
                    }
                }
                .padding(.top, 4)
            }
        }
        .padding(18)
        .frame(maxWidth: 380)
        .background(TerminalSessionManagementStyle.surfaceBackground, in: RoundedRectangle(cornerRadius: 14))
        .overlay {
            RoundedRectangle(cornerRadius: 14)
                .strokeBorder(.primary.opacity(contrast == .increased ? 0.42 : 0.16), lineWidth: 1)
        }
        .shadow(color: .black.opacity(colorScheme == .dark ? 0.4 : 0.14), radius: 14, y: 6)
    }

    @ViewBuilder
    private func alertButton(_ action: TerminalSessionManagementDialogSpec.Action, fullWidth: Bool) -> some View {
        switch action.role {
        case .defaultAction:
            Button {
                onAction(action.kind)
            } label: {
                Text(verbatim: action.title)
                    .airttyConnectionPromptFont(.callout, weight: .semibold)
                    .foregroundStyle(.white)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 4)
                    .frame(maxWidth: fullWidth ? .infinity : nil, minHeight: TerminalSessionManagementStyle.minTarget)
            }
            .buttonStyle(.borderedProminent)
            .tint(TerminalSessionManagementStyle.actionFill)

        case .destructive:
            Button(role: .destructive) {
                onAction(action.kind)
            } label: {
                Text(verbatim: action.title)
                    .airttyConnectionPromptFont(.callout, weight: .semibold)
                    .foregroundStyle(TerminalSessionManagementStyle.destructiveForeground(colorScheme))
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 4)
                    .frame(maxWidth: fullWidth ? .infinity : nil, minHeight: TerminalSessionManagementStyle.minTarget)
            }
            .buttonStyle(.bordered)

        case .cancel:
            Button(role: .cancel) {
                onAction(action.kind)
            } label: {
                Text(verbatim: action.title)
                    .airttyConnectionPromptFont(.callout, weight: .medium)
                    .foregroundStyle(.primary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 4)
                    .frame(maxWidth: fullWidth ? .infinity : nil, minHeight: TerminalSessionManagementStyle.minTarget)
            }
            .buttonStyle(.bordered)
        }
    }
}

struct TerminalSessionManagementIOSActionSheetCard: View {
    let spec: TerminalSessionManagementDialogSpec
    let onAction: (TerminalSessionManagementDialogSpec.ActionKind) -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast

    private var sheetActions: [TerminalSessionManagementDialogSpec.Action] {
        let nonCancel = spec.actions.filter { $0.role != .cancel }
        let defaults = nonCancel.filter { $0.role == .defaultAction }
        let destructives = nonCancel.filter { $0.role == .destructive }
        return defaults + destructives
    }

    private var cancelAction: TerminalSessionManagementDialogSpec.Action? {
        spec.actions.first { $0.role == .cancel }
    }

    var body: some View {
        VStack(spacing: 8) {
            VStack(spacing: 0) {
                VStack(spacing: 4) {
                    Text(verbatim: spec.title)
                        .airttyConnectionPromptFont(.footnote, weight: .semibold)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                    Text(verbatim: spec.message)
                        .airttyConnectionPromptFont(.caption)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
                .frame(maxWidth: .infinity)

                ForEach(sheetActions) { action in
                    Divider()
                    Button(role: action.role == .destructive ? .destructive : nil) {
                        onAction(action.kind)
                    } label: {
                        Text(verbatim: action.title)
                            .airttyConnectionPromptFont(.body, weight: action.role == .defaultAction ? .semibold : .regular)
                            .foregroundStyle(
                                action.role == .destructive
                                    ? TerminalSessionManagementStyle.destructiveForeground(colorScheme)
                                    : TerminalSessionManagementStyle.actionForeground(colorScheme)
                            )
                            .multilineTextAlignment(.center)
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(.horizontal, 16)
                            .padding(.vertical, 10)
                            .frame(maxWidth: .infinity, minHeight: max(50, TerminalSessionManagementStyle.minTarget))
                            .contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                }
            }
            .background(TerminalSessionManagementStyle.surfaceBackground, in: RoundedRectangle(cornerRadius: 14))
            .overlay {
                RoundedRectangle(cornerRadius: 14)
                    .strokeBorder(.primary.opacity(contrast == .increased ? 0.42 : 0.14), lineWidth: 1)
            }

            if let cancelAction {
                Button(role: .cancel) {
                    onAction(cancelAction.kind)
                } label: {
                    Text(verbatim: cancelAction.title)
                        .airttyConnectionPromptFont(.body, weight: .semibold)
                        .foregroundStyle(TerminalSessionManagementStyle.actionForeground(colorScheme))
                        .padding(.horizontal, 16)
                        .frame(maxWidth: .infinity, minHeight: max(50, TerminalSessionManagementStyle.minTarget))
                        .background(TerminalSessionManagementStyle.surfaceBackground, in: RoundedRectangle(cornerRadius: 14))
                        .overlay {
                            RoundedRectangle(cornerRadius: 14)
                                .strokeBorder(.primary.opacity(contrast == .increased ? 0.42 : 0.14), lineWidth: 1)
                        }
                }
                .buttonStyle(.plain)
            }
        }
    }
}

struct TerminalSessionManagementConfirmAndRetryScene: View {
    enum PlatformPresentation { case macAlert, iosActionSheet }

    let presentation: PlatformPresentation
    @Bindable var store: TerminalSessionManagementStore

    private var forgetRunningSpec: TerminalSessionManagementDialogSpec {
        TerminalSessionManagementConfirmation.forgetRunning(
            itemID: UUID(uuidString: "00000000-0000-4000-8000-000000000101")!,
            name: "airtty-build"
        ).dialogSpec!
    }

    private var forgetHistorySpec: TerminalSessionManagementDialogSpec {
        TerminalSessionManagementConfirmation.forgetHistory(
            itemID: UUID(uuidString: "00000000-0000-4000-8000-000000000203")!,
            name: "nightly-migration"
        ).dialogSpec!
    }

    private var endSessionSpec: TerminalSessionManagementDialogSpec {
        TerminalSessionManagementConfirmation.endSession(
            itemID: UUID(uuidString: "00000000-0000-4000-8000-000000000102")!,
            name: "prod-db-tunnel",
            affectedSummary: "已连接的设备会断开。"
        ).dialogSpec!
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                switch presentation {
                case .macAlert:
                    macContent
                case .iosActionSheet:
                    iosContent
                }

                VStack(alignment: .leading, spacing: 8) {
                    Text(verbatim: "删除失败重试")
                        .airttyConnectionPromptFont(.subheadline, weight: .semibold)
                        .foregroundStyle(.secondary)
                        .accessibilityAddTraits(.isHeader)

                    let retryItem = TerminalSessionManagementFixtureBank.makeRemovalRetryItem()
                    TerminalSessionManagementListSurface {
                        TerminalSessionManagementManagedRow(
                            item: retryItem,
                            showHostName: true,
                            onPrimaryAction: {},
                            onReconnect: {},
                            onRename: {},
                            onTerminate: {},
                            onForget: {},
                            onRevokeShare: {},
                            onRetryRemoval: { store.lastActionBanner = "已删除历史画面" }
                        )
                    }
                }
            }
            .padding(20)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .background(TerminalSessionManagementStyle.windowBackground)
    }

    private var macContent: some View {
        VStack(alignment: .leading, spacing: 16) {
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .top, spacing: 18) {
                    alertBlock(label: "忘记活跃会话", spec: forgetRunningSpec)
                    alertBlock(label: "忘记已结束会话", spec: forgetHistorySpec)
                }
                VStack(alignment: .leading, spacing: 16) {
                    alertBlock(label: "忘记活跃会话", spec: forgetRunningSpec)
                    alertBlock(label: "忘记已结束会话", spec: forgetHistorySpec)
                }
            }

            alertBlock(label: "结束会话", spec: endSessionSpec)
        }
    }

    private func alertBlock(label: String, spec: TerminalSessionManagementDialogSpec) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(verbatim: label)
                .airttyConnectionPromptFont(.subheadline, weight: .semibold)
                .foregroundStyle(.secondary)
                .accessibilityAddTraits(.isHeader)
            TerminalSessionManagementMacAlertCard(spec: spec) { kind in
                store.lastActionBanner = feedback(for: kind)
            }
        }
    }

    private var iosContent: some View {
        VStack(alignment: .leading, spacing: 18) {
            VStack(alignment: .leading, spacing: 8) {
                Text(verbatim: "忘记活跃会话")
                    .airttyConnectionPromptFont(.subheadline, weight: .semibold)
                    .foregroundStyle(.secondary)
                    .accessibilityAddTraits(.isHeader)
                TerminalSessionManagementIOSActionSheetCard(spec: forgetRunningSpec) { kind in
                    store.lastActionBanner = feedback(for: kind)
                }
            }

            VStack(alignment: .leading, spacing: 8) {
                Text(verbatim: "忘记已结束会话")
                    .airttyConnectionPromptFont(.subheadline, weight: .semibold)
                    .foregroundStyle(.secondary)
                    .accessibilityAddTraits(.isHeader)
                TerminalSessionManagementIOSActionSheetCard(spec: forgetHistorySpec) { kind in
                    store.lastActionBanner = feedback(for: kind)
                }
            }
        }
    }

    private func feedback(for kind: TerminalSessionManagementDialogSpec.ActionKind) -> String {
        switch kind {
        case .cancel: "已取消"
        case .confirmEndSession: "已结束会话"
        case .confirmForgetHistoryOnly: "已删除历史画面"
        case .confirmForgetAndTerminate: "已结束进程并删除历史"
        case .confirmRevokeShare: "已撤销共享"
        }
    }
}
