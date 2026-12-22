import SSHMonCore
import SwiftUI

enum TerminalSessionManagementScene: String, CaseIterable, Sendable {
    // macOS scenes
    case macLaunchRestore = "launch-restore"
    case macThisMacSessions = "this-mac-sessions"
    case macRemoteNodeSessions = "remote-node-sessions"
    case macConfirmAndRetry = "confirm-and-retry"
    case macEmpty = "empty"
    case macLoading = "loading"
    case macOffline = "offline"

    // iPhone scenes
    case phoneTerminalTab = "terminal-tab"
    case phoneHistoryReadOnly = "history-readonly"
    case phoneConfirmAndRetry = "phone-confirm-and-retry"
    case phoneEmpty = "phone-empty"
    case phoneLoading = "phone-loading"
    case phoneOffline = "phone-offline"

    // iPad scenes
    case ipadLaunchRestore = "ipad-launch-restore"
    case ipadMultiPaneWorkspace = "multipane-workspace"
    case ipadSplitControls = "split-controls"
    case ipadNarrowMultitasking = "narrow-multitasking"
    case ipadEmpty = "ipad-empty"
    case ipadLoading = "ipad-loading"
    case ipadOffline = "ipad-offline"

    static var macScenes: [Self] {
        [
            .macLaunchRestore,
            .macThisMacSessions,
            .macRemoteNodeSessions,
            .macConfirmAndRetry,
            .macEmpty,
            .macLoading,
            .macOffline,
        ]
    }

    static var iphoneScenes: [Self] {
        [
            .phoneTerminalTab,
            .phoneHistoryReadOnly,
            .phoneConfirmAndRetry,
            .phoneEmpty,
            .phoneLoading,
            .phoneOffline,
        ]
    }

    static var ipadScenes: [Self] {
        [
            .ipadLaunchRestore,
            .ipadMultiPaneWorkspace,
            .ipadSplitControls,
            .ipadNarrowMultitasking,
            .ipadEmpty,
            .ipadLoading,
            .ipadOffline,
        ]
    }

    var fileStem: String {
        switch self {
        case .macLaunchRestore: "macos-launch-restore"
        case .macThisMacSessions: "macos-this-mac-sessions"
        case .macRemoteNodeSessions: "macos-remote-node-sessions"
        case .macConfirmAndRetry: "macos-confirm-and-retry"
        case .macEmpty: "macos-empty"
        case .macLoading: "macos-loading"
        case .macOffline: "macos-offline"
        case .phoneTerminalTab: "iphone-terminal-tab"
        case .phoneHistoryReadOnly: "iphone-history-readonly"
        case .phoneConfirmAndRetry: "iphone-confirm-and-retry"
        case .phoneEmpty: "iphone-empty"
        case .phoneLoading: "iphone-loading"
        case .phoneOffline: "iphone-offline"
        case .ipadLaunchRestore: "ipad-launch-restore"
        case .ipadMultiPaneWorkspace: "ipad-multipane-workspace"
        case .ipadSplitControls: "ipad-split-controls"
        case .ipadNarrowMultitasking: "ipad-narrow-multitasking"
        case .ipadEmpty: "ipad-empty"
        case .ipadLoading: "ipad-loading"
        case .ipadOffline: "ipad-offline"
        }
    }
}

struct TerminalSessionManagementPrototype: View {
    let scene: TerminalSessionManagementScene
    @State private var store = TerminalSessionManagementStore()

    private var activeDialogBinding: Binding<Bool> {
        Binding(
            get: { store.activeConfirmation?.dialogSpec != nil },
            set: { if !$0 { store.activeConfirmation = nil } }
        )
    }

    private var activeRenameBinding: Binding<Bool> {
        Binding(
            get: {
                if case .rename = store.activeConfirmation { return true }
                return false
            },
            set: { if !$0 { store.activeConfirmation = nil } }
        )
    }

    var body: some View {
        sceneContent
            .foregroundStyle(.primary)
            .modifier(nativeConfirmationModifier)
            .alert(
                "重命名会话",
                isPresented: activeRenameBinding,
                presenting: store.activeConfirmation
            ) { confirmation in
                if case let .rename(itemID, _) = confirmation {
                    TextField("会话名称", text: $store.renameDraft)
                    Button("取消", role: .cancel) { store.activeConfirmation = nil }
                    Button("保存") { store.commitRename(itemID: itemID) }
                }
            }
            .overlay(alignment: .bottom) {
                if let notice = store.lastActionBanner {
                    Text(verbatim: notice)
                        .airttyConnectionPromptFont(.caption, weight: .semibold)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                        .background(.regularMaterial, in: Capsule())
                        .overlay { Capsule().strokeBorder(.primary.opacity(0.18), lineWidth: 1) }
                        .padding(.bottom, 12)
                        .accessibilityAddTraits(.isStaticText)
                }
            }
    }

    @ViewBuilder
    private var sceneContent: some View {
        switch scene {
        case .macLaunchRestore, .ipadLaunchRestore:
            TerminalSessionManagementMacLaunchRestoreView(store: store)
        case .macThisMacSessions:
            TerminalSessionManagementMacLocationView(location: .thisMac, loadState: .populated, store: store)
        case .macRemoteNodeSessions:
            TerminalSessionManagementMacLocationView(location: .remoteNode, loadState: .populated, store: store)
        case .macConfirmAndRetry:
            TerminalSessionManagementConfirmAndRetryScene(presentation: .macAlert, store: store)
        case .phoneConfirmAndRetry:
            TerminalSessionManagementConfirmAndRetryScene(presentation: .iosActionSheet, store: store)
        case .macEmpty:
            TerminalSessionManagementMacLocationView(location: .thisMac, loadState: .empty, store: store)
        case .ipadEmpty:
            TerminalSessionManagementMacLocationView(location: .remoteNode, loadState: .empty, store: store)
        case .macLoading, .ipadLoading:
            TerminalSessionManagementMacLocationView(location: .remoteNode, loadState: .loading, store: store)
        case .macOffline, .ipadOffline:
            TerminalSessionManagementMacLocationView(location: .remoteNode, loadState: .offline, store: store)
        case .phoneTerminalTab:
            TerminalSessionManagementPhoneTabView(loadState: .populated, store: store)
        case .phoneHistoryReadOnly:
            TerminalSessionManagementHistoryReadOnlyView(store: store)
        case .phoneEmpty:
            TerminalSessionManagementPhoneTabView(loadState: .empty, store: store)
        case .phoneLoading:
            TerminalSessionManagementPhoneTabView(loadState: .loading, store: store)
        case .phoneOffline:
            TerminalSessionManagementPhoneTabView(loadState: .offline, store: store)
        case .ipadMultiPaneWorkspace:
            TerminalSessionManagementIPadMultiPaneView(store: store)
        case .ipadSplitControls:
            TerminalSessionManagementIPadSplitControlsView(store: store)
        case .ipadNarrowMultitasking:
            TerminalSessionManagementIPadNarrowView(store: store)
        }
    }

    private var nativeConfirmationModifier: TerminalSessionManagementDialogPresentation {
        TerminalSessionManagementDialogPresentation(
            isPresented: activeDialogBinding,
            confirmation: store.activeConfirmation,
            onAction: { kind, confirmation in
                store.performDialogAction(kind, for: confirmation)
            }
        )
    }

    static func validateFixtures() throws {
        let bundle = TerminalSessionManagementFixtureBank.makeDefault()
        for item in bundle.localSessions + bundle.remoteSessions + bundle.mobileSessions {
            try item.route?.validate()
        }
        for tab in bundle.launchTabs {
            try tab.route?.validate()
            for pane in tab.panes {
                try pane.route?.validate()
            }
        }
        for pane in bundle.panesByID.values {
            try pane.route?.validate()
        }
    }
}

private struct TerminalSessionManagementDialogPresentation: ViewModifier {
    @Binding var isPresented: Bool
    let confirmation: TerminalSessionManagementConfirmation?
    let onAction: (TerminalSessionManagementDialogSpec.ActionKind, TerminalSessionManagementConfirmation) -> Void

    func body(content: Content) -> some View {
        let title = confirmation?.dialogSpec?.title ?? ""
        #if os(iOS)
        content.confirmationDialog(title, isPresented: $isPresented, titleVisibility: .visible, presenting: confirmation) { item in
            if let spec = item.dialogSpec {
                ForEach(spec.actions) { action in
                    dialogButton(action, item: item)
                }
            }
        } message: { item in
            if let message = item.dialogSpec?.message {
                Text(verbatim: message)
            }
        }
        #else
        content.alert(title, isPresented: $isPresented, presenting: confirmation) { item in
            if let spec = item.dialogSpec {
                ForEach(spec.actions) { action in
                    dialogButton(action, item: item)
                }
            }
        } message: { item in
            if let message = item.dialogSpec?.message {
                Text(verbatim: message)
            }
        }
        #endif
    }

    @ViewBuilder
    private func dialogButton(
        _ action: TerminalSessionManagementDialogSpec.Action,
        item: TerminalSessionManagementConfirmation
    ) -> some View {
        switch action.role {
        case .cancel:
            Button(action.title, role: .cancel) { onAction(action.kind, item) }
        case .destructive:
            Button(action.title, role: .destructive) { onAction(action.kind, item) }
        case .defaultAction:
            Button(action.title) { onAction(action.kind, item) }
                .keyboardShortcut(.defaultAction)
        }
    }
}
