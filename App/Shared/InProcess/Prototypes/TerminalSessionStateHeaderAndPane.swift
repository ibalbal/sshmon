import SSHMonCore
import SwiftUI

enum TerminalSessionStateMenuCommand: Sendable {
    case closeTab
    case detachSession
    case forgetSession
}

struct TerminalSessionStateHeaderBar: View {
    let fixture: TerminalSessionStateFixture
    var compactPane: Bool = false
    var backAction: (() -> Void)? = nil
    let reconnectAction: () -> Void
    let requestControlAction: () -> Void
    let checkpointDetailAction: () -> Void
    let menuAction: (TerminalSessionStateMenuCommand) -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.locale) private var locale

    private var copy: TerminalSessionStateCopy { .init(locale: locale) }

    var body: some View {
        ViewThatFits(in: .horizontal) {
            singleLineRow(archiveMode: .full)
            singleLineRow(archiveMode: .iconOnly)
            compactTwoBarLayout
            accessibilityStackedLayout
        }
        .padding(.horizontal, compactPane ? 12 : 16)
        .padding(.vertical, 4)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(TerminalSessionStatePalette.panelFill(colorScheme))
        .overlay(alignment: .bottom) {
            Rectangle().fill(Color.primary.opacity(contrast == .increased ? 0.45 : 0.14)).frame(height: 1)
        }
    }

    private func singleLineRow(archiveMode: TerminalSessionStateCheckpointButton.DisplayMode) -> some View {
        HStack(alignment: .center, spacing: archiveMode == .full ? 10 : 6) {
            leadingIdentity(singleLine: true)
            routeBadgeView.fixedSize(horizontal: true, vertical: false)
            mergedStatusContent.lineLimit(1).fixedSize(horizontal: true, vertical: true)
            archiveControl(mode: archiveMode).fixedSize(horizontal: true, vertical: false)
            Spacer(minLength: 4)
            primaryActionContent.lineLimit(1).fixedSize(horizontal: true, vertical: true)
            overflowMenu
        }
    }

    private var compactTwoBarLayout: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(alignment: .center, spacing: 6) {
                leadingIdentity(singleLine: true)
                Spacer(minLength: 4)
                archiveControl(mode: .iconOnly).fixedSize(horizontal: true, vertical: false)
                overflowMenu
            }
            if hasStatusOrActionRow {
                HStack(alignment: .center, spacing: 8) {
                    routeBadgeView.fixedSize(horizontal: true, vertical: false)
                    mergedStatusContent.lineLimit(1).fixedSize(horizontal: true, vertical: true)
                    Spacer(minLength: 4)
                    primaryActionContent.lineLimit(1).fixedSize(horizontal: true, vertical: true)
                }
            }
        }
    }

    private var accessibilityStackedLayout: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .center, spacing: 8) {
                leadingIdentity(singleLine: false)
                Spacer(minLength: 4)
                archiveControl(mode: .iconOnly)
                overflowMenu
            }
            routeBadgeView
            mergedStatusContent
            primaryActionContent
        }
    }

    @ViewBuilder
    private func archiveControl(mode: TerminalSessionStateCheckpointButton.DisplayMode) -> some View {
        if mode == .full || fixture.checkpoint.hasWarning || fixture.checkpoint.isPolicyDisabled {
            TerminalSessionStateCheckpointButton(
                status: fixture.checkpoint,
                displayMode: mode,
                tapAction: checkpointDetailAction
            )
        }
    }

    private func leadingIdentity(singleLine: Bool) -> some View {
        HStack(spacing: 4) {
            if let backAction {
                Button(action: backAction) {
                    Image(systemName: "chevron.left")
                        .airttyConnectionPromptFont(.body, weight: .semibold)
                        .foregroundStyle(.primary)
                        .frame(minWidth: TerminalSessionStateMetrics.target, minHeight: TerminalSessionStateMetrics.target, alignment: .leading)
                        .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text(verbatim: copy.text("返回终端列表", "Back to Terminals")))
            }
            Text(verbatim: fixture.sessionName)
                .airttyConnectionPromptFont(compactPane ? .subheadline : .headline, weight: .semibold)
                .lineLimit(singleLine ? 1 : nil)
                .fixedSize(horizontal: singleLine, vertical: true)
                .accessibilityAddTraits(.isHeader)
        }
    }

    @ViewBuilder
    private var routeBadgeView: some View {
        switch fixture.link {
        case .connecting:
            RouteBadgeView(route: nil, state: .observing, detailContext: fixture.detailContext)
        case let .attached(route), let .restoredConfirmed(route):
            RouteBadgeView(route: route, state: .observing, detailContext: fixture.detailContext)
        case let .reconnecting(waitedSeconds, _, _):
            RouteBadgeView(
                route: nil,
                state: .reconnecting(waitedSeconds: waitedSeconds),
                detailContext: fixture.detailContext,
                reconnect: reconnectAction
            )
        case .disconnected:
            RouteBadgeView(route: nil, state: .disconnected, detailContext: fixture.detailContext)
        case .restoringForeground, .backgroundStandby, .historyEnded, .historyUnresumable:
            EmptyView()
        }
    }

    @ViewBuilder
    private var mergedStatusContent: some View {
        switch fixture.link {
        case .historyEnded:
            TerminalSessionStateStatusLabel(text: copy.historyEnded, symbol: "clock.arrow.circlepath")
        case .historyUnresumable:
            TerminalSessionStateStatusLabel(text: copy.historyUnresumable, symbol: "clock.arrow.circlepath")
        case let .restoringForeground(savedTime):
            TerminalSessionStateStatusLabel(
                text: "\(copy.lastScreen(savedTime)) · \(copy.reattaching)",
                symbol: "arrow.triangle.2.circlepath",
                showsProgress: true
            )
        case .backgroundStandby:
            TerminalSessionStateStatusLabel(text: copy.backgroundStandby, symbol: "archivebox")
        case .connecting:
            TerminalSessionStateStatusLabel(text: copy.connecting, symbol: "arrow.triangle.2.circlepath", showsProgress: true)
        case let .reconnecting(_, queuedBytes, queueFull):
            if queueFull {
                TerminalSessionStateStatusLabel(text: copy.text("输入队列已满", "Input Queue Full"), symbol: "keyboard")
            } else if queuedBytes > 0 {
                TerminalSessionStateStatusLabel(text: copy.text("输入已排队", "Input Queued"), symbol: "keyboard")
            }
        case .attached, .restoredConfirmed, .disconnected:
            controlStatusLabel
        }
    }

    @ViewBuilder
    private var controlStatusLabel: some View {
        switch fixture.control {
        case .controller:
            if case .restoredConfirmed = fixture.link {
                TerminalSessionStateStatusLabel(text: copy.sessionRestored, symbol: "checkmark.circle")
            }
        case let .observerReadOnly(device):
            TerminalSessionStateStatusLabel(text: copy.observerReadOnly, symbol: "eye")
                .accessibilityLabel(Text(verbatim: copy.text(
                    "旁观只读，控制方为 \(device)",
                    "Observing read-only, controlled by \(device)"
                )))
        case .observerSharedWritable:
            TerminalSessionStateStatusLabel(text: copy.observerShared, symbol: "eye")
        case .requestingControl:
            TerminalSessionStateStatusLabel(text: copy.requestingControl, symbol: "hourglass", showsProgress: true)
        case .controlGranted:
            TerminalSessionStateStatusLabel(text: copy.controlGranted, symbol: "checkmark.circle")
        case let .controlDenied(reason):
            TerminalSessionStateStatusLabel(
                text: copy.controlDenied(reason),
                symbol: "exclamationmark.circle",
                warning: true
            )
        }
    }

    @ViewBuilder
    private var primaryActionContent: some View {
        if fixture.link.isHistoryReadOnly {
            TerminalSessionStateActionButton(
                title: copy.reconnectNewShell,
                symbol: "arrow.clockwise",
                prominent: true,
                action: reconnectAction
            )
            .accessibilityHint(Text(verbatim: copy.text("开启新的 Shell 会话", "Starts a new shell session")))
        } else {
            switch fixture.control {
            case .observerReadOnly, .observerSharedWritable:
                TerminalSessionStateActionButton(title: copy.requestControl, symbol: "hand.raised", action: requestControlAction)
            case .controlDenied:
                TerminalSessionStateActionButton(title: copy.requestControlAgain, symbol: "hand.raised", action: requestControlAction)
            case .controller, .requestingControl, .controlGranted:
                EmptyView()
            }
        }
    }

    private var hasStatusOrActionRow: Bool {
        fixture.link.routeBadgeState != .hidden
            || fixture.link.isHistoryReadOnly
            || fixture.control != .controller
            || isTransientLinkStatus
    }

    private var isTransientLinkStatus: Bool {
        switch fixture.link {
        case .restoringForeground, .backgroundStandby, .restoredConfirmed: true
        default: false
        }
    }

    private var overflowMenu: some View {
        Menu {
            Button(action: checkpointDetailAction) {
                Label(
                    copy.archiveMenuSummary(for: fixture.checkpoint),
                    systemImage: fixture.checkpoint.hasWarning ? "exclamationmark.triangle" : "archivebox"
                )
            }
            Divider()
            if fixture.canDetach {
                Button {
                    menuAction(.detachSession)
                } label: {
                    Label(copy.detachSession, systemImage: "rectangle.portrait.and.arrow.right")
                }
            }
            Button(role: fixture.requiresCloseConfirmation ? .destructive : nil) {
                menuAction(.closeTab)
            } label: {
                Label(
                    fixture.requiresCloseConfirmation ? copy.closeTabActiveMenu : copy.closeTabEndedMenu,
                    systemImage: "xmark"
                )
            }
            Button(role: .destructive) {
                menuAction(.forgetSession)
            } label: {
                Label(copy.forgetSession, systemImage: "trash")
            }
        } label: {
            Image(systemName: "ellipsis.circle")
                .airttyConnectionPromptFont(.body, weight: .medium)
                .foregroundStyle(.primary)
                .frame(minWidth: TerminalSessionStateMetrics.target, minHeight: TerminalSessionStateMetrics.target)
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(verbatim: copy.text("会话操作菜单", "Session Actions")))
    }
}

struct TerminalSessionStatePaneView: View {
    let fixture: TerminalSessionStateFixture
    var compactPane: Bool = false
    var backAction: (() -> Void)? = nil
    var isFocused: Bool = true
    let reconnectAction: () -> Void
    let requestControlAction: () -> Void
    let checkpointDetailAction: () -> Void
    let noticePrimaryAction: () -> Void
    let noticeDismissAction: () -> Void
    let readOnlyInputAttemptAction: () -> Void
    let menuAction: (TerminalSessionStateMenuCommand) -> Void

    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.locale) private var locale

    private var copy: TerminalSessionStateCopy { .init(locale: locale) }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            TerminalSessionStateHeaderBar(
                fixture: fixture,
                compactPane: compactPane,
                backAction: backAction,
                reconnectAction: reconnectAction,
                requestControlAction: requestControlAction,
                checkpointDetailAction: checkpointDetailAction,
                menuAction: menuAction
            )
            if let notice = fixture.notice {
                TerminalSessionStateInlineNoticeStrip(
                    notice: notice,
                    primaryAction: noticePrimaryAction,
                    dismissAction: noticeDismissAction
                )
            }
            terminalCanvas
        }
        .overlay {
            if compactPane, isFocused {
                Rectangle()
                    .strokeBorder(Color.accentColor.opacity(contrast == .increased ? 0.9 : 0.45), lineWidth: 1.5)
                    .allowsHitTesting(false)
            }
        }
    }

    private var terminalCanvas: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 6) {
                ForEach(Array(fixture.terminalLines.enumerated()), id: \.offset) { index, line in
                    Text(verbatim: line)
                        .foregroundStyle(index == 0 ? TerminalSessionStatePalette.terminalPrompt : .white)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if !fixture.link.isHistoryReadOnly, !fixture.control.isReadOnly {
                    Rectangle()
                        .fill(.white)
                        .frame(width: 7, height: 14)
                        .padding(.top, 4)
                        .accessibilityHidden(true)
                }
            }
            .airttyConnectionPromptFont(.callout, design: .monospaced)
            .padding(compactPane ? 14 : 18)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(TerminalSessionStatePalette.terminalBackground)
        .contentShape(.rect)
        .onTapGesture {
            if !fixture.link.isHistoryReadOnly, fixture.control.isReadOnly {
                readOnlyInputAttemptAction()
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text(verbatim: copy.text("终端输出", "Terminal output")))
    }
}
