import SwiftUI
import UIKit

/// Single workspace-owned coordinator that hands off UIKit first responder synchronously when the
/// next terminal is already in the window, or at `didMoveToWindow()` / `layoutSubviews()` when
/// UIKit mounts a newly active pane into the window.
@MainActor
final class TerminalFirstResponderCoordinator {
    weak var store: TerminalStore?
    private weak var pendingSession: MobileTerminalSessionController?

    func handleHandoff(previousHadFirstResponder: Bool, nextSession: MobileTerminalSessionController?) {
        pendingSession = nil
        guard previousHadFirstResponder,
              store?.isPresentingWorkspace == true,
              let nextSession else { return }
        if nextSession.terminalView.window != nil {
            _ = nextSession.terminalView.becomeFirstResponder()
        } else {
            pendingSession = nextSession
        }
    }

    func fulfillIfAttached(for sessionID: UUID? = nil) {
        guard let target = pendingSession,
              store?.isPresentingWorkspace == true,
              store?.activeSession?.id == target.id else {
            pendingSession = nil
            return
        }
        if let sessionID, target.id != sessionID { return }
        guard target.terminalView.window != nil else { return }
        pendingSession = nil
        _ = target.terminalView.becomeFirstResponder()
    }

    func cancel() {
        pendingSession = nil
    }
}

struct TerminalPaneResponderMountObserver: UIViewRepresentable {
    final class ObserverView: UIView {
        var sessionID: UUID
        weak var coordinator: TerminalFirstResponderCoordinator?

        init(sessionID: UUID, coordinator: TerminalFirstResponderCoordinator) {
            self.sessionID = sessionID
            self.coordinator = coordinator
            super.init(frame: .zero)
            isHidden = true
            isUserInteractionEnabled = false
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError() }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            guard window != nil else { return }
            coordinator?.fulfillIfAttached(for: sessionID)
            let sid = sessionID
            RunLoop.main.perform { [weak coordinator] in
                MainActor.assumeIsolated { coordinator?.fulfillIfAttached(for: sid) }
            }
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            coordinator?.fulfillIfAttached(for: sessionID)
        }
    }

    let sessionID: UUID
    let coordinator: TerminalFirstResponderCoordinator

    func makeUIView(context: Context) -> ObserverView {
        ObserverView(sessionID: sessionID, coordinator: coordinator)
    }

    func updateUIView(_ uiView: ObserverView, context: Context) {
        uiView.sessionID = sessionID
        uiView.coordinator = coordinator
        coordinator.fulfillIfAttached(for: sessionID)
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
                        onDismissCover: {
                            responderCoordinator.cancel()
                            _ = session.terminalView.resignFirstResponder()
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
                                    previewShowFontHUD: previewShowFontHUD && item.id == session.id
                                )
                                .background(
                                    TerminalPaneResponderMountObserver(
                                        sessionID: item.id,
                                        coordinator: responderCoordinator
                                    )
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
