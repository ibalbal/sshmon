import SwiftUI
import UIKit

/// Single workspace-owned coordinator for UIKit first responder across initial mount, tab switches,
/// split focus changes, search close, keyboard toggle, dismissal, and `⌘W` close.
/// Real `TerminalHostContainerView` instances notify it directly upon `didMoveToWindow()` / `attach(...)`.
@MainActor
final class TerminalFirstResponderCoordinator {
    weak var store: TerminalStore?
    private weak var pendingSession: MobileTerminalSessionController?

    func requestFocus(for session: MobileTerminalSessionController?) {
        pendingSession = nil
        guard store?.isPresentingWorkspace == true, let session else { return }
        claimOrDeferFocus(for: session)
    }

    func activate(_ session: MobileTerminalSessionController) {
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
        if active.terminalView.isFirstResponder {
            _ = active.terminalView.resignFirstResponder()
        } else {
            claimOrDeferFocus(for: active)
        }
    }

    func handleHandoff(previousHadFirstResponder: Bool, nextSession: MobileTerminalSessionController?) {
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
        guard target.id == sessionID, target.terminalView.window != nil else { return }
        pendingSession = nil
        _ = target.terminalView.becomeFirstResponder()
    }

    func resignAndCancel() {
        pendingSession = nil
        _ = store?.activeSession?.terminalView.resignFirstResponder()
    }

    func cancel() {
        pendingSession = nil
    }

    private func claimOrDeferFocus(for session: MobileTerminalSessionController) {
        guard store?.activeSession?.id == session.id else { return }
        if session.terminalView.window != nil {
            if !session.terminalView.isFirstResponder {
                _ = session.terminalView.becomeFirstResponder()
            }
        } else {
            pendingSession = session
        }
    }
}

/// Full-screen terminal host: depends strictly on `TerminalStore` ONLY (never reads `FleetStore` or `MobileAppModel`)
/// and acts as the single owner coordinating first-responder handoff across tab switches, split focus, and `⌘W` close.
struct MobileFullScreenTerminalView: View {
    @Environment(TerminalStore.self) private var terminalStore
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.dismiss) private var dismiss
    @State private var showingNewConnectionSheet = false
    @State private var responderCoordinator = TerminalFirstResponderCoordinator()
    var previewShowFontHUD: Bool = false

    private var activeSession: MobileTerminalSessionController? {
        terminalStore.activeSession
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
                        responderCoordinator: responderCoordinator,
                        onDismissCover: {
                            responderCoordinator.resignAndCancel()
                            terminalStore.isPresentingWorkspace = false
                            dismiss()
                        },
                        onSelectSession: { _ = terminalStore.selectSession($0) },
                        onNewSession: { showingNewConnectionSheet = true },
                        onCloseSession: { terminalStore.closeSession(id: $0) }
                    )

                    MobileShareReadOnlyLockBanner(session: session)

                    if horizontalSizeClass == .regular {
                        TerminalSplitWorkspaceView(
                            previewShowFontHUD: previewShowFontHUD,
                            responderCoordinator: responderCoordinator
                        )
                    } else {
                        TabView(selection: selectionBinding(for: session.id)) {
                            ForEach(terminalStore.sessions) { item in
                                TerminalSessionPage(
                                    session: item,
                                    isActive: item.id == session.id,
                                    previewShowFontHUD: previewShowFontHUD && item.id == session.id,
                                    responderCoordinator: responderCoordinator
                                )
                                .tag(item.id)
                            }
                        }
                        .tabViewStyle(.page(indexDisplayMode: .never))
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
            terminalStore.onRequestNewSessionSheet = {
                showingNewConnectionSheet = true
            }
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
            terminalStore.onActiveSessionHandoff = nil
        }
        .sheet(isPresented: $showingNewConnectionSheet) {
            NewTerminalSessionSheet()
        }
        .background { MobileEcosystemTerminalSheetHost() }
    }

    private func sessionPageIndicators(activeID: UUID) -> some View {
        VStack(spacing: 4) {
            HStack(spacing: 6) {
                ForEach(terminalStore.sessions) { item in
                    let isCurrent = item.id == activeID
                    Capsule()
                        .fill(isCurrent ? MobilePalette.text : MobilePalette.line)
                        .frame(width: isCurrent ? 18 : 5, height: 5)
                        .motionAware(MobileMotion.select, value: isCurrent)
                }
            }
            Text("顶部标签切换会话 · 终端内横滑选词 · 双指捏合调字号")
                .font(MobileType.caption)
                .foregroundStyle(MobilePalette.muted)
        }
        .padding(.vertical, 6)
        .frame(maxWidth: .infinity)
        .background(MobilePalette.terminalBackground)
    }
}
