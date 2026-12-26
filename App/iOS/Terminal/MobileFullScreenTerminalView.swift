import SSHMonCore
import SwiftUI
import UIKit

/// Single workspace-owned coordinator for UIKit first responder across initial mount, tab switches,
/// split focus changes, search close, keyboard toggle, dismissal, and `⌘W` close.
/// Strictly consumes `MobileTerminalSessionDriving` host-focus APIs (zero direct `terminalView` access).
@MainActor
final class TerminalFirstResponderCoordinator {
    weak var store: TerminalStore?
    private weak var pendingSession: (any MobileTerminalSessionDriving)?

    func requestFocus(for session: (any MobileTerminalSessionDriving)?) {
        pendingSession = nil
        guard store?.isPresentingWorkspace == true, let session else { return }
        claimOrDeferFocus(for: session)
    }

    func activate(_ session: any MobileTerminalSessionDriving) {
        pendingSession = nil
        guard let store, store.isPresentingWorkspace else { return }
        if store.activeSession?.id != session.id {
            guard store.focusSession(id: session.id) else { return }
        }
        claimOrDeferFocus(for: session)
    }

    func toggleKeyboard() {
        pendingSession = nil
        guard store?.isPresentingWorkspace == true,
              let active = store?.activeSession else { return }
        if active.isHostFirstResponder {
            _ = active.resignHostFocus()
        } else {
            claimOrDeferFocus(for: active)
        }
    }

    func handleHandoff(previousHadFirstResponder: Bool, nextSession: (any MobileTerminalSessionDriving)?) {
        let hadPendingFocus = pendingSession != nil
        pendingSession = nil
        guard previousHadFirstResponder || hadPendingFocus,
              store?.isPresentingWorkspace == true,
              let nextSession else { return }
        claimOrDeferFocus(for: nextSession)
    }

    func terminalHostDidMount(sessionID: UUID) {
        guard let target = pendingSession,
              store?.isPresentingWorkspace == true,
              store?.activeSession?.id == target.id else {
            pendingSession = nil
            return
        }
        guard target.id == sessionID, target.isHostMountedInWindow else { return }
        pendingSession = nil
        _ = target.requestHostFocus()
    }

    func resignAndCancel() {
        pendingSession = nil
        _ = store?.activeSession?.resignHostFocus()
    }

    func cancel() {
        pendingSession = nil
    }

    private func claimOrDeferFocus(for session: any MobileTerminalSessionDriving) {
        guard store?.activeSession?.id == session.id, !session.state.isHistoryOnly else { return }
        if session.isHostMountedInWindow {
            if !session.isHostFirstResponder {
                _ = session.requestHostFocus()
            }
        } else {
            pendingSession = session
        }
    }
}

/// Full-screen terminal host: depends on `TerminalStore` ONLY (never reads `FleetStore` or `MobileAppModel`),
/// hosts a single `TerminalWorkspacePresentationState` sheet presenter and native confirmation dialogs,
/// and supports lossless compact/Stage Manager split pane collapsing.
struct MobileFullScreenTerminalView: View {
    @Environment(TerminalStore.self) private var terminalStore
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.dismiss) private var dismiss

    @State private var showingNewConnectionSheet = false
    @State private var showingCompactSplitPopover = false
    @State private var responderCoordinator = TerminalFirstResponderCoordinator()
    @State private var presentationState: TerminalWorkspacePresentationState
    @State private var confirmationCoordinator: TerminalSessionConfirmationCoordinator
    var previewShowFontHUD: Bool = false

    init(
        previewShowFontHUD: Bool = false,
        presentationState: TerminalWorkspacePresentationState = TerminalWorkspacePresentationState(),
        confirmationCoordinator: TerminalSessionConfirmationCoordinator = TerminalSessionConfirmationCoordinator()
    ) {
        self.previewShowFontHUD = previewShowFontHUD
        _presentationState = State(initialValue: presentationState)
        _confirmationCoordinator = State(initialValue: confirmationCoordinator)
    }

    static func makeConfirmationModifier(
        coordinator: TerminalSessionConfirmationCoordinator,
        presentationState: TerminalWorkspacePresentationState,
        terminalStore: TerminalStore
    ) -> TerminalLifecycleConfirmationModifier<BoundTerminalLifecycleConfirmation> {
        TerminalLifecycleConfirmationModifier(
            item: Bindable(coordinator).pendingConfirmation
        ) { action, bound in
            coordinator.performConfirmation(
                action,
                bound: bound,
                presentationState: presentationState,
                onForget: { id, mode in await terminalStore.forgetSession(id: id, mode: mode) }
            )
        }
    }

    private var activeSession: MobileTerminalSessionController? {
        terminalStore.activeSession
    }

    private var splitPaneItems: [TerminalSplitPaneItem] {
        terminalStore.splitLeafIDs.compactMap { leafID in
            guard let sess = terminalStore.session(for: leafID) else { return nil }
            return TerminalSplitPaneItem(
                id: sess.id,
                title: sess.title,
                subtitle: sess.subtitle,
                isFocused: sess.id == terminalStore.selectedSessionID
            )
        }
    }

    private func selectionBinding(for currentID: UUID) -> Binding<UUID> {
        Binding(
            get: { terminalStore.selectedSessionID ?? currentID },
            set: { _ = terminalStore.selectSession($0) }
        )
    }

    var body: some View {
        #if DEBUG
        let _ = { TerminalRenderDiagnostics.fullScreenBodyEvaluations += 1 }()
        #endif
        Group {
            if let session = activeSession {
                VStack(spacing: 0) {
                    TerminalTopStrip(
                        sessions: terminalStore.sessions,
                        activeSession: session,
                        presentationState: presentationState,
                        responderCoordinator: responderCoordinator,
                        onDismissCover: {
                            responderCoordinator.resignAndCancel()
                            terminalStore.isPresentingWorkspace = false
                            dismiss()
                        },
                        onSelectSession: { _ = terminalStore.selectSession($0) },
                        onRenameSession: { id, newTitle in
                            guard let entry = terminalStore.recoverySnapshot.entries.first(where: { $0.openSessionID == id }) else { return }
                            Task {
                                do { try await terminalStore.rename(entry.id, to: newTitle) }
                                catch { presentationState.showTransientFeedback(TerminalStore.managementError(error), for: id) }
                            }
                        },
                        onNewSession: { showingNewConnectionSheet = true },
                        onReconnectAsNewSession: { id in
                            Task {
                                if case .failure(let error) = await terminalStore.reconnectAsNewSession(from: id) {
                                    let msg = error.message.isEmpty ? "无法开启新会话，请检查网络连接。" : error.message
                                    presentationState.showTransientFeedback(msg, for: id)
                                }
                            }
                        },
                        onDetachSession: { id in Task { _ = await terminalStore.detachSession(id: id) } },
                        onRequestCloseSession: { id in requestClose(sessionID: id) },
                        onRequestForgetSession: { id in requestForget(sessionID: id) }
                    )

                    MobileShareReadOnlyLockBanner(session: session)

                    if horizontalSizeClass == .regular {
                        TerminalSplitWorkspaceView(
                            previewShowFontHUD: previewShowFontHUD,
                            presentationState: presentationState,
                            responderCoordinator: responderCoordinator
                        )
                    } else {
                        if splitPaneItems.count > 1 {
                            TerminalCollapsedPaneStrip(
                                panes: splitPaneItems,
                                maxLeaves: terminalStore.maxTerminalLeaves,
                                onFocusPane: { _ = terminalStore.focusSession(id: $0) },
                                onOpenSplitPopover: { showingCompactSplitPopover = true }
                            )
                        }

                        TabView(selection: selectionBinding(for: session.id)) {
                            ForEach(terminalStore.sessions) { item in
                                TerminalSessionPage(
                                    session: item,
                                    isActive: item.id == session.id,
                                    isVisible: item.id == session.id,
                                    previewShowFontHUD: previewShowFontHUD && item.id == session.id,
                                    presentationState: presentationState,
                                    onFocusRequested: { responderCoordinator.activate(item) },
                                    onRequestDetach: { _ = await terminalStore.detachSession(id: item.id) },
                                    onRequestForget: { mode in
                                        await terminalStore.forgetSession(id: item.id, mode: mode)
                                    },
                                    onRequestReconnectAsNew: {
                                        await terminalStore.reconnectAsNewSession(from: item.id)
                                    }
                                ) {
                                    MobileTerminalRepresentable(
                                        session: item,
                                        responderCoordinator: responderCoordinator
                                    )
                                }
                                .tag(item.id)
                            }
                        }
                        .tabViewStyle(.page(indexDisplayMode: .never))
                        .scrollDisabled(session.blocksOuterHorizontalPaging)
                        .onGeometryChange(for: CGSize.self) { $0.size } action: { newSize in
                            terminalStore.updateWorkspaceViewport(size: newSize, isCompactWidth: true)
                        }

                        if terminalStore.sessions.count > 1 {
                            sessionPageIndicators(activeID: session.id)
                        }
                    }
                }
                .background(MobilePalette.terminalBackground.ignoresSafeArea())
            } else {
                Color.clear.onAppear {
                    terminalStore.isPresentingWorkspace = false
                    dismiss()
                }
            }
        }
        .onAppear {
            terminalStore.setCompactWidth(horizontalSizeClass != .regular)
            responderCoordinator.store = terminalStore
            terminalStore.onRequestNewSessionSheet = { showingNewConnectionSheet = true }
            terminalStore.onRequestCloseSession = { id in requestClose(sessionID: id) }
            terminalStore.onActiveSessionHandoff = { hadResponder, next in
                responderCoordinator.handleHandoff(previousHadFirstResponder: hadResponder, nextSession: next)
            }
            responderCoordinator.requestFocus(for: terminalStore.activeSession)
        }
        .onChange(of: horizontalSizeClass) { _, newSizeClass in
            terminalStore.setCompactWidth(newSizeClass != .regular)
        }
        .onDisappear {
            responderCoordinator.cancel()
            terminalStore.onRequestNewSessionSheet = nil
            terminalStore.onRequestCloseSession = nil
            terminalStore.onActiveSessionHandoff = nil
        }
        .modifier(
            Self.makeConfirmationModifier(
                coordinator: confirmationCoordinator,
                presentationState: presentationState,
                terminalStore: terminalStore
            )
        )
        .sheet(isPresented: $showingNewConnectionSheet) {
            NewTerminalSessionSheet()
        }
        .sheet(isPresented: $showingCompactSplitPopover) {
            NavigationStack {
                TerminalSplitControlsPopover(
                    panes: splitPaneItems,
                    maxLeaves: terminalStore.maxTerminalLeaves,
                    companionPane: currentCompanionChoice,
                    canBroadcastInput: terminalStore.canBroadcastInput,
                    isBroadcastInputEnabled: terminalStore.isBroadcastInputEnabled,
                    onSplitRight: {
                        showingCompactSplitPopover = false
                        if let active = terminalStore.activeSession {
                            _ = terminalStore.duplicateSessionIntoSplit(active, axis: .horizontal)
                        }
                    },
                    onSplitDown: {
                        showingCompactSplitPopover = false
                        if let active = terminalStore.activeSession {
                            _ = terminalStore.duplicateSessionIntoSplit(active, axis: .vertical)
                        }
                    },
                    onEqualize: {
                        showingCompactSplitPopover = false
                        terminalStore.equalizeSplits()
                    },
                    onCloseFocused: {
                        showingCompactSplitPopover = false
                        if let id = terminalStore.selectedSessionID { requestClose(sessionID: id) }
                    },
                    onFocusPane: { paneID in
                        showingCompactSplitPopover = false
                        _ = terminalStore.focusSession(id: paneID)
                    },
                    onSelectCompanion: { choice in
                        showingCompactSplitPopover = false
                        switch choice {
                        case .none: terminalStore.setCompanionPane(nil)
                        case .diff: terminalStore.setCompanionPane(.diff)
                        case .telemetry: terminalStore.setCompanionPane(.telemetry)
                        case .sftp: terminalStore.setCompanionPane(.sftp)
                        }
                    },
                    onToggleBroadcast: {
                        showingCompactSplitPopover = false
                        terminalStore.toggleBroadcastInput()
                    }
                )
                .navigationTitle("已折叠窗格")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("关闭") { showingCompactSplitPopover = false }
                    }
                }
            }
            .presentationDetents([.medium, .large])
            .presentationDragIndicator(.visible)
        }
        .sheet(item: Bindable(presentationState).activeSheet, onDismiss: {
            presentationState.presentQueuedSheetIfNeeded()
        }) { request in
            workspaceSheetContent(for: request)
        }
        .background { MobileEcosystemTerminalSheetHost() }
    }

    private var currentCompanionChoice: TerminalSplitCompanionChoice {
        switch terminalStore.companionPane {
        case nil: return .none
        case .diff: return .diff
        case .telemetry: return .telemetry
        case .sftp: return .sftp
        }
    }

    @ViewBuilder
    private func workspaceSheetContent(for request: TerminalWorkspacePresentationState.ActiveSheet) -> some View {
        if let targetSession = terminalStore.session(for: request.sessionID) {
            switch request.kind {
            case .openTextSnapshot:
                TerminalTextSnapshotSheet(
                    title: targetSession.title,
                    loadSnapshot: { await targetSession.captureTextSnapshot(maxScrollbackLines: 400) },
                    onOpenPathInSFTP: { remotePath in
                        presentationState.enqueueAfterDismiss(.openSFTP(initialPath: remotePath), to: targetSession.id)
                    },
                    onOpenLocalhostPort: { port in
                        presentationState.enqueueAfterDismiss(.openPortForward(port: port), to: targetSession.id)
                    }
                )
            case .openSnippets(let parameterSnippet):
                TerminalSnippetsSheet(vault: terminalStore.snippets, initialParameterEntry: parameterSnippet) { command, autoExec in
                    targetSession.sendCommandText(command, executeImmediately: autoExec)
                }
                .onDisappear {
                    targetSession.syncToolbarSnippets(from: terminalStore.snippets)
                }
            case .openSFTP(let initialPath):
                MobileSFTPBrowserSheet(
                    title: targetSession.title,
                    target: targetSession.target,
                    credentialSource: targetSession.credentialSource,
                    initialPath: initialPath
                )
            case .openPortForward(let port):
                MobilePortForwardSheet(
                    defaults: terminalStore.appearanceStore.defaults,
                    title: targetSession.title,
                    target: targetSession.target,
                    credentialSource: targetSession.credentialSource,
                    suggestedRemotePort: port ?? targetSession.state.detectedLocalhostPort
                )
            case .toggleSearch:
                EmptyView()
            }
        } else {
            EmptyView()
        }
    }

    private func requestClose(sessionID: UUID) {
        guard let session = terminalStore.session(for: sessionID) else { return }
        let presentation = TerminalSessionHeaderPresentation.make(from: session)
        confirmationCoordinator.requestClose(
            for: session,
            presentation: presentation,
            onDetach: { _ = await terminalStore.detachSession(id: sessionID) }
        )
    }

    private func requestForget(sessionID: UUID) {
        guard let session = terminalStore.session(for: sessionID) else { return }
        let presentation = TerminalSessionHeaderPresentation.make(from: session)
        confirmationCoordinator.requestForget(for: session, presentation: presentation)
    }

    private func sessionPageIndicators(activeID: UUID) -> some View {
        HStack(spacing: 6) {
            ForEach(terminalStore.sessions) { item in
                let isCurrent = item.id == activeID
                Capsule()
                    .fill(isCurrent ? MobilePalette.text : MobilePalette.line)
                    .frame(width: isCurrent ? 16 : 5, height: 5)
            }
        }
        .padding(.vertical, 6)
        .frame(maxWidth: .infinity)
        .background(MobilePalette.terminalBackground)
        .accessibilityHidden(true)
    }
}
