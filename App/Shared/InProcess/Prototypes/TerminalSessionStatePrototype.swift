import SSHMonCore
import SwiftUI

enum TerminalSessionStatePlatformStyle: Sendable {
    case macOS
    case iPhone
    case iPadSplit
}

struct TerminalSessionStatePrototype: View {
    let scene: TerminalSessionStateScene
    var platformStyle: TerminalSessionStatePlatformStyle = Self.defaultPlatformStyle
    var rendersDetailContent: Bool = false
    var startsAtEnd: Bool = false

    private enum DestructiveAlert: Equatable {
        case closeActive
        case forgetAndTerminate
    }

    @State private var activeTabID: String = "prod-db-2"
    @State private var primaryFixture: TerminalSessionStateFixture = .primaryTerminal
    @State private var ipadPrimaryFixture: TerminalSessionStateFixture = .ipadPrimaryPane
    @State private var ipadSecondaryFixture: TerminalSessionStateFixture = .ipadSecondaryPane
    @State private var controlDemo: TerminalSessionStateControlKind = .observerReadOnly(controllerDevice: "Mac Studio")
    @State private var restoredConfirmed: Bool = false
    @State private var reconnectedDemo: Bool = false
    @State private var archiveRetried: Bool = false
    @State private var removalResolved: Bool = false
    @State private var lastFeedback: String? = nil
    @State private var detailCheckpoint: TerminalSessionStateCheckpointKind?
    @State private var activeDestructiveAlert: DestructiveAlert? = nil
    @State private var showsForgetDialog = false

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.locale) private var locale

    private var copy: TerminalSessionStateCopy { .init(locale: locale) }

    static var defaultPlatformStyle: TerminalSessionStatePlatformStyle {
        #if os(macOS)
        .macOS
        #else
        UIDevice.current.userInterfaceIdiom == .pad ? .iPadSplit : .iPhone
        #endif
    }

    var body: some View {
        Group {
            switch scene {
            case .states:
                page {
                    TerminalSessionStateMatrixView(
                        controlDemo: $controlDemo,
                        restoredConfirmed: $restoredConfirmed,
                        reconnectedDemo: $reconnectedDemo,
                        archiveRetried: $archiveRetried,
                        openCheckpointDetail: { detailCheckpoint = $0 }
                    )
                }
            case .terminal:
                terminalScene
            case .lifecycle:
                page {
                    TerminalSessionStateLifecycleShowcaseView(
                        platformStyle: platformStyle,
                        removalResolved: $removalResolved,
                        lastFeedback: $lastFeedback
                    )
                }
            case .details:
                detailsScene
            }
        }
        .foregroundStyle(.primary)
        .background(TerminalSessionStatePalette.windowFill(colorScheme))
        .alert(
            activeDestructiveAlert == .forgetAndTerminate
                ? copy.forgetTerminateConfirmTitle(for: primaryFixture.sessionName)
                : copy.text("关闭「\(primaryFixture.sessionName)」并结束进程？", "Close “\(primaryFixture.sessionName)” and End Process?"),
            isPresented: Binding(get: { activeDestructiveAlert != nil }, set: { if !$0 { activeDestructiveAlert = nil } })
        ) {
            Button(copy.cancel, role: .cancel) {}
            Button(
                activeDestructiveAlert == .forgetAndTerminate ? copy.endAndDeleteAction : copy.closeTabAndEndAction,
                role: .destructive
            ) {
                primaryFixture.notice = activeDestructiveAlert == .forgetAndTerminate
                    ? .removalFailed(hostExitConfirmed: true)
                    : .closeDenied(reason: copy.text("仅控制方可结束此进程。", "Only the controller can end this process."))
            }
        } message: {
            Text(verbatim: activeDestructiveAlert == .forgetAndTerminate
                ? copy.forgetTerminateConfirmMessage
                : copy.text(
                    "正在运行的进程将被结束且无法恢复。若需保留进程在后台运行，请改用「分离」。",
                    "The running process will be ended and cannot be resumed. Use Detach to keep it running."
                ))
        }
        .confirmationDialog(
            copy.forgetDialogTitle(for: primaryFixture.sessionName),
            isPresented: $showsForgetDialog,
            titleVisibility: .visible
        ) {
            ForEach(TerminalSessionStateForgetChoice.allCases, id: \.self) { choice in
                Button(copy.title(for: choice, leadsToSecondaryConfirmation: true), role: .destructive) {
                    if choice.terminatesProcess {
                        activeDestructiveAlert = .forgetAndTerminate
                    } else {
                        primaryFixture.notice = .removalFailed(hostExitConfirmed: false)
                    }
                }
            }
            Button(copy.cancel, role: .cancel) {}
        } message: {
            Text(verbatim: copy.forgetActiveMessage)
        }
    }

    @ViewBuilder
    private var terminalScene: some View {
        switch platformStyle {
        case .macOS: macTerminalWindow
        case .iPhone: iphoneTerminalPage
        case .iPadSplit: ipadSplitWorkspace
        }
    }

    private var macTerminalWindow: some View {
        VStack(alignment: .leading, spacing: 0) {
            macTabBar
            Divider()
            TerminalSessionStatePaneView(
                fixture: activeMacFixture,
                compactPane: false,
                isFocused: true,
                reconnectAction: { primaryFixture.link = .attached(route: TerminalSessionStateFixture.directRoute) },
                requestControlAction: cyclePrimaryControl,
                checkpointDetailAction: { detailCheckpoint = activeMacFixture.checkpoint },
                noticePrimaryAction: { handleNoticePrimaryAction(for: &primaryFixture) },
                noticeDismissAction: { primaryFixture.notice = nil },
                readOnlyInputAttemptAction: { primaryFixture.notice = .readOnlyInputHint },
                menuAction: { handleMenuCommand($0, fixture: activeMacFixture) }
            )
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .popover(isPresented: Binding(get: { detailCheckpoint != nil }, set: { if !$0 { detailCheckpoint = nil } })) {
            if let status = detailCheckpoint {
                TerminalSessionStateCheckpointDetailView(
                    sessionName: activeMacFixture.sessionName,
                    status: status,
                    retryAction: {
                        primaryFixture.checkpoint = .saved(lastSavedTime: "14:35", usedLabel: "1.4 MB / 64 MB")
                        detailCheckpoint = nil
                    },
                    closeAction: { detailCheckpoint = nil }
                )
            }
        }
    }

    private var activeMacFixture: TerminalSessionStateFixture {
        activeTabID == "build-worker" ? .macBackgroundRestoring : primaryFixture
    }

    private var macTabBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(TerminalSessionStateFixture.macTabs) { tab in
                    macTabButton(tab, isSelected: tab.id == activeTabID)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
        }
        .background(TerminalSessionStatePalette.windowFill(colorScheme))
    }

    private func macTabButton(_ tab: TerminalSessionStateTabFixture, isSelected: Bool) -> some View {
        Button { activeTabID = tab.id } label: {
            HStack(spacing: 6) {
                if tab.hasArchiveWarning {
                    Image(systemName: "exclamationmark.triangle")
                        .foregroundStyle(TerminalSessionStatePalette.warningIcon(colorScheme))
                        .accessibilityHidden(true)
                } else if tab.isBackgroundStandby {
                    Image(systemName: "archivebox")
                        .foregroundStyle(TerminalSessionStatePalette.subtleText(colorScheme))
                        .accessibilityHidden(true)
                }
                VStack(alignment: .leading, spacing: 1) {
                    Text(verbatim: tab.name).airttyConnectionPromptFont(.caption, weight: .semibold)
                    Text(verbatim: tab.subtitle)
                        .airttyConnectionPromptFont(.caption2)
                        .foregroundStyle(TerminalSessionStatePalette.subtleText(colorScheme))
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .frame(minHeight: TerminalSessionStateMetrics.target)
            .background(isSelected ? TerminalSessionStatePalette.panelFill(colorScheme) : .clear, in: RoundedRectangle(cornerRadius: 8))
            .overlay {
                RoundedRectangle(cornerRadius: 8)
                    .strokeBorder(Color.primary.opacity(isSelected ? (contrast == .increased ? 0.55 : 0.24) : 0.10), lineWidth: 1)
            }
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(verbatim: "\(tab.name)，\(tab.subtitle)"))
    }

    private var iphoneTerminalPage: some View {
        TerminalSessionStatePaneView(
            fixture: primaryFixture,
            compactPane: true,
            backAction: { lastFeedback = copy.text("返回终端列表", "Back to Terminals") },
            isFocused: false,
            reconnectAction: { primaryFixture.link = .attached(route: TerminalSessionStateFixture.directRoute) },
            requestControlAction: cyclePrimaryControl,
            checkpointDetailAction: { detailCheckpoint = primaryFixture.checkpoint },
            noticePrimaryAction: { handleNoticePrimaryAction(for: &primaryFixture) },
            noticeDismissAction: { primaryFixture.notice = nil },
            readOnlyInputAttemptAction: { primaryFixture.notice = .readOnlyInputHint },
            menuAction: { handleMenuCommand($0, fixture: primaryFixture) }
        )
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private var ipadSplitWorkspace: some View {
        VStack(alignment: .leading, spacing: 0) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 12) {
                    ipadTopBarTitle
                    Spacer(minLength: 8)
                    ipadShortcutHint
                }
                VStack(alignment: .leading, spacing: 4) {
                    ipadTopBarTitle
                    ipadShortcutHint
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 6)
            .background(TerminalSessionStatePalette.windowFill(colorScheme))
            Divider()
            HStack(spacing: 0) {
                TerminalSessionStatePaneView(
                    fixture: ipadPrimaryFixture,
                    compactPane: true,
                    isFocused: true,
                    reconnectAction: {},
                    requestControlAction: { ipadPrimaryFixture.control = .requestingControl(controllerDevice: "Mac Studio") },
                    checkpointDetailAction: { detailCheckpoint = ipadPrimaryFixture.checkpoint },
                    noticePrimaryAction: { handleNoticePrimaryAction(for: &ipadPrimaryFixture) },
                    noticeDismissAction: { ipadPrimaryFixture.notice = nil },
                    readOnlyInputAttemptAction: { ipadPrimaryFixture.notice = .readOnlyInputHint },
                    menuAction: { handleMenuCommand($0, fixture: ipadPrimaryFixture) }
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                Rectangle()
                    .fill(Color.primary.opacity(contrast == .increased ? 0.55 : 0.22))
                    .frame(width: 1)
                TerminalSessionStatePaneView(
                    fixture: ipadSecondaryFixture,
                    compactPane: true,
                    isFocused: false,
                    reconnectAction: { ipadSecondaryFixture.link = .connecting },
                    requestControlAction: {},
                    checkpointDetailAction: { detailCheckpoint = ipadSecondaryFixture.checkpoint },
                    noticePrimaryAction: {},
                    noticeDismissAction: {},
                    readOnlyInputAttemptAction: {},
                    menuAction: { handleMenuCommand($0, fixture: ipadSecondaryFixture) }
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private var ipadTopBarTitle: some View {
        Label {
            Text(verbatim: copy.text("iPad 分屏 · 2 个独立终端窗格", "iPad Split · 2 Independent Terminal Panes"))
                .airttyConnectionPromptFont(.subheadline, weight: .semibold)
                .fixedSize(horizontal: false, vertical: true)
        } icon: {
            Image(systemName: "rectangle.split.2x1")
                .accessibilityHidden(true)
        }
    }

    private var ipadShortcutHint: some View {
        Text(verbatim: "⌘W \(copy.text("关闭并结束焦点窗格（先确认）", "Close & End Focused Pane (Confirm)"))")
            .airttyConnectionPromptFont(.caption, design: .monospaced)
            .foregroundStyle(TerminalSessionStatePalette.subtleText(colorScheme))
            .fixedSize(horizontal: false, vertical: true)
    }

    private var detailsScene: some View {
        TerminalSessionStateCheckpointDetailView(
            sessionName: "prod-db 2",
            status: .failedCapacity(lastSavedTime: "14:32", usedLabel: "64 MB / 64 MB"),
            showPolicyComparison: true,
            retryAction: { archiveRetried = true },
            closeAction: {}
        )
        .background(TerminalSessionStatePalette.windowFill(colorScheme))
    }

    private func handleNoticePrimaryAction(for fixture: inout TerminalSessionStateFixture) {
        switch fixture.notice {
        case .readOnlyInputHint:
            fixture.control = .requestingControl(controllerDevice: "Mac Studio")
            fixture.notice = nil
        default:
            detailCheckpoint = fixture.checkpoint
        }
    }

    private func cyclePrimaryControl() {
        switch primaryFixture.control {
        case .observerReadOnly: primaryFixture.control = .requestingControl(controllerDevice: "Mac Studio")
        case .requestingControl: primaryFixture.control = .controlDenied(reason: copy.text("Mac Studio 仍持有", "Held by Mac Studio"))
        case .controlDenied: primaryFixture.control = .controlGranted
        default: primaryFixture.control = .observerReadOnly(controllerDevice: "Mac Studio")
        }
    }

    private func handleMenuCommand(_ command: TerminalSessionStateMenuCommand, fixture: TerminalSessionStateFixture) {
        switch command {
        case .closeTab:
            if fixture.requiresCloseConfirmation { activeDestructiveAlert = .closeActive }
            else { lastFeedback = copy.closeTabEndedMenu }
        case .detachSession:
            lastFeedback = copy.detachSession
        case .forgetSession:
            showsForgetDialog = true
        }
    }

    private func page<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                Text(verbatim: scene.title(locale: locale))
                    .airttyConnectionPromptFont(.title2, weight: .semibold)
                    .accessibilityAddTraits(.isHeader)
                content()
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 16)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .defaultScrollAnchor(startsAtEnd ? .bottom : .top)
    }

    static func validateFixtures() throws {
        try TerminalSessionStateFixture.validateFixtures()
    }
}
